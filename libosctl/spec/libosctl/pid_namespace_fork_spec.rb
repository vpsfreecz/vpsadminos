# frozen_string_literal: true

require 'spec_helper'
require 'libosctl/sys'
require 'timeout'

# Explicitly enabled only with the candidate Ruby/native extension and namespace
# privileges. Each example changes only its own disposable descendant process.
RSpec.describe OsCtl::Lib::Sys, '#fork_pid_namespace', if: ENV['LIBOSCTL_PID_NAMESPACE_TESTS'] == '1' do
  include NamespaceProcessHelpers

  it 'preserves parent namespaces, child PID 1, threads and later ordinary forks' do
    runner_namespace = File.readlink('/proc/self/ns/pid')
    result = in_owned_process do
      sys = described_class.new
      before = %w[pid pid_for_children].map { |n| File.readlink("/proc/self/ns/#{n}") }
      reader, writer = IO.pipe
      child = sys.fork_pid_namespace
      if child.nil?
        reader.close
        Marshal.dump([Process.pid, File.readlink('/proc/self/ns/pid'), Thread.new { :child_thread }.value], writer)
        writer.close
        exit! 0
      end
      writer.close
      child_data = Marshal.load(reader) # rubocop:disable Security/MarshalLoad
      reader.close
      waited, status = Process.wait2(child)
      after = %w[pid pid_for_children].map { |n| File.readlink("/proc/self/ns/#{n}") }
      thread = Thread.new { :parent_thread }.value
      ordinary = Process.fork { exit! 7 }
      ordinary_status = Process.wait2(ordinary).last.exitstatus
      [before, after, child, waited, status.exitstatus, child_data, thread, ordinary_status]
    end

    before, after, child, waited, status, child_data, thread, ordinary_status = result
    expect(after).to eq(before)
    expect(child).to eq(waited)
    expect(child).to be > 1
    expect(status).to eq(0)
    expect(child_data[0]).to eq(1)
    expect(child_data[1]).not_to eq(before[0])
    expect(child_data[2]).to eq(:child_thread)
    expect(thread).to eq(:parent_thread)
    expect(ordinary_status).to eq(7)
    expect(File.readlink('/proc/self/ns/pid')).to eq(runner_namespace)
  end

  it 'uses normal fork block completion and exit hooks' do
    result = in_owned_process do
      reader, writer = IO.pipe
      child = described_class.new.fork_pid_namespace do
        reader.close
        at_exit { writer.puts('at_exit') }
        writer.puts("child:#{Process.pid}")
        :ordinary_block_return
      end
      writer.close
      output = reader.read
      reader.close
      [output, Process.wait2(child).last.exitstatus]
    end

    expect(result).to eq(["child:1\nat_exit\n", 0])
  end

  it 'reports a child block exception through the normal wait status' do
    result = in_owned_process do
      child = described_class.new.fork_pid_namespace { raise 'PID namespace child failure' }
      [Process.wait2(child).last.exitstatus, Thread.new { :running }.value]
    end

    expect(result).to eq([1, :running])
  end

  it 'restores Ruby after unshare refusal without creating a child' do
    result = in_owned_process do
      # Drop capabilities only in this owned disposable process. The surrounding
      # runner/user namespace is never changed by the example.
      capset = Fiddle::Function.new(
        Fiddle::Handle::DEFAULT['capset'], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT
      )
      raise 'capset failed' unless capset.call([0x2008_0522, 0].pack('L2'), [0, 0, 0, 0, 0, 0].pack('L6')) == 0

      before = File.readlink('/proc/self/ns/pid_for_children')
      begin
        described_class.new.fork_pid_namespace
        raise 'unshare unexpectedly succeeded'
      rescue Errno::EPERM
        no_children = begin
          Process.waitpid(-1, Process::WNOHANG)
          false
        rescue Errno::ECHILD
          true
        end
        [before, File.readlink('/proc/self/ns/pid_for_children'), no_children, Thread.new { :running }.value]
      end
    end

    expect(result[0]).to eq(result[1])
    expect(result[2..]).to eq([true, :running])
  end

  it 'enters a live pinned namespace without leaking FDs or changing parent namespaces' do
    result = in_owned_process do
      before = %w[pid pid_for_children].map { |n| File.readlink("/proc/self/ns/#{n}") }
      Thread.new { nil }.join
      warmed = Process.fork { exit! 0 }
      Process.wait(warmed)
      fd_count = Dir.children('/proc/self/fd').length
      data = with_live_pid_namespace do |sys, io, init|
        target = File.readlink("/proc/#{init}/ns/pid")
        target_inode = io.stat.ino
        reader, writer = IO.pipe
        child = sys.fork_in_pid_namespace(io) do
          reader.close
          ordinary = Process.fork { exit! 9 }
          Marshal.dump([
                         Process.pid, File.readlink('/proc/self/ns/pid'), io.stat.ino == target_inode,
                         Thread.new { :child_thread }.value, Process.wait2(ordinary).last.exitstatus
                       ], writer)
          writer.close
        end
        writer.close
        child_data = Marshal.load(reader) # rubocop:disable Security/MarshalLoad
        reader.close
        waited, status = Process.wait2(child)
        ordinary = Process.fork { exit! 7 }
        [target, child, waited, status.exitstatus, child_data, io.stat.ino == target_inode,
         Thread.new { :parent_thread }.value, Process.wait2(ordinary).last.exitstatus]
      end
      [before, %w[pid pid_for_children].map { |n| File.readlink("/proc/self/ns/#{n}") },
       fd_count, Dir.children('/proc/self/fd').length, data]
    end

    before, after, fd_before, fd_after, data = result
    expect(after).to eq(before)
    expect(fd_after).to eq(fd_before)
    target, child, waited, status, child_data, io_open, thread, ordinary = data
    expect(child).to eq(waited)
    expect(status).to eq(0)
    expect(child_data[0]).to be > 1
    expect(child_data[1]).to eq(target)
    expect(child_data[2..]).to eq([true, :child_thread, 9])
    expect([io_open, thread, ordinary]).to eq([true, :parent_thread, 7])
  end

  it 'preserves existing-namespace block exceptions and wait status' do
    result = in_owned_process do
      with_live_pid_namespace do |sys, io, _init|
        child = sys.fork_in_pid_namespace(io) { raise 'entered child failure' }
        [Process.wait2(child).last.exitstatus, io.stat.ino > 0, Thread.new { :running }.value]
      end
    end
    expect(result).to eq([1, true, :running])
  end

  it 'rejects invalid and wrong-namespace descriptors without a child or parent damage' do
    result = in_owned_process do
      sys = described_class.new
      before = File.readlink('/proc/self/ns/pid_for_children')
      invalid = Struct.new(:fileno).new(-1)
      errors = []
      [invalid, File.open('/proc/self/ns/mnt')].each do |io|
        sys.fork_in_pid_namespace(io)
        raise 'invalid namespace unexpectedly succeeded'
      rescue Errno::EBADF, Errno::EINVAL => e
        errors << e.class.name
      ensure
        io.close if io.is_a?(IO)
      end
      no_child = begin
        Process.waitpid(-1, Process::WNOHANG)
        false
      rescue Errno::ECHILD
        true
      end
      ordinary = Process.fork { exit! 6 }
      [errors, before, File.readlink('/proc/self/ns/pid_for_children'), no_child,
       Thread.new { :running }.value, Process.wait2(ordinary).last.exitstatus]
    end
    expect(result[0]).to eq(%w[Errno::EBADF Errno::EINVAL])
    expect(result[1]).to eq(result[2])
    expect(result[3..]).to eq([true, :running, 6])
  end

  it 'rejects a retained namespace whose init has exited without creating a payload' do
    result = in_owned_process do
      sys = described_class.new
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
      io = File.open("/proc/#{init}/ns/pid", &:dup)
      stop_writer.close
      Process.wait(init)
      init = nil
      before = File.readlink('/proc/self/ns/pid_for_children')
      begin
        sys.fork_in_pid_namespace(io) { raise 'dead namespace payload ran' }
        raise 'dead namespace unexpectedly succeeded'
      rescue SystemCallError => e
        no_child = begin
          Process.waitpid(-1, Process::WNOHANG)
          false
        rescue Errno::ECHILD
          true
        end
        [e.is_a?(SystemCallError), before, File.readlink('/proc/self/ns/pid_for_children'),
         io.stat.ino > 0, no_child, Thread.new { :running }.value]
      end
    ensure
      [ready_reader, ready_writer, stop_reader, stop_writer, io].compact.each { |fd| fd.close unless fd.closed? }
      Process.wait(init) if init
    end
    expect(result[0]).to be(true)
    expect(result[1]).to eq(result[2])
    expect(result[3..]).to eq([true, true, :running])
  end

  it 'restores Ruby after existing-namespace permission refusal' do
    result = in_owned_process do
      with_live_pid_namespace do |sys, io, _init|
        capset = Fiddle::Function.new(
          Fiddle::Handle::DEFAULT['capset'], [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT
        )
        raise 'capset failed' unless capset.call([0x2008_0522, 0].pack('L2'), [0, 0, 0, 0, 0, 0].pack('L6')) == 0

        before = File.readlink('/proc/self/ns/pid_for_children')
        begin
          sys.fork_in_pid_namespace(io)
          raise 'entry unexpectedly succeeded'
        rescue Errno::EPERM
          [before, File.readlink('/proc/self/ns/pid_for_children'), io.stat.ino > 0, Thread.new { :running }.value]
        end
      end
    end
    expect(result[0]).to eq(result[1])
    expect(result[2..]).to eq([true, :running])
  end

  it 'keeps legacy mount transitions followed by ordinary Ruby thread and fork work usable' do
    result = in_owned_process do
      sys = described_class.new
      sys.unshare_ns(described_class::CLONE_NEWNS)
      File.open('/proc/self/ns/mnt') { |io| sys.setns_io(io, described_class::CLONE_NEWNS) }
      child = Process.fork { exit! 8 }
      [Thread.new { :running }.value, Process.wait2(child).last.exitstatus]
    end
    expect(result).to eq([:running, 8])
  end

  it 'keeps the legacy pidfd USER|NET entry followed by Ruby thread and fork work usable' do
    result = in_owned_process do
      sys = described_class.new
      ready_reader, ready_writer = IO.pipe
      stop_reader, stop_writer = IO.pipe
      uid = Process.uid
      gid = Process.gid
      target = Process.fork do
        ready_reader.close
        stop_writer.close
        sys.unshare_ns(described_class::CLONE_NEWUSER | described_class::CLONE_NEWNET)
        File.write('/proc/self/setgroups', 'deny')
        File.write('/proc/self/uid_map', "0 #{uid} 1")
        File.write('/proc/self/gid_map', "0 #{gid} 1")
        ready_writer.write('R')
        ready_writer.close
        stop_reader.read(1)
        stop_reader.close
        exit! 0
      end
      ready_writer.close
      stop_reader.close
      raise 'USER|NET target did not start' unless ready_reader.read(1) == 'R'

      ready_reader.close
      pidfd = sys.pidfd_open(target)
      sys.setns_io(pidfd, described_class::CLONE_NEWUSER | described_class::CLONE_NEWNET)
      pidfd.close
      child = Process.fork { exit! 9 }
      [Thread.new { :running }.value, Process.wait2(child).last.exitstatus]
    ensure
      [ready_reader, ready_writer, stop_reader, stop_writer, pidfd].compact.each { |io| io.close unless io.closed? }
      Process.wait(target) if target
    end
    expect(result).to eq([:running, 9])
  end
end
