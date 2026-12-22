# frozen_string_literal: true

require 'open3'
require 'spec_helper'
require_relative '../../../tests/runner/extensions/vpsadminos_logs'

RSpec.describe VpsadminosFailureLogs do
  let(:machine) do
    instance_spy(OsVm::Machine, name: 'machine', running?: true, can_execute?: true)
  end
  let(:script_result) { instance_double(TestRunner::TestScriptResult, unexpected_result?: true) }

  before do
    allow(machine).to receive(:shells).and_return(OsVm::ShellCollection.new(machine, {}))
    load File.join(REPO_ROOT, 'tests/runner/extensions/vpsadminos_logs.rb')
  end

  def collect_failure(directory)
    TestRunner::Hook.call(
      :after_test_script_run,
      kwargs: { script_result:, machines: { machine: }, state_dir: directory }
    )
  end

  def run_stack_selector(rows)
    selector = described_class.diagnostics_script[/^ps -eLo pid=,tid=,stat=,comm= \|.*?^  done$/m]
    raise 'missing actual kernel stack selector' unless selector

    # Execute only the real selector with synthetic ps rows. The run stub
    # records its arguments; it never reads host proc files or runs a VM.
    stubs = <<~SH
      ps() { cat <<'TASKS'
      #{rows.join("\n")}
      TASKS
      }
      run() { printf '%s\\n' "$*"; }
    SH
    stdout, stderr, status = Open3.capture3('sh', '-c', stubs + selector)
    expect(status).to be_success, stderr
    stdout.lines
  end

  def transfer_context
    filename = File.join(REPO_ROOT, 'tests/suite/osctl/ct-send-recv.nix')
    source = File.read(filename)
    script = source[/commonScript = ''\n(.*?)^    def self.ensure_cluster_ready/m, 1]
    raise 'missing actual transfer diagnostic helper' unless script

    clone_script = source[/^          def self.collect_authorization_diagnostics\n.*?(?=^          def self.reset_authorization_state)/m]
    raise 'missing actual authorization diagnostic helpers' unless clone_script

    guest = machine
    context = Object.new
    context.define_singleton_method(:machines) { { machine: guest } }
    context.define_singleton_method(:node1) { guest }
    context.instance_eval(script, filename)
    context.instance_eval(clone_script, filename)
    context
  end

  it 'preserves the healthy authorization clone path without collecting diagnostics' do
    allow(machine).to receive(:succeeds).with('send clone').and_return('sent')
    context = transfer_context
    allow(context).to receive(:collect_authorization_diagnostics)

    expect(context.send_clone_with_diagnostics('send clone')).to eq('sent')
    expect(machine).not_to have_received(:execute)
    expect(context).not_to have_received(:collect_authorization_diagnostics)
  end

  it 'keeps first-transfer and authorization diagnostics without replacing the clone failure' do
    error = RuntimeError.new('clone stalled')
    allow(machine).to receive(:succeeds).with('send clone').and_raise(error)
    allow(machine).to receive(:execute).and_return([0, 'snapshot'])
    context = transfer_context
    allow(context).to receive(:collect_authorization_diagnostics).and_raise('snapshot failed')

    expect { context.send_clone_with_diagnostics('send clone') }.to raise_error(error)
    expect(machine).to have_received(:execute).exactly(4).times
    expect(context).to have_received(:collect_authorization_diagnostics).once
  end

  it 'does not collect transfer diagnostics on the healthy path or change its options' do
    allow(machine).to receive(:succeeds).with('send sync', timeout: 900).and_return('sent')

    expect(transfer_context.send_succeeds(machine, 'send sync', timeout: 900)).to eq('sent')
    expect(machine).not_to have_received(:execute)
  end

  it 'captures all guest pipe owners on the reserved channel before preserving the transfer error' do
    error = RuntimeError.new('transfer stalled')
    allow(machine).to receive(:succeeds).with('send sync', timeout: 900).and_raise(error)
    allow(machine).to receive(:shells)
      .and_return(OsVm::ShellCollection.new(machine, diagnostics: instance_double(OsVm::Shell)))
    commands = []
    allow(machine).to receive(:execute) do |command, **options|
      expect(options).to eq(timeout: 15, shell: :diagnostics)
      commands << command
      [0, 'snapshot']
    end

    expect { transfer_context.send_succeeds(machine, 'send sync', timeout: 900) }.to raise_error(error)
    expect(commands.length).to eq(4)
    expect(commands.join).to include('/proc/\\[0-9\\]\\*/fd')
    expect(commands.join).not_to include('pgrep')
    commands.each do |command|
      expect(command).to start_with('timeout -k 1 12 sh -c ')
      _stdout, stderr, status = Open3.capture3('sh', '-n', stdin_data: command)
      expect(status).to be_success, stderr
    end
  end

  it 'reports incomplete transfer snapshots without replacing the original error' do
    error = RuntimeError.new('transfer stalled')
    allow(machine).to receive(:succeeds).and_raise(error)
    allow(machine).to receive(:execute).and_return([124, 'partial snapshot'])

    expect do
      expect { transfer_context.send_succeeds(machine, 'send sync') }.to raise_error(error)
    end.to output(/Transfer diagnostic incomplete: status=124/).to_stderr
    expect(machine).to have_received(:execute).exactly(4).times
  end

  it 'uses the ordinary transfer channel when no reserved shell is available' do
    error = RuntimeError.new('transfer stalled')
    allow(machine).to receive(:succeeds).and_raise(error)
    allow(machine).to receive(:execute).and_return([0, 'snapshot'])

    expect { transfer_context.send_succeeds(machine, 'send sync') }.to raise_error(error)
    expect(machine).to have_received(:execute)
      .with(a_string_starting_with('timeout -k 1 12 sh -c '), timeout: 15, shell: nil).exactly(4).times
  end

  it 'does not collect transfer diagnostics from a stopped guest' do
    error = RuntimeError.new('transfer stalled')
    allow(machine).to receive(:succeeds).and_raise(error)
    allow(machine).to receive(:running?).and_return(false)

    expect { transfer_context.send_succeeds(machine, 'send sync') }.to raise_error(error)
    expect(machine).not_to have_received(:execute)
  end

  it 'captures guest diagnostics through the existing failure hook' do
    allow(machine).to receive(:execute)
      .with(described_class.diagnostics_script, timeout: 300, shell: nil)
      .and_return([0, "guest snapshot\n"])

    with_tmpdir do |directory|
      collect_failure(directory)
      expect(machine).to have_received(:execute).with(described_class.diagnostics_script, timeout: 300, shell: nil)
      expect(File.read(File.join(directory, 'machine-failure-diagnostics.log')))
        .to include("machine: machine\nstatus: 0", 'guest snapshot')
    end
  end

  it 'uses the reserved diagnostics channel when the machine provides it' do
    allow(machine).to receive(:shells)
      .and_return(OsVm::ShellCollection.new(machine, diagnostics: instance_double(OsVm::Shell)))
    allow(machine).to receive(:execute)
      .with(described_class.diagnostics_script, timeout: 300, shell: :diagnostics)
      .and_return([0, "reserved snapshot\n"])

    with_tmpdir do |directory|
      collect_failure(directory)
      expect(machine).to have_received(:execute)
        .with(described_class.diagnostics_script, timeout: 300, shell: :diagnostics)
      expect(File.read(File.join(directory, 'machine-failure-diagnostics.log')))
        .to include("machine: machine\nstatus: 0", 'reserved snapshot')
    end
  end

  it 'does not run diagnostics for an expected result' do
    allow(script_result).to receive(:unexpected_result?).and_return(false)

    with_tmpdir do |directory|
      collect_failure(directory)
      expect(machine).not_to have_received(:execute)
      expect(Dir.children(directory)).to be_empty
    end
  end

  it 'does not run diagnostics without an available guest shell' do
    allow(machine).to receive(:can_execute?).and_return(false)

    with_tmpdir do |directory|
      collect_failure(directory)
      expect(machine).not_to have_received(:execute)
      expect(Dir.children(directory)).to be_empty
    end
  end

  it 'records collection errors without masking the test failure' do
    allow(machine).to receive(:execute).and_raise(RuntimeError, 'shell unavailable')

    with_tmpdir do |directory|
      expect { collect_failure(directory) }.not_to raise_error
      expect(File.read(File.join(directory, 'machine-failure-diagnostics.log')))
        .to include('diagnostic collection failed: RuntimeError: shell unavailable')
    end
  end

  it 'bounds kernel stack reads and includes guest pressure and thread waits' do
    expect(described_class.diagnostics_script).to include(
      "show_glob '/proc/pressure/*'",
      'ps -eLo pid,tid,stat,wchan:32,comm',
      'head -n 32',
      'timeout 2 cat',
      '/proc/$pid/task/$tid/stack'
    )
  end

  it 'captures running module loaders before other blocked threads within the cap' do
    rows = (1..33).map { |pid| "#{pid} #{pid} D blocked" }
    rows.push('25951 25951 R insmod', '26000 26000 R modprobe', '999 999 R user')

    output = run_stack_selector(rows)
    expect(output.length).to eq(32)
    expect(output.first).to include('/proc/25951/task/25951/stack')
    expect(output[1]).to include('/proc/26000/task/26000/stack')
    expect(output.join).to include('/proc/30/task/30/stack')
    expect(output.join).not_to include('/proc/31/task/31/stack', '/proc/999/')
  end

  it 'does not duplicate a blocked module loader or capture unrelated running tasks' do
    output = run_stack_selector(['1 1 D blocked', '25951 25951 D insmod', '999 999 R user'])

    expect(output.length).to eq(2)
    expect(output.first).to include('/proc/25951/task/25951/stack')
    expect(output.last).to include('/proc/1/task/1/stack')
    expect(output.join).not_to include('/proc/999/')
  end

  it 'generates valid shell syntax without executing diagnostics on the host' do
    _stdout, stderr, status = Open3.capture3('sh', '-n', stdin_data: described_class.diagnostics_script)

    expect(status).to be_success, stderr
  end

  it 'bounds kernel-stack collection to blocked and ZFS sync tasks' do
    script = described_class.diagnostics_script

    expect(script).to include('ps -eo pid=,stat=,comm=')
    expect(script).to include('$2 ~ /^D/ || $3 == "dp_sync_taskq"')
    expect(script).to include('head -n 16')
    expect(script).to include('timeout 2 cat "/proc/$pid/stack" 2>&1')
  end

  it 'captures bounded host route and link state before teardown' do
    script = described_class.diagnostics_script

    expect(script).to include('timeout 10 ip -o link show')
    expect(script).to include('timeout 10 ip -4 addr show')
    expect(script).to include('timeout 10 ip -4 rule show')
    expect(script).to include('timeout 10 ip -4 route show table all')
    expect(script.index('timeout 10 ip -o link show')).to be < script.index('run dmesg -T')
  end

  it 'captures bounded public daemon-thread stacks before container queries' do
    script = described_class.diagnostics_script

    expect(script).to include("section 'osctld Ruby thread backtraces'")
    expect(script).to include('timeout 10 osctl debug threads ls 2>&1')
    expect(script).to include("printf 'osctl debug threads ls status=%s\\n' \"$?\"")
    expect(script.index('timeout 10 osctl debug threads ls')).to be < script.index('timeout 10 osctl ct ls')
  end

  it 'retains collected output in the normal failure artifact' do
    output = "===== /proc/123/stack (D zfs) =====\n[<0>] zio_wait\n"
    output += "===== osctld Ruby thread backtraces =====\nfrontend.rb:321:in `readline'\n"
    output += "osctl debug threads ls status=0\n"

    allow(machine).to receive(:execute).and_return([0, output])

    Dir.mktmpdir do |dir|
      path = File.join(dir, 'machine-failure-diagnostics.log')
      described_class.collect(machine, path)
      expect(File.read(path)).to include('status: 0', output)
    end

    expect(machine).to have_received(:execute).with(
      include('timeout 2 cat "/proc/$pid/stack"', 'timeout 10 osctl debug threads ls'),
      timeout: 300,
      shell: nil
    )
  end

  it 'bounds read-only guest network and root-aware resolver snapshots' do
    script = described_class.diagnostics_script

    expect(script).to include('timeout 10 osctl ct ls -H -o pool,id,state,init_pid')
    expect(script).to include('$3 == "running" && $4 ~ /^[1-9][0-9]*$/')
    expect(script).to include('timeout 5 nsenter -t "$pid" -n -- sh -c')
    expect(script).to include('ip -4 addr show; ip -6 addr show')
    expect(script).to include('ip -4 route show table all; ip -6 route show table all')
    expect(script).to include('timeout 2 nsenter -t "$pid" -m -r -- /bin/sh -c')
    expect(script).to include('PATH=/run/current-system/sw/bin:/usr/sbin:/usr/bin:/sbin:/bin')
    expect(script).not_to include('osctl ct exec')
  end

  it 'uses supported container listing columns and retains the PID query status' do
    script = described_class.diagnostics_script

    expect(script).to include('timeout 10 osctl ct ls -H -o pool,id,state,init_pid 2>/dev/null || true')
    expect(script).to include("printf 'guest PID listing status=%s\\n' \"$?\" >&2")
    expect(script).not_to include('init-pid', 'log-file')
  end

  it 'retains guest resolver configuration and DHCP client/package identity without changing them' do
    script = described_class.diagnostics_script

    expect(script).to include('guest resolver/network/package identity (init $pid)')
    expect(script).to include('/etc/os-release /etc/resolv.conf /etc/nsswitch.conf')
    expect(script).to include('/etc/network/interfaces /etc/network/interfaces.d/*')
    expect(script).to include('for client in dhcpcd dhclient udhcpc; do command -v "$client"; done')
    expect(script).to include('if command -v dpkg-query >/dev/null 2>&1; then')
    expect(script).to include('dpkg-query -s ifupdown dhcpcd-base isc-dhcp-client udhcpc systemd-resolved')
    expect(script).to include("printf 'guest resolver/network/package snapshot status=%s\\n' \"$?\"")
    expect(script).not_to include('apt-get', 'ifup eth', 'dhclient eth', 'dhcpcd eth')
  end

  it 'retains bounded recent networking journals without filtering by a possibly lost boot ID' do
    script = described_class.diagnostics_script

    expect(script).to include('guest networking journal (init $pid)')
    expect(script).to include('timeout -k 1 5 nsenter -t "$pid" -m -r -- /bin/sh -c')
    expect(script).to include('if command -v journalctl >/dev/null 2>&1; then')
    expect(script).to include('journalctl --no-pager -n 80 -o short-iso-precise')
    expect(script).to include('-u networking.service -u systemd-networkd.service')
    expect(script).to include('-u NetworkManager.service -u "dhcpcd*" -u "ifup*"')
    expect(script).to include("printf 'guest networking journal snapshot status=%s\\n' \"$?\"")
    expect(script).not_to include('journalctl -b', 'systemctl restart', 'systemctl reset-failed')
  end

  describe 'bounded in-flight livepatch diagnostics' do
    let(:identity) { { 'moduleName' => 'lp_selected', 'module' => '/nix/store/exact/module.ko' } }
    let(:member) { { 'identity' => identity, 'release' => '6.12.48.1' } }

    def mutation_context(row_id: 'selected-row')
      path = File.join(REPO_ROOT, 'tests/suite/kernel/livepatch-set.nix')
      source = File.read(path)
      methods = source[/# MUTATION_GENERIC_DIAGNOSTICS_BEGIN\n(.*?)# MUTATION_GENERIC_DIAGNOSTICS_END/m, 1]
      raise 'missing actual mutation methods' unless methods

      klass = Class.new do
        attr_accessor :clock, :on_wait, :guest
        attr_reader :messages

        def initialize
          @clock = 0.0
          @mutation_observations = 0
          @messages = []
        end

        def monotonic_seconds
          clock
        end

        def machine
          guest
        end

        def puts(message)
          @messages << message
        end
      end
      klass.const_set(:ROW, { 'rowId' => row_id })
      klass.class_eval(methods, path)
      klass.class_eval do
        def mutation_diagnostic_wait(condition, mutex, seconds)
          on_wait.call(condition, mutex, seconds)
        end
      end
      context = klass.new
      context.guest = machine
      context
    end

    it 'preopens only the named channel with15s and stops before mutation if allocation fails' do
      context = mutation_context
      allow(machine).to receive(:succeeds).with('true', timeout: 15, shell: :diagnostics).and_raise('allocated shell unavailable')
      expect { context.prepare_mutation_diagnostics }.to raise_error('allocated shell unavailable')
      expect(machine).to have_received(:succeeds).with('true', timeout: 15, shell: :diagnostics).once
      source = File.read(File.join(REPO_ROOT, 'tests/suite/kernel/livepatch-set.nix'))
      expect(source).to include('shells = [ "diagnostics" ];')
      body = source[source.index('                validate_capture')..]
      expect(body.index('prepare_mutation_diagnostics')).to be > body.index('platform = admit_platform')
      expect(body.index('prepare_mutation_diagnostics')).to be < body.index("case ROW.fetch('role')")
    end

    it 'keeps fast commands on their calling thread and joins the cancelled observer without a snapshot' do
      context = mutation_context
      ready = Queue.new
      context.on_wait = lambda { |condition, mutex, _seconds|
        ready << true
        condition.wait(mutex)
      }
      thread = Thread.current
      allow(machine).to receive(:succeeds).with('insmod exact', timeout: 180) do
        ready.pop
        expect(Thread.current).to equal(thread)
        [0, 'primary result']
      end
      allow(described_class).to receive(:livepatch_snapshot)
      expect(context.mutation_succeeds(member, 'insmod', 'insmod exact')).to eq([0, 'primary result'])
      expect(described_class).not_to have_received(:livepatch_snapshot)
      expect(context.messages).to be_empty
    end

    it 'takes one snapshot per still-pending operation and caps the row at21, without changing primary argv/timeout' do
      context = mutation_context
      ready = Queue.new
      context.on_wait = lambda do |_condition, _mutex, seconds|
        expect(seconds).to eq(30)
        context.clock += 30
        ready << Thread.current
      end
      allow(described_class).to receive(:livepatch_snapshot) do |_guest, exact, operation, **options|
        expect(exact).to eq(identity)
        expect(operation).to match(/\A(insmod|disable|rmmod)\z/)
        expect(options[:deadline]).to eq(context.clock + 15)
        expect(options[:python]).to eq('${pkgs.python3}/bin/python3')
        { status: 0, output: 'snapshot' }
      end
      allow(machine).to receive(:succeeds).with('exact mutation', timeout: 180) do
        ready.pop.join
        [0, 'primary']
      end
      22.times do |index|
        context.mutation_succeeds(member, %w[insmod disable rmmod][index % 3], 'exact mutation')
      end
      expect(described_class).to have_received(:livepatch_snapshot).exactly(21).times
      expect(context.instance_variable_get(:@mutation_observations)).to eq(21)
      expect(context.messages.last).to include('observation cap exhausted')
    end

    [35, 40].each do |late|
      it "records a missed observation when scheduled at#{late}s without a guest diagnostic call" do
        context = mutation_context
        ready = Queue.new
        context.on_wait = lambda { |_condition, _mutex, _seconds|
          context.clock = late
          ready << Thread.current
        }
        allow(machine).to receive(:succeeds) {
          ready.pop.join
          [0, 'primary']
        }
        allow(described_class).to receive(:livepatch_snapshot)
        context.mutation_succeeds(member, 'disable', 'exact disable')
        expect(described_class).not_to have_received(:livepatch_snapshot)
        expect(context.messages.join).to include('late/missed')
      end
    end

    it 'preserves the original unrecoverable exception/backtrace when the independent snapshot fails' do
      context = mutation_context
      ready = Queue.new
      primary = OsVm::UnrecoverableTimeoutError.new('primary mutation')
      primary.set_backtrace(['original mutation:60'])
      context.on_wait = ->(_condition, _mutex, _seconds) { context.clock = 30 }
      allow(described_class).to receive(:livepatch_snapshot) {
        ready << true
        raise 'secondary diagnostic timeout'
      }
      allow(machine).to receive(:succeeds).with('exact insmod', timeout: 180) {
        ready.pop
        raise primary
      }
      expect { context.mutation_succeeds(member, 'insmod', 'exact insmod') }.to raise_error do |error|
        expect(error).to equal(primary)
        expect(error.backtrace).to eq(['original mutation:60'])
      end
      expect(context.messages.join).to include('secondary diagnostic timeout')
      record = JSON.parse(context.messages.fetch(0).split(': ', 2).last)
      expect(record.fetch('completedDuringCollection')).to be_nil
      expect(machine).not_to have_received(:execute)
    end

    it 'does not reconnect or reuse an unrecoverable diagnostic channel on a later mutation' do
      context = mutation_context
      ready = Queue.new
      context.on_wait = lambda { |_condition, _mutex, _seconds|
        context.clock += 30
        ready << Thread.current
      }
      allow(described_class).to receive(:livepatch_snapshot).and_raise(OsVm::UnrecoverableTimeoutError, 'diagnostic channel lost')
      allow(machine).to receive(:succeeds).with('exact mutation', timeout: 180) {
        ready.pop.join
        [0, 'primary']
      }
      2.times { expect(context.mutation_succeeds(member, 'disable', 'exact mutation')).to eq([0, 'primary']) }
      expect(described_class).to have_received(:livepatch_snapshot).once
      expect(context.messages.last).to include('diagnostics channel is unrecoverable; observation skipped')
      expect(machine).not_to have_received(:execute)
    end

    it 'records a completion during collection and joins before returning to the next mutation' do
      context = mutation_context
      collecting = Queue.new
      completed = Queue.new
      context.on_wait = ->(_condition, _mutex, _seconds) { context.clock = 30 }
      allow(described_class).to receive(:livepatch_snapshot) do
        collecting << true
        completed.pop
        context.clock = 32
        { status: 124, output: 'partial' }
      end
      condition = ConditionVariable.new
      allow(ConditionVariable).to receive(:new).and_return(condition)
      allow(condition).to(receive(:broadcast).and_wrap_original do |original|
        completed << true
        original.call
      end)
      allow(machine).to receive(:succeeds) {
        collecting.pop
        context.clock = 31
        [0, 'primary']
      }
      expect(context.mutation_succeeds(member, 'rmmod', 'exact rmmod')).to eq([0, 'primary'])
      record = JSON.parse(context.messages.fetch(0).split(': ', 2).last)
      expect(record.fetch('completedDuringCollection')).to be(true)
      expect(record.fetch('mutationCompleted')).to eq(31)
      expect(record.fetch('ended')).to eq(32)
    end

    it 'consumes the NMI option once for only the exact pending Intel48 insmod' do
      [
        ['6.12.48.1--set-vendor-busy-transition--intel', 'insmod', [true, false]],
        ['6.12.48.1--set-vendor-busy-transition--amd', 'insmod', [false, false]],
        ['6.12.48.1--set-vendor-busy-transition--intel', 'disable', [false, false]]
      ].each do |row_id, operation, expected|
        context = mutation_context(row_id: row_id)
        ready = Queue.new
        options = []
        context.on_wait = lambda { |_condition, _mutex, _seconds|
          context.clock += 30
        }
        allow(described_class).to receive(:livepatch_snapshot) do |*_, **kwargs|
          options << kwargs.fetch(:nmi_backtrace)
          expect(context.instance_variable_get(:@mutation_nmi_attempted)).to be(true) if kwargs.fetch(:nmi_backtrace)
          ready << true
          { status: 0, output: 'NMI skipped or partial' }
        end
        allow(machine).to receive(:succeeds).with('exact mutation', timeout: 180) {
          ready.pop
          [0, 'primary']
        }
        2.times { context.mutation_succeeds(member, operation, 'exact mutation') }
        expect(options).to eq(expected)
      end
    end

    it 'uses only the preopened channel, inner8s+1s and host15s/absolute45s; caps raw output' do
      allow(machine).to receive_messages(
        shells: OsVm::ShellCollection.new(machine, diagnostics: instance_double(OsVm::Shell)),
        execute: [124, 'x' * ((256 * 1024) + 3)]
      )
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(30)
      result = described_class.livepatch_snapshot(machine, identity, 'insmod', python: '/pinned/python3', deadline: 45)
      expect(result).to include(status: 124, partial: true, truncated: true)
      expect(result.fetch(:output).bytesize).to eq(256 * 1024)
      expect(machine).to have_received(:execute).with(a_string_starting_with('timeout -k 1 8 /pinned/python3 - lp_selected'),
                                                      timeout: 15, deadline: 45, shell: :diagnostics)
    end

    it 'never falls back to the primary shell or starts a late snapshot' do
      expect do
        described_class.livepatch_snapshot(machine, identity, 'disable', python: '/pinned/python3', deadline: 45)
      end.to raise_error(/reserved diagnostics shell/)
      allow(machine).to receive(:shells).and_return(OsVm::ShellCollection.new(machine, diagnostics: instance_double(OsVm::Shell)))
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(35)
      expect(described_class.livepatch_snapshot(machine, identity, 'disable', python: '/pinned/python3', deadline: 45))
        .to include(status: 'late/missed', partial: true)
      expect(machine).not_to have_received(:execute)
    end
  end

  it 'executes the actual bounded snapshot against fake guest proc/workload data only' do
    program = <<~'PYTHON'
      import errno
      import io
      import json
      import os
      import re
      import signal
      import stat
      import subprocess
      import sys
      import time
      from types import SimpleNamespace
      from unittest.mock import patch

      source = sys.stdin.read()
      dimensions = ('cpu', 'scheduler', 'forkExec', 'cgroupMigration', 'loopbackNetwork', 'filesystemIntegrity')
      module_path = '/nix/store/exact/module.ko'

      def proc_stat(pid, start=100, state='S', pgid=None):
          fields = [state, '1', str(pgid or pid)] + ['0'] * 16 + [str(start)]
          return ('%s (task) %s\n' % (pid, ' '.join(fields))).encode()

      def fixture(*, reused=False, missing=False, exited=False, duplicates=False, symlink=False, many=False, alarm=False, arm_failure=False, nmi=False, nmi_case="eligible"):
          ns = {}
          records = {name: dict(pid=100 + i, pgid=100 + i, startTime=100) for i, name in enumerate(dimensions)}
          if duplicates:
              records[dimensions[1]] = records[dimensions[0]].copy()
          files = {
              '/run/livepatch-generic-workload/owner.json': b'{"schemaVersion":1,"token":"diagnostic-fixture"}',
              '/run/livepatch-generic-workload/pids.json': json.dumps(records).encode(),
          }
          for name, entry in records.items():
              pid = entry['pid']
              files['/run/livepatch-generic-workload/counters/' + name] = b'7\n'
              files['/run/livepatch-generic-workload/error.' + name] = b''
              files['/proc/%s/stat' % pid] = proc_stat(pid)
              files['/proc/%s/cmdline' % pid] = b'/exact/python\0/exact/workload\0worker\0' + name.encode() + b'\0'
          rows = ['900 900 1 900 R - insmod', '901 901 1 901 R - insmod']
          if nmi and nmi_case != 'ambiguous':
              rows = rows[:1] if nmi_case != 'missing' else []
          if nmi_case == 'scan-budget':
              rows += ['%s %s 1 %s S wait sh' % (pid, pid, pid) for pid in range(2000, 2250)]
              for pid in range(2000, 2250):
                  files['/proc/%s/cmdline' % pid] = b'/unrelated\0'
          if nmi_case == 'malformed-table':
              rows.append('malformed task row')
          if nmi_case in ('candidate-read-error', 'candidate-cap', 'candidate-unterminated'):
              rows.append('901 901 1 901 R - insmod')
          rows += ['%s %s 1 %s S wait worker' % (pid, pid, pid) for pid in range(100, 106)]
          rows += ['%s %s 1 %s D wait blocked' % (pid, pid, pid) for pid in range(1000, 1010)]
          if many:
              rows = ['%s %s 1 %s S wait sh' % (pid, pid, pid) for pid in range(2000, 2250)] + rows
          for pid in (900, 901):
              files['/proc/%s/stat' % pid] = proc_stat(pid, state='R')
              files['/proc/%s/task/%s/stack' % (pid, pid)] = b''
              files['/proc/%s/cmdline' % pid] = b'/bin/insmod\0' + module_path.encode() + b'\0'
          for pid in range(1000, 1010):
              files['/proc/%s/stat' % pid] = proc_stat(pid)
              files['/proc/%s/cmdline' % pid] = b'/irrelevant\0'
          if nmi_case == 'candidate-cap':
              files['/proc/901/cmdline'] = b'x' * 2048
          if nmi_case == 'candidate-unterminated':
              files['/proc/901/cmdline'] = b'/unrelated'
          if missing:
              files.pop('/proc/105/stat')
          if exited:
              files['/proc/105/stat'] = proc_stat(105, state='Z')
          files['/sys/devices/system/cpu/online'] = b'0-7\n' if nmi_case != 'many-cpus' else b'0-8\n'
          if nmi_case == 'nonempty-stack':
              files['/proc/900/task/900/stack'] = b'not empty'
          if nmi_case == 'truncated-stack':
              files['/proc/900/task/900/stack'] = b'x' * 3072
          if nmi_case in ('sleeping', 'loader-exited'):
              files['/proc/900/stat'] = proc_stat(900, state='S' if nmi_case == 'sleeping' else 'Z')
          if nmi_case == 'missing-stat':
              files.pop('/proc/900/stat')
          if nmi_case == 'invalid-cpus':
              files['/sys/devices/system/cpu/online'] = b'not-a-set\n'
          descriptors = {}
          writes = []
          closed = []
          events = []
          opened = []
          read_sizes = []
          stat_calls = {}
          timers = []
          handlers = []
          output = io.BytesIO()
          def fake_open(path, flags, dir_fd=None):
              path = str(path)
              if dir_fd is not None:
                  path = descriptors[dir_fd] + '/' + path
              assert flags & os.O_NOFOLLOW, (path, flags)
              if flags & os.O_WRONLY:
                  assert nmi and path == '/proc/sysrq-trigger' and flags & os.O_CLOEXEC
                  assert timers[-1] == 0, timers
                  if nmi_case == 'open-error':
                      raise PermissionError('synthetic SysRq open refusal')
                  events.append('open-sysrq')
              elif path == '/proc/sysrq-trigger':
                  raise AssertionError('unexpected proc read')
              if symlink and path.endswith('/pids.json'):
                  raise OSError(errno.ELOOP, 'no-follow refused')
              if path.startswith('/run/') and flags & os.O_DIRECTORY:
                  pass
              elif path not in files and path != '/proc/sysrq-trigger' and not (path.startswith('/proc/') and '/task/' in path):
                  raise FileNotFoundError(path)
              fd = 10 + len(opened)
              opened.append(path)
              descriptors[fd] = path
              return fd
          def fake_read(fd, limit):
              path = descriptors[fd]
              read_sizes.append((path, limit))
              if alarm and path.endswith('/stack'):
                  raise ns['TaskTimeout']('synthetic group alarm')
              if nmi_case == 'candidate-read-error' and path == '/proc/901/cmdline':
                  raise PermissionError('synthetic candidate read refusal')
              if nmi and path == '/proc/900/task/900/stack' and nmi_case == 'failed-stack':
                  raise PermissionError('synthetic stack read refusal')
              if path.endswith('/stat'):
                  stat_calls[path] = stat_calls.get(path, 0) + 1
                  if nmi and path == '/proc/900/stat' and nmi_case in ('reused', 'recheck-race') and stat_calls[path] >= (2 if nmi_case == 'reused' else 3):
                      return proc_stat(900, start=101, state='R')[:limit]
                  if nmi and path == '/proc/900/stat' and nmi_case == 'completed' and stat_calls[path] >= 4:
                      return proc_stat(900, state='Z')[:limit]
                  if reused and path == '/proc/100/stat' and stat_calls[path] == 2:
                      return proc_stat(100, start=101)[:limit]
              return files.get(path, b'x' * 10000)[:limit]
          def fake_write(fd, value):
              assert descriptors[fd] == '/proc/sysrq-trigger' and value == b'l'
              assert not writes
              writes.append(value)
              events.append('write-sysrq')
              if nmi_case == 'write-error':
                  raise OSError('synthetic NMI write failure')
              return 0 if nmi_case == 'short-write' else 1
          def fake_close(fd):
              closed.append(fd)
          def fake_run(argv, **kwargs):
              assert argv[:2] == ['sh', '-c']
              command = argv[2]
              if command.startswith('ps -eLo '):
                  assert command.endswith('| head -c 32768')
                  value = ('\n'.join(rows) + '\n').encode()[:32768]
                  if nmi_case == 'table-cap':
                      value = (b'900 900 1 900 R - insmod\n' + b'777 777 1 777 S wait worker\n' * 2000)[:32768]
                  if nmi_case == 'unterminated-table':
                      value = value.rstrip(b'\n')
              else:
                  events.append('dmesg')
                  assert command == 'dmesg 2>&1 | tail -c 65536'
                  value = b'dmesg fixture\n' + b'd' * (65536 - 14)
              return SimpleNamespace(returncode=1 if command.startswith('ps -eLo ') and nmi_case == 'partial-table' else 0, stdout=value)
          clock_calls = []
          def fake_monotonic():
              clock_calls.append(True)
              return 8 if nmi_case == 'late' and len(clock_calls) > 1 else 0
          def fake_signal(signum, handler):
              assert signum == signal.SIGALRM
              handlers.append(handler)
              return 'original-handler'
          def fake_timer(kind, value):
              assert kind == signal.ITIMER_REAL
              timers.append(value)
              if arm_failure and value == 1:
                  raise ns['TaskTimeout']('synthetic alarm during arm')
          with patch.object(sys, 'argv', ['snapshot', 'lp_selected', module_path, 'insmod'] + (['nmi'] if nmi else [])), \
               patch.object(sys, 'stdout', SimpleNamespace(buffer=output)), \
               patch.object(os, 'open', fake_open), patch.object(os, 'close', fake_close), patch.object(os, 'write', fake_write), \
               patch.object(os, 'read', fake_read), patch.object(os, 'fstat', lambda fd: SimpleNamespace(st_mode=stat.S_IFREG)), \
               patch.object(subprocess, 'run', fake_run), patch.object(signal, 'signal', fake_signal), \
               patch.object(signal, 'setitimer', fake_timer), patch.object(time, 'monotonic', fake_monotonic):
              exec(compile(source, '<actual-guest-snapshot>', 'exec'), ns)
          result = output.getvalue()
          assert len(result) <= 256 * 1024, len(result)
          assert ns['reads'] <= 128 and len(ns['seen']) <= 8
          assert all(size <= 4096 for _, size in read_sizes)
          assert timers == [value for _ in ns['seen'] for value in (1, 0)], timers
          assert all(handlers[i] == 'original-handler' for i in range(1, len(handlers), 2))
          assert all(fd in closed for fd in descriptors)
          if nmi:
              assert events.count('dmesg') == 1
              if writes:
                  assert events.index('write-sysrq') < events.index('dmesg')
              assert result.index(b'dmesg tail:') < result.index(b'owner.json:')
              ns['fixture_writes'] = writes
          else:
              assert writes == [] and '/proc/sysrq-trigger' not in opened
          assert '/proc/self/environ' not in opened
          assert all(path.startswith(('/sys/kernel/livepatch/lp_selected/', '/sys/module/lp_selected/',
                                      '/proc/', '/sys/devices/system/cpu/online', '/run/livepatch-generic-workload')) for path in opened)
          text = result.decode('utf-8', 'replace')
          groups = re.split(r'(?m)^task group: ', text)[1:]
          for group in groups:
              body = group.split('end task group: ')[0]
              assert len(body.encode()) <= 8192
          return text, ns, opened

      text, ns, opened = fixture(reused=True)
      assert "'count': 2, 'ambiguous': True" in text
      assert text.index("'pid': 900") < text.index("'pid': 100")
      assert 'raced/reused' in text and 'taskGroups=8/8' in text
      assert '/proc/1000/stat' not in opened
      text, ns, opened = fixture(missing=True, duplicates=True)
      assert 'missing/exited/malformed' in text and 'duplicate task group' in text
      assert 'ambiguous duplicate recorded PID' in text
      text, ns, opened = fixture(exited=True)
      assert "'state': 'exited'" in text
      text, ns, opened = fixture(symlink=True)
      assert 'no-follow refused' in text and 'ambiguous/malformed' in text
      text, ns, opened = fixture(many=True)
      assert ns['reads'] <= 128
      assert 'cmdline-read budget exhausted' in text
      text, ns, opened = fixture(alarm=True)
      assert 'task group partial: synthetic group alarm' in text
      assert 'partial=True' in text
      text, ns, opened = fixture(arm_failure=True)
      assert 'task group partial: synthetic alarm during arm' in text
      assert ns['matches_mutation']([b'/bin/rmmod', b'other']) is False
      assert ns['matches_mutation']([b'/bin/insmod', b'other']) is False
      assert ns['matches_mutation']([b'/bin/insmod', module_path.encode()]) is True
      assert ns['matches_mutation']([b'/bin/kmod', b'modinfo', module_path.encode()]) is False
      ns['operation'] = 'rmmod'
      assert ns['matches_mutation']([b'/bin/rmmod', b'lp_selected']) is True
      assert ns['matches_mutation']([b'/bin/kmod', b'rmmod', b'lp_selected']) is True
      ns['operation'] = 'disable'
      assert ns['matches_mutation']([b'/bin/sh', b'-c', b'echo 0 > /sys/kernel/livepatch/lp_selected/enabled']) is True
      assert ns['matches_mutation']([b'/bin/sh', b'-c', b'echo 0 > /other']) is False
      for case in ('eligible', 'open-error', 'write-error', 'short-write', 'completed'):
          text, ns, opened = fixture(nmi=True, nmi_case=case)
          assert ns['fixture_writes'] == ([] if case == 'open-error' else [b'l'])
          assert 'NMI backtrace request:' in text and 'completeCpuDump' in text or case in ('open-error', 'write-error')
          assert 'partial=True' in text and 'coalesced, missing or truncated frames possible' in text
      for case in ('ambiguous', 'missing', 'sleeping', 'nonempty-stack', 'failed-stack', 'truncated-stack', 'reused', 'recheck-race', 'many-cpus', 'invalid-cpus', 'late', 'loader-exited', 'missing-stat'):
          text, ns, opened = fixture(nmi=True, nmi_case=case)
          assert ns['fixture_writes'] == [] and '/proc/sysrq-trigger' not in opened, case
          assert 'NMI backtrace skipped:' in text, case
      for case in ('scan-budget', 'table-cap', 'partial-table', 'malformed-table', 'unterminated-table',
                   'candidate-read-error', 'candidate-cap', 'candidate-unterminated'):
          text, ns, opened = fixture(nmi=True, nmi_case=case)
          assert ns['fixture_writes'] == [] and '/proc/sysrq-trigger' not in opened, case
          assert len(ns['mutation_tasks']) == 1 and not ns['candidate_scan_complete'], case
          assert 'NMI backtrace skipped: candidate scan incomplete' in text, case
          if case == 'scan-budget':
              assert 'cmdline-read budget exhausted' in text
      print('incomplete candidate scan skip matrix passed (8 cases)')
      print('actual mutation snapshot fake-guest identity/cap/no-follow/timer matrix passed')
    PYTHON
    stdout, stderr, status = Open3.capture3('python3', '-c', program, stdin_data: described_class.livepatch_snapshot_python)
    expect(status).to be_success, stderr
    expect(stdout).to include('fake-guest identity/cap/no-follow/timer matrix passed')
  end
end
