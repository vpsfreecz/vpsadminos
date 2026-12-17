require 'osctld/exceptions'
require 'osctld/container_control/command'
require 'osctld/container_control/commands/wall'
require 'osctld/container_control/frontend'
require 'osctld/container_control/runner'
require 'osctld/container_control/utils/wall'
require 'libosctl'

module OsCtld
  # Stop/shutdown/kill container
  #
  # Available stop modes:
  #
  # - `:stop` attempts a clean shutdown, falls back to kill
  # - `:shutdown` either shuts down the container cleanly, or fails
  # - `:kill` kills the container immediately
  class ContainerControl::Commands::Stop < ContainerControl::Command
    class Frontend < ContainerControl::Frontend
      include ContainerControl::Utils::Wall::Frontend

      # @param mode [:stop, :shutdown, :kill]
      # @param opts [Hash] options
      # @option opts [Integer] :timeout how log to wait for clean shutdown
      # @option opts [String, nil] :message
      # @return [true]
      def execute(mode, **opts)
        unless %i[stop shutdown kill].include?(mode)
          raise ArgumentError, "invalid stop mode '#{mode}'"
        end

        message = opts.delete(:message)

        ret =
          if mode == :kill
            send_kill_notice(message) if message && ct.running?
            force_stop(opts)
          elsif ct.running?
            graceful_opts = opts.merge(halt_from_inside: true)
            graceful_opts[:message] = make_message(message) if message
            exec_runner(
              args: [mode, graceful_opts],
              switch_extra_namespaces: false
            )
          else
            fork_runner(args: [mode, opts])
          end

        ret = force_stop(opts) if !ret.ok? && mode == :stop
        return ret unless ret.ok?

        # LXC cannot remove a payload still containing the shutdown runner.
        # exec_runner has now reaped it and removed its osctl.attach leaf.
        # Remove the empty payload before the next start chooses a suffixed
        # cgroup and leaves helpers in the old, unsuffixed sibling.
        CGroup.rmpath_all(ct.payload_cgroup_path)
        true
      end

      protected

      def send_kill_notice(message)
        # Reap the attached wall runner before freezing the payload.
        ContainerControl::Commands::Wall.run!(ct, message:)
      rescue ContainerControl::Error, SystemCallError
        # The notice is best effort.
      end

      def force_stop(opts)
        with_forced_teardown do
          result = fork_runner(args: [:kill, opts])
          raise result.message unless result.ok?

          result
        end
      rescue StandardError => e
        # DistConfig normally logs errors and continues. A forced stop can
        # leave the original run alive with terminally cancelled clients.
        raise ForcedStopFailed, e.message, e.backtrace
      end

      def with_forced_teardown
        run_conf = ct.get_run_conf
        # Leave the LXC monitor runnable to receive the stop command.
        payload = File.join(ct.cgroup_path, "lxc.payload.#{ct.id}")
        run_conf.nfs_cancellation.capture(run_conf.init_pid)
        # A previously frozen parent also freezes the LXC monitor. Replace
        # that freeze with a payload-only one before establishing the barrier.
        CGroup.thaw_tree(ct.cgroup_path)
        CGroup.freeze_tree(payload)
        # A blocked NFS task may never freeze. Once the kernel rejects new
        # clients throughout the run, LXC can stop init immediately.
        unless run_conf.nfs_cancellation.abort == :tree
          CGroup.wait_frozen(payload)
          # Legacy controls only cover clients we could discover.
          run_conf.nfs_cancellation.abort
        end
        yield
      ensure
        CGroup.thaw_tree(payload) if payload
      end
    end

    class Runner < ContainerControl::Runner
      include ContainerControl::Utils::Wall::Runner

      def execute(mode, opts)
        if opts[:message]
          begin
            ct_wall(opts[:message])
          rescue LXC::Error
            # ignore
          end
        end

        send(:"do_#{mode}", opts)
      end

      protected

      def do_stop(opts)
        if do_shutdown(opts)[:status]
          ok
        else
          error('kill required')
        end
      end

      def do_shutdown(opts)
        timeout = opts[:timeout]

        if opts[:halt_from_inside]
          halt_seconds = run_halt(timeout)
          timeout -= halt_seconds
          timeout = 60 if timeout < 60
        end

        lxc_ct.shutdown(timeout)
        ok
      rescue LXC::Error
        error('unable to shutdown container')
      end

      def do_kill(_opts)
        lxc_ct.stop
        ok
      rescue LXC::Error
        error('unable to kill container')
      end

      # @return [Integer] halt duration in seconds
      def run_halt(timeout)
        t1 = Time.now

        lxc_attach_wait(timeout:) do
          setup_exec_env

          %w[halt poweroff shutdown].each do |cmd|
            LXC.run_command(cmd)
          rescue LXC::Error
            next
          end
        end

        Time.now - t1
      end
    end
  end
end
