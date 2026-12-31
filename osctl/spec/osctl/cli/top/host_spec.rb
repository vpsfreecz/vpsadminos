# frozen_string_literal: true

require 'spec_helper'

RSpec.describe OsCtl::Cli::Top::Host do
  def arcstats(**counters)
    OsCtl::Cli::Top::ArcStats.allocate.tap do |arc|
      arc.instance_variable_set(:@data, {
        c_max: 100, c: 80, size: 70, l2_size: 60, l2_asize: 50,
        hits: 100, misses: 20, l2_hits: 50, l2_misses: 10
      }.merge(counters))
    end
  end

  def sampled_host(arc:, iostat: nil)
    described_class.new(nil, enable_netif: false).tap do |host|
      host.instance_variable_set(:@zfs_sample, { arcstats: arc, iostat: })
    end
  end

  it 'computes cpu diffs and totals' do
    cpu1 = described_class::Cpu.new(10, 0, 5, 20, 0, 0, 0, 0, 0, 0)
    sleep 0.001
    cpu2 = described_class::Cpu.new(20, 0, 15, 30, 0, 0, 0, 0, 0, 0)
    diff = cpu2.diff(cpu1)

    expect(diff.total).to be > 0
    expect(diff.total_used).to be > 0
  end

  it 'keeps interactive ARC gauges and iostat independent through gaps and counter rollback' do
    previous = sampled_host(arc: arcstats)
    io = double(io_read: 1, io_written: 2, bytes_read: 3, bytes_written: 4)
    host = sampled_host(arc: arcstats(hits: 1, misses: 2, l2_hits: 60, l2_misses: 12), iostat: io)
    data = host.local_zfs_diff(previous)
    expect(data[:arcstats][:arc]).to eq(c_max: 100, c: 80, size: 70, hit_rate: nil, misses: nil)
    expect(data[:arcstats][:l2arc][:misses]).to eq(2)
    expect(data[:iostat][:io_read]).to eq(1)

    gap = sampled_host(arc: nil, iostat: io)
    expect(gap.local_zfs_diff(host)).to eq(arcstats: nil, iostat: data[:iostat])
    recovered = sampled_host(arc: arcstats, iostat: nil)
    expect(recovered.local_zfs_diff(gap)[:arcstats][:arc]).to include(size: 70, hit_rate: nil)
    expect(recovered.local_zfs_diff(gap)[:iostat]).to be_nil
    next_sample = sampled_host(arc: arcstats(hits: 110, misses: 22))
    expect(next_sample.local_zfs_diff(recovered)[:arcstats][:arc]).to include(misses: 2)
  end

  it 'does not let a malformed optional source hide the other interactive source' do
    io = double(io_read: 1, io_written: 2, bytes_read: 3, bytes_written: 4)
    malformed_arc = arcstats
    malformed_arc.instance_variable_get(:@data).delete(:c_max)
    host = sampled_host(arc: malformed_arc, iostat: io)
    expect(host.local_zfs_diff(nil)).to include(arcstats: nil, iostat: { io_read: 1, io_written: 2, bytes_read: 3, bytes_written: 4 })
    malformed_io = double('unavailable iostat')
    allow(malformed_io).to receive(:io_read).and_raise(IOError)
    host = sampled_host(arc: arcstats, iostat: malformed_io)
    expect(host.local_zfs_diff(nil)).to include(iostat: nil)
    expect(host.local_zfs_diff(nil)[:arcstats][:arc][:size]).to eq(70)
  end

  it 'acquires optional ARC and iostat independently' do
    reader = double('iostat reader')
    allow(reader).to receive(:current_all).and_raise(IOError)
    host = described_class.new(reader, enable_netif: false, independent_zfs: true)
    allow(OsCtl::Cli::Top::ArcStats).to receive(:new).and_return(arcstats)
    host.send(:measure_zfs)
    expect(host.local_zfs_diff(nil)[:arcstats][:arc][:size]).to eq(70)
    allow(OsCtl::Cli::Top::ArcStats).to receive(:new).and_raise(IOError)
    allow(reader).to receive(:current_all).and_return(double(io_read: 1, io_written: 2, bytes_read: 3, bytes_written: 4))
    host.send(:measure_zfs)
    expect(host.local_zfs_diff(nil)).to include(arcstats: nil, iostat: { io_read: 1, io_written: 2, bytes_read: 3, bytes_written: 4 })
  end

  %i[arcstats iostat].each do |failed_source|
    it "clears the prior optional JSON sample after #{failed_source} acquisition fails" do
      arc = arcstats
      io = double(io_read: 1, io_written: 2, bytes_read: 3, bytes_written: 4)
      reader = double('iostat reader', current_all: io)
      host = described_class.new(reader, enable_netif: false)
      allow(OsCtl::Cli::Top::ArcStats).to receive(:new).and_return(arc)
      host.send(:measure_zfs)
      prior = { arcstats: arc, iostat: io }
      expect(host.send(:zfs_sample)).to eq(prior)
      candidate = host.snapshot

      if failed_source == :arcstats
        allow(OsCtl::Cli::Top::ArcStats).to receive(:new).and_raise(IOError)
      else
        allow(reader).to receive(:current_all).and_raise(IOError)
      end

      aggregate_failures do
        expect { candidate.send(:measure_zfs) }.not_to raise_error
        expect(candidate.send(:zfs_sample)).to be_nil
        expect(candidate.zfs_diff(host)).to be_nil
        expect(host.send(:zfs_sample)).to eq(prior)
      end
    end
  end

  it 'shapes zfs results with and without iostat data' do
    host = described_class.new(nil)
    current_arc = double(
      c_max: 10,
      c: 8,
      size: 7,
      hit_rate: 80.0,
      misses: 2,
      l2_size: 6,
      l2_asize: 5,
      l2_hit_rate: 90.0,
      l2_misses: 1
    )
    previous_arc = double('previous_arc')
    iostat = double(io_read: 1, io_written: 2, bytes_read: 3, bytes_written: 4)
    previous = described_class.new(nil)
    previous.instance_variable_set(:@zfs_sample, { arcstats: previous_arc, iostat: nil })
    host.instance_variable_set(:@zfs_sample, { arcstats: current_arc, iostat: })

    expect(host.zfs_diff(previous)).to eq(
      arcstats: {
        arc: { c_max: 10, c: 8, size: 7, hit_rate: 80.0, misses: 2 },
        l2arc: { size: 6, asize: 5, hit_rate: 90.0, misses: 1 }
      },
      iostat: { io_read: 1, io_written: 2, bytes_read: 3, bytes_written: 4 }
    )
  end
end
