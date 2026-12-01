require 'osctl/exportfs/operations/base'
require 'libosctl'

module OsCtl::ExportFS
  # Attach to the server's namespaces and run an arbitrary code block
  #
  # A new process is forked and attached to namespaces of the server's init
  # process. The code block is run in the forked process.
  class Operations::Server::Exec < Operations::Base
    # @param server [Server]
    def initialize(server, &block)
      super()
      @server = server
      @block = block
      @cgroup = Operations::Server::CGroup.new(server)
      @sys = OsCtl::Lib::Sys.new
    end

    def execute
      unless server.running?
        raise 'the server is not running'
      end

      unless sys.fork_in_pid_namespace_supported?
        raise 'server exec requires Ruby PID namespace entry support'
      end

      pid = server.read_pid
      namespaces = {
        'mnt' => OsCtl::Lib::Sys::CLONE_NEWNS,
        'net' => OsCtl::Lib::Sys::CLONE_NEWNET,
        'uts' => OsCtl::Lib::Sys::CLONE_NEWUTS,
        'ipc' => OsCtl::Lib::Sys::CLONE_NEWIPC,
        'pid' => OsCtl::Lib::Sys::CLONE_NEWPID
      }
      ios = {}

      main = Process.fork do
        cgroup.enter_payload

        begin
          namespaces.each_key do |ns|
            ios[ns] = File.open(File.join('/proc', pid.to_s, 'ns', ns), 'r')
          end

          pid = sys.fork_in_pid_namespace(ios.fetch('pid')) do
            ios.fetch('pid').close
            namespaces.each do |ns, type|
              next if ns == 'pid'

              sys.setns_io(ios.fetch(ns), type)
              ios.fetch(ns).close
            end
            block.call
          ensure
            ios.each_value { |io| io.close unless io.closed? }
          end
        ensure
          ios.each_value { |io| io.close unless io.closed? }
        end
        _waited, status = Process.wait2(pid)
        exit!(status.exitstatus || 1) unless status.success?
      end

      _waited, status = Process.wait2(main)
      return if status.success?

      raise "server exec failed with exit status #{status.exitstatus || 1}"
    end

    protected

    attr_reader :server, :block, :cgroup, :sys
  end
end
