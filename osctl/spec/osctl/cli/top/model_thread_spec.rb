# frozen_string_literal: true

require 'spec_helper'

RSpec.describe OsCtl::Cli::Top::Tui::ModelThread do
  it 'keeps heartbeat handoffs and mode changes separate from the sample deadline' do
    now = 0
    measured = []
    frame = { containers: [], sequence: 1 }
    model = double(mode: :realtime, 'mode=': nil)
    allow(model).to receive(:measure) { measured << now }
    allow(model).to receive(:data) { frame.dup }
    thread = described_class.new(model, 10)
    allow(thread).to receive(:monotonic) { now }
    queue = double
    calls = 0
    allow(queue).to receive(:pop) do |timeout:|
      expect(timeout).to eq(1)
      calls += 1
      case calls
      when 1
        now = 1
        frame[:sequence] = 2
        nil
      when 2
        expect(thread.get_data.first[:sequence]).to eq(2)
        now = 2
        %i[mode cumulative]
      when 3
        expect(measured).to eq([0])
        now = 10
        nil
      else
        [:stop]
      end
    end
    thread.instance_variable_set(:@queue, queue)
    thread.send(:work)
    expect(measured).to eq([0, 10])
    expect(thread.generation).to eq(4)
  end

  it 'stops the model before joining its sampling worker, once' do
    model = double(mode: :realtime)
    worker = double
    expect(model).to receive(:stop).ordered
    expect(worker).to receive(:join).ordered
    thread = described_class.new(model, 10)
    thread.instance_variable_set(:@thread, worker)
    2.times { thread.stop }
  end

  it 'measures model data, increments generations, and switches modes' do
    model = double(
      'model',
      mode: :realtime,
      'mode=': nil,
      measure: nil,
      data: { containers: [] },
      iostat_enabled?: true,
      containers: []
    )
    thread = described_class.new(model, 0.01)

    thread.send(:measure)
    data, _time, generation = thread.get_data
    expect(data).to eq(containers: [])
    expect(generation).to eq(1)
    measured_at = thread.last_measurement

    thread.send(:measure, mode: :cumulative)
    expect(thread.mode).to eq(:cumulative)
    expect(thread.generation).to eq(2)
    expect(model).to have_received(:measure).once
    expect(thread.last_measurement).to eq(measured_at)
  end
end
