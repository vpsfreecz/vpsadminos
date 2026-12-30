# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'timeout'

RSpec.describe 'NFS retry policy fixture' do # rubocop:disable RSpec/DescribeClass
  let(:harness_class) do
    Class.new do
      include RSpec::Matchers
      attr_accessor :machine
    end.tap do |klass|
      klass.class_eval(File.read(File.join(REPO_ROOT, 'tests/suite/osctl/nfs-cancellation/retry_policy.rb')))
    end
  end
  let(:harness) { harness_class.new }
  let(:machine) { instance_double(OsVm::Machine) }
  let(:rules) do
    [
      'FORWARD -s 192.168.1.21 -d 10.0.0.10 -p tcp --dport 2049 -j REJECT --reject-with tcp-reset',
      'FORWARD -s 10.0.0.10 -d 192.168.1.21 -p tcp --sport 2049 -j REJECT --reject-with tcp-reset'
    ]
  end
  let(:probes) do
    %w[default hard soft softerr].to_h do |mode|
      [mode, { base: "/root/#{mode}", file: "retry-#{mode}", pid: 123, version: '4.2', argv: ['/helper', mode] }]
    end
  end

  before { harness.machine = machine }

  # Execute the emitted nested command through the same outer errexit/nounset
  # boundary, replacing only the container dispatch, never its shell quoting.
  def local_shell(command)
    Open3.capture3('bash', '-c', "set -euo pipefail; osctl() { shift 3; \"$@\"; }; #{command}")
  end

  def await_worker_exit(base)
    Timeout.timeout(5) { sleep(0.01) until File.size?("#{base}.exit") }
  end

  def with_local_iptables(check_status, delete_status)
    Dir.mktmpdir('nfs-retry-firewall') do |dir|
      log = File.join(dir, 'argv.log')
      path = File.join(dir, 'iptables')
      File.write(path, <<~BASH)
        #!/usr/bin/env bash
        set -euo pipefail
        printf '%s\\n' "$*" >> "$IPTABLES_LOG"
        case "$3" in
          -C) exit "$CHECK_STATUS";;
          -D) exit "$DELETE_STATUS";;
          *) exit 99;;
        esac
      BASH
      File.chmod(0o755, path)
      env = {
        'PATH' => "#{dir}:#{ENV.fetch('PATH')}", 'IPTABLES_LOG' => log,
        'CHECK_STATUS' => check_status.to_s, 'DELETE_STATUS' => delete_status.to_s
      }
      yield env, log
    end
  end

  [[1, 0, 0], [0, 0, 0], [2, 0, 2], [0, 1, 1], [0, 4, 4]].each do |check_status, delete_status, expected_status|
    it "executes generated firewall cleanup under errexit (check=#{check_status}, delete=#{delete_status})" do
      with_local_iptables(check_status, delete_status) do |env, log|
        failures = []
        allow(machine).to receive(:succeeds) do |command, **options|
          expect(options).to eq(timeout: 15)
          output, error, status = Open3.capture3(env, 'bash', '-euo', 'pipefail', '-c', command)
          expect(output).to be_empty
          expect(error).to be_empty
          expect(status.exitstatus).to eq(expected_status)
          unless status.success?
            failures << RuntimeError.new("iptables status=#{status.exitstatus}")
            raise failures.last
          end
          [0, output]
        end
        if expected_status == 0
          expect { harness.nfs_retry_isolate('D', rules) }.not_to raise_error
        else
          expect { harness.nfs_retry_isolate('D', rules) }.to(raise_error { |e| expect(e).to equal(failures.first) })
          expect(failures.length).to eq(2)
        end
        expected = rules.flat_map do |rule|
          ["-w 5 -C #{rule}"] + (check_status == 0 ? ["-w 5 -D #{rule}"] : [])
        end
        expect(File.readlines(log, chomp: true)).to eq(expected)
      end
    end
  end

  [true, false].each do |completed|
    it "preserves primary errors with generated firewall cleanup (completed=#{completed})" do
      with_local_iptables(2, 0) do |env, log|
        failures = []
        allow(machine).to receive(:succeeds) do |command, **_options|
          _, _, status = Open3.capture3(env, 'bash', '-euo', 'pipefail', '-c', command)
          expect(status.exitstatus).to eq(2)
          failures << RuntimeError.new("iptables status=#{status.exitstatus}")
          raise failures.last
        end
        allow(harness).to receive(:warn)
        primary = RuntimeError.new('primary body failure')
        expect do
          raise primary unless completed
        ensure
          harness.nfs_retry_cleanup(true, {}, [], rules: rules, completed: completed)
        end.to(raise_error { |e| expect(e).to equal(completed ? failures.first : primary) })
        expect(failures.length).to eq(2)
        expect(File.readlines(log, chomp: true)).to eq(rules.map { |rule| "-w 5 -C #{rule}" })
        expect(harness).to have_received(:warn).with(/iptables status=2/)
      end
    end
  end

  it 'strictly compiles the probe, distinguishes setup errors and invokes its advertised syscall' do
    Dir.mktmpdir('nfs-retry-probe') do |dir|
      binary = File.join(dir, 'retry-write')
      source = File.join(REPO_ROOT, 'tests/suite/osctl/nfs-cancellation/retry-write.c')
      wrapper = File.join(dir, 'wrap-syscall.c')
      File.write(wrapper, <<~C)
        #include <errno.h>
        #include <stdio.h>
        long __wrap_syscall(long number, ...)
        {
          fprintf(stderr, "write_syscall=%ld\\n", number);
          errno = EIO;
          return -1;
        }
      C
      _, error, status = Open3.capture3(
        ENV.fetch('CC', 'cc'), '-std=gnu11', '-O2', '-Wall', '-Wextra', '-Werror',
        '-Wl,--wrap=syscall', '-o', binary, source, wrapper
      )
      expect(status.success?).to be(true), error
      output, _, status = Open3.capture3(binary, '--pwrite-syscall')
      expect(status.success?).to be(true)
      expect(output).to match(/\A\d+\n\z/)
      advertised_syscall = output.strip
      payload = File.join(dir, 'short-payload')
      File.write(payload, 'too short')
      output, _, status = Open3.capture3(binary, File.join(dir, 'target'), payload, File.join(dir, 'fifo'))
      expect(status.exitstatus).to eq(1)
      expect(output).to eq("result operation=payload-size errno=22\n")
      File.binwrite(payload, 'x' * 65_536)
      File.write(File.join(dir, 'fifo'), 'g')
      output, error, status = Open3.capture3(binary, File.join(dir, 'target'), payload, File.join(dir, 'fifo'))
      expect(status.exitstatus).to eq(1)
      expect(output).to match(/\Aready pid=\d+\nwriting\nresult operation=pwrite errno=5\n\z/)
      expect(error).to eq("write_syscall=#{advertised_syscall}\n")
    end
  end

  %w[3 4.0 4.1 4.2].each do |version|
    [nil, 'insert', 'restore'].each do |failure_phase|
      it "uses the exact #{version} rules through normal/ensure cleanup (failure=#{failure_phase.inspect})" do
        pair = if version == '3'
                 ['FORWARD -s 192.168.1.21 -d 10.0.0.10 -j DROP', 'FORWARD -s 10.0.0.10 -d 192.168.1.21 -j DROP']
               else
                 rules
               end
        insert = pair.map { |rule| "iptables -w 5 -I #{rule}" }
        restore = pair.map do |rule|
          "if iptables -w 5 -C #{rule}; then iptables -w 5 -D #{rule}; " \
            'else status=$?; case "$status" in 1) :;; *) exit "$status";; esac; fi'
        end
        failure_command = failure_phase == 'insert' ? insert.first : restore.first
        failure = RuntimeError.new("#{failure_phase} failed")
        commands = []
        allow(machine).to receive(:push_file)
        allow(machine).to receive(:succeeds) do |command, **options|
          commands << command
          expect(options).to eq(timeout: 15) if command.start_with?('iptables ', 'if iptables ')
          raise failure if failure_phase && command == failure_command

          output = if command.include?('--pwrite-syscall')
                     '18'
                   elsif command.end_with?('.pid')
                     '123'
                   elsif command == 'cat /srv/nfs-cancellation/retry-sibling'
                     "sibling-#{version}"
                   else
                     ''
                   end
          [0, output]
        end
        allow(machine).to receive(:wait_until_succeeds) do |command, **_options|
          commands << command
          [0, '']
        end
        allow(harness).to receive(:nfs_retry_mounts) { |_, mounts| mounts << ['', '/mnt/test'] }
        allow(harness).to receive(:nfs_retry_start_probes) { |_, actual| actual.merge!(probes) }
        allow(harness).to receive(:nfs_retry_assert_soft_failures)
        allow(harness).to receive(:nfs_retry_assert_hard_pending)
        allow(harness).to receive(:nfs_retry_assert_recovered)
        allow(harness).to receive(:nfs_retry_control_is_clear)
        allow(harness).to receive(:sleep)
        allow(harness).to receive(:puts)
        allow(harness).to receive(:warn)
        if failure_phase
          expect { harness.check_nfs_retry_recovery(version, '/unused-program') }.to raise_error(failure)
        else
          harness.check_nfs_retry_recovery(version, '/unused-program')
        end
        expected = insert + restore
        expected += restore if failure_phase == 'restore'
        expect(commands.grep(/\A(?:if )?iptables /)).to eq(expected)
        # Both restoration directions precede every identity check and reap,
        # even when ordinary restoration and its ensure retry both fail.
        expect(commands.rindex(restore.last)).to be < commands.index('osctl ct exec nfs1 cat /root/default.pid')
        expect(commands).to include('osctl ct exec nfs1 test -s /root/default.exit')
        expect(commands.last).to eq("sh -c 'if mountpoint -q /mnt/test; then umount /mnt/test; fi'")
        expect(commands.grep(/printf g/)).to be_empty if failure_phase == 'insert'
      end
    end
  end

  it 'requires both hard workers to be in pwrite, not still blocked on their local FIFO' do
    commands = []
    allow(machine).to receive(:succeeds) { |command|
      commands << command
      [0, '']
    }
    allow(machine).to receive(:wait_until_succeeds) do |command, **options|
      commands << command
      expect(options).to eq(timeout: 10)
    end
    harness.nfs_retry_assert_hard_pending(probes, 18)
    expect(commands.grep(%r{/proc/123/syscall}).length).to eq(2)
    expect(commands.grep(/kill -0 123/).length).to eq(2)
    expect(commands.grep(/! grep -q result/).length).to eq(2)
  end

  %w[3 4.0 4.1 4.2].each do |version|
    %w[default hard soft softerr].each do |mode|
      it "accepts only negotiated #{version} and disjoint #{mode} flags" do
        policy = mode == 'default' ? 'hard' : mode
        record = ['source', '/mnt', 'nfs', "rw,#{policy},vers=#{version},timeo=10,retrans=2,nosharecache"]
        harness.assert_nfs_retry_mode(record, version, mode)
        %w[hard soft softerr].reject { |other| other == policy }.each do |other|
          expect do
            harness.assert_nfs_retry_mode(record.dup.tap { |r| r[3] += ",#{other}" }, version, mode)
          end.to raise_error(RSpec::Expectations::ExpectationNotMetError)
        end
        expect do
          harness.assert_nfs_retry_mode(record, '9', mode)
        end.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      end
    end
  end

  it 'requires actual soft pwrite errno rather than a wrapper status' do
    allow(machine).to receive(:wait_until_succeeds)
    allow(machine).to receive(:succeeds) do |command|
      case command
      when /cat .*\.exit$/ then [0, "1\n"]
      when /cat .*softerr\.log$/ then [0, "ready pid=123\nwriting\nresult operation=pwrite errno=110\n"]
      when /cat .*soft\.log$/ then [0, "ready pid=123\nwriting\nresult operation=pwrite errno=5\n"]
      else raise command
      end
    end
    harness.nfs_retry_assert_soft_failures(probes)
    allow(machine).to receive(:succeeds).with('osctl ct exec nfs1 cat /root/soft.log')
                                        .and_return([0, "ready pid=123\nwriting\nresult operation=fsync errno=5\n"])
    expect do
      harness.nfs_retry_assert_soft_failures(probes)
    end.to raise_error(RSpec::Expectations::ExpectationNotMetError)
  end

  it 'emits syntactically valid gated probe and same-syscall shell commands' do
    commands = []
    allow(machine).to receive(:succeeds) do |command|
      commands << command
      [0, "ready pid=123\n"]
    end
    allow(machine).to receive(:wait_until_succeeds) do |command, **|
      commands << command
      [0, "123\n"]
    end
    started = {}
    harness.nfs_retry_start_probes('4.2', started)
    harness.nfs_retry_assert_hard_pending(started, 18)
    expect(started.keys).to eq(%w[default hard soft softerr])
    commands.each do |command|
      _, error, status = Open3.capture3('sh', '-n', stdin_data: command)
      expect(status.success?).to be(true), "#{command}: #{error}"
    end
    expect(commands.grep(/nohup/).length).to eq(4)
    expect(commands.grep(/nohup/).first).to include('wait', '.pid', '.exit')
  end

  [7, 127].each do |exit_status|
    it "records the exact direct child PID/status #{exit_status} through nested quoting" do
      Dir.mktmpdir('nfs-retry-supervisor') do |dir|
        base = File.join(dir, "probe ' quoted")
        probe = { base: base, argv: ['sh', '-c', "printf 'child=%s\\n' \"$$\"; exit #{exit_status}"] }
        _, error, status = local_shell(harness.nfs_retry_supervisor_command(probe))
        expect(status.success?).to be(true), error
        await_worker_exit(base)
        pid = Integer(File.read("#{base}.pid").strip)
        expect(pid).to be > 1
        expect(File.read("#{base}.log")).to eq("child=#{pid}\n")
        expect(File.read("#{base}.exit")).to eq("#{exit_status}\n")
      end
    end
  end

  it 'registers a probe before dispatch and preserves a launch failure' do
    started = {}
    failure = RuntimeError.new('dispatch failed after detach')
    allow(machine).to receive(:succeeds) do |command|
      if command.include?('nohup')
        expected_argv = [
          '/root/nfs-retry-write',
          '/mnt/nfs-retry-default/retry-4.1-default',
          '/root/nfs-retry-payload',
          '/root/nfs-retry-4.1-default.go'
        ]
        expect(started.fetch('default').fetch(:argv)).to eq(expected_argv)
        raise failure
      end
      expect(command).to include('rm -f', ' && mkfifo')
      expect(started).to be_empty
      [0, '']
    end
    expect { harness.nfs_retry_start_probes('4.1', started) }.to raise_error(failure)
    expect(started.keys).to eq(['default'])
    expect(started.fetch('default')).not_to have_key(:pid)
  end

  it 'requires one matching live decimal ready PID, not a launch success or an exited child' do
    Dir.mktmpdir('nfs-retry-ready') do |dir|
      base = File.join(dir, 'probe')
      probe = { base: base, version: '4.1' }
      File.write("#{base}.pid", "#{Process.pid}\n")
      command = harness.nfs_retry_ready_command('default', probe)
      ['', "ready pid=1\n", "ready pid=#{Process.pid + 1}\n",
       "ready pid=#{Process.pid}\nready pid=#{Process.pid}\n"].each do |log|
        File.write("#{base}.log", log)
        output, _, status = local_shell(command)
        expect(status.exitstatus).to eq(1)
        expect(output).to include('protocol=4.1 mode=default phase=ready', 'exit=missing', 'syscall_pid=')
      end
      File.write("#{base}.log", "ready pid=#{Process.pid}\n")
      output, _, status = local_shell(command)
      expect(status.success?).to be(true)
      expect(output).to eq("#{Process.pid}\n")
      File.write("#{base}.exit", '')
      output, _, status = local_shell(command)
      expect(status.exitstatus).to eq(1)
      expect(output).to include('exit=empty')
      File.write("#{base}.exit", "7\n")
      output, _, status = local_shell(command)
      expect(status.exitstatus).to eq(1)
      expect(output).to include("exit=7\n")
      File.write("#{base}.pid", "1\n")
      File.write("#{base}.log", "ready pid=1\n")
      File.unlink("#{base}.exit")
      expect(local_shell(command).last.exitstatus).to eq(1)
    end
  end

  it 'observes each soft mode independently in the failed joint poll without swallowing failure' do
    Dir.mktmpdir('nfs-retry-soft') do |dir|
      local_probes = probes.transform_values { |probe| probe.merge(base: File.join(dir, probe[:file])) }
      File.write("#{local_probes.fetch('soft')[:base]}.exit", "1\n")
      File.write("#{local_probes.fetch('soft')[:base]}.log", 'x' * 4096)
      File.write("#{local_probes.fetch('softerr')[:base]}.exit", '')
      allow(machine).to receive(:wait_until_succeeds) do |command, **options|
        expect(options).to eq(timeout: 90)
        output, _, status = local_shell(command)
        expect(status.exitstatus).to eq(1)
        expect(output).to include('mode=soft phase=soft-exit', "exit=1\n", 'mode=softerr phase=soft-exit', 'exit=empty')
        expect(output).not_to include('x' * 2049)
        raise 'joint poll remains failed'
      end
      expect { harness.nfs_retry_assert_soft_failures(local_probes) }.to raise_error('joint poll remains failed')
    end
  end

  ['0 0x1 0x2', '328 0x3 0x4', 'running', '-1 0x0', 'unavailable'].each do |sample|
    it "prints the same hard syscall sample #{sample.inspect} that failed the predicate" do
      Dir.mktmpdir('nfs-retry-syscall') do |dir|
        counter = File.join(dir, 'reads')
        File.write(File.join(dir, 'head'), "#!/bin/sh\n" \
                                           "if test \"$3\" = /proc/123/syscall; then echo read >> #{Shellwords.escape(counter)}; fi\n" \
                                           "printf '%s\\n' '#{sample}'\nexit 0\n")
        File.chmod(0o755, File.join(dir, 'head'))
        allow(machine).to receive(:succeeds).and_return([0, ''])
        allow(machine).to receive(:wait_until_succeeds) do |command, **options|
          expect(options).to eq(timeout: 10)
          output, _, status = local_shell("PATH=#{Shellwords.escape(dir)}:$PATH; #{command}")
          expect(status.exitstatus).to eq(1)
          expect(output).to include('phase=hard-syscall', 'expected_pwrite_syscall=18', "first=#{sample.split.first} sample=#{sample}")
        end
        harness.nfs_retry_assert_hard_pending(probes, 18)
        expect(File.readlines(counter).size).to eq(2)
      end
    end
  end

  it 'refuses a failed syscall read even if its output starts with the expected number' do
    Dir.mktmpdir('nfs-retry-syscall-error') do |dir|
      File.write(File.join(dir, 'head'), "#!/bin/sh\necho '18 read error'\nexit 1\n")
      File.chmod(0o755, File.join(dir, 'head'))
      allow(machine).to receive(:succeeds).and_return([0, ''])
      allow(machine).to receive(:wait_until_succeeds) do |command, **|
        output, _, status = local_shell("PATH=#{Shellwords.escape(dir)}:$PATH; #{command}")
        expect(status.exitstatus).to eq(1)
        expect(output).to include('status=1 first=18 sample=18 read error')
      end
      harness.nfs_retry_assert_hard_pending(probes, 18)
    end
  end

  it 'reaps the supervised worker before ready while refusing a different argv identity' do
    Dir.mktmpdir('nfs-retry-pre-ready') do |dir|
      sleep_path = Open3.capture2('sh', '-c', 'command -v sleep').first.strip
      base = File.join(dir, "probe ' quoted")
      probe = { base: base, version: '4.1', argv: [sleep_path, '30', '30', '30'] }
      expect(local_shell(harness.nfs_retry_supervisor_command(probe)).last.success?).to be(true)
      Timeout.timeout(5) { sleep(0.01) until File.size?("#{base}.pid") }
      pid = Integer(File.read("#{base}.pid"))
      expect(local_shell(harness.nfs_retry_ready_command('default', probe)).last.exitstatus).to eq(1)
      allow(machine).to receive(:succeeds) do |command|
        output, error, status = local_shell(command)
        raise error unless status.success?

        [0, output]
      end
      allow(machine).to receive(:wait_until_succeeds) do |command, **options|
        expect(options.fetch(:timeout)).to eq(60).or(eq(10))
        Timeout.timeout(5) { sleep(0.01) until local_shell(command).last.success? }
      end
      wrong = probe.merge(pid: pid, argv: probe[:argv].dup.tap { |argv| argv[2] = 'different-payload' })
      _, refusal, status = local_shell(harness.nfs_retry_stop_command(wrong))
      expect(status.exitstatus).to eq(1)
      expect(refusal).to include("refuses uncertain PID #{pid}")
      expect { Process.kill(0, pid) }.not_to raise_error
      harness.nfs_retry_cleanup(false, { 'default' => probe }, [], rules: rules, completed: true)
      expect(probe.fetch(:pid)).to eq(pid)
      expect(Integer(File.read("#{base}.exit"))).to eq(143)
    ensure
      if pid && !File.size?("#{base}.exit")
        Process.kill('TERM', pid)
        await_worker_exit(base)
      end
    end
  end

  ['', '0', '1', '-1', '123x', "123\n456"].each do |pid|
    it "refuses uncertain cleanup PID #{pid.inspect} but still waits and unmounts" do
      allow(machine).to receive(:succeeds).and_return([0, pid])
      allow(machine).to receive(:wait_until_succeeds)
      allow(harness).to receive(:warn)
      expect do
        harness.nfs_retry_cleanup(false, { 'soft' => probes['soft'].reject { |key| key == :pid } }, [['', '/mnt/test']], rules: rules, completed: true)
      end.to raise_error(/Invalid NFS retry PID/)
      expect(machine).not_to have_received(:succeeds).with(/TERM/)
      expect(machine).to have_received(:wait_until_succeeds).with('osctl ct exec nfs1 test -s /root/soft.exit', timeout: 60)
      expect(machine).to have_received(:succeeds).with("sh -c 'if mountpoint -q /mnt/test; then umount /mnt/test; fi'", timeout: 30)
    end
  end

  it 'refuses a tracked PID that disagrees with the captured ready PID' do
    allow(machine).to receive(:succeeds).with('osctl ct exec nfs1 cat /root/soft.pid').and_return([0, '124'])
    allow(machine).to receive(:wait_until_succeeds)
    allow(harness).to receive(:warn)
    expect do
      harness.nfs_retry_cleanup(false, { 'soft' => probes['soft'] }, [], rules: rules, completed: true)
    end.to raise_error('NFS retry PID changed from 123 to 124')
    expect(machine).not_to have_received(:succeeds).with(/TERM/)
  end

  it 'retains a missing PID file as cleanup failure and still attempts the exit wait' do
    allow(machine).to receive(:succeeds).with('osctl ct exec nfs1 cat /root/soft.pid').and_raise('missing PID file')
    allow(machine).to receive(:wait_until_succeeds)
    allow(harness).to receive(:warn)
    expect do
      harness.nfs_retry_cleanup(false, { 'soft' => probes['soft'] }, [], rules: rules, completed: true)
    end.to raise_error('missing PID file')
    expect(machine).not_to have_received(:succeeds).with(/TERM/)
    expect(machine).to have_received(:wait_until_succeeds).with('osctl ct exec nfs1 test -s /root/soft.exit', timeout: 60)
  end

  it 'unconditionally restores a blackout when a body assertion fails before soft completion' do
    operations = []
    primary = RuntimeError.new('soft completion assertion failed')
    allow(machine).to receive(:push_file)
    allow(machine).to receive(:succeeds) do |command|
      [0, command.include?('--pwrite-syscall') ? '18' : 'test']
    end
    allow(harness).to receive(:nfs_retry_mounts)
    allow(harness).to receive(:nfs_retry_start_probes)
    allow(harness).to receive(:nfs_retry_isolate) { |op, _rules| operations << op }
    allow(harness).to receive(:nfs_retry_assert_soft_failures).and_raise(primary)
    expect { harness.check_nfs_retry_recovery('3', '/unused-program') }.to raise_error(primary)
    expect(operations).to eq(%w[I D])
  end

  it 'checks the same hard PIDs and flush completion plus server-side data' do
    allow(machine).to receive(:wait_until_succeeds)
    commands = []
    allow(machine).to receive(:succeeds) do |command|
      commands << command
      if command.end_with?('.exit')
        [0, "0\n"]
      elsif command.end_with?('.log')
        [0, "ready pid=123\nwriting\nresult operation=fsync errno=0 bytes=65536\n"]
      else
        [0, '']
      end
    end
    harness.nfs_retry_assert_recovered(probes)
    expect(commands.grep(/^cmp /)).to eq([
                                           'cmp /run/nfs-retry-expected /srv/nfs-cancellation/retry-default',
                                           'cmp /run/nfs-retry-expected /srv/nfs-cancellation/retry-hard'
                                         ])
    allow(machine).to receive(:succeeds).with('osctl ct exec nfs1 cat /root/hard.log')
                                        .and_return([0, "ready pid=124\nwriting\nresult operation=fsync errno=0 bytes=65536\n"])
    expect do
      harness.nfs_retry_assert_recovered(probes)
    end.to raise_error(RSpec::Expectations::ExpectationNotMetError)
  end

  [true, false].each do |completed|
    it "restores before reaping/unmounting and preserves body failures (completed=#{completed})" do
      operations = []
      error = RuntimeError.new('restore failed')
      allow(harness).to receive(:nfs_retry_isolate) {
        operations << 'network'
        raise error
      }
      allow(harness).to receive(:warn)
      allow(machine).to receive(:wait_until_succeeds) { |_, **options| operations << (options[:timeout] == 60 ? 'exit' : 'gone') }
      allow(machine).to receive(:succeeds) do |command|
        operations << if command.end_with?('.pid')
                        'pid'
                      elsif command.include?('kill')
                        'stop'
                      else
                        'unmount'
                      end
        [0, '123']
      end
      cleanup = lambda do
        harness.nfs_retry_cleanup(true, { 'soft' => probes['soft'] }, [['', '/mnt/test']], rules: rules, completed: completed)
      end
      if completed
        expect(&cleanup).to raise_error(error)
      else
        expect(&cleanup).not_to raise_error
      end
      expect(operations).to eq(%w[network pid stop exit gone unmount])
    end
  end

  it 'keeps destructive timing and native legacy coverage independent' do
    common = File.read(File.join(REPO_ROOT, 'tests/suite/osctl/nfs-cancellation-common.nix'))
    legacy = File.read(File.join(REPO_ROOT, 'tests/kernel-specific/6.12.113/suite/osctl/nfs-cancellation-legacy.nix'))
    expect(common).to include('nfsRetryOptions = "timeo=300,retrans=2";', 'schedulingCost = 50;')
    expect(legacy).not_to include('nfs-cancellation-common.nix', 'retry_policy.rb')
    expect(legacy).to include('kernelVersion = "6.12.113";', 'builds."1"', 'services.live-patches.enable = false;')
  end
end
