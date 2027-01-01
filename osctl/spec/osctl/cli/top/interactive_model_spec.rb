# frozen_string_literal: true

require 'spec_helper'
require 'stringio'

RSpec.describe OsCtl::Cli::Top::InteractiveModel do
  let(:model) { described_class.new(enable_netif: false, enable_zfs: false) }
  let(:state) { { phase: 0, time: 100_000_000_000, ticks: 123, namespace: [1, 201], ended: false } }
  let(:ct) { { pool: 'tank', id: '101', init_pid: 201, group_path: 'ct101', state: 'running', dataset: 'tank/ct101' } }
  let(:snapshot) { { pools: [{ name: 'tank', dataset: 'tank', state: 'active' }], inventory: [ct], netifs: [], subsystems: {} } }

  def advance
    state[:phase] += 1
    state[:time] += 1_000_000_000
  end

  def row(id = '101')
    model.data[:containers].find { |v| v[:id] == id }
  end

  def join_snapshot(value = snapshot, &block)
    model.reconcile(value, &block || -> { true })
  end

  before do
    recovery = instance_double(OsCtl::Cli::Top::Recovery, subscribe: nil, start: nil, stop: nil)
    allow(OsCtl::Cli::Top::Recovery).to receive(:new).and_return(recovery)
    allow(OsCtl::Client).to receive(:new).and_raise('interactive sampling opened a daemon connection')
    allow(OsCtl::Lib::CGroup).to receive(:v1?).and_return(false)
    allow(OsCtl::Cli::Top::RunIdentity).to receive(:new) do |**args|
      raise 'missing namespace capture' unless args[:capture_namespaces]
      raise Errno::ENOENT if state[:ended]
      raise OsCtl::Cli::Top::RunIdentity::Invalid if state[:invalid]

      if (namespace = args[:pid_namespace]) && state[:namespace] != [namespace.stat.dev, namespace.stat.ino]
        raise OsCtl::Cli::Top::RunIdentity::Invalid
      end

      double(ticks: state[:ticks], pid_namespace_identity: state[:namespace], load_namespace: state.fetch(:cgroup_namespace, '201'))
    end
    stub_backticks(model, 'nproc' => "4\n")
    allow(model).to receive(:monotonic_ns) { state[:time] }
    allow(model).to receive(:counter_clock) { state[:time] }
    allow(File).to receive(:open).and_call_original
    allow(File).to receive(:open).with('/proc/stat') do |&block|
      n = state[:phase] * 100
      block.call(StringIO.new("cpu #{1000 + n} 0 #{2000 + n} #{5000 + n} 0 0 0 0 0 0\n"))
    end
    allow(OsCtl::Lib::MemInfo).to receive(:new).and_return(double(total: 4000, used: 2000, free: 2000, buffers: 0, cached: 0,
                                                                  swap_total: 0, swap_used: 0, swap_free: 0))
    allow(OsCtl::Lib::LoadAvg).to receive(:new).and_return(double(to_a: [20.0, 10.0, 5.0], total: 150))
    allow(OsCtl::Lib::LoadAvgReader).to receive(:read_namespaces) do |namespaces|
      namespaces.to_h { |_ns, container| [container.ident, double(averages: [3.0, 2.0, 1.0])] }
    end
    allow(OsCtl::Lib::CGroup::PathReader).to receive(:new) do |_, path|
      reader = instance_double(OsCtl::Lib::CGroup::PathReader)
      allow(reader).to receive(:read_stats) do |fields, _precise|
        n = state[:phase]
        { cpu_us: 1000 + (n * 100_000), cpu_user_hz: 100 + (n * 10), cpu_system_hz: 100 + (n * 5),
          memory: path.empty? ? 1000 : 100 + n, nproc: 3, cpu_limit: 200, memory_limit: 2000 }.slice(*(fields + %i[cpu_user_hz cpu_system_hz]))
      end
      reader
    end
    model.setup
  end

  after { model.stop }

  it 'hands off the first validated frame and keeps fresh local rates, counts and residuals offline' do
    expect(model.containers).to be_empty
    expect(join_snapshot).to be(true)
    expect(row).to include(run_verified: true, memory: 100, unconfirmed: false)
    expect(model.connection_status[:state]).to eq('live')
    model.connection_lost('retry', retry_at: 20)
    before = model.data[:sequence]
    expect(model.connection_status[:retry_at]).to eq(20)
    expect(model.data[:sequence]).to eq(before)
    advance
    model.measure
    expect(row).to include(memory: 101, unconfirmed: true, tx: nil, rx: nil, zfsio: nil)
    expect(row[:cpu_usage]).to be > 0
    advance
    model.measure
    expect(row[:cpu_usage]).to be > 0
    expect(row[:cpu_us]).to be > 0
    expect(model.data).to include(inventory_complete: false, state_counts: { 'running' => 1 }, state_counts_approximate: true)
    expect(row('[host]')).to include(memory: (2000 * 1024) - 102, approximate: true)
    expect(model.data[:node_totals][:memory]).to eq(2000 * 1024)
    expect(model.current_run?(row)).to be(true)
  end

  it 'does not bless a reused PID or a changed namespace from the cached catalog' do
    join_snapshot
    model.connection_lost
    state[:ticks] += 1
    advance
    model.measure
    expect(row).to be_nil
    expect(model.containers.map(&:id)).to eq(['101'])
    join_snapshot
    expect(row[:init_start_time_ticks]).to eq(state[:ticks])
    model.connection_lost
    state[:namespace] = [1, 999]
    advance
    model.measure
    expect(row).to be_nil
  end

  it 'keeps missing/importing pools on every sweep, while independently reconciling active pools' do
    join_snapshot
    model.connection_lost
    pending = { pools: [{ name: 'later', dataset: 'later', state: 'importing' }], inventory: [], netifs: [] }
    join_snapshot(pending)
    expect(row[:memory]).to eq(100)
    expect(model.connection_status[:pending]).to eq(2)
    2.times do
      advance
      model.measure
      expect(row).not_to be_nil
    end
    next_ct = ct.merge(pool: 'newpool', id: '102')
    value = { pools: [{ name: 'newpool', dataset: 'newpool', state: 'active' }], inventory: [next_ct], netifs: [] }
    join_snapshot(value)
    expect(model.data[:containers].map { |v| v[:id] }).to include('101', '102')
    expect(row('102')[:unconfirmed]).to be(false)
    join_snapshot
    expect(row[:unconfirmed]).to be(false)
    expect(model.connection_status[:pending]).to eq(1) # newpool now unresolved
  end

  it 'allows local inspection of a proven run absent from an active pool and prunes an ended absence' do
    join_snapshot
    empty = snapshot.merge(inventory: [])
    join_snapshot(empty)
    expect(row[:unconfirmed]).to be(true)
    expect(model.current_run?(row)).to be(true)
    state[:ended] = true
    advance
    model.measure
    expect(model.reconciliation_needed?).to be(true)
    expect(join_snapshot(empty) { false }).to be(false)
    expect(model.reconciliation_needed?).to be(true)
    join_snapshot(empty)
    expect(row).to be_nil
    expect(model.containers).to be_empty
    expect(model.connection_status[:unconfirmed]).to eq(0)
    expect(model.reconciliation_needed?).to be(false)
  end

  it 'rechecks the trusted namespace tuple before allowing an action on a live row' do
    join_snapshot
    displayed = row
    expect(model.current_run?(displayed)).to be(true)
    state[:namespace] = [1, 999]
    expect(model.current_run?(displayed)).to be(false)
  end

  it 'keeps the displayed proof immutable across copied and paused frames' do
    join_snapshot
    displayed = row
    proof = displayed.fetch(:inspection_run)
    expect(row.fetch(:inspection_run)).to equal(proof)
    expect(proof).to be_frozen
    expect(proof.pool).to be_frozen
    expect(proof.group_path).to be_frozen
    expect(proof.proof).to be_frozen
    expect(proof.proof[1]).to be_frozen
    expect(proof.proof[2]).to be_frozen
    expect { proof.proof[1][1] = 999 }.to raise_error(FrozenError)
    expect(model.current_run?(displayed.except(:inspection_run))).to be(false)
    expect(model.current_run?(displayed.merge(group_path: 'other'))).to be(false)
    expect(model.current_run?(displayed.merge(run_verified: false))).to be(false)
    model.connection_lost
    advance
    model.measure
    expect(model.current_run?(displayed)).to be(true)
  end

  %i[ticks namespace cgroup_namespace].each do |field|
    it "refuses a stale paused proof after replacement of #{field}, even if the latest run is verified" do
      join_snapshot
      displayed = row
      model.connection_lost
      state[field] = { ticks: 124, namespace: [1, 999], cgroup_namespace: '999' }.fetch(field)
      join_snapshot
      expect(row[:run_verified]).to be(true)
      expect(model.current_run?(row)).to be(true)
      expect(model.current_run?(displayed)).to be(false)
    end
  end

  it 'refuses a changed init PID or group, unknown/latest missing run, ended init and mismatched pinned namespace' do
    join_snapshot
    displayed = row
    namespace = double(stat: double(dev: 1, ino: 999))
    expect(model.current_run?(displayed, pid_namespace: namespace)).to be(false)
    [ct.merge(init_pid: 202), ct.merge(group_path: 'new-group'), ct.merge(state: 'stopped')].each do |attrs|
      join_snapshot(snapshot.merge(inventory: [attrs]))
      expect(model.current_run?(displayed)).to be(false)
    end
    join_snapshot
    state[:ended] = true
    expect(model.current_run?(displayed)).to be(false)
    advance
    model.measure
    expect(model.current_run?(displayed)).to be(false)
  end

  it 'refuses a paused row when the latest proof is unreadable, even if a fresh action read would succeed' do
    join_snapshot
    displayed = row
    state[:invalid] = true
    advance
    model.measure
    expect(row[:run_verified]).not_to be(true)
    state[:invalid] = false
    expect(model.current_run?(displayed)).to be(false)
  end

  %i[lifecycle replacement invalidation].each do |race|
    it "rejects #{race} during pinned local proof acquisition without holding the model lock" do
      join_snapshot
      displayed = row
      allow(model).to receive(:read_run).and_wrap_original do |original, attrs, **options|
        value = original.call(attrs, **options)
        if options[:installed]
          expect(model.instance_variable_get(:@mutex)).not_to be_owned
          case race
          when :lifecycle
            model.sync { model.changed!(:lifecycle, 'tank:101') }
            advance
            model.measure # Clears dirty flags; the lifecycle revision must still fence the action.
          when :replacement
            state[:namespace] = [1, 999]
            join_snapshot
          when :invalidation
            model.sync { model.changed!(:lifecycle) }
          end
        end
        value
      end
      expect(model.current_run?(displayed)).to be(false)
    end
  end

  %w[top htop].product(%i[live offline pending]).each do |tool, status|
    it "opens host #{tool} in the same pinned container run while #{status}" do
      join_snapshot
      displayed = row
      model.connection_lost if status == :offline
      join_snapshot(snapshot.merge(pools: [], inventory: [])) if status == :pending
      namespace = File.open(File::NULL)
      allow(namespace).to receive(:stat).and_return(double(dev: 1, ino: 201))
      allow(File).to receive(:open).with('/proc/201/ns/pid', 'r').and_return(namespace)
      sys = instance_double(OsCtl::Lib::Sys, fork_in_pid_namespace_supported?: true, unshare_ns: nil, mount_proc: nil)
      allow(OsCtl::Lib::Sys).to receive(:new).and_return(sys)
      allow(Process).to receive(:fork).and_yield.and_return(101)
      allow(sys).to receive(:fork_in_pid_namespace).with(namespace).and_yield.and_return(202)
      allow(Process).to receive(:wait2).with(202).and_return([202, double(exitstatus: 0)])
      allow(Curses).to receive(:close_screen)
      screen = OsCtl::Cli::Top::Tui::Main.allocate
      screen.instance_variable_set(:@model_thread, model)
      allow(screen).to receive(:exit).with(0)
      expect(Process).to receive(:exec).with(tool)
      expect(screen.send(:open_container_program, displayed) { [tool] }).to eq(101)
      expect(namespace).to be_closed
    end
  end

  it 'allows an unchanged run retained as unconfirmed during pinned proof acquisition' do
    join_snapshot
    displayed = row
    namespace = double('pinned PID namespace', stat: double(dev: state[:namespace][0], ino: state[:namespace][1]))
    expect(model.current_run?(displayed, pid_namespace: namespace)).to be(true)
    handoff = false
    allow(model).to receive(:read_run).and_wrap_original do |original, attrs, **options|
      proof = original.call(attrs, **options)
      if options[:pid_namespace].equal?(namespace) && !handoff
        handoff = true
        expect(proof.first).to have_attributes(ticks: displayed[:init_start_time_ticks], pid_namespace_identity: state[:namespace])
        expect(join_snapshot(snapshot.merge(inventory: []))).to be(true)
        expect(row).to include(run_verified: true, unconfirmed: true)
        expect(model.connection_status[:state]).to eq('live')
      end
      proof
    end

    expect(model.current_run?(displayed, pid_namespace: namespace)).to be(true)
    expect(handoff).to be(true)
  end

  it 'does not let concurrent actions use a candidate sampling proof context' do
    join_snapshot
    displayed = row
    join_snapshot do
      state[:namespace] = [1, 999]
      expect(Thread.new { model.current_run?(displayed) }.value).to be(false)
      false
    end
  end

  it 'discards a second disconnect between first-frame validation and handoff' do
    join_snapshot
    model.connection_lost
    sequence = model.data[:sequence]
    expect(join_snapshot(snapshot.merge(inventory: [])) do
      model.connection_lost
      true
    end).to be(false)
    expect(model.connection_status[:state]).to eq('retry')
    expect(model.containers.map(&:id)).to eq(['101'])
    expect(model.data[:sequence]).to eq(sequence)
    expect(model.current_run?(row)).to be(true)
  end

  it 'does not publish a candidate rejected by channel/snapshot validation' do
    join_snapshot
    sequence = model.data[:sequence]
    expect(join_snapshot(snapshot.merge(inventory: [ct.merge(id: '202')])) { false }).to be(false)
    expect(model.containers.map(&:id)).to eq(['101'])
    expect(model.data[:sequence]).to eq(sequence)
  end

  it 'stages iostat only for changed pool sources and retires it only on accepted handoff' do
    original = instance_double(OsCtl::Lib::Zfs::IOStat, stop: nil)
    replacement = instance_double(OsCtl::Lib::Zfs::IOStat, stop: nil, start: nil)
    model.instance_variable_set(:@iostat, original)
    model.instance_variable_set(:@collector_sources, [%w[tank tank]])
    allow(OsCtl::Lib::Zfs::IOStat).to receive(:new).and_return(replacement)
    join_snapshot
    model.connection_lost
    advance
    join_snapshot
    expect(OsCtl::Lib::Zfs::IOStat).not_to have_received(:new)
    changed = snapshot.merge(pools: snapshot[:pools].map { |pool| pool.merge(dataset: 'tank/replaced') })
    expect(join_snapshot(changed) { false }).to be(false)
    expect(replacement).to have_received(:start).once
    expect(replacement).to have_received(:stop).once
    expect(original).not_to have_received(:stop)
    join_snapshot(changed)
    expect(replacement).to have_received(:start).twice
    expect(original).to have_received(:stop).once
  end

  it 'preserves CPU histories on unchanged reconnect but breaks changed runs and reset counters' do
    join_snapshot
    advance
    join_snapshot
    expect(row[:cpu_usage]).to be > 0
    model.connection_lost
    advance
    join_snapshot
    expect(row[:cpu_usage]).to be > 0
    advance
    join_snapshot
    expect(row[:cpu_usage]).to be > 0
    state[:ticks] += 1
    advance
    join_snapshot
    expect(row[:cpu_usage]).to be_nil
    state[:phase] = -1
    state[:time] += 1_000_000_000
    model.measure
    expect(row[:cpu_usage]).to be_nil
  end

  it 'distinguishes no known roster from an authoritative empty roster' do
    expect(model.data).to include(inventory_complete: false, state_counts: nil)
    expect(row('[host]')[:memory]).to be_nil
    join_snapshot(snapshot.merge(inventory: []))
    expect(model.data).to include(inventory_complete: true, state_counts: {})
    expect(row('[host]')[:memory]).to eq(2000 * 1024)
  end

  it 'counts an unverifiable retained run as unknown, never stopped or running' do
    join_snapshot
    model.connection_lost
    state[:ended] = true
    advance
    model.measure
    expect(model.data[:state_counts]).to eq('unknown' => 1)
    expect(row).to be_nil
    expect(row('[host]')[:memory]).to be_nil
  end

  it 'rejects incomplete or mid-sweep namespace proofs without blessing a candidate' do
    join_snapshot
    allow(OsCtl::Cli::Top::RunIdentity).to receive(:new).and_return(
      double(ticks: 123, pid_namespace_identity: [1, 201], load_namespace: nil)
    )
    advance
    join_snapshot
    expect(row[:run_verified]).to be(false)
    expect(model.current_run?(row)).to be(false)
    n = 0
    allow(OsCtl::Cli::Top::RunIdentity).to receive(:new) do
      n += 1
      double(ticks: 123, pid_namespace_identity: [1, n], load_namespace: '201')
    end
    advance
    join_snapshot
    expect(row[:run_verified]).to be(false)
    expect(row[:cpu_usage]).to be_nil
    expect(row('[host]')[:memory]).to be_nil
  end

  context 'with two independently changing local sources' do
    let(:model) { described_class.new(enable_iostat: false) }
    let(:second_ct) { ct.merge(id: '102', init_pid: 202, group_path: 'ct102', dataset: 'tank/ct102') }
    let(:snapshot) do
      { pools: [{ name: 'tank', dataset: 'tank', state: 'active' }], inventory: [ct, second_ct], subsystems: {},
        netifs: [ct, second_ct].map { |v| { pool: v[:pool], ctid: v[:id], name: 'eth0', veth: "veth#{v[:id]}" } } }
    end

    def objsets(pools)
      tree = OsCtl::Lib::Zfs::ObjsetStats::Tree.new
      pools.each do |pool|
        pool_tree = OsCtl::Lib::Zfs::ObjsetStats::PoolTree.new(pool)
        entries = [[pool, 1000], ["#{pool}/ct101", 10], ["#{pool}/ct102", 20]]
        entries << ["#{pool}/ct101/child", 5] if state[:child_dataset]
        entries.each do |name, step|
          next if state[:missing_dataset] == name

          objset = OsCtl::Lib::Zfs::ObjsetStats::Objset.new
          objset.dataset_name = name
          objset.source_id = [name, state.fetch(:objset_generation, {}).fetch(name, 1)]
          value = 10_000 + (state[:phase] * step)
          objset.write_ios = objset.read_ios = value
          objset.write_bytes = objset.read_bytes = value * 10
          pool_tree << objset
        end
        pool_tree.build
        tree << pool_tree
      end
      tree
    end

    before do
      allow(OsCtl::Cli::Top::RunIdentity).to receive(:new) do |**args|
        pid = args[:pid]
        raise Errno::ENOENT if state[:ended_pid] == pid

        double(ticks: state.fetch(:run_ticks, {}).fetch(pid, 123), pid_namespace_identity: [1, pid], load_namespace: pid.to_s)
      end
      netif = double(reset: nil, list_netifs: ['eth0'])
      allow(netif).to receive(:verified_stats) do |name|
        next [nil, nil] if state[:missing_netif] == name

        step = name == 'eth0' ? 1000 : 10
        value = 10_000 + (state[:phase] * state.fetch(:net_step, step))
        identity = [name, state.fetch(:net_generation, {}).fetch(name, 1)]
        [identity, { tx: { bytes: value, packets: value }, rx: { bytes: value * 2, packets: value * 2 } }]
      end
      allow(OsCtl::Lib::NetifStats).to receive(:new).and_return(netif)
      model.instance_variable_get(:@host).instance_variable_set(:@netif_stats, netif)
      allow(OsCtl::Lib::Zfs::ObjsetStats).to receive(:read_pools) { |pools| objsets(pools) }
      allow(OsCtl::Cli::Top::ArcStats).to receive(:new) do
        raise IOError if state[:arc_missing]

        n = state[:phase]
        double(c_max: 1000, c: 500, size: 400 + n, hits: n * 100, misses: n * 10, hit_rate: 90.0,
               l2_size: 0, l2_asize: 0, l2_hits: 0, l2_misses: 0, l2_hit_rate: 0.0)
      end
    end

    it 'keeps per-source rates and cumulative origins through loss, retries, pending pools and rejoin' do
      join_snapshot
      origin = state[:time]
      advance
      model.measure
      baseline = row
      expect(baseline).to include(tx: { bytes: 20, packets: 20 }, rx: { bytes: 10, packets: 10 })
      expect(baseline[:zfsio][:bytes][:w]).to eq(100)
      model.mode = :cumulative
      installed = model.data
      model.connection_lost
      expect(model.data.except(:containers, :complete, :inventory_complete, :invalid_reason, :state_counts_approximate)).to eq(
        installed.except(:containers, :complete, :inventory_complete, :invalid_reason, :state_counts_approximate)
      )
      expect(row[:column_windows]).to eq(baseline[:column_windows])
      2.times do
        model.connection_lost('retry', retry_at: 20)
        advance
        model.measure
        expect(row[:cpu_us]).to eq(state[:phase] * 100_000)
        expect(row[:tx][:bytes]).to eq(state[:phase] * 20)
        expect(row[:zfsio][:bytes][:w]).to eq(state[:phase] * 100)
        expect(row[:column_windows].values.uniq).to eq([origin])
        expect(row('[host]')[:tx]).not_to be_nil
        expect(model.data[:zfs][:arcstats][:arc][:size]).to eq(400 + state[:phase])
      end
      advance
      join_snapshot(snapshot.merge(pools: [], inventory: [], netifs: []))
      expect(model.connection_status[:pending]).to eq(1)
      2.times do
        advance
        model.measure
        expect(row[:tx][:bytes]).to eq(state[:phase] * 20)
        expect(row[:zfsio][:bytes][:w]).to eq(state[:phase] * 100)
      end
      advance
      join_snapshot
      expect(row[:column_windows].values.uniq).to eq([origin])
      expect(row[:unconfirmed]).to be(false)
      expect(model.data[:state_counts]).to eq('running' => 2)
      expect(model.data[:state_counts_approximate]).to be_nil
      expect(model.connection_status).to include(state: 'live', pending: 0, unconfirmed: 0)
      advance
      model.measure
      expect(model.current_run?(row)).to be(true)
      expect(row[:tx][:bytes]).to eq(state[:phase] * 20)
    end

    it 'withholds a reused veth or objset until trusted refresh without resetting other fields or runs' do
      join_snapshot
      advance
      model.measure
      model.connection_lost
      state[:net_generation] = { 'veth101' => 2 }
      state[:objset_generation] = { 'tank/ct101' => 2 }
      3.times do
        advance
        model.measure
        expect(row).to include(tx: nil, rx: nil, zfsio: nil)
        expect(row[:cpu_us]).to be > 0
        expect(row('102')[:tx][:bytes]).to eq(20)
        expect(row('102')[:zfsio][:bytes][:w]).to eq(200)
        expect(row('[host]')[:tx]).to be_nil
        expect(row('[host]')[:memory]).not_to be_nil
      end
      advance
      join_snapshot
      expect(row[:tx]).to be_nil
      advance
      model.measure
      expect(row[:tx][:bytes]).to eq(20)
      expect(row[:zfsio][:bytes][:w]).to eq(100)
    end

    it 'requires two compatible endpoints after a read gap or reset, affecting only dependent fields' do
      join_snapshot
      advance
      model.measure
      model.connection_lost
      state[:missing_netif] = 'veth101'
      state[:missing_dataset] = 'tank/ct101'
      advance
      model.measure
      expect(row).to include(tx: nil, zfsio: nil)
      expect(row[:cpu_us]).to be > 0
      expect(model.data[:node_totals][:memory]).not_to be_nil
      state.delete(:missing_netif)
      state.delete(:missing_dataset)
      advance
      model.measure
      expect(row).to include(tx: nil, zfsio: nil)
      advance
      model.measure
      expect(row[:tx][:bytes]).to eq(20)
      expect(row[:zfsio][:bytes][:w]).to eq(100)
      state[:phase] = 0
      state[:time] += 1_000_000_000
      model.measure
      expect(row).to include(cpu_us: nil, tx: nil, zfsio: nil)
      advance
      model.measure
      expect(row[:tx][:bytes]).to eq(20)
    end

    it 'keeps the other run and node CPU continuous when one runtime identity changes' do
      join_snapshot
      advance
      model.measure
      model.connection_lost
      state[:run_ticks] = { 201 => 999 }
      advance
      model.measure
      expect(row).to be_nil
      expect(model.data[:state_counts]).to eq('unknown' => 1, 'running' => 1)
      expect(row('102')[:cpu_usage]).to be > 0
      expect(model.data[:node_totals][:cpu_usage]).to be > 0
      expect(row('[host]')[:cpu_usage]).to be_nil
      advance
      join_snapshot
      expect(row[:cpu_usage]).to be_nil
      expect(row('102')[:cpu_usage]).to be > 0
    end

    it 'fences replaced child objsets contributing to the same dataset aggregate' do
      state[:child_dataset] = true
      join_snapshot
      advance
      model.measure
      expect(row[:zfsio][:bytes][:w]).to eq(150)
      model.connection_lost
      state[:objset_generation] = { 'tank/ct101/child' => 2 }
      2.times do
        advance
        model.measure
        expect(row[:zfsio]).to be_nil
        expect(row('102')[:zfsio][:bytes][:w]).to eq(200)
        expect(row[:tx]).not_to be_nil
      end
      advance
      join_snapshot
      expect(row[:zfsio]).to be_nil
      advance
      model.measure
      expect(row[:zfsio][:bytes][:w]).to eq(150)
    end

    it 'does not let rejected candidates change installed source anchors or cumulative origins' do
      join_snapshot
      model.mode = :cumulative
      advance
      model.measure
      installed = model.data
      state[:net_generation] = { 'veth101' => 2 }
      state[:objset_generation] = { 'tank/ct101' => 2 }
      advance
      expect(join_snapshot { false }).to be(false)
      expect(model.data).to eq(installed)
      state.delete(:net_generation)
      state.delete(:objset_generation)
      advance
      model.measure
      expect(row[:tx][:bytes]).to eq(60)
      expect(row[:zfsio][:bytes][:w]).to eq(300)
      expect(row[:column_windows]).to eq(installed[:containers].find { |v| v[:id] == '101' }[:column_windows])
    end

    it 'distinguishes known zero from missing interfaces and rejects nonpositive source windows' do
      state[:net_step] = 0
      join_snapshot
      advance
      model.measure
      expect(row[:tx]).to eq(bytes: 0, packets: 0)
      model.measure
      expect(row[:tx]).to be_nil
      expect(row[:cpu_us]).to be_nil
      advance
      model.measure
      expect(row[:tx]).to eq(bytes: 0, packets: 0)
      state[:missing_netif] = 'veth101'
      advance
      model.measure
      expect(row[:tx]).to be_nil
      expect(row('102')[:tx]).to eq(bytes: 0, packets: 0)
    end
  end
end
