# frozen_string_literal: true

require 'spec_helper'
require 'open3'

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
  let(:probes) do
    %w[default hard soft softerr].to_h do |mode|
      [mode, { base: "/root/#{mode}", file: "retry-#{mode}", pid: 123 }]
    end
  end

  before { harness.machine = machine }

  it 'compiles the syscall probe with strict warnings and reports setup errors separately' do
    Dir.mktmpdir('nfs-retry-probe') do |dir|
      binary = File.join(dir, 'retry-write')
      source = File.join(REPO_ROOT, 'tests/suite/osctl/nfs-cancellation/retry-write.c')
      _, error, status = Open3.capture3(
        ENV.fetch('CC', 'cc'), '-std=gnu11', '-O2', '-Wall', '-Wextra', '-Werror', '-o', binary, source
      )
      expect(status.success?).to be(true), error
      output, _, status = Open3.capture3(binary, '--pwrite-syscall')
      expect(status.success?).to be(true)
      expect(output).to match(/\A\d+\n\z/)
      payload = File.join(dir, 'short-payload')
      File.write(payload, 'too short')
      output, _, status = Open3.capture3(binary, File.join(dir, 'target'), payload, File.join(dir, 'fifo'))
      expect(status.exitstatus).to eq(1)
      expect(output).to eq("result operation=payload-size errno=22\n")
    end
  end

  it 'restores both firewall directions with bounded waits even after partial installation' do
    commands = []
    failure = RuntimeError.new('first deletion failed')
    allow(machine).to receive(:succeeds) do |command, **options|
      commands << command
      expect(options).to eq(timeout: 15)
      raise failure if commands.length == 1

      [0, '']
    end
    expect { harness.nfs_retry_isolate('D') }.to raise_error(failure)
    expect(commands.length).to eq(2)
    expect(commands.first).to include('-s 192.168.1.21 -d 10.0.0.10', '-w 5 -C', '-w 5 -D')
    expect(commands.last).to include('-s 10.0.0.10 -d 192.168.1.21', '-w 5 -C', '-w 5 -D')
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
    allow(machine).to receive(:wait_until_succeeds) { |command, **| commands << command }
    started = {}
    harness.nfs_retry_start_probes('4.2', started)
    harness.nfs_retry_assert_hard_pending(started, 18)
    expect(started.keys).to eq(%w[default hard soft softerr])
    commands.each do |command|
      _, error, status = Open3.capture3('sh', '-n', stdin_data: command)
      expect(status.success?).to be(true), "#{command}: #{error}"
    end
    expect(commands.grep(/nohup/).length).to eq(4)
    expect(commands.grep(/nohup/).first).to include('echo \\$? >')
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
    allow(harness).to receive(:nfs_retry_isolate) { |op| operations << op }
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
      allow(machine).to receive(:wait_until_succeeds) { operations << 'reap' }
      allow(machine).to receive(:succeeds) {
        operations << 'unmount'
        [0, '']
      }
      cleanup = lambda do
        harness.nfs_retry_cleanup(true, { 'soft' => { base: '/root/soft' } }, [['', '/mnt/test']], completed: completed)
      end
      if completed
        expect(&cleanup).to raise_error(error)
      else
        expect(&cleanup).not_to raise_error
      end
      expect(operations).to eq(%w[network reap unmount])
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
