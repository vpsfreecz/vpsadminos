# frozen_string_literal: true

require 'osctld/container/nfs_cancellation'
require 'osctld/container_control/commands/stop'
require 'osctld/container_control/commands/wall'
require 'osctld/container_control/result'

RSpec.describe OsCtld::ContainerControl::Commands::Stop do
  subject(:frontend) do
    Class.new(described_class::Frontend) do
      attr_accessor :exec_result, :fork_result, :exec_calls, :fork_calls, :call_trace, :stop_runner

      def exec_runner(**opts)
        self.exec_calls ||= []
        exec_calls << opts
        exec_result
      end

      def fork_runner(**opts)
        call_trace&.push([:runner, opts])
        self.fork_calls ||= []
        fork_calls << opts
        return fork_result unless stop_runner

        OsCtld::ContainerControl::Result.from_runner(stop_runner.execute(*opts.fetch(:args)))
      end
    end.new(described_class, ct)
  end

  let(:running) { true }
  let(:cancellation) { instance_double(OsCtld::Container::NfsCancellation, capture: nil, abort: 0) }
  let(:run_conf) { Struct.new(:init_pid, :nfs_cancellation).new(123, cancellation) }
  let(:ct) do
    Struct.new(:running, :id, :cgroup_path, :payload_cgroup_path, :get_run_conf, keyword_init: true) do
      def running?
        running
      end
    end.new(
      running:,
      id: 'ct1',
      cgroup_path: '/osctl/pool.tank/ct.ct1',
      payload_cgroup_path: '/osctl/pool.tank/ct.ct1/lxc.payload.ct1',
      get_run_conf: run_conf
    )
  end

  let(:payload) { '/osctl/pool.tank/ct.ct1/lxc.payload.ct1' }

  def wall
    OsCtld::ContainerControl::Commands::Wall
  end

  before do
    cgroup = stub_const('OsCtld::CGroup', Module.new)
    cgroup.define_singleton_method(:thaw_tree) { |_path| nil }
    cgroup.define_singleton_method(:freeze_tree) { |_path| nil }
    cgroup.define_singleton_method(:wait_frozen) { |_path| nil }
    cgroup.define_singleton_method(:rmpath_all) { |_path| nil }
    allow(OsCtld::CGroup).to receive(:thaw_tree)
    allow(OsCtld::CGroup).to receive(:freeze_tree)
    allow(OsCtld::CGroup).to receive(:wait_frozen)
    allow(OsCtld::CGroup).to receive(:rmpath_all)
  end

  it 'rejects invalid stop modes' do
    expect { frontend.execute(:reboot) }.to raise_error(ArgumentError, /invalid stop mode/)
    expect(cancellation).not_to have_received(:abort)
  end

  it 'preserves NFS retries during a successful graceful shutdown' do
    frontend.exec_result = OsCtld::ContainerControl::Result.new(true)

    expect(frontend.execute(:shutdown, timeout: 30)).to be(true)
    expect(cancellation).not_to have_received(:abort)
    expect(OsCtld::CGroup).not_to have_received(:freeze_tree)
  end

  it 'does not abort NFS when shutdown-only mode times out' do
    frontend.exec_result = OsCtld::ContainerControl::Result.new(false, message: 'timeout')

    expect(frontend.execute(:shutdown, timeout: 30, message: 'maintenance')).to equal(frontend.exec_result)
    expect(cancellation).not_to have_received(:abort)
    expect(frontend.fork_calls).to be_nil
  end

  it 'delivers a direct kill notice before the forced-stop barrier' do
    frontend.fork_result = OsCtld::ContainerControl::Result.new(true)
    calls = []
    wall_frontend = wall::Frontend.new(wall, ct)
    allow(wall::Frontend).to receive(:new).with(wall, ct).and_return(wall_frontend)
    allow(wall_frontend).to receive(:exec_runner) do |opts|
      calls << [:wall, opts]
      OsCtld::ContainerControl::Result.new(true)
    end
    allow(Socket).to receive(:gethostname).and_return('test-host')
    allow(cancellation).to receive(:capture) { |pid| calls << [:capture, pid] }
    allow(OsCtld::CGroup).to receive(:thaw_tree) { |path| calls << [:thaw, path] }
    allow(OsCtld::CGroup).to receive(:freeze_tree) { |path| calls << [:freeze, path] }
    allow(cancellation).to receive(:abort) { calls << [:abort] }
    allow(OsCtld::CGroup).to receive(:wait_frozen) { |path| calls << [:wait, path] }
    frontend.call_trace = calls

    expect(frontend.execute(:kill, message: 'maintenance')).to be(true)
    stage, wall_opts = calls.shift
    expect(stage).to eq(:wall)
    expect(wall_opts[:switch_extra_namespaces]).to be(false)
    expect(wall_opts[:args].one?).to be(true)
    expect(wall_opts[:args].first).to match(/\A\n\nMessage from host machine test-host \([^)]+\):\n\nmaintenance\n\n\z/)
    expect(calls).to eq([
                          [:capture, 123], [:thaw, ct.cgroup_path], [:freeze, payload],
                          [:abort], [:wait, payload], [:abort],
                          [:runner, { args: [:kill, {}] }], [:thaw, payload]
                        ])
  end

  %i[kill stop].each do |mode|
    it "stops through LXC after tree cancellation even if the payload cannot freeze (#{mode})" do
      frontend.exec_result = OsCtld::ContainerControl::Result.new(false, message: 'timeout')
      runner = described_class::Runner.allocate
      lxc = instance_double(LXC::Container, stop: true)
      allow(runner).to receive(:lxc_ct).and_return(lxc)
      frontend.stop_runner = runner
      allow(cancellation).to receive(:abort).and_return(:tree)
      allow(OsCtld::CGroup).to receive(:wait_frozen).and_raise('freeze timeout')

      expect(frontend.execute(mode)).to be(true)
      expect(OsCtld::CGroup).to have_received(:freeze_tree).with(payload).ordered
      expect(cancellation).to have_received(:abort).once.ordered
      expect(OsCtld::CGroup).not_to have_received(:wait_frozen)
      expect(lxc).to have_received(:stop).once.ordered
      expect(OsCtld::CGroup).to have_received(:thaw_tree).with(payload).ordered
      expect(OsCtld::CGroup).to have_received(:rmpath_all).with(payload).ordered
    end
  end

  it 'requires a full freeze even after a positive individual cancellation count' do
    allow(cancellation).to receive(:abort).and_return(1)
    allow(OsCtld::CGroup).to receive(:wait_frozen).and_raise('freeze timeout')

    expect { frontend.execute(:kill) }.to raise_error(OsCtld::ForcedStopFailed, 'freeze timeout')
    expect(cancellation).to have_received(:abort).once
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with(payload)
    expect(OsCtld::CGroup).not_to have_received(:rmpath_all)
    expect(frontend.fork_calls).to be_nil
  end

  it 'thaws the container and surfaces a failed cancellation' do
    allow(cancellation).to receive(:abort).and_raise('cancellation failed')

    expect { frontend.execute(:kill) }.to raise_error(OsCtld::ForcedStopFailed, 'cancellation failed')
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with(payload)
    expect(frontend.fork_calls).to be_nil
  end

  it 'keeps only the payload frozen until the forced-stop runner returns' do
    allow(wall).to receive(:run!)
    frontend.fork_result = OsCtld::ContainerControl::Result.new(true)

    expect(frontend.execute(:kill)).to be(true)
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with(payload)
    expect(OsCtld::CGroup).to have_received(:rmpath_all).with(ct.payload_cgroup_path)
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with('/osctl/pool.tank/ct.ct1')
    expect(frontend.fork_calls).to eq([{ args: [:kill, {}] }])
    expect(wall).not_to have_received(:run!)
  end

  it 'continues a direct kill after the optional notice fails' do
    allow(wall).to receive(:run!).with(ct, message: 'maintenance')
                                 .and_raise(OsCtld::ContainerControl::Error, 'wall failed')
    frontend.fork_result = OsCtld::ContainerControl::Result.new(true)

    expect(frontend.execute(:kill, message: 'maintenance')).to be(true)
    expect(frontend.fork_calls).to eq([{ args: [:kill, {}] }])
  end

  it 'runs the forced-stop barrier after Wall cannot open its daemon-side pipe' do
    allow(IO).to receive(:pipe).and_raise(Errno::EMFILE)
    runner = described_class::Runner.allocate
    lxc = instance_double(LXC::Container, stop: true)
    allow(runner).to receive(:lxc_ct).and_return(lxc)
    frontend.stop_runner = runner

    expect(frontend.execute(:kill, message: 'maintenance')).to be(true)
    expect(IO).to have_received(:pipe).once.ordered
    expect(cancellation).to have_received(:capture).with(123).ordered
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with(ct.cgroup_path).ordered
    expect(OsCtld::CGroup).to have_received(:freeze_tree).with(payload).ordered
    expect(OsCtld::CGroup).to have_received(:wait_frozen).with(payload).ordered
    expect(lxc).to have_received(:stop).once.ordered
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with(payload).ordered
    expect(OsCtld::CGroup).to have_received(:rmpath_all).with(ct.payload_cgroup_path).ordered
    expect(cancellation).to have_received(:abort).twice
    expect(frontend.fork_calls).to eq([{ args: [:kill, {}] }])
  end

  context 'when the container is no longer running' do
    let(:running) { false }

    it 'skips an explicit kill notice' do
      allow(wall).to receive(:run!)
      frontend.fork_result = OsCtld::ContainerControl::Result.new(true)

      expect(frontend.execute(:kill, message: 'maintenance')).to be(true)
      expect(frontend.fork_calls).to eq([{ args: [:kill, {}] }])
      expect(wall).not_to have_received(:run!)
    end

    it 'keeps a shutdown notice out of the external runner' do
      frontend.fork_result = OsCtld::ContainerControl::Result.new(true)

      expect(frontend.execute(:shutdown, message: 'maintenance', timeout: 30)).to be(true)
      expect(frontend.fork_calls).to eq([{ args: [:shutdown, { timeout: 30 }] }])
      expect(frontend.exec_calls).to be_nil
    end
  end

  it 'thaws without pruning when native stop fails' do
    runner = described_class::Runner.allocate
    lxc = instance_double(LXC::Container)
    allow(lxc).to receive(:stop).and_raise(LXC::Error, 'stop failed')
    allow(runner).to receive(:lxc_ct).and_return(lxc)
    frontend.stop_runner = runner

    allow(cancellation).to receive(:abort).and_return(:tree)

    expect { frontend.execute(:kill) }.to raise_error(OsCtld::ForcedStopFailed, 'unable to kill container')
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with(payload)
    expect(OsCtld::CGroup).not_to have_received(:rmpath_all)
  end

  it 'still reports a forced stop failure if thawing the payload also fails' do
    allow(cancellation).to receive(:abort).and_return(:tree)
    frontend.fork_result = OsCtld::ContainerControl::Result.new(false, message: 'unable to kill container')
    allow(OsCtld::CGroup).to receive(:thaw_tree).with(payload).and_raise(Errno::EMFILE)

    expect { frontend.execute(:kill) }.to raise_error(OsCtld::ForcedStopFailed) { |error|
      expect(error.cause).to be_a(Errno::EMFILE)
      expect(error.cause.cause.message).to eq('unable to kill container')
    }
    expect(OsCtld::CGroup).not_to have_received(:rmpath_all)
  end

  it 'sends the notice in the graceful runner only when stop falls back to kill' do
    allow(Socket).to receive(:gethostname).and_return('test-host')
    allow(Time).to receive(:now).and_return(Time.utc(2026, 12, 15, 12))
    frontend.exec_result = OsCtld::ContainerControl::Result.new(false, message: 'kill required')
    frontend.fork_result = OsCtld::ContainerControl::Result.new(true)

    expect(frontend.execute(:stop, message: 'maintenance', timeout: 60)).to be(true)
    notice = "\n\nMessage from host machine test-host (2026-12-15 12:00:00 UTC):\n\nmaintenance\n\n"
    expect(frontend.exec_calls).to contain_exactly(
      args: [:stop, { halt_from_inside: true, timeout: 60, message: notice }],
      switch_extra_namespaces: false
    )
    expect(cancellation).to have_received(:abort).twice
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with(payload)
    expect(OsCtld::CGroup).to have_received(:rmpath_all).with(ct.payload_cgroup_path)
    expect(OsCtld::CGroup).to have_received(:thaw_tree).with('/osctl/pool.tank/ct.ct1')
    expect(frontend.fork_calls).to eq([{ args: [:kill, { timeout: 60 }] }])
  end

  it 'wraps wall messages before invoking shutdown paths' do
    allow(Socket).to receive(:gethostname).and_return('test-host')
    frontend.exec_result = OsCtld::ContainerControl::Result.new(true)

    frontend.execute(:shutdown, message: 'maintenance', timeout: 60)

    call = frontend.exec_calls.first

    expect(call[:args].first).to eq(:shutdown)
    expect(call[:args].last[:halt_from_inside]).to be(true)
    expect(call[:args].last[:timeout]).to eq(60)
    expect(call[:args].last[:message]).to include('Message from host machine test-host')
    expect(OsCtld::CGroup).to have_received(:rmpath_all).with(ct.payload_cgroup_path)
  end

  it 'does not prune the payload on a failed shutdown' do
    frontend.exec_result = OsCtld::ContainerControl::Result.new(false, message: 'still running')

    expect(frontend.execute(:shutdown, timeout: 60)).to eq(frontend.exec_result)
    expect(OsCtld::CGroup).not_to have_received(:rmpath_all)
  end

  it 'does not accept a shutdown leaving a populated payload' do
    frontend.exec_result = OsCtld::ContainerControl::Result.new(true)
    allow(OsCtld::CGroup).to receive(:rmpath_all).and_raise(Errno::EBUSY)

    expect { frontend.execute(:shutdown, timeout: 60) }.to raise_error(Errno::EBUSY)
  end
end
