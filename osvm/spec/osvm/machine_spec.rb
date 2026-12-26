# frozen_string_literal: true

require 'spec_helper'

RSpec.describe OsVm::Machine do
  it 'creates tmp and socket directories and adds the default shared filesystem' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)

      expect(File.directory?(File.join(dir, 'tmp'))).to be(true)
      expect(File.directory?(File.join(dir, 'sock'))).to be(true)
      expect(machine.send(:shared_filesystems)).to include(
        'vmSharedDir' => File.join(dir, 'tmp', 'shared-dir'),
        'extra' => '/srv/extra'
      )
    end
  end

  it 'resolves disk paths for machine placeholders and absolute paths' do
    with_tmpdir do |dir|
      machine = build_machine(dir:, name: 'alpha')

      expect(machine.send(:disk_path, '{machine}-disk.img')).to eq(File.join(dir, 'tmp', 'alpha-disk.img'))
      expect(machine.send(:disk_path, '/var/lib/data.img')).to eq('/var/lib/data.img')
    end
  end

  it 'produces stable socket paths for a machine and hash base' do
    with_tmpdir do |dir|
      machine = build_machine(dir:, name: 'alpha', hash_base: 'suite')
      socket_path = machine.send(:socket_path, 'console.sock')
      digest = Digest::SHA256.new
      %w[suite alpha].each do |field|
        digest << [field.bytesize].pack('Q>')
        digest << field
      end

      expect(socket_path).to eq(File.join(dir, 'sock', "#{digest.hexdigest[0, 16]}-console.sock"))
    end
  end

  it 'length-prefixes socket identity fields before hashing' do
    with_tmpdir do |dir|
      first = build_machine(dir:, name: 'c', hash_base: 'ab')
      second = build_machine(dir:, name: 'bc', hash_base: 'a')

      expect(first.send(:socket_hash)).not_to eq(second.send(:socket_hash))
    end
  end

  it 'fails closed when distinct machine identities collide' do
    with_tmpdir do |dir|
      first = build_machine(dir:, name: 'first', hash_base: 'suite')
      second = build_machine(dir:, name: 'second', hash_base: 'suite')
      allow(first).to receive(:socket_identity_digest).and_return('a' * 64)
      allow(second).to receive(:socket_identity_digest).and_return('a' * 64)
      first.instance_variable_set(:@socket_hash, nil)
      second.instance_variable_set(:@socket_hash, nil)

      first.send(:socket_path, 'shell.sock')

      expect do
        second.send(:socket_path, 'shell.sock')
      end.to raise_error(OsVm::Error, /Socket hash collision/)
    end
  end

  it 'renders qemu boot options for direct boot' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)

      expect(machine.send(:qemu_boot_options, ['debug'])).to eq(
        [
          '-kernel', '/boot/kernel',
          '-initrd', '/boot/initrd',
          '-append', 'console=ttyS0 init=/run/current-system/init panic=1 debug'
        ]
      )
    end
  end

  it 'renders qemu boot options for firmware boot' do
    with_tmpdir do |dir|
      config = build_machine_config(
        {
          'bootMode' => 'firmware',
          'bootOrder' => 'dc',
          'kernel' => nil,
          'initrd' => nil,
          'toplevel' => nil,
          'squashfs' => nil
        }
      )
      machine = build_machine(dir:, config:)

      expect(machine.send(:qemu_boot_options, [])).to eq(['-boot', 'order=dc'])
    end
  end

  it 'renders qemu boot media for configured ISO images' do
    with_tmpdir do |dir|
      machine = build_machine(dir:, config: build_machine_config('iso' => '/images/install.iso'))
      no_media_machine = build_machine(dir:)

      expect(machine.send(:qemu_boot_media_options)).to eq(['-cdrom', '/images/install.iso'])
      expect(no_media_machine.send(:qemu_boot_media_options)).to eq([])
    end
  end

  it 'renders qemu disk options for configured disks' do
    with_tmpdir do |dir|
      config = build_machine_config(
        'disks' => [
          { 'device' => '{machine}-data.img', 'type' => 'file', 'size' => '1G' },
          { 'device' => '/var/lib/extra.img', 'type' => 'file', 'size' => '2G' }
        ]
      )
      machine = build_machine(dir:, name: 'alpha', config:)

      expect(machine.send(:qemu_disk_options)).to eq(
        [
          '-drive', "id=disk0,file=#{File.join(dir, 'tmp', 'alpha-data.img')},if=none,format=raw",
          '-device', 'ide-hd,drive=disk0,bus=ahci.0',
          '-drive', 'id=disk1,file=/var/lib/extra.img,if=none,format=raw',
          '-device', 'ide-hd,drive=disk1,bus=ahci.1'
        ]
      )
    end
  end

  it 'renders virtiofs qemu options when shared filesystems exist' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)

      options = machine.send(:qemu_virtiofs_options)

      expect(options).to include(
        '-object',
        'memory-backend-file,id=m0,size=512M,mem-path=/dev/shm,share=on'
      )
      expect(options).to include('-numa', 'node,memdev=m0')
      expect(options.grep(/tag=vmSharedDir/).first).not_to be_nil
      expect(options.grep(/tag=extra/).first).not_to be_nil
    end
  end

  it 'expands machine runtime paths in extra qemu options without mutating config' do
    with_tmpdir do |dir|
      config = build_machine_config(
        'extraQemuOptions' => [
          '-object',
          'memory-backend-file,id=node0,size=512M,mem-path=@OSVM_TMPDIR@/node0.mem,share=on'
        ]
      )
      machine = build_machine(dir:, config:)

      expect(machine.send(:expanded_extra_qemu_options)).to eq(
        [
          '-object',
          "memory-backend-file,id=node0,size=512M,mem-path=#{File.join(dir, 'tmp', 'node0.mem')},share=on"
        ]
      )
      expect(config.extra_qemu_options.last).to include('@OSVM_TMPDIR@')
    end
  end

  it 'destroys only file-backed disks marked for creation' do
    with_tmpdir do |dir|
      config = build_machine_config(
        'disks' => [
          { 'device' => '{machine}-keep.img', 'type' => 'file', 'size' => '1G', 'create' => false },
          { 'device' => '{machine}-remove.img', 'type' => 'file', 'size' => '1G', 'create' => true },
          { 'device' => '/dev/loop0', 'type' => 'blockdev', 'size' => '1G', 'create' => true }
        ]
      )
      machine = build_machine(dir:, name: 'alpha', config:)
      removable = File.join(dir, 'tmp', 'alpha-remove.img')
      kept = File.join(dir, 'tmp', 'alpha-keep.img')

      File.write(removable, 'x')
      File.write(kept, 'y')

      expect(machine.destroy_disks).to eq(machine)
      expect(File.exist?(removable)).to be(false)
      expect(File.exist?(kept)).to be(true)
    end
  end

  it 'cleans up shell and virtiofs sockets' do
    with_tmpdir do |dir|
      machine = build_machine(
        dir:,
        config: build_machine_config('testShells' => 2)
      )
      shell_sockets = [
        machine.send(:shell_socket_path, 0),
        machine.send(:shell_socket_path, 1)
      ]
      virtio_sockets = machine.send(:shared_filesystems).keys.map do |fs_name|
        machine.send(:virtiofs_socket_path, fs_name)
      end

      shell_sockets.each { |path| FileUtils.touch(path) }
      virtio_sockets.each { |path| FileUtils.touch(path) }

      expect(machine.cleanup).to eq(machine)
      expect(shell_sockets.any? { |path| File.exist?(path) }).to be(false)
      expect(virtio_sockets.any? { |path| File.exist?(path) }).to be(false)
    end
  end

  it 'treats console EOF as a normal shutdown' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      console_read, console_write = IO.pipe
      machine.instance_variable_set(:@qemu_read, console_read)

      machine.send(:run_console_thread)
      console_write.write('console output')
      console_write.close

      thread = machine.send(:console_thread)
      expect(thread.join(5)).to be(thread)
      expect(thread.value).to be_nil
      expect(File.read(machine.send(:console_log_path))).to eq('console output')
    ensure
      console_write&.close unless console_write&.closed?
      console_read&.close unless console_read&.closed?
    end
  end

  it 'delegates pull_file to the shared dir' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shared_dir = instance_double(OsVm::SharedDir, pull_file: '/tmp/copied.txt')
      machine.instance_variable_set(:@shared_dir, shared_dir)

      expect(machine.pull_file('/etc/target.txt', preserve: true)).to eq('/tmp/copied.txt')
      expect(shared_dir).to have_received(:pull_file).with('/etc/target.txt', preserve: true)
    end
  end

  it 'raises when stop times out waiting for the qemu reaper' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.instance_variable_set(:@qemu_reaper, instance_double(Thread, join: nil))
      allow(machine).to receive(:execute).and_return([0, ''])

      expect do
        machine.stop(timeout: 0)
      end.to raise_error(OsVm::UnrecoverableTimeoutError, /Timeout while stopping machine/)
    end
  end

  it 'uses an available alternate shell to stop when the current shell is down' do
    with_tmpdir do |dir|
      config = build_machine_config('testShells' => 2, 'shells' => ['zfs-run'])
      machine = build_machine(dir:, config:)
      current_shell, alternate_shell = machine.send(:shell_instances)
      machine.instance_variable_set(:@qemu_reaper, instance_double(Thread, join: true))
      allow(current_shell).to receive(:up?).and_return(false)
      allow(alternate_shell).to receive_messages(up?: true, execute: [0, ''])
      allow(machine).to receive(:execute)

      expect(machine.stop(timeout: 3)).to eq(machine)
      expect(alternate_shell).to have_received(:execute).with('poweroff -f').once
      expect(machine).not_to have_received(:execute)
    end
  end

  it 'keeps the exact reaper when an immediate exit clears published state' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      reaper = instance_double(OsVm::Machine::QemuReaper, join: true)
      machine.instance_variable_set(:@qemu_reaper, reaper)
      machine.instance_variable_set(:@running, true)
      allow(machine).to receive(:execute) do
        machine.send(:mark_runtime_stopped)
        [0, '']
      end

      expect(machine.stop(timeout: 3)).to eq(machine)

      expect(reaper).to have_received(:join).with(1).once
      expect(machine.send(:qemu_reaper)).to be_nil
      expect(machine).not_to be_running
    end
  end

  it 'signals the snapshotted reaper when running state clears concurrently' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      reaper = instance_double(OsVm::Machine::QemuReaper, signal: true, join: true)
      machine.instance_variable_set(:@qemu_reaper, reaper)
      machine.instance_variable_set(:@running, true)
      allow(machine).to receive(:running?) do
        machine.send(:mark_runtime_stopped)
        true
      end

      expect(machine.kill(signal: 'KILL')).to eq(machine)

      expect(reaper).to have_received(:signal).with('KILL').once
      expect(reaper).to have_received(:join).once
    end
  end

  it 'waits until commands succeed' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      allow(shell).to receive(:execute).and_return([1, 'not yet'], [0, 'ready'])
      allow(shell).to receive(:sleep)

      expect(machine.wait_until_succeeds('true')).to eq([0, 'ready'])
    end
  end

  it 'times out while waiting for commands to succeed' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      allow(shell).to receive(:execute).and_return([1, 'not yet'])

      expect do
        machine.wait_until_succeeds('true', timeout: 0)
      end.to raise_error(OsVm::TimeoutError, /Timeout occurred while running command 'true'/)
    end
  end

  it 'waits until commands fail' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      allow(shell).to receive(:execute).and_return([0, 'still up'], [1, 'failed'])
      allow(shell).to receive(:sleep)

      expect(machine.wait_until_fails('false')).to eq([1, 'failed'])
    end
  end

  it 'keeps a sub-five-second online budget through the real shell protocol' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      writes = []
      wait_timeouts = []
      io = instance_double(IO, closed?: false, close: nil)
      allow(SecureRandom).to receive(:hex).with(16).and_return('online-test')
      allow(io).to receive(:write) { |data| writes << data }
      allow(io).to receive(:wait_readable) do |timeout|
        wait_timeouts << timeout
        true
      end
      allow(io).to receive(:read_nonblock).and_return(
        ":osvm-online-test:begin\n#{Base64.strict_encode64('online:osvm-online-test-completed:0')}\n:osvm-online-test:0\n"
      )
      machine.instance_variable_set(:@running, true)
      shell.instance_variable_set(:@up, true)
      shell.instance_variable_set(:@io, io)

      expect(machine.wait_until_online(timeout: 0.5)).to eq(machine)

      timeout_args = writes.first.match(/timeout --kill-after=([0-9.]+) ([0-9.]+)/)
      kill_after = timeout_args[1].to_f
      guest_timeout = timeout_args[2].to_f
      expect(kill_after).to be_between(0, 0.5).exclusive
      expect(guest_timeout).to be_between(0, 0.5).exclusive
      expect(kill_after + guest_timeout).to be < 0.5
      expect(wait_timeouts).not_to be_empty
      expect(wait_timeouts).to all(be_between(0, 0.5).exclusive)
    end
  end

  it 'does not add output-read allowances beyond the online deadline' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      wait_timeouts = []
      io = instance_double(IO, closed?: false, close: nil, write: nil)
      allow(io).to receive(:wait_readable) do |timeout|
        wait_timeouts << timeout
        sleep(timeout)
        false
      end
      machine.instance_variable_set(:@running, true)
      shell.instance_variable_set(:@up, true)
      shell.instance_variable_set(:@io, io)
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        machine.wait_until_online(timeout: 0.05)
      end.to raise_error(OsVm::TimeoutError, /waiting for network to become online/)

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
      expect(elapsed).to be < 0.5
      expect(wait_timeouts).not_to be_empty
      expect(wait_timeouts).to all(be_between(0, 0.05).exclusive)
    end
  end

  it 'caps the five-second restart delay at the startup deadline' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.instance_variable_set(:@stopped_at, Time.now)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.05
      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      expect do
        machine.start(deadline:, timeout_message: 'startup deadline expired')
      end.to raise_error(OsVm::TimeoutError, 'startup deadline expired')

      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at
      expect(elapsed).to be < 0.5
      expect(machine).not_to be_running
    end
  end

  it 'rolls back prepared listeners and virtiofs after startup expires' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      allow(machine).to receive(:start_virtiofs) do
        machine.send(:virtiofsd_pids) << 12_345
      end
      allow(machine).to receive(:stop_virtiofs) do
        machine.send(:virtiofsd_pids).clear
      end
      allow(machine).to receive(:sleep_with_deadline).and_raise(
        OsVm::TimeoutError,
        'startup deadline expired'
      )

      expect do
        machine.start(
          deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10,
          timeout_message: 'startup deadline expired'
        )
      end.to raise_error(OsVm::TimeoutError, 'startup deadline expired')

      expect(machine).not_to be_running
      expect(machine.send(:virtiofsd_pids)).to be_empty
      expect(shell.send(:server)).to be_nil
      expect(File.exist?(shell.socket_path)).to be(false)
      expect(machine).to have_received(:stop_virtiofs).once
    end
  end

  it 'reaps an earlier virtiofs child when a later spawn fails' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      spawn_calls = 0
      allow(Process).to receive(:spawn) do
        spawn_calls += 1
        raise OsVm::TimeoutError, 'startup deadline expired' if spawn_calls == 2

        12_345
      end
      allow(Process).to receive(:kill).with('TERM', 12_345)
      allow(Process).to receive(:wait).with(12_345)

      expect do
        machine.start(
          deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10,
          timeout_message: 'startup deadline expired'
        )
      end.to raise_error(OsVm::TimeoutError, 'startup deadline expired')

      expect(spawn_calls).to eq(2)
      expect(Process).to have_received(:kill).with('TERM', 12_345).once
      expect(Process).to have_received(:wait).with(12_345).once
      expect(machine.send(:virtiofsd_pids)).to be_empty
      expect(machine).not_to be_running
      expect(shell.send(:server)).to be_nil
      expect(File.exist?(shell.socket_path)).to be(false)
    end
  end

  it 'takes back QEMU ownership when startup expires around reaper handoff' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      allow(machine).to receive(:start_virtiofs)
      allow(machine).to receive(:stop_virtiofs)
      allow(machine).to receive(:sleep_with_deadline)
      allow(Process).to receive(:spawn).and_return(43_210)
      allow(machine).to receive(:spawned_boot_process_identity).with(43_210, deadline: kind_of(Numeric)).and_return(nil)
      status = instance_double(Process::Status, exitstatus: 0, signaled?: false)
      allow(Process).to receive(:waitpid2).with(43_210, Process::WNOHANG).and_return(nil)
      allow(Process).to receive(:waitpid2).with(43_210).and_return([43_210, status])
      allow(Process).to receive(:kill).with('KILL', 43_210)
      allow(machine).to receive(:run_qemu_reaper).with(43_210).and_raise(
        OsVm::TimeoutError,
        'startup deadline expired'
      )

      expect do
        machine.start(
          deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10,
          timeout_message: 'startup deadline expired'
        )
      end.to raise_error(OsVm::TimeoutError, 'startup deadline expired')

      expect(Process).to have_received(:kill).with('KILL', 43_210).once
      expect(Process).to have_received(:waitpid2).with(43_210, Process::WNOHANG).once
      expect(Process).to have_received(:waitpid2).with(43_210).once
      expect(machine).not_to be_running
      expect(machine.send(:qemu_pid)).to be_nil
      expect(machine.send(:qemu_read)).to be_nil
      expect(shell.send(:server)).to be_nil
    end
  end

  it 'activates a published paused reaper when pre-start console setup fails' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      failure = RuntimeError.new('console setup failed')
      status = instance_double(Process::Status, exitstatus: 0, signaled?: false)
      wait_calls = 0
      allow(machine).to receive(:start_virtiofs)
      allow(machine).to receive(:stop_virtiofs)
      allow(machine).to receive(:sleep_with_deadline)
      allow(machine).to receive(:run_console_thread).and_raise(failure)
      allow(Process).to receive(:spawn).and_return(43_210)
      allow(machine).to receive(:spawned_boot_process_identity).with(43_210, deadline: kind_of(Numeric)).and_return(nil)
      allow(Process).to receive(:waitpid2).with(43_210, Process::WNOHANG) do
        wait_calls += 1
        wait_calls == 1 ? nil : [43_210, status]
      end
      allow(Process).to receive(:kill).with('KILL', 43_210)

      expect do
        Timeout.timeout(5) do
          machine.start(
            deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10,
            timeout_message: 'startup deadline expired'
          )
        end
      end.to raise_error(failure)

      expect(Process).to have_received(:kill).with('KILL', 43_210).once
      expect(wait_calls).to eq(2)
      expect(machine.send(:qemu_reaper)).to be_nil
      expect(machine).not_to be_running
    end
  end

  it 'defers a second timeout until startup rollback reclaims every resource' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      rollback_entered = Queue.new
      release_rollback = Queue.new
      result = Queue.new
      first_error = OsVm::TimeoutError.new('first startup timeout')
      second_error = OsVm::TimeoutError.new('second startup timeout')

      allow(machine).to receive(:start_virtiofs) do
        machine.send(:virtiofsd_pids) << 12_345
      end
      allow(machine).to receive(:stop_virtiofs) do
        machine.send(:virtiofsd_pids).clear
      end
      allow(machine).to receive(:sleep_with_deadline)
      allow(machine).to receive(:wait_for_boot).and_raise(first_error)
      allow(machine).to receive(:run_qemu_reaper).with(43_210).and_return(nil)
      allow(Process).to receive(:spawn).and_return(43_210)
      allow(machine).to receive(:spawned_boot_process_identity).with(43_210, deadline: kind_of(Numeric)).and_return(nil)
      status = instance_double(Process::Status, exitstatus: 0, signaled?: false)
      allow(Process).to receive(:waitpid2).with(43_210, Process::WNOHANG).and_return(nil)
      allow(Process).to receive(:waitpid2).with(43_210).and_return([43_210, status])
      allow(Process).to receive(:kill).with('KILL', 43_210) do
        rollback_entered << true
        Timeout.timeout(5) { release_rollback.pop }
      end

      start_thread = Thread.new do
        Thread.current.report_on_exception = false
        machine.start(
          wait_for_boot: true,
          deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10,
          timeout_message: 'startup deadline expired'
        )
      rescue StandardError => e
        result << e
      end

      Timeout.timeout(5) { rollback_entered.pop }
      injector = Thread.new { start_thread.raise(second_error) }
      Timeout.timeout(5) do
        sleep(0.01) until start_thread.pending_interrupt?(OsVm::TimeoutError)
      end
      expect { result.pop(true) }.to raise_error(ThreadError)

      release_rollback << true
      expect(injector.join(5)).to be(injector)
      expect(start_thread.join(5)).to be(start_thread)
      expect(Timeout.timeout(5) { result.pop }).to be(second_error)

      expect(Process).to have_received(:kill).with('KILL', 43_210).once
      expect(Process).to have_received(:waitpid2).with(43_210, Process::WNOHANG).once
      expect(Process).to have_received(:waitpid2).with(43_210).once
      expect(machine.send(:virtiofsd_pids)).to be_empty
      expect(machine.send(:qemu_pid)).to be_nil
      expect(machine.send(:qemu_read)).to be_nil
      expect(machine.send(:console_thread)).to be_nil
      expect(machine).not_to be_running
      expect(shell.send(:server)).to be_nil
      expect(File.exist?(shell.socket_path)).to be(false)
    ensure
      release_rollback&.push(true) if start_thread&.alive?
      injector&.join(5)
      start_thread&.join(5)
    end
  end

  it 'never kills a reaped immediate-exit PID when startup times out later' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      observed_running = Queue.new
      child_reaped = Queue.new
      allow(machine).to receive(:start_virtiofs)
      allow(machine).to receive(:stop_virtiofs).and_call_original
      allow(machine).to receive(:cleanup).and_call_original
      allow(machine).to receive(:sleep_with_deadline)
      allow(machine).to receive(:wait_for_boot) do
        Timeout.timeout(5) { child_reaped.pop }
        raise OsVm::TimeoutError, 'startup deadline expired'
      end
      allow(Process).to receive(:spawn).and_return(43_210)
      allow(machine).to receive(:spawned_boot_process_identity).with(43_210, deadline: kind_of(Numeric)).and_return(nil)
      status = instance_double(Process::Status, exitstatus: 0, signaled?: false)
      allow(Process).to receive(:waitpid2).with(43_210, Process::WNOHANG) do
        observed_running << machine.running?
        child_reaped << true
        [43_210, status]
      end
      allow(Process).to receive(:kill)

      expect do
        machine.start(
          wait_for_boot: true,
          deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + 10,
          timeout_message: 'startup deadline expired'
        )
      end.to raise_error(OsVm::TimeoutError, 'startup deadline expired')

      expect(Timeout.timeout(5) { observed_running.pop }).to be(true)
      expect(Process).not_to have_received(:kill).with('KILL', 43_210)
      expect(machine).not_to be_running
      expect(machine.send(:qemu_pid)).to be_nil
      expect(machine.send(:qemu_read)).to be_nil
      expect(machine).to have_received(:stop_virtiofs).twice
      expect(machine).to have_received(:cleanup).twice
    end
  end

  it 'times out while waiting for commands to fail' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      shell = machine.send(:current_shell)
      allow(shell).to receive(:execute).and_return([0, 'still up'])

      expect do
        machine.wait_until_fails('false', timeout: 0)
      end.to raise_error(OsVm::TimeoutError, /Timeout occurred while running command 'false'/)
    end
  end

  it 'waits for services using the subclass service check command' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      allow(machine).to receive(:wait_until_succeeds).and_return([0, ''])

      expect(machine.wait_for_service('sshd')).to eq(machine)
      expect(machine).to have_received(:wait_until_succeeds).with('sv check sshd')
    end
  end

  it 'waits for console text successfully' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.instance_variable_set(:@console_output, "system booted\nready\n")
      machine.instance_variable_set(:@running, true)

      expect(machine.wait_for_console_text(/ready/, timeout: 0)).to eq(machine)
    end
  end

  it 'returns captured console output' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.instance_variable_set(:@console_output, "system booted\nready\n")

      expect(machine.console_output).to eq("system booted\nready\n")
    end
  end

  it 'detects fatal kernel output split across console reads' do
    with_tmpdir do |dir|
      machine = build_machine(dir:, name: 'services')

      machine.send(:append_console_output, '[    7.067] BUG: unable to handle page')
      expect(machine.kernel_failed?).to be(false)

      machine.send(:append_console_output, " fault for address: ffffffffc0ef7000\r\n")

      expect(machine.kernel_failed?).to be(true)
      expect { machine.raise_if_kernel_failed! }
        .to raise_error(OsVm::KernelFailure) do |error|
          expect(error.machine_name).to eq('services')
          expect(error.console_line).to include('BUG: unable to handle page fault')
          expect(error.console_log_path).to end_with('services-console.log')
        end
    end
  end

  it 'flushes an empty console scan buffer when the console closes' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.send(:append_console_output, "ordinary output\n")

      expect { machine.send(:append_console_output, '', flush: true) }
        .not_to raise_error
      expect(machine.kernel_failed?).to be(false)
    end
  end

  describe 'livepatch eligibility receipt retention' do
    let(:tag) { 'LIVEPATCH-ELIGIBILITY-V1 ' }

    it 'mirrors complete CRLF lines and preserves both records and exit status over a launch reset' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        path = File.join(dir, 'tmp', 'test-log.log')
        machine.send(:append_console_output, "#{tag}YQ")
        expect(File.read(path)).not_to include('RECEIPT_BASE64:')
        machine.send(:append_console_output, "==\r\n#{tag}Yg==")
        machine.send(:append_console_output, '', flush: true)
        expect(File.read(path)).not_to include('RECEIPT_BASE64: Yg==')

        machine.send(:log).exit(instance_double(Process::Status, exitstatus: 0, signaled?: false))
        machine.send(:reset_kernel_failure)
        machine.send(:append_console_output, "#{tag}Yw==\n[  1.0] Oops: unrelated failure\n")

        expect(File.read(path)).to include('RECEIPT_BASE64: YQ==', 'RECEIPT_BASE64: Yw==', "ACTION: qemu_exit\nSTATUS: 0")
        expect { machine.raise_if_kernel_failed! }.to raise_error(OsVm::KernelFailure, /unrelated failure/)
      end
    end

    it 'ignores unrelated, malformed and oversized lines and bounds copies without deduplicating' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        path = File.join(dir, 'tmp', 'test-log.log')
        lines = ['ordinary output', "prefix #{tag}YQ==", tag, "#{tag}YQ=", "#{tag}YQ==\x00", "#{tag}#{'A' * 8192}"]
        machine.send(:append_console_output, "#{lines.join("\n")}\n")
        expect(File.read(path)).not_to include('RECEIPT_BASE64:')

        machine.send(:append_console_output, ("#{tag}YQ==\n" * 4) + "#{tag}Yg==\n")
        expect(File.read(path).scan('RECEIPT_BASE64: YQ==').length).to eq(4)
        expect(File.read(path)).not_to include('RECEIPT_BASE64: Yg==')
        machine.send(:reset_kernel_failure)
        machine.send(:append_console_output, "#{tag}Yg==\n")
        expect(File.read(path)).to include('RECEIPT_BASE64: Yg==')
        expect(machine.kernel_failed?).to be(false)
      end
    end
  end

  it 'detects fatal kernel signatures for both machine spins' do
    with_tmpdir do |dir|
      machines = [
        build_vpsadminos_machine(dir:, name: 'vpsadminos'),
        build_nixos_machine(dir:, name: 'nixos')
      ]

      machines.each do |machine|
        machine.send(:append_console_output, "[    1.000] Oops: 0003 [#1] SMP\n")
        expect { machine.raise_if_kernel_failed! }.to raise_error(OsVm::KernelFailure)
      end
    end
  end

  it 'recognizes all fatal kernel signature classes' do
    signatures = [
      'BUG: unable to handle page fault for address: deadbeef',
      'BUG: kernel NULL pointer dereference, address: 0',
      'BUG: Bad rss-counter state mm:0000000000000001 type:MM_FILEPAGES val:-25',
      'kernel BUG at arch/x86/kernel/alternative.c:2531!',
      'Oops: 0003 [#1] SMP',
      'general protection fault, probably for non-canonical address',
      'Kernel panic - not syncing: fatal exception'
    ]

    with_tmpdir do |dir|
      signatures.each_with_index do |signature, i|
        machine = build_machine(dir:, name: "machine#{i}")
        machine.send(:append_console_output, "[    1.000] #{signature}\n")

        expect { machine.raise_if_kernel_failed! }.to raise_error(OsVm::KernelFailure, /#{Regexp.escape(signature)}/)
      end
    end
  end

  it 'does not treat warnings and sanitizers as fatal kernel output' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.send(
        :append_console_output,
        "[    1.000] WARNING: suspicious state\nKASAN: use-after-free\nUBSAN: array index out of bounds\n"
      )

      expect(machine.kernel_failed?).to be(false)
      expect(machine.raise_if_kernel_failed!).to eq(machine)
    end
  end

  it 'recognizes a fragmented bad RSS counter report after powerdown' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.send(
        :append_console_output,
        "[  284.744778] reboot: Power down\n[  284.746937] BUG: Bad rss-counter"
      )
      expect(machine.kernel_failed?).to be(false)

      machine.send(:append_console_output, " state mm:0000000000000001 type:MM_FILEPAGES val:-25\n")

      expect { machine.raise_if_kernel_failed! }.to raise_error(OsVm::KernelFailure, /Bad rss-counter state/)
    end
  end

  it 'does not treat a DEBUG prefix as a kernel BUG marker' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.send(:append_console_output, "DEBUG: Bad rss-counter state diagnostic enabled\n")

      expect(machine.kernel_failed?).to be(false)
    end
  end

  it 'retains the first unexpected kernel failure' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.send(:append_console_output, "[    1.000] Oops: first failure\n")
      machine.send(:append_console_output, "[    2.000] Kernel panic - not syncing: second failure\n")

      expect { machine.raise_if_kernel_failed! }
        .to raise_error(OsVm::KernelFailure, /first failure/)
    end
  end

  it 'allows only matching kernel failures within a scoped block' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)

      machine.allow_kernel_failure(/sysrq triggered crash/) do
        machine.send(
          :append_console_output,
          "[    1.000] Kernel panic - not syncing: sysrq triggered crash\n"
        )
      end

      expect(machine.kernel_failed?).to be(false)

      machine.allow_kernel_failure(/sysrq triggered crash/) do
        machine.send(:append_console_output, "[    2.000] Oops: unrelated failure\n")
      end

      expect { machine.raise_if_kernel_failed! }
        .to raise_error(OsVm::KernelFailure, /unrelated failure/)
    end
  end

  it 'ends a kernel failure allowance when its block raises' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)

      expect do
        machine.allow_kernel_failure(/expected panic/) { raise 'test failure' }
      end.to raise_error('test failure')

      machine.send(
        :append_console_output,
        "[    1.000] Kernel panic - not syncing: expected panic\n"
      )

      expect { machine.raise_if_kernel_failed! }.to raise_error(OsVm::KernelFailure)
    end
  end

  it 'waits without a deadline when join timeout is nil' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      reaper = instance_double(OsVm::Machine::QemuReaper)
      allow(reaper).to receive(:join).with(1).and_return(nil, reaper)
      machine.instance_variable_set(:@qemu_reaper, reaper)

      expect(machine.join(timeout: nil)).to be_nil
      expect(reaper).to have_received(:join).with(1).twice
    end
  end

  [10, nil].each do |join_timeout|
    it "interrupts a join with timeout #{join_timeout.inspect} when the console reports a kernel failure" do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        reaper = instance_double(OsVm::Machine::QemuReaper)
        waits = []
        allow(reaper).to receive(:join) do |timeout|
          waits << timeout
          machine.send(:append_console_output, "[    1.000] Oops: join failure\n")
          nil
        end
        machine.instance_variable_set(:@qemu_reaper, reaper)

        expect { machine.join(timeout: join_timeout) }
          .to raise_error(OsVm::KernelFailure, /join failure/)
        expect(waits.length).to eq(1)
        expect(waits.first).to be <= 1
      end
    end
  end

  it 'interrupts the post-poweroff wait on a kernel failure' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      reaper = instance_spy(OsVm::Machine::QemuReaper, join: nil)
      allow(machine).to receive(:execute) do
        machine.send(:append_console_output, "[    1.000] Oops: stop failure\n")
        [0, '']
      end
      machine.instance_variable_set(:@qemu_reaper, reaper)

      expect { machine.stop(timeout: 10) }
        .to raise_error(OsVm::KernelFailure, /stop failure/)
      expect(reaper).not_to have_received(:join)
    end
  end

  it 'times out waiting for console text' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.instance_variable_set(:@console_output, '')
      machine.instance_variable_set(:@running, true)

      expect do
        machine.wait_for_console_text(/ready/, timeout: 0)
      end.to raise_error(OsVm::TimeoutError, %r{Timeout occurred while waiting for /ready/})
    end
  end

  it 'fails waiting for console text when the machine is not running' do
    with_tmpdir do |dir|
      machine = build_machine(dir:)
      machine.instance_variable_set(:@console_output, '')
      machine.instance_variable_set(:@running, false)

      expect do
        machine.wait_for_console_text(/ready/, timeout: 1)
      end.to raise_error(OsVm::Error, 'Machine is not running')
    end
  end

  it 'renders compatible console options for multiple legacy test shells' do
    with_tmpdir do |dir|
      machine = build_machine(
        dir:,
        config: build_machine_config('testShells' => 2)
      )

      expect(machine.send(:qemu_shell_options)).to eq(
        [
          '-device', 'virtio-serial',
          '-chardev', "socket,id=shell,path=#{machine.send(:shell_socket_path, 0)}",
          '-device', 'virtconsole,chardev=shell',
          '-chardev', "socket,id=shell1,path=#{machine.send(:shell_socket_path, 1)}",
          '-device', 'virtconsole,chardev=shell1'
        ]
      )
    end
  end

  it 'renders flow-controlled serial ports for new guest configurations' do
    with_tmpdir do |dir|
      machine = build_machine(
        dir:,
        config: build_machine_config('testShells' => 2, 'testShellTransport' => 'virtserialport')
      )

      expect(machine.send(:qemu_shell_options)).to eq(
        [
          '-device', 'virtio-serial',
          '-chardev', "socket,id=shell,path=#{machine.send(:shell_socket_path, 0)}",
          '-device', 'virtserialport,chardev=shell,name=org.osvm.shell0',
          '-chardev', "socket,id=shell1,path=#{machine.send(:shell_socket_path, 1)}",
          '-device', 'virtserialport,chardev=shell1,name=org.osvm.shell1'
        ]
      )
    end
  end

  it 'exposes named shells after worker shells' do
    with_tmpdir do |dir|
      machine = build_machine(
        dir:,
        config: build_machine_config('testShells' => 4, 'shells' => %w[first second])
      )

      expect(machine.shells.keys).to eq(%w[first second])
      expect(machine.shells['first'].index).to eq(2)
      expect(machine.shells[:second].index).to eq(3)
      expect(machine.shells['first'].name).to eq('first')
      expect(machine.shells.include?(:second)).to be(true)

      expect do
        machine.shells['missing']
      end.to raise_error(KeyError, /unknown shell "missing" for machine test/)
    end
  end

  it 'forwards command helpers to named shells' do
    with_tmpdir do |dir|
      machine = build_machine(
        dir:,
        config: build_machine_config('testShells' => 2, 'shells' => ['aux'])
      )
      aux_shell = machine.shells['aux']
      allow(aux_shell).to receive(:execute).with('echo aux', timeout: 10).and_return([0, "aux\n"])
      allow(aux_shell).to receive(:succeeds).with('true', timeout: 7).and_return([0, ''])
      allow(aux_shell).to receive(:succeeds_with_retries)
        .with('flaky', attempts: 3, retry_delay: 2, timeout: 11)
        .and_return([0, 'ready'])
      allow(aux_shell).to receive(:fails).with('false', timeout: 8).and_return([1, ''])
      allow(aux_shell).to receive(:fails_with_retries)
        .with('eventually-down', attempts: 4, retry_delay: 3, timeout: 12)
        .and_return([1, 'stopped'])
      allow(aux_shell).to receive(:all_succeed).with('a', 'b').and_return([[0, 'a'], [0, 'b']])
      allow(aux_shell).to receive(:all_fail).with('a', 'b').and_return([[1, 'a'], [1, 'b']])
      allow(aux_shell).to receive(:wait_until_succeeds).with('ready', timeout: 9).and_return([0, 'ready'])
      allow(aux_shell).to receive(:wait_until_fails).with('down', timeout: 6).and_return([1, 'down'])

      expect(machine.execute('echo aux', shell: 'aux')).to eq([0, "aux\n"])
      expect(machine.succeeds('true', timeout: 7, shell: :aux)).to eq([0, ''])
      expect(
        machine.succeeds_with_retries(
          'flaky', attempts: 3, retry_delay: 2, timeout: 11, shell: :aux
        )
      ).to eq([0, 'ready'])
      expect(machine.fails('false', timeout: 8, shell: 'aux')).to eq([1, ''])
      expect(
        machine.fails_with_retries(
          'eventually-down', attempts: 4, retry_delay: 3, timeout: 12, shell: :aux
        )
      ).to eq([1, 'stopped'])
      expect(machine.all_succeed('a', 'b', shell: 'aux')).to eq([[0, 'a'], [0, 'b']])
      expect(machine.all_fail('a', 'b', shell: 'aux')).to eq([[1, 'a'], [1, 'b']])
      expect(machine.wait_until_succeeds('ready', timeout: 9, shell: 'aux')).to eq([0, 'ready'])
      expect(machine.wait_until_fails('down', timeout: 6, shell: 'aux')).to eq([1, 'down'])
    end
  end

  it 'formats inspect output with the machine name' do
    with_tmpdir do |dir|
      machine = build_machine(dir:, name: 'alpha')

      expect(machine.inspect).to match(/name=alpha>/)
    end
  end

  describe 'boot observations' do
    def proc_stat(pid, parent: Process.pid, start: 123, state: 'S', threads: 40)
      # Linux /proc/PID/stat fields 3 through 24; comm may contain parentheses.
      fields = Array.new(22, '0')
      { 0 => state, 1 => parent, 11 => 17, 12 => 9, 17 => threads, 19 => start, 21 => 30 }.each do |index, value|
        fields[index] = value.to_s
      end
      "#{pid} (qemu (worker)) #{fields.join(' ')}\n"
    end

    def write_boot_proc(directory, pid, **options)
      FileUtils.mkdir_p(File.join(directory, 'task'))
      File.write(File.join(directory, 'stat'), proc_stat(pid, **options))
      File.symlink("/nix/store/#{'a' * 32}-qemu/bin/qemu-system-x86_64", File.join(directory, 'exe'))
      40.times do |index|
        task = File.join(directory, 'task', (pid + index).to_s)
        FileUtils.mkdir_p(task)
        File.write(File.join(task, 'stat'), proc_stat(pid + index))
        File.write(File.join(task, 'wchan'), 'futex_wait_queue')
      end
    end

    def prepare_boot_observation(machine, directory, pid: 43_210)
      allow(machine).to receive(:with_boot_process).with(pid).and_yield(directory)
      machine.instance_variable_set(:@boot_process_identity, { pid:, start_time_ticks: 123 })
    end

    it 'records only safe actual spawn inputs without changing argv or the reaper handoff' do
      with_tmpdir do |dir|
        store = "/nix/store/#{'a' * 32}"
        config = build_machine_config(
          'qemu' => "#{store}-qemu", 'kernel' => "#{store}-kernel/bzImage",
          'initrd' => "#{store}-initrd/initrd", 'toplevel' => "#{store}-system",
          'squashfs' => "#{store}-squashfs.img", 'kernelParams' => ['password=SECRET'],
          'extraQemuOptions' => ['-name', 'SECRET', '-m', '1024']
        )
        machine = build_vpsadminos_machine(dir:, config:)
        directory = File.join(dir, 'proc')
        write_boot_proc(directory, 43_210)
        allow(machine).to receive(:with_boot_process).with(43_210).and_yield(directory)
        allow(machine).to receive(:start_virtiofs)
        allow(machine).to receive(:stop_virtiofs)
        allow(machine).to receive(:sleep_with_deadline)
        allow(machine).to receive(:run_console_thread)
        command = machine.send(:qemu_command, kernel_params: ['token=SECRET'])
        reaper = instance_spy(OsVm::Machine::QemuReaper)
        allow(Process).to receive(:spawn).with(*command, any_args).and_return(43_210)
        allow(machine).to receive(:run_qemu_reaper).with(43_210) do
          expect(machine.instance_variable_get(:@boot_process_identity)).to eq(pid: 43_210, start_time_ticks: 123)
          reaper
        end

        expect(machine.start(kernel_params: ['token=SECRET'])).to eq(machine)
        expect(Process).to have_received(:spawn).with(*command, any_args).once
        expect(reaper).to have_received(:start).once
        output = File.read(File.join(dir, 'tmp', 'test-log.log'))
        expect(output).to include('ACTION: qemu-launch', 'PID: 43210', 'START_TIME_TICKS: 123')
        expect(output).to include("KERNEL: #{store}-kernel/bzImage", "INITRD: #{store}-initrd/initrd")
        expect(output).to include("SYSTEM: #{store}-system", "SQUASHFS: #{store}-squashfs.img")
        expect(output).to include('MEMORY_MIB: unavailable', 'CPUS: 2', 'OTHER_ARGUMENTS: omitted')
        expect(output).not_to include('SECRET', 'password', 'token')
      ensure
        machine&.send(:cleanup_runtime_resources)
        machine&.finalize
      end
    end

    [IOError, ::Timeout::Error].each do |failure_class|
      it "does not roll back a successful spawn when launch logging raises #{failure_class}" do
        with_tmpdir do |dir|
          machine = build_machine(dir:)
          allow(machine).to receive(:start_virtiofs)
          allow(machine).to receive(:stop_virtiofs)
          allow(machine).to receive(:sleep_with_deadline)
          allow(machine).to receive(:run_console_thread)
          reaper = instance_spy(OsVm::Machine::QemuReaper)
          allow(machine).to receive_messages(spawned_boot_process_identity: nil, run_qemu_reaper: reaper)
          allow(Process).to receive(:spawn).and_return(43_210)
          allow(machine.send(:log)).to receive(:launch).and_raise(failure_class, 'SECRET')
          allow(machine).to receive(:rollback_start).and_call_original

          expect(machine.start).to eq(machine)
          expect(machine).to be_running
          expect(reaper).to have_received(:start).once
          expect(machine).not_to have_received(:rollback_start)
        ensure
          machine&.send(:cleanup_runtime_resources)
          machine&.finalize
        end
      end
    end

    it 'keeps a startup deadline and its existing rollback when launch logging is interrupted' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        allow(machine).to receive(:start_virtiofs)
        allow(machine).to receive(:stop_virtiofs)
        allow(machine).to receive(:sleep_with_deadline)
        allow(machine).to receive(:run_console_thread)
        reaper = instance_spy(OsVm::Machine::QemuReaper)
        allow(machine).to receive_messages(spawned_boot_process_identity: nil, run_qemu_reaper: reaper)
        allow(Process).to receive(:spawn).and_return(43_210)
        original = OsVm::TimeoutError.new('startup deadline')
        allow(machine.send(:log)).to receive(:launch).and_raise(original)

        expect { machine.start }.to(raise_error { |error| expect(error).to be(original) })
        expect(reaper).to have_received(:signal).with('KILL').once
        expect(reaper).to have_received(:join).once
        expect(machine).not_to be_running
        expect(machine.send(:qemu_pid)).to be_nil
      ensure
        machine&.finalize
      end
    end

    it 'keeps a QEMU spawn failure and never creates a launch observation for it' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        allow(machine).to receive(:start_virtiofs)
        allow(machine).to receive(:stop_virtiofs)
        allow(machine).to receive(:sleep_with_deadline)
        original = IOError.new('spawn failure')
        allow(Process).to receive(:spawn).and_raise(original)
        allow(machine).to receive(:spawned_boot_process_identity)
        allow(machine).to receive(:record_boot_launch)

        expect { machine.start }.to(raise_error { |error| expect(error).to be(original) })
        expect(machine).not_to have_received(:spawned_boot_process_identity)
        expect(machine).not_to have_received(:record_boot_launch)
        expect(machine).not_to be_running
        expect(machine.send(:qemu_pid)).to be_nil
      ensure
        machine&.finalize
      end
    end

    [nil, :future].each do |startup_deadline|
      it "bounds a blocked identity read with startup deadline #{startup_deadline.inspect}" do
        with_tmpdir do |dir|
          stub_const('OsVm::Machine::BOOT_OBSERVATION_TIMEOUT', 0.05)
          machine = build_machine(dir:)
          allow(machine).to receive_messages(start_virtiofs: nil, stop_virtiofs: nil,
                                             sleep_with_deadline: nil, run_console_thread: nil)
          allow(machine).to receive(:with_boot_process).and_yield('/unused')
          allow(machine).to receive(:boot_process_stat) { sleep(1) }
          reaper = instance_spy(OsVm::Machine::QemuReaper)
          allow(machine).to receive(:run_qemu_reaper).and_return(reaper)
          allow(Process).to receive(:spawn).and_return(43_210)
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2 if startup_deadline
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

          expect(machine.start(deadline:)).to eq(machine)
          expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.5
          expect(machine).to be_running
          expect(reaper).to have_received(:start).once
          expect(reaper).not_to have_received(:signal)
          expect(machine.instance_variable_get(:@boot_process_identity)).to be_nil
        ensure
          machine&.send(:cleanup_runtime_resources)
          machine&.finalize
        end
      end
    end

    it 'skips identity I/O when spawn has consumed the remaining startup deadline' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        allow(machine).to receive_messages(start_virtiofs: nil, stop_virtiofs: nil,
                                           sleep_with_deadline: nil, run_console_thread: nil)
        allow(machine).to receive(:with_boot_process)
        reaper = instance_spy(OsVm::Machine::QemuReaper)
        allow(machine).to receive(:run_qemu_reaper).and_return(reaper)
        allow(Process).to receive(:spawn) do
          sleep(0.05)
          43_210
        end
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.01

        expect { machine.start(deadline:, timeout_message: 'startup expired') }
          .to raise_error(OsVm::TimeoutError, 'startup expired')
        expect(machine).not_to have_received(:with_boot_process)
        expect(reaper).to have_received(:start).once
        expect(reaper).to have_received(:signal).with('KILL').once
        expect(reaper).to have_received(:join).once
        expect(machine).not_to be_running
        expect(machine.send(:qemu_pid)).to be_nil
      ensure
        machine&.finalize
      end
    end

    it 'preserves a pending original startup timeout through a slow identity read and reaper handoff' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        allow(machine).to receive_messages(start_virtiofs: nil, stop_virtiofs: nil,
                                           sleep_with_deadline: nil, run_console_thread: nil)
        # Inject one exact async timeout below rather than racing two timer
        # exceptions. Existing startup tests cover the outer deadline wrapper.
        allow(machine).to receive(:with_deadline) { |*, &block| block.call }
        allow(machine).to receive(:with_boot_process).and_yield('/unused')
        entered = Queue.new
        result = Queue.new
        allow(machine).to receive(:boot_process_stat) do
          entered << true
          sleep(1)
        end
        handoff = []
        reaper = instance_spy(OsVm::Machine::QemuReaper)
        allow(reaper).to receive(:start) { handoff << :start }
        allow(reaper).to receive(:signal).with('KILL') { handoff << :kill }
        allow(reaper).to receive(:join) { handoff << :join }
        allow(machine).to receive(:run_qemu_reaper).and_return(reaper)
        allow(Process).to receive(:spawn).and_return(43_210)
        original = OsVm::TimeoutError.new('original startup timeout')
        deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 0.1
        runner = Thread.new do
          Thread.current.report_on_exception = false
          machine.start(deadline:)
        rescue StandardError => e
          result << e
        end
        Timeout.timeout(5) { entered.pop }
        injector = Thread.new { runner.raise(original) }

        expect(runner.join(0.5)).to be(runner)
        expect(injector.join(0.5)).to be(injector)
        expect(Timeout.timeout(1) { result.pop }).to be(original)
        expect(handoff).to eq(%i[start kill join])
        expect(machine).not_to be_running
        expect(machine.send(:qemu_pid)).to be_nil
      ensure
        injector&.join(2)
        runner&.join(2)
        machine&.finalize
      end
    end

    it 'omits non-store paths, ambiguous flags and credential-bearing arguments' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        machine.send(:record_boot_launch, [
                       '/home/SECRET/qemu', '-kernel', '/boot/SECRET', '-initrd', 'https://user:SECRET@host',
                       '-append', 'init=/run/SECRET/init password=SECRET', '-smp', 'cpus=2,cpus=SECRET'
                     ], 43_210)
        output = File.read(File.join(dir, 'tmp', 'test-log.log'))
        expect(output).to include('QEMU: unavailable', 'KERNEL: unavailable', 'INITRD: unavailable', 'SYSTEM: unavailable')
        expect(output).to include('CPUS: unavailable', 'OTHER_ARGUMENTS: omitted')
        expect(output).not_to include('SECRET', 'password', 'https://')
      end
    end

    it 'observes a real owned child through proc descriptors without reaping or signaling it' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        read_end, write_end = IO.pipe
        pid = fork do
          write_end.close
          read_end.read(1)
          exit!(0)
        end
        read_end.close
        identity = machine.send(:spawned_boot_process_identity, pid)
        expect(identity[:pid]).to eq(pid)
        expect(identity[:start_time_ticks]).to be > 0
        machine.instance_variable_set(:@boot_process_identity, identity)
        original = OsVm::TimeoutError.new('original')
        allow(machine.send(:current_shell)).to receive(:wait).and_raise(original)

        expect { machine.wait_for_boot }.to(raise_error { |error| expect(error).to be(original) })
        output = File.read(File.join(dir, 'tmp', 'test-log.log'))
        expect(output).to include("PID: #{pid}", "START_TIME_TICKS: #{identity[:start_time_ticks]}", 'TASK:')
        expect(output).not_to include('UNAVAILABLE:')
        write_end.write('x')
        write_end.close
        expect(Process.wait(pid)).to eq(pid)
        pid = nil
      ensure
        read_end&.close unless read_end&.closed?
        write_end&.close unless write_end&.closed?
        Process.wait(pid) if pid
      end
    end

    it 'keeps a successful boot wait and its deadline options unchanged' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        shell = machine.send(:current_shell)
        result = Object.new
        allow(shell).to receive(:wait).with(timeout: 7, deadline: 123, timeout_message: 'boot').and_return(result)
        allow(machine).to receive(:record_boot_wait_failure)
        expect(machine.wait_for_boot(timeout: 7, deadline: 123, timeout_message: 'boot')).to be(result)
        expect(machine).not_to have_received(:record_boot_wait_failure)
      end
    end

    it 'captures owned host state without a guest shell and preserves the same boot error' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        directory = File.join(dir, 'proc')
        write_boot_proc(directory, 43_210)
        prepare_boot_observation(machine, directory)
        original = OsVm::TimeoutError.new('original boot failure')
        allow(machine.send(:current_shell)).to receive(:wait).and_raise(original)
        allow(machine).to receive(:execute).and_return([0, ''])
        allow(Process).to receive(:kill)

        expect { machine.wait_for_boot(timeout: 0) }.to(raise_error { |error| expect(error).to be(original) })

        output = File.read(File.join(dir, 'tmp', 'test-log.log'))
        expect(machine).not_to have_received(:execute)
        expect(Process).not_to have_received(:kill)
        expect(output).to include('ACTION: boot-wait-failure', 'PID: 43210', 'STATE: S')
        expect(output).to include("EXE: /nix/store/#{'a' * 32}-qemu/bin/qemu-system-x86_64")
        expect(output).to include('UTIME_TICKS: 17', 'STIME_TICKS: 9', 'RSS_PAGES: 30', 'THREADS: 40')
        expect(output.lines.grep(/^TASK: /).length).to eq(32)
        expect(output).to include('TASK_LIMIT: 32', 'futex_wait_queue')
        expect(output).not_to include('original boot failure')
      end
    end

    { reused: { start: 124 }, unowned: { parent: 1 }, exited: { state: 'Z' } }.each do |kind, options|
      it "stops before reading other process files for a #{kind} PID" do
        with_tmpdir do |dir|
          machine = build_machine(dir:)
          directory = File.join(dir, 'proc')
          write_boot_proc(directory, 43_210, **options)
          prepare_boot_observation(machine, directory)
          original = OsVm::TimeoutError.new('original')
          allow(machine.send(:current_shell)).to receive(:wait).and_raise(original)
          allow(File).to receive(:readlink).and_call_original
          allow(Dir).to receive(:open).and_call_original

          expect { machine.wait_for_boot }.to(raise_error { |error| expect(error).to be(original) })
          output = File.read(File.join(dir, 'tmp', 'test-log.log'))
          reason = kind == :exited ? 'exited' : 'identity_changed'
          expect(output).to include("UNAVAILABLE: #{reason}")
          expect(output).not_to include('TASK:', 'EXE:')
          expect(File).not_to have_received(:readlink).with(File.join(directory, 'exe'))
          expect(Dir).not_to have_received(:open).with(File.join(directory, 'task'))
        end
      end
    end

    it 'reports a missing PID without probing another process' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        prepare_boot_observation(machine, '/missing')
        allow(machine).to receive(:with_boot_process).and_raise(Errno::ENOENT)
        original = OsVm::TimeoutError.new('original')
        allow(machine.send(:current_shell)).to receive(:wait).and_raise(original)
        expect { machine.wait_for_boot }.to(raise_error { |error| expect(error).to be(original) })
        expect(File.read(File.join(dir, 'tmp', 'test-log.log'))).to include('UNAVAILABLE: proc_entry_missing')
      end
    end

    it 'stops sampling when process identity changes after the executable read' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        directory = File.join(dir, 'proc')
        write_boot_proc(directory, 43_210)
        prepare_boot_observation(machine, directory)
        allow(File).to receive(:readlink).and_call_original
        allow(File).to receive(:readlink).with(File.join(directory, 'exe')).and_wrap_original do |method, path|
          result = method.call(path)
          File.write(File.join(directory, 'stat'), proc_stat(43_210, start: 124))
          result
        end
        allow(Dir).to receive(:open).and_call_original
        original = OsVm::TimeoutError.new('original')
        allow(machine.send(:current_shell)).to receive(:wait).and_raise(original)
        expect { machine.wait_for_boot }.to(raise_error { |error| expect(error).to be(original) })
        expect(File.read(File.join(dir, 'tmp', 'test-log.log'))).to include('UNAVAILABLE: identity_changed')
        expect(Dir).not_to have_received(:open).with(File.join(directory, 'task'))
      end
    end

    it 'omits unsafe executable and wait-channel text without emitting their values' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        directory = File.join(dir, 'proc')
        write_boot_proc(directory, 43_210)
        File.unlink(File.join(directory, 'exe'))
        File.symlink('/home/SECRET/qemu', File.join(directory, 'exe'))
        Dir.glob(File.join(directory, 'task/*/wchan')).each { |path| File.write(path, "SECRET=value\n") }
        prepare_boot_observation(machine, directory)
        original = OsVm::TimeoutError.new('original')
        allow(machine.send(:current_shell)).to receive(:wait).and_raise(original)

        expect { machine.wait_for_boot }.to(raise_error { |error| expect(error).to be(original) })
        output = File.read(File.join(dir, 'tmp', 'test-log.log'))
        expect(output).to include('EXE: unavailable')
        expect(output.lines.grep(/^TASK: /)).to all(end_with(" S unavailable\n"))
        expect(output).not_to include('SECRET')
      end
    end

    it 'bounds collection and reports its timeout without replacing the original error' do
      with_tmpdir do |dir|
        stub_const('OsVm::Machine::BOOT_OBSERVATION_TIMEOUT', 0.05)
        machine = build_machine(dir:)
        original = OsVm::TimeoutError.new('original')
        allow(machine.send(:current_shell)).to receive(:wait).and_raise(original)
        allow(machine).to receive(:boot_host_snapshot) { sleep(1) }
        started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        expect { machine.wait_for_boot }.to(raise_error { |error| expect(error).to be(original) })
        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 0.5
        expect(File.read(File.join(dir, 'tmp', 'test-log.log'))).to include('UNAVAILABLE: collection_timeout')
      end
    end

    it 'omits read-error messages and survives a failed log write' do
      with_tmpdir do |dir|
        machine = build_machine(dir:)
        original = OsVm::TimeoutError.new('original')
        allow(machine.send(:current_shell)).to receive(:wait).and_raise(original)
        allow(machine).to receive(:boot_host_snapshot).and_raise(IOError, 'SECRET')
        expect { machine.wait_for_boot }.to(raise_error { |error| expect(error).to be(original) })
        output = File.read(File.join(dir, 'tmp', 'test-log.log'))
        expect(output).to include('UNAVAILABLE: read_error')
        expect(output).not_to include('SECRET')
        allow(machine.send(:log)).to receive(:boot_wait_failure).and_raise(IOError, 'SECRET')
        expect { machine.wait_for_boot }.to(raise_error { |error| expect(error).to be(original) })
      end
    end
  end
end
