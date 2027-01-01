import ../../make-test.nix (
  { pkgs }:
  let
    # The normal t key launches this finite host-tool wrapper. It performs no
    # namespace or mount setup: that must be done by ct top itself.
    topInspection = pkgs.writeShellScriptBin "top" ''
      set -eu
      base="$CT_TOP_INSPECTION_BASE"
      readlink /proc/self/ns/pid > "$base.inspection-ns"
      ${pkgs.procps}/bin/top -b -n 1 -c -w 512 > "$base.inspection-output.tmp"
      mv "$base.inspection-output.tmp" "$base.inspection-output"
      echo 0 > "$base.inspection-status"
    '';
    topTerminal = pkgs.writeText "ct-top-terminal.rb" ''
      require 'io/console'
      require 'json'
      require 'pty'
      require 'strscan'

      # Only accept a fresh clear-delimited redraw, and retain its terminal
      # coordinates. Removing CSI bytes alone cannot prove footer placement.
      class TerminalFrame
        def initialize(height, width)
          @height, @width = height, width
          @rows = Array.new(height) { Array.new(width, ' ') }
          @row = @column = 0
          @saved = [0, 0]
          @last = ' '
        end

        def render(bytes)
          input = StringScanner.new(bytes.dup.force_encoding('UTF-8').scrub)
          until input.eos?
            if (sequence = input.scan(/\e\[[0-?]*[ -\/]*[@-~]/))
              control(sequence)
            elsif input.scan(/\e[()][0-9A-Za-z]|\e[=>]/)
              # Character-set and keypad modes do not change coordinates.
            elsif input.scan(/\e7/)
              @saved = [@row, @column]
            elsif input.scan(/\e8/)
              @row, @column = @saved
            else
              char = input.getch
              case char
              when "\r" then @column = 0
              when "\n" then @row = [@row + 1, @height - 1].min
              when "\b" then @column = [@column - 1, 0].max
              when "\t" then @column = [(@column / 8 + 1) * 8, @width - 1].min
              else write(char) if char >= ' '
              end
            end
          end
          @rows.map { |row| row.join.rstrip }
        end

        def write(char)
          if @column >= @width
            @column = 0
            @row = [@row + 1, @height - 1].min
          end
          @rows[@row][@column] = char
          @column += 1
          @last = char
        end

        def control(sequence)
          values = sequence[2...-1].split(';').map(&:to_i)
          count = [values.fetch(0, 1), 1].max
          case sequence[-1]
          when 'H', 'f'
            @row = count - 1
            @column = [values.fetch(1, 1), 1].max - 1
          when 'A' then @row -= count
          when 'B' then @row += count
          when 'C' then @column += count
          when 'D' then @column -= count
          when 'G', '`' then @column = count - 1
          when 'd' then @row = count - 1
          when 'b' then count.times { write(@last) }
          when 'X' then (@column...[@column + count, @width].min).each { |column| @rows[@row][column] = ' ' }
          when 'K'
            range = case values.fetch(0, 0)
                    when 1 then 0..[@column, @width - 1].min
                    when 2 then 0...@width
                    else @column...@width
                    end
            range.each { |column| @rows[@row][column] = ' ' }
          when 'J'
            if values.fetch(0, 0) == 2
              @rows = Array.new(@height) { Array.new(@width, ' ') }
            else
              (@row...@height).each do |row|
                first = row == @row ? @column : 0
                (first...@width).each { |column| @rows[row][column] = ' ' }
              end
            end
          when 'm', 'h', 'l', 'r', 't'
            # Attributes, modes and the scrolling region do not move the cursor.
          else raise "unsupported terminal control: #{sequence.inspect}"
          end
          @row = @row.clamp(0, @height - 1)
          @column = @column.clamp(0, @width)
        end
      end

      base = ARGV.fetch(0)
      clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      redraw_key = "\e[5~"
      command = 'stty cols 75 rows 12; exec osctl ct top --rate 10 --no-processes --no-zfs --no-netif'
      status = nil
      dimensions = [12, 75]
      environment = {
        'TERM' => 'xterm', 'PATH' => "${topInspection}/bin:#{ENV.fetch('PATH')}",
        'CT_TOP_INSPECTION_BASE' => base
      }
      PTY.spawn(environment, 'sh', '-c', command) do |reader, writer, pid|
        File.write("#{base}.pid", pid.to_s)
        previous = nil
        pending = nil
        frame_number = 0
        frame_started = false
        redraw_at = nil
        quit_at = nil
        screen = +"".b
        begin
          File.open("#{base}.raw", 'wb') do |log|
            log.sync = true
            until (status = Process.waitpid2(pid, Process::WNOHANG)&.last)
              ready = IO.select([reader], nil, nil, 0.05)
              if ready
                begin
                  bytes = reader.readpartial(16_384)
                rescue Errno::EIO
                  # Linux PTYs report EIO while the exiting child is reaped.
                  sleep(0.05)
                  next
                end
                log.write(bytes)
                if pending
                  screen << bytes
                  if (clear = screen.rindex("\e[2J".b))
                    screen = screen.byteslice(clear + 4..)
                    frame_started = true
                  end
                end
              elsif pending && frame_started && !screen.empty?
                # Only a new clear-delimited frame can acknowledge an input.
                # Keep binary bytes until idle, including split UTF-8/escapes.
                rows = TerminalFrame.new(*dimensions).render(screen)
                plain = rows.join("\n")
                frame_number += 1
                frame = { sequence: pending, number: frame_number, screen: plain, rows:, dimensions: }
                File.write("#{base}.screen.tmp", plain)
                File.rename("#{base}.screen.tmp", "#{base}.screen")
                File.write("#{base}.frame.tmp", JSON.generate(frame))
                File.rename("#{base}.frame.tmp", "#{base}.frame")
                File.open("#{base}.frames.jsonl", 'a') { |io| io.puts(JSON.generate(frame)) }
                pending = nil
              end

              input = File.exist?("#{base}.input") ? File.read("#{base}.input") : nil
              if input && input != previous
                sequence, key = input.split(':', 2)
                key = key.strip
                # Quit must not wait for a missing frame acknowledgement.
                if key == 'q'
                  previous = input
                  writer.write(key)
                  quit_at = clock.call
                elsif !ready && !pending
                  # Drain old output before associating a redraw with input.
                  previous = input
                  pending = sequence.to_i
                  screen = +"".b
                  frame_started = false
                  if key == 'wide' || key == 'compact'
                    dimensions = key == 'wide' ? [24, 140] : [12, 75]
                    writer.winsize = dimensions
                    Process.kill('WINCH', pid)
                  else
                    writer.write(key == 'down' ? "\eOB" : key) unless key == 'redraw'
                  end
                  # Page Up clears this fixture's first/only page without changing
                  # sort or selection. FIFO consumes the action before the redraw.
                  writer.write(redraw_key)
                  redraw_at = clock.call + 0.5
                end
              end
              raise 'ct top did not quit within three seconds' if quit_at && clock.call - quit_at > 3

              if pending && !quit_at && clock.call >= redraw_at
                # Bounded by the caller's phase deadline; never replay p.
                writer.write(redraw_key)
                redraw_at = clock.call + 0.5
              end
            end
          end
        ensure
          unless status
            begin
              Process.kill('KILL', pid)
            rescue Errno::ESRCH
              nil
            end
            Process.waitpid(pid)
          end
        end
      end
      exit(status.exitstatus || 128 + status.termsig)
    '';
  in
  {
    name = "osctld-restart";
    # Expanded lifecycle coverage changes the whole-parent runtime. Use the
    # default unknown band until completed full-parent CI is available.
    schedulingCost = 10;

    description = ''
      Test osctld graceful and abrupt restarts with idle and active clients
    '';

    tags = [ "ci" ];

    machine = (import ../../machines/vpsadminos/tank.nix pkgs) // {
      modules = [
        {
          system.extraDependencies = [
            topTerminal
            topInspection
          ];
        }
      ];
      shells = [
        "client"
        "restart"
      ];
    };

    testScript = ''
      require 'json'
      require 'shellwords'

      OSCTLD_SOCKET = '/run/osctl/osctld.sock'
      JOB_DIR = '/tmp/osctld-restart-jobs'

      def self.ensure_ready
        machine.start
        wait_osctld_ready
        machine.wait_until_online
      end

      def self.wait_osctld_ready
        machine.wait_for_service('osctld')
        machine.wait_until_succeeds("test -S #{OSCTLD_SOCKET}", timeout: 60)
        machine.wait_for_osctl_pool('tank')
      end

      def self.restart_osctld
        machine.succeeds('sv -w 60 restart osctld')
        wait_osctld_ready
      end

      def self.ct_state(ctid)
        machine.osctl_json("ct show #{ctid}")['state']
      end

      def self.ct_rootfs(ctid)
        machine.succeeds("osctl ct show -H -o rootfs #{ctid}")[1].strip
      end

      def self.ct_exec(ctid, command)
        machine.succeeds("osctl ct exec #{ctid} /bin/sh -c #{command.inspect}")
      end

      def self.wait_ct_running(ctid)
        wait_for_block(name: "#{ctid} becomes running", timeout: 120) do
          state = ct_state(ctid)
          next false unless state == 'running'

          state
        end

        machine.wait_until_succeeds("osctl ct exec #{ctid} true", timeout: 120)
      end

      def self.write_ct_file(ctid, path, value)
        ct_exec(
          ctid,
          "mkdir -p /#{File.dirname(path)} && printf '%s\\n' #{value.inspect} > /#{path}"
        )
      end

      def self.expect_ct_file(ctid, path, value)
        _, out = ct_exec(ctid, "cat /#{path}")
        expect(out.strip).to eq(value)
      end

      def self.cleanup_ct(*ctids)
        ctids.each do |ctid|
          machine.succeeds("osctl ct del -f --prune #{ctid} >/dev/null 2>&1 || true")
        end
      end

      def self.hook_path(ctid, hook_name)
        "/tank/hook/ct/#{ctid}/#{hook_name}"
      end

      def self.block_paths(label)
        dir = "/tmp/osctld-restart-blocks/#{label}"

        {
          dir:,
          started: "#{dir}/started",
          release: "#{dir}/release"
        }
      end

      def self.install_blocking_hook(ctid, hook_name, label)
        path = hook_path(ctid, hook_name)
        paths = block_paths(label)

        machine.succeeds(<<~CMD)
          rm -rf #{Shellwords.escape(paths[:dir])}
          install -d -m 755 #{Shellwords.escape(paths[:dir])}
          install -d -m 700 #{Shellwords.escape(File.dirname(path))}
          cat > #{Shellwords.escape(path)} <<'EOF'
          #!/bin/sh
          set -eu
          : > #{paths[:started]}
          while [ ! -e #{paths[:release]} ]; do
            sleep 0.1
          done
          EOF
          chmod 700 #{Shellwords.escape(path)}
        CMD
      end

      def self.remove_hook(ctid, hook_name)
        machine.succeeds("rm -f #{Shellwords.escape(hook_path(ctid, hook_name))}")
      end

      def self.wait_block_started(label)
        paths = block_paths(label)
        machine.wait_until_succeeds("test -e #{Shellwords.escape(paths[:started])}", timeout: 60)
      end

      def self.release_block(label)
        paths = block_paths(label)
        machine.succeeds("touch #{Shellwords.escape(paths[:release])}")
      end

      def self.release_block_if_present(label)
        paths = block_paths(label)
        machine.execute(
          "test ! -d #{Shellwords.escape(paths[:dir])} || touch #{Shellwords.escape(paths[:release])}"
        )
      end

      def self.job_ready_path(name)
        "#{JOB_DIR}/#{name}.ready"
      end

      def self.prepare_job(name)
        ready_path = job_ready_path(name)
        machine.succeeds("install -d -m 755 #{JOB_DIR} && rm -f #{Shellwords.escape(ready_path)}")
        ready_path
      end

      def self.shell_job(name, script, shell:, timeout: 120, mark_ready: true)
        ready_path = prepare_job(name)
        command = mark_ready ? ": > #{Shellwords.escape(ready_path)}\n#{script}" : script

        thread = Thread.new do
          machine.execute(command, shell:, timeout:)
        end

        job = {
          name:,
          ready_path:,
          shell:,
          thread:
        }

        wait_shell_job_ready(job) if mark_ready
        job
      end

      def self.shell_job_finished?(job)
        !job[:thread].alive?
      end

      def self.shell_job_result(job)
        job[:thread].value
      rescue StandardError => e
        fail "job #{job[:name]} raised #{e.class}: #{e.message}"
      end

      def self.wait_shell_job(job, timeout: 120)
        status, output = wait_shell_job_exit(job, timeout:)
        return if status == 0

        fail "job #{job[:name]} failed with #{status}: #{output}"
      end

      def self.wait_shell_job_exit(job, timeout: 120)
        wait_for_block(name: "#{job[:name]} exits", timeout:) do
          shell_job_finished?(job)
        end

        shell_job_result(job)
      end

      def self.wait_shell_job_ready(job, timeout: 30)
        wait_until_block_succeeds(name: "#{job[:name]} becomes ready", timeout:) do
          if shell_job_finished?(job)
            status, output = shell_job_result(job)
            fail "job #{job[:name]} exited before becoming ready with #{status}: #{output}"
          end

          machine.succeeds("test -f #{Shellwords.escape(job.fetch(:ready_path))}")
        end
      end

      def self.event_monitor_job(name)
        ready_path = job_ready_path(name)
        shell_job(
          name,
          <<~SH,
            ruby <<'RUBY'
              require 'json'
              require 'socket'

              socket = UNIXSocket.new(#{OSCTLD_SOCKET.inspect})
              socket.gets
              socket.puts({ cmd: :event_subscribe, opts: {} }.to_json)

              response = JSON.parse(socket.gets, symbolize_names: true)

              unless response[:status] && response[:response] == 'subscribed'
                raise(response[:message] || "unexpected response: " + response.inspect)
              end

              File.write(#{ready_path.inspect}, "1\\n")

              socket.each_line do |line|
                response = JSON.parse(line, symbolize_names: true)

                unless response[:status]
                  warn "error: " + response[:message].to_s
                  exit(1)
                end

                event = response[:response]
                break if event.nil?

                puts event.to_json
                STDOUT.flush
              end
            RUBY
          SH
          shell: 'client',
          mark_ready: false
        )
      end

      def self.with_top_job(name)
        out = "#{JOB_DIR}/#{name}.jsonl"
        err = "#{JOB_DIR}/#{name}.stderr"
        cancel = "#{JOB_DIR}/#{name}.cancel"
        machine.succeeds("rm -f #{Shellwords.join([out, err, cancel])}")
        job = shell_job(
          name,
          <<~SH,
            ruby <<'RUBY'
              cancel = #{cancel.inspect}
              exit(1) if File.exist?(cancel)

              pid = Process.spawn('osctl', '-j', 'ct', 'top', '--rate', '2', out: #{out.inspect}, err: #{err.inspect})
              signal_child = ->(signal) do
                Process.kill(signal, pid)
              rescue Errno::ESRCH
                # The child may have exited just before the signal.
                nil
              end
              status = nil
              begin
                deadline = nil
                until (status = Process.waitpid2(pid, Process::WNOHANG)&.last)
                  if deadline && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
                    signal_child.call('KILL')
                    status = Process.waitpid2(pid).last
                    break
                  elsif !deadline && File.exist?(cancel)
                    signal_child.call('TERM')
                    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
                  end
                  sleep(0.05) unless status
                end
              ensure
                unless status
                  signal_child.call('KILL')
                  Process.waitpid(pid)
                end
              end
              exit(status.exitstatus || 128 + status.termsig)
            RUBY
          SH
          shell: 'client', mark_ready: false
        ).merge(out:, err:)
        yield(job)
      ensure
        if job
          original_error = $!
          begin
            unless shell_job_finished?(job)
              machine.succeeds("touch #{Shellwords.escape(cancel)}", timeout: 5)
              fail "#{name} did not leave the client shell after cancellation" unless job[:thread].join(8)
            end
          rescue StandardError, RSpec::Expectations::ExpectationNotMetError => cleanup_error
            raise unless original_error

            warn "#{name} cleanup failed: #{cleanup_error.message}"
          end
        end
      end

      def self.wait_top_window(job)
        wait_for_block(name: "#{job[:name]} publishes a complete JSON window", timeout: 45) do
          if shell_job_finished?(job)
            status, = shell_job_result(job)
            fail "#{job[:name]} exited before a complete window with #{status}"
          end

          status, output = machine.execute("cat #{Shellwords.escape(job[:out])}")
          next false unless status == 0

          # The writer may still be writing the last line. Once it exits,
          # expect_top_exit also checks that every line is valid JSON.
          frames = output.lines.filter_map do |line|
            JSON.parse(line)
          rescue JSON::ParserError
            nil
          end
          frames.each_cons(2).filter_map do |previous, current|
            next unless current['top_schema'] == 2 && current['complete'] && current['inventory_complete']
            next unless current['epoch'] == previous['epoch'] && current['sequence'] == previous['sequence'] + 1
            next unless current['measurement_window_started_monotonic_ns'] == previous['sample_started_monotonic_ns']

            current
          end.last || false
        end
      end

      def self.expect_top_exit(job)
        status, = wait_shell_job_exit(job, timeout: 30)
        expect(status).to eq(1)
        _, errors = machine.succeeds("cat #{Shellwords.escape(job[:err])}")
        expect(errors.lines.grep(/ct top: lost osctld event coverage/).length).to eq(1)
        _, output = machine.succeeds("cat #{Shellwords.escape(job[:out])}")
        expect(output.lines.map { |line| JSON.parse(line).fetch('top_schema') }.uniq).to eq([2])
        machine.succeeds('true', shell: job[:shell])
      end

      def self.tui_input(job, key)
        fail 'previous ct top input is not acknowledged' if job[:pending_input] && key != 'q'

        job[:input_sequence] += 1
        machine.succeeds(
          "printf '%s' #{Shellwords.escape("#{job[:input_sequence]}:#{key}")} > #{job[:base]}.input.tmp; " \
          "mv #{job[:base]}.input.tmp #{job[:base]}.input"
        )
        job[:pending_input] = job[:input_sequence] unless key == 'q'
      end

      def self.with_top_terminal
        base = "#{JOB_DIR}/ct-top-terminal"
        machine.succeeds("rm -f #{base}.*")
        job = shell_job(
          'ct-top-terminal', "ruby ${topTerminal} #{base}", shell: 'client', timeout: 240
        ).merge(base:, input_sequence: 0, last_frame: 0)
        yield(job)
      ensure
        if job
          original_error = $!
          begin
            unless shell_job_finished?(job)
              tui_input(job, 'q')
              wait_shell_job(job, timeout: 8)
            end
          rescue StandardError, RSpec::Expectations::ExpectationNotMetError => cleanup_error
            raise unless original_error

            warn "ct top terminal cleanup failed: #{cleanup_error.message}"
          end
        end
      end

      def self.wait_tui_screen(job, name:, key: 'redraw', &predicate)
        tui_input(job, key)
        wait_for_block(name: "ct top terminal: #{name}", timeout: 30) do
          if shell_job_finished?(job)
            status, log = shell_job_result(job)
            fail "ct top terminal exited with #{status}: #{log}"
          end
          status, output = machine.execute("cat #{job[:base]}.frame")
          next false unless status == 0

          frame = JSON.parse(output)
          next false unless frame.fetch('sequence') == job[:pending_input] && frame.fetch('number') > job[:last_frame]

          job[:pending_input] = nil
          job[:last_frame] = frame.fetch('number')
          screen = frame.fetch('screen')
          rows = frame.fetch('rows')
          footer = rows.last
          fail 'ct top footer page is not on the last line' unless footer.match?(/\[\d+-\d+\/\d+\]$/)
          fail 'ct top status escaped the last-line footer' if rows[0...-1].any? { |row| tui_notice?(row) }
          fail 'ct top static unconfirmed legend remains' if screen.include?('? unconfirmed')
          # All three node loads must remain visible, including at 75x12.
          loads = /load(?:avg| average)\s+\d+\.\d+,\s*\d+\.\d+,\s*\d+\.\d+/
          next screen if screen.match?(loads) && predicate.call(screen)

          tui_input(job, 'redraw')
          false
        end
      end

      def self.tui_ct_row?(screen, label)
        screen.lines.any? { |row| row[0, 15] == format('%-14s ', label) }
      end

      def self.tui_notice?(screen)
        notice = /osctld:|connecting\.\.\.|disconnected;|reconnect|connected;|pool(?:s)? pending|CT unconfirmed|readiness unknown/
        screen.match?(notice)
      end

      def self.kill_osctld
        machine.succeeds(<<~'SH')
          pids=$(ps -eo pid=,args= | awk '$0 ~ /^[[:space:]]*[0-9]+ osctld: main$/ {print $1}')
          test -n "$pids"
          kill -KILL $pids
        SH
      end

      def self.expect_osctl_lost_osctld(job)
        status, log = wait_shell_job_exit(job, timeout: 30)
        expected = [
          'osctld closed connection',
          "No such file or directory - connect(2) for #{OSCTLD_SOCKET}"
        ]

        expect(status).not_to eq(0)
        expect(log).to satisfy { |v| expected.any? { |msg| v.include?(msg) } }
      end

      def self.wait_restart_draining_clients(job)
        wait_until_block_succeeds(name: 'osctld restart reaches client drain', timeout: 30) do
          machine.succeeds("test ! -S #{OSCTLD_SOCKET}")
        end

        if shell_job_finished?(job)
          status, output = shell_job_result(job)
          fail "restart finished before blocked command was released: #{status}: #{output}"
        end
      end

      configure_examples do |config|
        config.default_order = :defined
      end

      ensure_ready

      describe 'idle clients' do
        it 'do not keep osctld restart hanging' do
          ready = job_ready_path('idle-clients')
          idle_job = shell_job(
            'idle-clients',
            <<~SH,
              ruby -rsocket -e '
                sockets = Array.new(8) do
                  s = UNIXSocket.new("/run/osctl/osctld.sock")
                  s.gets
                  s
                end

                File.write(#{ready.inspect}, "1\n")
                sockets.each(&:read)
              '
            SH
            shell: 'client',
            mark_ready: false
          )

          idle_job[:ready_path] = ready
          wait_shell_job_ready(idle_job, timeout: 60)
          restart_osctld
          wait_shell_job(idle_job)
        end

        it 'notifies monitor clients during graceful restart' do
          monitor_job = event_monitor_job('ct-monitor-osctld-graceful-restart')
          wait_shell_job_ready(monitor_job)

          restart_osctld

          _status, log = wait_shell_job_exit(monitor_job, timeout: 30)
          expect(log).to include('"type":"osctld_shutdown"')
        end
      end

      describe 'clients after abrupt osctld death' do
        it 'ct monitor exits instead of spinning' do
          monitor_job = shell_job(
            'ct-monitor-osctld-killed',
            'osctl ct monitor',
            shell: 'client'
          )

          kill_osctld
          expect_osctl_lost_osctld(monitor_job)
          wait_osctld_ready
        end

        it 'ct top ends its JSON stream and starts a fresh epoch after relaunch' do
          old_window = nil
          with_top_job('ct-top-osctld-killed') do |job|
            old_window = wait_top_window(job)
            kill_osctld
            expect_top_exit(job)
          end
          wait_osctld_ready

          with_top_job('ct-top-osctld-relaunched') do |job|
            fresh_window = wait_top_window(job)
            expect(fresh_window.fetch('epoch')).not_to eq(old_window.fetch('epoch'))
            expect(fresh_window.fetch('measurement_window_started_monotonic_ns')).to be >
              old_window.fetch('sample_started_monotonic_ns')

            restart_osctld
            expect_top_exit(job)
          end
        end
      end

      describe 'interactive ct top' do
        ctid = "#{get_container_id}-top"
        other_ctid = "other-#{get_container_id}"
        label = ctid.length > 12 ? "#{ctid[0..11]}.." : ctid

        before(:context) do
          [ctid, other_ctid].each do |id|
            cleanup_ct(id)
            machine.all_succeed(
              "osctl ct new --distribution alpine #{id}",
              "osctl ct unset start-menu #{id}",
              "osctl ct start #{id}"
            )
            wait_ct_running(id)
          end
          [[ctid, 'ct-top-selected'], [other_ctid, 'ct-top-other']].each do |id, marker|
            command = "sh -c 'while :; do sleep 60; done' #{marker} >/dev/null 2>&1 & " \
                      'echo $! > /run/ct-top-marker.pid'
            machine.succeeds("osctl ct exec #{id} sh -c #{Shellwords.escape(command)}")
            verify = %q{pid=$(cat /run/ct-top-marker.pid); kill -0 "$pid"; tr '\000' ' ' < /proc/$pid/cmdline}
            machine.succeeds("osctl ct exec #{id} sh -c #{Shellwords.escape(verify)} | grep -F #{marker}")
          end
          machine.succeeds("install -d #{JOB_DIR}; " \
                           "timeout 240 sh -c 'while :; do sleep 60; done' ct-top-host >/dev/null 2>&1 & " \
                           "echo $! > #{JOB_DIR}/ct-top-host.pid")
          machine.succeeds("kill -0 $(cat #{JOB_DIR}/ct-top-host.pid); " \
                           "tr '\\000' ' ' < /proc/$(cat #{JOB_DIR}/ct-top-host.pid)/cmdline | grep -F ct-top-host")
        end

        after(:context) do
          machine.succeeds('zfs set org.vpsadminos.osctl:active=yes tank')
          machine.succeeds('sv -w 60 start osctld')
          machine.execute('osctl pool import tank')
          wait_osctld_ready
          [ctid, other_ctid].each { |id| cleanup_ct(id) }
          machine.execute("test ! -f #{JOB_DIR}/ct-top-host.pid || kill $(cat #{JOB_DIR}/ct-top-host.pid)")
        end

        it 'retains one terminal through graceful/abrupt restart and delayed pool reimport' do
          init_pid = machine.osctl_json("ct show #{ctid}").fetch('init_pid')
          _, selected_namespace = machine.succeeds("readlink /proc/#{init_pid}/ns/pid")
          other_init = machine.osctl_json("ct show #{other_ctid}").fetch('init_pid')
          _, other_namespace = machine.succeeds("readlink /proc/#{other_init}/ns/pid")
          _, host_namespace = machine.succeeds('readlink /proc/1/ns/pid')
          expect(selected_namespace.strip).not_to eq(other_namespace.strip)
          expect(selected_namespace.strip).not_to eq(host_namespace.strip)
          with_top_terminal do |job|
            wait_tui_screen(job, name: 'initial confirmed compact frame') do |screen|
              tui_ct_row?(screen, label) && !tui_notice?(screen)
            end
            selected = nil
            3.times do
              selected = wait_tui_screen(job, name: 'select container before outage', key: 'down') do |screen|
                screen.lines.last.include?('Selected container:')
              end
              break if selected.lines.last.include?("tank:#{ctid}")
            end
            expect(selected.lines.last).to include("tank:#{ctid}")
            _, top_pid = machine.succeeds("cat #{job[:base]}.pid")

            machine.succeeds('sv -w 60 stop osctld')
            wait_tui_screen(job, name: 'graceful stop retains bare row') do |screen|
              tui_ct_row?(screen, label) && screen.include?('reconnect')
            end
            # Hold displayed data while connection status continues refreshing.
            wait_tui_screen(job, name: 'paused offline frame', key: 'p') do |screen|
              tui_ct_row?(screen, label) && screen.include?('reconnect')
            end
            # Inspect the paused retained run while the daemon is truly down.
            # The real top sees only the selected CT, not the host or other CT.
            machine.succeeds("test ! -S #{OSCTLD_SOCKET}")
            %w[ct-top-selected ct-top-other ct-top-host].each do |marker|
              machine.succeeds("ps -eo args= | grep -Fx 'sh -c while :; do sleep 60; done #{marker}'")
            end
            wait_tui_screen(job, name: 'return from real local top during outage', key: 't') do |screen|
              tui_ct_row?(screen, label) && screen.include?('reconnect')
            end
            machine.succeeds("test $(cat #{job[:base]}.inspection-status) = 0")
            _, inspection_namespace = machine.succeeds("cat #{job[:base]}.inspection-ns")
            expect(inspection_namespace.strip).to eq(selected_namespace.strip)
            _, inspection = machine.succeeds("cat #{job[:base]}.inspection-output")
            expect(inspection).to include('ct-top-selected')
            expect(inspection).not_to include('ct-top-host', 'ct-top-other')
            machine.succeeds("test ! -S #{OSCTLD_SOCKET}; test $(cat #{job[:base]}.pid) = #{top_pid.strip}; kill -0 #{top_pid.strip}")
            machine.succeeds('zfs set org.vpsadminos.osctl:active=no tank')
            machine.succeeds('sv -w 60 start osctld')
            wait_for_block(name: 'daemon ready without imported pools', timeout: 60) do
              status, output = machine.execute(<<~SH)
                ruby <<'RUBY'
                  require 'json'
                  require 'socket'

                  ready = UNIXSocket.open(#{OSCTLD_SOCKET.inspect}) do |socket|
                    socket.gets
                    socket.puts({ cmd: :self_status, opts: {} }.to_json)
                    response = JSON.parse(socket.gets, symbolize_names: true)
                    response[:status] == true && response[:response].is_a?(Hash) && response[:response][:initialized] == true
                  end
                  puts ready
                RUBY
              SH
              status == 0 && JSON.parse(output) == true
            end
            expect(machine.osctl_json('pool ls')).to eq([])
            wait_tui_screen(job, name: 'paused status advances to pool pending') do |screen|
              tui_ct_row?(screen, label) && screen.include?('1 pool pending')
            end
            machine.succeeds("kill -0 #{init_pid}")
            # Longer than --rate: an initialized daemon without the owning pool
            # must not erase the locally proven retained run.
            sleep(11)
            wait_tui_screen(job, name: 'unpaused retention after more than one sample interval', key: 'p') do |screen|
              tui_ct_row?(screen, label) && screen.include?('1 pool pending')
            end

            machine.succeeds('zfs set org.vpsadminos.osctl:active=yes tank')
            machine.succeeds('osctl pool import tank')
            wait_osctld_ready
            wait_tui_screen(job, name: 'delayed import confirms the retained row') do |screen|
              tui_ct_row?(screen, label) && !tui_notice?(screen)
            end
            wait_tui_screen(job, name: '140x24 confirmed frame and footer', key: 'wide') do |screen|
              screen.include?('load average') && screen.include?('Selected container:') &&
                tui_ct_row?(screen, label) && !tui_notice?(screen)
            end
            wait_tui_screen(job, name: '75x12 confirmed return before abrupt restart', key: 'compact') do |screen|
              screen.include?('loadavg') && screen.lines.last.include?('Selected container:') &&
                tui_ct_row?(screen, label) && !tui_notice?(screen)
            end

            # Keep runit down after SIGKILL so the retry is observable.
            machine.succeeds('sv once osctld')
            kill_osctld
            wait_tui_screen(job, name: 'held-down abrupt restart retains bare row') do |screen|
              tui_ct_row?(screen, label) && screen.include?('reconnect')
            end
            machine.succeeds('sv -w 60 start osctld')
            wait_osctld_ready
            wait_tui_screen(job, name: 'abrupt restart recovers confirmed row') do |screen|
              tui_ct_row?(screen, label) && !tui_notice?(screen)
            end
            expect(machine.osctl_json("ct show #{ctid}").fetch('init_pid')).to eq(init_pid)
            machine.succeeds("test $(cat #{job[:base]}.pid) = #{top_pid.strip}; kill -0 #{top_pid.strip}")

            machine.succeeds('sv -w 60 stop osctld')
            wait_tui_screen(job, name: 'offline before timely quit') { |screen| screen.include?('reconnect') }
            tui_input(job, 'q')
            wait_shell_job(job, timeout: 5)
          end
        end
      end

      describe 'active container start' do
        ctid = "#{get_container_id}-start-restart"

        before(:context) do
          wait_osctld_ready
          cleanup_ct(ctid)
          machine.all_succeed(
            "osctl ct new --distribution alpine #{ctid}",
            "osctl ct unset start-menu #{ctid}"
          )
        end

        after(:context) do
          release_block_if_present('ct-start')
          remove_hook(ctid, 'pre-start')
          cleanup_ct(ctid)
        end

        it 'continues through a concurrent osctld restart' do
          install_blocking_hook(ctid, 'pre-start', 'ct-start')
          start_job = shell_job('ct-start', "osctl ct start #{ctid}", shell: 'client')
          wait_block_started('ct-start')

          restart_job = shell_job(
            'restart-during-ct-start',
            'sv -w 180 restart osctld',
            shell: 'restart',
            timeout: 240
          )
          wait_restart_draining_clients(restart_job)

          release_block('ct-start')
          wait_shell_job(start_job)
          wait_shell_job(restart_job, timeout: 240)
          wait_osctld_ready
          wait_ct_running(ctid)
        end
      end

      describe 'active container restart after abrupt osctld death' do
        ctid = "#{get_container_id}-restart-killed"

        before(:context) do
          wait_osctld_ready
          cleanup_ct(ctid)
          machine.all_succeed(
            "osctl ct new --distribution alpine #{ctid}",
            "osctl ct unset start-menu #{ctid}",
            "osctl ct start #{ctid}"
          )
          wait_ct_running(ctid)
        end

        after(:context) do
          release_block_if_present('ct-restart-killed')
          remove_hook(ctid, 'pre-stop')
          cleanup_ct(ctid)
        end

        it 'ct restart exits instead of spinning' do
          install_blocking_hook(ctid, 'pre-stop', 'ct-restart-killed')
          restart_job = shell_job(
            'ct-restart-osctld-killed',
            "osctl ct restart #{ctid}",
            shell: 'client'
          )
          wait_block_started('ct-restart-killed')

          kill_osctld
          expect_osctl_lost_osctld(restart_job)
          release_block('ct-restart-killed')
          wait_osctld_ready
        end
      end

      describe 'active local copy state' do
        ctid = "#{get_container_id}-copy-restart"
        target = "#{ctid}-dst"

        before(:context) do
          wait_osctld_ready
          cleanup_ct(ctid, target)
          machine.all_succeed(
            "osctl ct new --distribution alpine #{ctid}",
            "osctl ct unset start-menu #{ctid}",
            "osctl ct start #{ctid}"
          )
          wait_ct_running(ctid)
          machine.all_succeed(
            "osctl ct cp config #{ctid} #{target}",
            "osctl ct cp rootfs #{ctid}"
          )
        end

        after(:context) do
          release_block_if_present('ct-copy-state')
          remove_hook(ctid, 'pre-stop')
          cleanup_ct(ctid, target)
        end

        it 'continues through restart and remains cleanup-capable' do
          write_ct_file(ctid, 'tmp/osctld-restart-copy/state', 'state-after-restart')
          install_blocking_hook(ctid, 'pre-stop', 'ct-copy-state')

          state_job = shell_job(
            'ct-copy-state',
            "osctl ct cp state #{ctid}",
            shell: 'client',
            timeout: 180
          )
          wait_block_started('ct-copy-state')

          restart_job = shell_job(
            'restart-during-copy-state',
            'sv -w 180 restart osctld',
            shell: 'restart',
            timeout: 240
          )
          wait_restart_draining_clients(restart_job)

          release_block('ct-copy-state')
          wait_shell_job(state_job, timeout: 180)
          wait_shell_job(restart_job, timeout: 240)
          wait_osctld_ready

          machine.succeeds("osctl ct cp cleanup #{ctid}")
          machine.succeeds("osctl ct start #{target}")
          wait_ct_running(target)
          expect_ct_file(target, 'tmp/osctld-restart-copy/state', 'state-after-restart')
        end
      end
    '';
  }
)
