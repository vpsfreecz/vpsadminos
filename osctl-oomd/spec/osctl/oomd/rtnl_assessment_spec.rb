# frozen_string_literal: true

require 'spec_helper'

RSpec.describe OsCtl::Oomd::RtnlAssessment do
  subject(:assessment) { described_class.new }

  let(:releases) { [] }

  def ms(value) = value * 1_000_000

  def hold(id, group, start, finish)
    { 'kind' => 'container', 'pool' => 'tank', 'id' => group.to_s, 'cgroup_id' => group,
      'acquisition_id' => id, 'started_ns' => ms(start), 'ended_ns' => ms(finish) }
  end

  def observe(tick, at, probe, start, holds, completed: true, coverage: 1, count: nil, delivered: true)
    releases.concat(holds)
    sample = { 'tick' => tick, 'start_ns' => 1, 'sampled_ns' => ms(at), 'rounding_ns' => ms(5),
               'active' => { 'kind' => 'container', 'id' => 'other' },
               'paired' => { 'count' => count || releases.size, 'holds' => holds } }
    frame = { 'probe_sequence' => probe, 'observed_monotonic_ns' => ms(at),
              'started_monotonic_ns' => ms(start), 'completed_monotonic_ns' => completed ? ms(at) : nil,
              'latency_run' => { 'coverage_started_ns' => coverage, 'cutoff_ns' => ms(1000) } }
    result = nil
    assessment.observe(sample, frame) do |decision|
      result = decision
      delivered
    end
    result
  end

  it 'ranks multiple recent contributors after handoff and never charges the current open owner' do
    expect(observe(1, 2000, 1, 100, [hold(2, 1, 100, 1050), hold(6, 2, 1050, 1750)])).to be_nil
    result = observe(2, 4900, 2, 3000, [hold(10, 2, 3000, 3700), hold(14, 1, 3700, 4600)], completed: false)
    expect(result).to include(mode: 'permissive', would_freeze: 1, slow_ns: ms(3800))
    expect(result[:candidates]).to match([include('id' => '1', :overlap_ns => ms(1840)),
                                          include('id' => '2', :overlap_ns => ms(1390))])
    expect(observe(3, 5000, 2, 3000, [])).to be_nil
  end

  it 'retries a dropped assessment only while qualified and stops after successful enqueue' do
    observe(1, 2000, 1, 100, [hold(2, 1, 100, 1600)])
    expect(observe(2, 4800, 2, 3000, [hold(6, 1, 3000, 4600)], completed: false, delivered: false)).to include(would_freeze: 1)
    expect(observe(3, 5050, 2, 3000, [], completed: false)).to include(would_freeze: 1)
    expect(observe(4, 5300, 2, 3000, [])).to be_nil
  end

  it 'requires distinct releases and ignores repeated observations of a single crossing hold' do
    observe(1, 2000, 1, 1, [])
    expect(observe(2, 5000, 2, 3000, [hold(2, 1, 200, 4700)])).to be_nil
    expect(observe(3, 5300, 2, 3000, [])).to be_nil
  end

  it 'includes unobserved, host and unmapped time in the denominator' do
    observe(1, 2500, 1, 1, [hold(2, 1, 100, 800), hold(6, 1, 800, 2300).merge('kind' => 'host')])
    expect(observe(2, 6000, 2, 3500, [hold(10, 1, 3500, 4200), hold(14, 1, 4200, 5800).merge('kind' => 'unmapped')])).to be_nil
  end

  it 'does not combine an old slow probe with a recent acquisition outside the ten-second window' do
    observe(1, 2000, 1, 1, [hold(2, 1, 10, 1990)])
    expect(observe(2, 13_000, 2, 3000, [hold(6, 1, 4000, 12_500)])).to be_nil
  end

  it 'requires fresh overlap even if two earlier holds dominated a long slow probe' do
    observe(1, 2000, 1, 1, [hold(2, 1, 10, 1990)])
    expect(observe(2, 8000, 2, 3000, [hold(6, 1, 3000, 4000)])).to be_nil
  end

  %i[tick coverage count probe pending].each do |gap|
    it "does not combine holds across a #{gap} gap" do
      observe(1, 2000, 1, 1, [hold(2, 1, 100, 1800)], completed: gap != :pending)
      result = observe(gap == :tick ? 3 : 2, 4500, gap == :probe ? 3 : 2, 3000, [hold(6, 1, 3000, 4400)],
                       coverage: gap == :coverage ? 5 : 1, count: gap == :count ? 4 : nil)
      expect(result).to be_nil
    end
  end
end
