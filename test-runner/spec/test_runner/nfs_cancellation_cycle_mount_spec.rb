# frozen_string_literal: true

require 'spec_helper'
require 'open3'

# Execute the actual Nix-rendered fixture helpers; no guest namespace is simulated.
RSpec.describe 'NFS cancellation cycle mount observation' do # rubocop:disable RSpec/DescribeClass
  let(:fixture_script) do
    source = File.join(REPO_ROOT, 'tests/suite/osctl/nfs-cancellation-common.nix')
    expression = <<~NIX
      (import #{source} {
        name = "osctl-nfs-cancellation"; description = "";
        expectedKernelRelease = "fixture"; expectedKernelRevision = "fixture";
        machine = {};
        pkgs = {
          coreutils = "/unused-coreutils"; kmod = "/unused-kmod";
          pkgsStatic.stdenv.mkDerivation = _: "/unused-program";
          writeScript = _: _: "/unused-script";
          writeShellScript = _: _: "/unused-shell-script";
          ruby = "/unused-ruby"; util-linux = "/unused-util-linux";
          lib.optionalString = condition: value: if condition then value else "";
        };
      }).testScript
    NIX
    output, error, status = Open3.capture3(
      { 'VPSADMINOS_NFS_CANCELLATION_EXAMPLE_FILTER' => '' },
      'nix-instantiate', '--eval', '--strict', '--json', '--expr', expression
    )
    raise error unless status.success?

    JSON.parse(output)
  end

  let(:fixture_class) do
    klass = Class.new do
      include RSpec::Matchers
      attr_accessor :machine

      class << self
        attr_reader :examples, :cleanups

        def before(*) end

        def after(scope, &block)
          (@cleanups ||= []) << block if scope == :context
        end

        def describe(*, &block)
          class_eval(&block)
        end

        def it(message, **, &block)
          (@examples ||= []) << [message, block]
        end
      end
    end
    klass.class_eval(fixture_script, 'nfs-cancellation-common.nix')
    klass
  end

  let(:harness) { fixture_class.new }
  let(:machine) { instance_double(OsVm::Machine) }
  let(:commands) { [] }

  def record
    "10.0.0.10:/srv/nfs-cancellation /mnt/nfs nfs rw,soft,vers=3 0 0\n"
  end

  before do
    harness.machine = machine
    allow(harness).to receive(:puts)
    allow(machine).to receive(:succeeds) do |command, **|
      commands << command
      case command
      when 'osctl ct show -H -o init_pid nfs1' then [0, "123\n"]
      when 'cat /proc/123/mounts', 'osctl ct exec nfs1 cat /proc/mounts' then [0, record]
      else [0, '']
      end
    end
  end

  it 'registers all 66 examples with the actual evaluator without running hooks or guests' do
    evaluator = TestRunner::TestEvaluator.allocate
    evaluator.instance_variable_set(:@config, { 'testScripts' => { 'default' => { 'script' => fixture_script } } })
    groups = nil
    evaluator.define_singleton_method(:run_examples) do
      state = send(:current_script_state)
      raise 'suite setup lost' if state.before.empty?

      groups = state.example_groups
    end
    evaluator.send(:test_script, 'default')
    expect(groups.map(&:message)).to eq(['NFS 3', 'NFS 4.0', 'NFS 4.1', 'NFS 4.2'])
    expect(groups.map { |group| group.examples.length }).to eq([18, 16, 16, 16])
    expect(groups.map { |group| group.instance_variable_get(:@after).fetch(:context).length }).to eq([1, 1, 1, 1])
    messages = groups.flat_map { |group| group.examples.map(&:full_message) }
    expect(messages.grep(/25 forced stop/).length).to eq(4)
    expect(messages.grep(/post-publication RPC auth setup|first NLM lock/).length).to eq(2)
  end

  it 'retains the original reader for non-cycle callers without a PID lookup' do
    harness.mount_nfs('nfs1', '3')

    expect(commands.last).to eq('osctl ct exec nfs1 cat /proc/mounts')
    expect(commands.grep(%r{init_pid|cat /proc/123})).to be_empty
  end

  it 'reads a freshly looked-up init PID after the unchanged mount command' do
    expect(harness.mount_nfs('nfs1', '3', cycle: 1)).to eq(123)
    expect(commands).to eq([
                             'osctl ct exec nfs1 mount -t nfs -o vers=3,proto=tcp,timeo=300,retrans=2 10.0.0.10:/srv/nfs-cancellation /mnt/nfs',
                             'osctl ct show -H -o init_pid nfs1',
                             'cat /proc/123/mounts'
                           ])
  end

  it 'compares all selected fields with the old reader on the first cycle' do
    harness.mount_nfs('nfs1', '3', cycle: 0)

    expect(commands.last(2)).to eq(['cat /proc/123/mounts', 'osctl ct exec nfs1 cat /proc/mounts'])
    expect(harness).to have_received(:puts).with('NFS cycle mount reader guard matched protocol=3 init_pid=123')
  end

  %w[4.0 4.1 4.2].each do |version|
    it "accepts the protocol-appropriate nfs4 type for #{version}" do
      allow(machine).to receive(:succeeds).with('cat /proc/123/mounts').and_return([0, record.sub(' nfs ', ' nfs4 ')])

      expect(harness.mount_nfs('nfs1', version, cycle: 1)).to eq(123)
    end
  end

  ['', '0', '-1', '12x', '1; echo bad'].each do |pid|
    it "rejects invalid init PID #{pid.inspect} without reading a proc table" do
      allow(machine).to receive(:succeeds).with('osctl ct show -H -o init_pid nfs1').and_return([0, pid])

      expect do
        harness.mount_nfs('nfs1', '3', cycle: 1)
      end.to raise_error(RuntimeError, /NFS 3 nfs1 cycle 1: invalid init PID/)
      expect(commands.grep(/cat .*mounts/)).to be_empty
    end
  end

  ['cat /proc/123/mounts', 'osctl ct exec nfs1 cat /proc/mounts'].each do |command|
    it "propagates a failed #{command} read without fallback" do
      failure = RuntimeError.new("read failed: #{command}")
      allow(machine).to receive(:succeeds).with(command).and_raise(failure)

      expect { harness.mount_nfs('nfs1', '3', cycle: 0) }.to raise_error(failure)
      expect(harness).not_to have_received(:puts)
    end
  end

  {
    'missing path' => '',
    'different root path' => '10.0.0.10:/srv/nfs-cancellation /root/mnt/nfs nfs rw,soft 0 0',
    'duplicate path' => :duplicate,
    'malformed record' => '10.0.0.10:/srv/nfs-cancellation /mnt/nfs nfs',
    'wrong export' => '10.0.0.10:/wrong /mnt/nfs nfs rw,soft 0 0',
    'wrong filesystem' => '10.0.0.10:/srv/nfs-cancellation /mnt/nfs nfs4 rw,soft 0 0'
  }.each do |name, table|
    it "fails closed on #{name}" do
      allow(machine).to receive(:succeeds).with('cat /proc/123/mounts').and_return(
        [0, table == :duplicate ? record * 2 : table]
      )

      expect { harness.mount_nfs('nfs1', '3', cycle: 1) }.to raise_error(RuntimeError, /NFS 3 nfs1 cycle 1 init PID 123/)
    end
  end

  ['rw,hard', 'rw,soft,hard', 'rw,soft,softerr'].each do |options|
    it "retains the policy rejection for #{options}" do
      allow(machine).to receive(:succeeds).with('cat /proc/123/mounts').and_return(
        [0, record.sub('rw,soft,vers=3', options)]
      )

      expect do
        harness.mount_nfs('nfs1', '3', cycle: 1)
      end.to raise_error(RSpec::Expectations::ExpectationNotMetError)
    end
  end

  ['rw,soft,vers=3 1 0', 'rw,soft,vers=3 0 1', 'ro,soft,vers=3 0 0'].each do |fields|
    it "rejects an old-reader field mismatch #{fields}" do
      allow(machine).to receive(:succeeds).with('osctl ct exec nfs1 cat /proc/mounts').and_return(
        [0, record.sub('rw,soft,vers=3 0 0', fields)]
      )

      expect do
        harness.mount_nfs('nfs1', '3', cycle: 0)
      end.to raise_error(RSpec::Expectations::ExpectationNotMetError, /mount readers disagree/)
    end
  end

  it 'uses fresh PIDs and exactly four old-reader guards across the actual 100 cycles' do
    pid = 100
    allow(machine).to receive(:fails).and_return([1, ''])
    allow(machine).to receive(:succeeds) do |command, **|
      commands << command
      case command
      when 'osctl ct show -H -o init_pid nfs1' then [0, (pid += 1).to_s]
      when %r{cat /proc/\d+/mounts}, 'osctl ct exec nfs1 cat /proc/mounts'
        version = commands.reverse.find { |cmd| cmd.include?(' mount -t nfs ') }[/vers=([^,]+)/, 1]
        [0, version == '3' ? record : record.sub(' nfs ', ' nfs4 ')]
      when 'osctl ct show -H -o state nfs1' then [0, 'stopped']
      else [0, '']
      end
    end
    allow(harness).to receive_messages(isolate_client: nil, start_writer: nil, stop_nfs_client: nil)
    allow(harness).to receive(:sleep)
    allow(harness).to receive(:nfs_namespace_control) { |init_pid| "control-#{init_pid}" }
    cycles = fixture_class.examples.select { |message, _| message.start_with?('survives 25 forced') }
    expect(cycles.length).to eq(4)
    cycles.map(&:last).each { |block| harness.instance_exec(&block) }

    expect(commands.count('osctl ct show -H -o init_pid nfs1')).to eq(100)
    expect(commands.count('osctl ct exec nfs1 cat /proc/mounts')).to eq(4)
    expect(commands.grep(%r{\Acat /proc/\d+/mounts\z}).uniq.length).to eq(100)
    expect(commands.grep(/control-\d+/).map { |cmd| cmd[/control-(\d+)/, 1].to_i }).to eq((101..200).to_a)
    expect(harness).to have_received(:sleep).with(5).exactly(100).times
    expect(harness).to have_received(:puts).exactly(4).times
  end

  it 'retains protocol cleanup when the cycle mount observation fails' do
    failure = RuntimeError.new('init process disappeared')
    allow(machine).to receive(:succeeds).with('cat /proc/123/mounts').and_raise(failure)
    allow(machine).to receive(:succeeds).with('osctl ct show -H -o state nfs1').and_return([0, 'running'])
    allow(machine).to receive(:succeeds).with('osctl ct show -H -o state nfs2').and_return([0, 'running'])
    allow(machine).to receive(:all_succeed)

    expect { harness.mount_nfs('nfs1', '3', cycle: 1) }.to raise_error(failure)
    harness.instance_exec(&fixture_class.cleanups.first)

    %w[nfs1 nfs2].each do |ct|
      expect(machine).to have_received(:succeeds).with(
        "osctl ct exec #{ct} sh -c 'if mountpoint -q /mnt/nfs; then umount /mnt/nfs; fi'"
      )
    end
    expect(machine).to have_received(:all_succeed).with(
      'echo 0 > /sys/kernel/tracing/instances/nfs_cancellation_transport/tracing_on',
      'echo 0 > /sys/kernel/tracing/instances/nfs_cancellation_transport/events/enable',
      'rmdir /sys/kernel/tracing/instances/nfs_cancellation_transport'
    )
  end
end
