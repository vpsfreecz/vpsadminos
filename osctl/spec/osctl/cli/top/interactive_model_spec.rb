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

      double(ticks: state[:ticks], pid_namespace_identity: state[:namespace], load_namespace: '201')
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
      namespaces.to_h { |key, _ns| [key, double(averages: [3.0, 2.0, 1.0])] }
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

  it 'hands off the first validated frame and catalog together, then keeps local gauges offline' do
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
    expect(row).to include(memory: 101, cpu_usage: nil, unconfirmed: true, tx: nil, rx: nil, zfsio: nil)
    advance
    model.measure
    expect(row[:cpu_usage]).to be > 0
    expect(row[:cpu_us]).to be > 0
    expect(model.data).to include(inventory_complete: false, state_counts: nil)
    expect(row('[host]')[:memory]).to be_nil
    expect(model.data[:node_totals][:memory]).to eq(2000 * 1024)
    expect(model.current_run?(row)).to be(false)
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

  it 'retains a proven run absent from an active pool as non-actionable and prunes an ended absence' do
    join_snapshot
    empty = snapshot.merge(inventory: [])
    join_snapshot(empty)
    expect(row[:unconfirmed]).to be(true)
    expect(model.current_run?(row)).to be(false)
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
    expect(model.current_run?(row)).to be(false)
  end

  it 'does not publish a candidate rejected by channel/snapshot validation' do
    join_snapshot
    sequence = model.data[:sequence]
    expect(join_snapshot(snapshot.merge(inventory: [ct.merge(id: '202')])) { false }).to be(false)
    expect(model.containers.map(&:id)).to eq(['101'])
    expect(model.data[:sequence]).to eq(sequence)
  end

  it 'replaces iostat only for changed sources or lost connection continuity' do
    original = instance_double(OsCtl::Lib::Zfs::IOStat, stop: nil)
    replacement = instance_double(OsCtl::Lib::Zfs::IOStat, stop: nil, start: nil)
    model.instance_variable_set(:@iostat, original)
    allow(OsCtl::Lib::Zfs::IOStat).to receive(:new).and_return(replacement)
    context = described_class::Context.new(generation: 1, pools: snapshot[:pools])
    2.times { model.send(:refresh_collectors, context) }
    expect(replacement).to have_received(:start).once
    context.pools = snapshot[:pools].map { |pool| pool.merge(dataset: 'tank/replaced') }
    model.send(:refresh_collectors, context)
    context.generation += 1
    model.send(:refresh_collectors, context)
    expect(replacement).to have_received(:start).exactly(3).times
    expect(original).to have_received(:stop).once
  end

  it 'resets CPU histories on reconnect, changed runs and counter resets' do
    join_snapshot
    advance
    join_snapshot
    expect(row[:cpu_usage]).to be > 0
    model.connection_lost
    advance
    join_snapshot
    expect(row[:cpu_usage]).to be_nil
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
end
