# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe OsCtl::Oomd::RtnlDiagnostics do
  let(:settings) { described_class.settings('enable' => true, 'program' => '/test/rtnl-hold') }
  let(:evidence) do
    OsCtl::Oomd::Evidence.new(writer: lambda { |line|
      events << JSON.parse(line)
      line.bytesize
    })
  end
  let(:events) { Queue.new }
  let(:capture) { instance_double(OsCtl::Oomd::RtnlCapture) }
  let(:scheduler) { described_class.new(settings, evidence, capture:) }

  def completed(probe, at, count: 3)
    { 'epoch' => 'observer', 'probe_sequence' => probe, 'state' => 'healthy', 'observed_monotonic_ns' => at * 1_000_000_000,
      'latency_run' => { 'slow_count' => count, 'last_probe' => probe, 'last_completed_ns' => at * 1_000_000_000 } }
  end

  def pending(probe, start, at, coverage: start)
    completed(probe, at, count: 0).merge('state' => 'pending', 'started_monotonic_ns' => start * 1_000_000_000,
                                         'latency_run' => { 'coverage_started_ns' => coverage * 1_000_000_000, 'slow_count' => 0 })
  end

  def event
    Timeout.timeout(3) { events.pop }
  end

  before do
    allow(capture).to receive(:stopping=)
    allow(capture).to receive(:run).and_yield.and_return({ result: 'empty' })
    evidence.start
  end

  after do
    scheduler.stop
    evidence.stop
  end

  it 'defaults off and validates the independent limits and absolute program path' do
    expect(described_class.build(nil, evidence)).to be_nil
    expect(settings).to include('capture_seconds' => 30, 'pending_seconds' => 5, 'cooldown_seconds' => 300, 'max_holders' => nil)
    [nil, 1, 10, 1024].each do |limit|
      expect(described_class.settings('max_holders' => limit)['max_holders']).to eq(limit)
    end
    [0, -1, 1025, 1.5, 'all'].each do |limit|
      expect { described_class.settings('max_holders' => limit) }.to raise_error(ArgumentError)
    end
    expect(settings).to include('mode' => 'permissive', 'max_extensions' => 2)
    expect(described_class.settings('mode' => 'diagnostics', 'max_extensions' => 0)['mode']).to eq('diagnostics')
    { 'mode' => 'enforcing', 'max_extensions' => 3, 'enable' => 1, 'capture_seconds' => 301, 'cooldown_seconds' => 35, 'pending_seconds' => 0,
      'consecutive_slow_probes' => 0, 'program' => 'rtnl-hold' }.each do |key, value|
      expect { described_class.settings(settings.merge(key => value)) }.to raise_error(ArgumentError)
    end
  end

  it 'samples every 250 ms by default and allows slower sampling or an explicit opt-out' do
    expect(settings.fetch('live_interval_ms')).to eq(250)
    [nil, 250, 500].each do |ms|
      expect(described_class.settings(settings.merge('live_interval_ms' => ms)).fetch('live_interval_ms')).to eq(ms)
    end
    [0, 1, 250.0, '250', 1000].each do |ms|
      expect { described_class.settings('live_interval_ms' => ms) }.to raise_error(ArgumentError)
    end
  end

  it 'links samples to the trigger and includes only fresh watchdog context' do
    allow(capture).to receive(:run) do |_, on_sample:, **, &started|
      started.call
      on_sample.call('tick' => 1, 'received_ns' => 40_250_000_000)
      on_sample.call('tick' => 6, 'received_ns' => 41_500_000_000)
      { 'result' => 'empty', 'holders' => [] }
    end
    scheduler.observe(completed(3, 40).merge('boot_id' => 'boot'))
    id = event.fetch('capture_id')
    expect(event).to include('capture_id' => id, 'type' => 'rtnl_capture_sample', 'tick' => 1,
                             'boot_id' => 'boot', 'epoch' => 'observer', 'probe' => 3,
                             'watchdog' => include('state' => 'healthy', 'probe_sequence' => 3))
    expect(event).to include('tick' => 6, 'watchdog' => nil)
    expect(event).to include('capture_id' => id, 'type' => 'rtnl_capture_result')
  end

  [0, 3, 346, 1024].each do |count|
    it "logs #{count} holders in ranked order across complete, bounded JSON pages" do
      rows = Array.new(count) do |i|
        { 'kind' => 'container', 'pool' => 'tank', 'id' => "#{i}-#{'ž' * (i % 80)}", 'cgroup_id' => 10_000_000 + i,
          'count' => 42, 'zero_count' => 36, 'total_ns' => 90_000_000, 'min_total_ns' => 60_000_000, 'max_ns' => 15_000_000,
          'max_offsets_ns' => [0, 15_000_000], 'slices' => Array.new(6) { |j| [7, 10_000_000, j * 5_000_000_000, (j * 5_000_000_000) + 15_000_000] } }
      end
      active = { 'kind' => 'host', 'pid' => 123, 'tid' => 456, 'age_ns' => 7800 }
      allow(capture).to receive(:run).and_yield.and_return('result' => 'observed', 'active' => active, 'holders' => rows, 'omitted' => 0)
      scheduler.observe(completed(3, 40).merge('boot_id' => 'boot'))
      started = event
      result = event
      expect([started, result]).to all(include('boot_id' => 'boot'))
      expect(result).to include('type' => 'rtnl_capture_result', 'page' => 1, 'holder_count' => count, 'omitted' => 0, 'active' => active)
      expect(result['pages']).to eq(1) if count <= 3
      expect(result['pages']).to be > 1 if count >= 346
      pages = [result] + Array.new(result['pages'] - 1) { event }
      pages.each_with_index do |page, i|
        expect(page).to include('capture_id' => started['capture_id'], 'page' => i + 1, 'pages' => pages.size,
                                'event_sequence' => started['event_sequence'] + i + 1, 'diagnostic_drops' => 0)
        expect(page['type']).to eq('rtnl_capture_holders') if i > 0
        expect(JSON.generate(page).bytesize + 1).to be <= OsCtl::Oomd::Evidence::LINE_BYTES
      end
      expect(pages.flat_map { |page| page['holders'] }).to eq(rows)
    end
  end

  it 'needs three slow probes and skips cooldown evidence without replaying it later' do
    scheduler.observe(nil)
    scheduler.observe(completed(2, 20, count: 2))
    scheduler.observe(completed(3, 21, count: 0))
    scheduler.observe(completed(6, 40))
    expect(event).to include('reason' => 'slow_responses', 'probe' => 6, 'capture_seconds' => 30)
    expect(event).to include('result' => 'empty')
    scheduler.observe(completed(6, 40))
    scheduler.observe(completed(7, 339))
    scheduler.observe(completed(7, 339).merge('observed_monotonic_ns' => 350_000_000_000))
    scheduler.observe(completed(8, 351))
    expect(event).to include('probe' => 8, 'suppressed' => 1)
    expect(event).to include('result' => 'empty')
  end

  it 'keeps the original cooldown deadline when restarting with a recent attempt' do
    allow(capture).to receive(:run).and_return({ result: 'suppressed', next_ns: 300_000_000_000 }, { result: 'empty' })
    scheduler.observe(completed(3, 250))
    expect(event).to include('result' => 'suppressed')
    scheduler.observe(completed(4, 299))
    scheduler.observe(completed(5, 300))
    expect(event).to include('result' => 'empty', 'probe' => 5)
  end

  it 'uses acknowledged continuous coverage and never repeats a pending probe on completion' do
    scheduler.observe(pending(4, 1, 50).merge('started_monotonic_ns' => nil))
    scheduler.observe(pending(4, 1, 51, coverage: 47))
    scheduler.observe(pending(4, 1, 52, coverage: 47))
    expect(event).to include('reason' => 'pending', 'pending_ns' => 5_000_000_000)
    expect(event).to include('result' => 'empty')
    scheduler.observe(pending(4, 1, 400))
    scheduler.observe(completed(4, 401))
    scheduler.observe(completed(5, 404))
    expect(event).to include('probe' => 5)
    expect(event).to include('result' => 'empty')
  end

  it 'renews only for recent slow requests with fresh evidence on the original boot and epoch' do
    trigger = { epoch: 'observer', boot_id: 'boot' }
    deadline = 70_000_000_000
    check = ->(at) { scheduler.send(:extend_capture?, trigger, { 'received_ns' => at * 1_000_000_000 }, deadline) }
    scheduler.observe(completed(3, 64).merge('boot_id' => 'boot'))
    expect(check.call(65)).to be_falsey
    scheduler.observe(completed(4, 66).merge('boot_id' => 'boot'))
    expect(check.call(66)).to be(true)
    expect(check.call(68)).to be_falsey
    current = pending(5, 65, 67).merge('boot_id' => 'boot')
    current['latency_run']['cutoff_ns'] = 1_000_000_000
    scheduler.observe(current)
    expect(check.call(67)).to be(true)
    scheduler.observe(current.merge('epoch' => 'different'))
    expect(check.call(67)).to be_falsey
    scheduler.observe(current.merge('boot_id' => 'different'))
    expect(check.call(67)).to be_falsey
    scheduler.observe(nil)
    expect(check.call(67)).to be_falsey
  end

  %w[diagnostics permissive].each do |mode|
    it "emits only the requested #{mode} evidence after a handoff" do
      settings['mode'] = mode
      acknowledgements = Queue.new
      allow(capture).to receive(:run) do |_, on_sample:, **, &started|
        started.call
        [1, 2].each do |tick|
          frame = completed(3 + tick, 40 + (3 * tick), count: 0).merge('boot_id' => 'boot')
          at = frame['observed_monotonic_ns']
          frame['latency_run'].merge!('coverage_started_ns' => 1, 'cutoff_ns' => 1_000_000_000)
          scheduler.observe(frame.merge('started_monotonic_ns' => at - 2_000_000_000, 'completed_monotonic_ns' => at))
          row = { 'kind' => 'container', 'pool' => 'tank', 'id' => 'ct1', 'cgroup_id' => 42,
                  'acquisition_id' => tick * 4, 'started_ns' => at - 1_500_000_000, 'ended_ns' => at - 100_000_000 }
          on_sample.call('tick' => tick, 'start_ns' => 40_000_000_000, 'sampled_ns' => at, 'received_ns' => at,
                         'active' => nil, 'paired' => { 'count' => tick, 'holds' => [row] }, 'rounding_ns' => 0)
          # Allow the evidence writer to drain the two bounded progress slots.
          acknowledgements.pop if tick == 1
        end
        { 'result' => 'observed', 'holders' => [] }
      end
      scheduler.observe(completed(3, 40).merge('boot_id' => 'boot'))
      id = event.fetch('capture_id')
      expect(event['type']).to eq('rtnl_capture_sample')
      acknowledgements << true
      expect(event['type']).to eq('rtnl_capture_sample')
      if mode == 'permissive'
        expect(event).to include('type' => 'rtnl_capture_assessment', 'mode' => mode, 'would_freeze' => 42, 'capture_id' => id,
                                 'evaluated_probe' => 5, 'candidates' => [include('pool' => 'tank', 'id' => 'ct1')])
      end
      expect(event['type']).to eq('rtnl_capture_result')
    ensure
      acknowledgements << true
    end
  end

  it 'logs the result once even if the child exits successfully after publishing' do
    allow(capture).to receive(:run) do |_, on_result:, **, &started|
      started.call
      snapshot = { 'result' => 'empty', 'holders' => [] }
      on_result.call(snapshot)
      snapshot
    end
    scheduler.observe(completed(3, 40))
    expect(event['type']).to eq('rtnl_capture_started')
    expect(event).to include('type' => 'rtnl_capture_result', 'result' => 'empty')
    scheduler.stop
    evidence.stop
    expect(events).to be_empty
  end

  it 'keeps the result and reports cleanup separately without overlapping captures' do
    release = Queue.new
    allow(capture).to receive(:run) do |_, on_result:, on_error:, **, &started|
      started.call
      on_result.call({ 'result' => 'observed', 'holders' => [{ 'id' => '42' }] })
      on_error.call(RuntimeError.new('capture cleanup timeout'))
      release.pop
      raise 'reap failed'
    end
    scheduler.observe(completed(3, 40))
    id = event.fetch('capture_id')
    expect(event).to include('type' => 'rtnl_capture_result', 'capture_id' => id, 'holders' => [{ 'id' => '42' }])
    expect(event).to include('type' => 'rtnl_capture_cleanup_failed', 'capture_id' => id, 'message' => 'capture cleanup timeout')
    scheduler.observe(completed(4, 400))
    release << true
    scheduler.stop
    evidence.stop
    expect(events).to be_empty
    expect(capture).to have_received(:run).once
  ensure
    release << true
  end

  it 'continues observing without queuing a second child and contains worker failures' do
    release = Queue.new
    allow(capture).to receive(:run) do |_, &started|
      started.call
      release.pop
      raise 'worker failed'
    end
    scheduler.observe(completed(3, 40))
    expect(event).to include('probe' => 3)
    scheduler.observe(completed(4, 400))
    scheduler.observe(nil)
    release << true
    expect(event).to include('result' => 'failed', 'message' => 'worker failed', 'watchdog_state' => nil)
    scheduler.stop
    expect(capture).to have_received(:run).once
  end
end
