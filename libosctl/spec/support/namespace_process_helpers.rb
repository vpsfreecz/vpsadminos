# frozen_string_literal: true

require 'timeout'

module NamespaceProcessHelpers
  def in_owned_process
    reader, writer = IO.pipe
    start_reader, start_writer = IO.pipe
    ready = false
    pid = Process.fork do
      reader.close
      start_writer.close
      Process.setpgrp
      writer.write('R')
      writer.flush
      # Do not create descendants until the parent owns group-wide cleanup.
      exit! 74 unless start_reader.read(1) == 'G'

      start_reader.close
      begin
        Marshal.dump({ result: yield }, writer)
      rescue Exception => e # rubocop:disable Lint/RescueException
        Marshal.dump({ error: "#{e.class}: #{e.message}" }, writer)
      end
      writer.close
      sleep
    end
    writer.close
    start_reader.close
    response = Timeout.timeout(15) do
      raise 'owned process did not establish its process group' unless reader.read(1) == 'R'

      ready = true
      start_writer.write('G')
      start_writer.close
      Marshal.load(reader) # rubocop:disable Security/MarshalLoad
    end
    raise response[:error] if response.has_key?(:error)

    response.fetch(:result)
  ensure
    start_writer&.close
    start_reader&.close
    reader&.close
    writer&.close
    if pid
      # The leader has not been reaped, so its PID/group cannot be reused.
      begin
        Process.kill('KILL', ready ? -pid : pid)
      rescue Errno::ESRCH
        nil
      end
      Process.wait(pid)
    end
  end

  def with_live_pid_namespace
    sys = OsCtl::Lib::Sys.new
    ready_reader, ready_writer = IO.pipe
    stop_reader, stop_writer = IO.pipe
    init = sys.fork_pid_namespace do
      ready_reader.close
      stop_writer.close
      ready_writer.write('R')
      ready_writer.close
      stop_reader.read(1)
      stop_reader.close
    end
    ready_writer.close
    stop_reader.close
    raise 'namespace init did not start' unless ready_reader.read(1) == 'R'

    ready_reader.close
    File.open("/proc/#{init}/ns/pid") { |io| yield sys, io, init }
  ensure
    [ready_reader, ready_writer, stop_reader, stop_writer].compact.each { |io| io.close unless io.closed? }
    Process.wait(init) if init
  end
end
