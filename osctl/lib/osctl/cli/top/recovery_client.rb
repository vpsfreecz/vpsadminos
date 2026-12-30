require 'osctl/client'
require 'io/wait'

module OsCtl::Cli
  # Deadlines belong only to interactive top. Do not retry arbitrary osctl RPCs.
  class Top::RecoveryClient < OsCtl::Client
    WAIT = 0.5
    MAX_MESSAGE = 4 * 1024 * 1024
    Deadline = Class.new(OsCtl::Client::Error)
    Rejected = Class.new(OsCtl::Client::Error)

    def initialize(*)
      super
      @input = +''
    end

    def open
      @sock = Socket.new(Socket::AF_UNIX, Socket::SOCK_STREAM, 0)
      bounded do
        result = @sock.connect_nonblock(Socket.sockaddr_un(@sock_path), exception: false)
        if result == :wait_writable
          wait(:write)
          error = @sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_ERROR).int
          raise SystemCallError.new('connect', error) unless error == 0
        end
        @version = receive_version[:version]
      end
    end

    def request(command, **opts)
      bounded do
        cmd(command, **opts)
        response!.data
      end
    end

    def response!
      response = receive_resp
      raise Rejected, response.message if response.error?

      response
    end

    def event
      bounded { response!.data }
    end

    def pending?
      @buffer.any? || @input.include?("\n") || !!@sock.wait_readable(0)
    end

    def close
      @sock.shutdown
    rescue IOError, SystemCallError
      nil
    ensure
      super
    end

    def peer
      pid, = @sock.getsockopt(Socket::SOL_SOCKET, Socket::SO_PEERCRED).unpack('iii')
      stat = File.read("/proc/#{pid}/stat")
      closing = stat.rindex(')')
      raise Error, 'invalid daemon identity' unless closing && stat.start_with?("#{pid} (")

      fields = stat[(closing + 1)..].split
      ticks = fields[19]
      unless ticks&.match?(/\A[1-9][0-9]*\z/) && !%w[Z X x].include?(fields[0])
        raise Error, 'invalid daemon identity'
      end

      [pid, ticks.to_i]
    end

    def cmd(command, **opts)
      data = "#{JSON.generate(cmd: command, opts:)}\n"
      until data.empty?
        n = @sock.write_nonblock(data, exception: false)
        if n == :wait_writable
          wait(:write)
        else
          data = data.byteslice(n..)
        end
      end
    end

    def receive
      loop do
        raise Deadline, 'osctld response deadline' if @deadline && monotonic >= @deadline

        if (newline = @input.index("\n"))
          return [@input.slice!(0..newline).chomp]
        end

        part = @sock.read_nonblock(16_384, exception: false)
        case part
        when :wait_readable then wait(:read)
        when nil then raise Error, 'osctld closed connection'
        else
          @input << part
          raise Error, 'oversized daemon response' if @input.bytesize > MAX_MESSAGE
        end
      end
    end

    protected

    def bounded
      @deadline = monotonic + WAIT
      yield
    ensure
      @deadline = nil
    end

    def wait(direction)
      remaining = @deadline - monotonic
      raise Deadline, 'osctld response deadline' unless remaining > 0

      ready = if direction == :read
                @sock.wait_readable(remaining)
              else
                @sock.wait_writable(remaining)
              end
      raise Deadline, 'osctld response deadline' unless ready
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
