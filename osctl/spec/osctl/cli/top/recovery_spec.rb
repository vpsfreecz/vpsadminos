# frozen_string_literal: true

require 'spec_helper'

RSpec.describe OsCtl::Cli::Top::Recovery do
  let(:model) { double(netif_enabled?: true, connection_lost: nil, reconciliation_needed?: false) }
  let(:recovery) { described_class.new(model) }
  let(:command) { instance_double(OsCtl::Cli::Top::RecoveryClient, open: nil, peer: [10, 123]) }
  let(:events) { instance_double(OsCtl::Cli::Top::RecoveryClient, open: nil, peer: [10, 123], pending?: false) }
  let(:ct) { { pool: 'tank', id: '101', state: 'running', init_pid: 201, group_path: 'ct101' } }

  def pools
    @pools ||= [{ name: 'tank', dataset: 'tank', state: 'active' }]
  end

  before do
    allow(OsCtl::Lib::CGroup).to receive(:v1?).and_return(false)
    allow(OsCtl::Cli::Top::RecoveryClient).to receive(:new).and_return(command, events)
    allow(command).to receive(:request).with(:self_status).and_return(initialized: true)
    allow(command).to receive(:request).with(:pool_list) { pools.map(&:dup) }
    allow(command).to receive(:request).with(:ct_list, read_hostname: false) { [ct.dup] }
    allow(command).to receive(:request).with(:netif_list).and_return([])
    allow(events).to receive(:request).with(:event_subscribe).and_return('subscribed')
  end

  it 'requires explicit readiness before subscribing or reading inventories' do
    [false, nil, 'true'].each do |initialized|
      allow(OsCtl::Cli::Top::RecoveryClient).to receive(:new).and_return(command, events)
      allow(command).to receive(:request).with(:self_status).and_return(initialized:)
      expect { recovery.send(:connect) }.to raise_error(described_class::NotReady)
    end
    expect(events).not_to have_received(:request)
    expect(command).not_to have_received(:request).with(:ct_list, read_hostname: false)
  end

  it 'rejects a bad subscription acknowledgement or a different daemon peer' do
    allow(events).to receive(:request).with(:event_subscribe).and_return('ok')
    expect { recovery.send(:connect) }.to raise_error(described_class::Invalid, /subscription/)
    allow(events).to receive(:peer).and_return([10, 124])
    allow(OsCtl::Cli::Top::RecoveryClient).to receive(:new).and_return(command, events)
    expect { recovery.send(:connect) }.to raise_error(described_class::Invalid, /daemon changed/)
  end

  ['readiness unknown', 'pool readiness unknown'].each do |reason|
    it "publishes #{reason} with a retry deadline when its readiness field is missing" do
      if reason == 'readiness unknown'
        allow(command).to receive(:request).with(:self_status).and_return({})
      else
        pools.first.delete(:state)
      end
      allow(recovery).to receive(:now).and_return(17.2)
      allow(recovery).to receive(:retire)
      allow(recovery).to receive(:pause) { recovery.instance_variable_set(:@stopping, true) }
      recovery.send(:work)
      expect(model).to have_received(:connection_lost).with(reason, retry_at: 18.2)
    end
  end

  it 'validates stable pools, CT runs, uniqueness and optional network inventory' do
    recovery.send(:connect)
    expect(recovery.send(:read_snapshot)).to include(inventory: [ct], pools:)
    allow(command).to receive(:request).with(:ct_list, read_hostname: false).and_return([ct, ct])
    expect { recovery.send(:read_snapshot) }.to raise_error(described_class::Invalid, /duplicate/)
    allow(command).to receive(:request).with(:ct_list, read_hostname: false).and_return([ct])
    pools.first.delete(:state)
    expect { recovery.send(:read_snapshot) }.to raise_error(described_class::NotReady, /pool readiness/)
  end

  it 'rejects pool/CT changes between the authoritative reads' do
    recovery.send(:connect)
    allow(command).to receive(:request).with(:ct_list, read_hostname: false).and_return([ct], [])
    expect { recovery.send(:read_snapshot) }.to raise_error(described_class::Invalid, /inventory changed/)
    allow(command).to receive(:request).with(:ct_list, read_hostname: false).and_return([ct])
    allow(command).to receive(:request).with(:pool_list).and_return(pools, pools.map { |p| p.merge(state: 'importing') })
    expect { recovery.send(:read_snapshot) }.to raise_error(described_class::Invalid, /inventory changed/)
  end

  it 'treats optional rejection as unknown but retires command transport loss and deadlines' do
    recovery.send(:connect)
    allow(command).to receive(:request).with(:netif_list).and_raise(OsCtl::Cli::Top::RecoveryClient::Rejected)
    expect(recovery.send(:read_snapshot)[:netifs]).to be_nil
    [OsCtl::Client::Error, OsCtl::Cli::Top::RecoveryClient::Deadline, IOError].each do |error|
      allow(command).to receive(:request).with(:netif_list).and_raise(error)
      expect { recovery.send(:read_snapshot) }.to raise_error(error)
    end
  end

  it 'invalidates relevant events without replaying them and ignores management RPC events' do
    recovery.send(:connect)
    allow(events).to receive(:pending?).and_return(true, true, true, false)
    allow(events).to receive(:event).and_return({ type: 'management', opts: {} },
                                                { type: 'db', opts: { object: 'user' } },
                                                { type: 'ct_netif', opts: { pool: 'tank', id: '101' } })
    expect(recovery.send(:drain_events)).to eq(1)
    expect(model).to have_received(:connection_lost).with('syncing').twice
    allow(events).to receive_messages(pending?: true, event: { type: 'osctld_shutdown', opts: {} })
    expect { recovery.send(:drain_events) }.to raise_error(described_class::Invalid, /shutdown/)
  end

  it 'discards a first frame when an event arrives during local acquisition' do
    recovery.send(:connect)
    allow(model).to receive(:reconcile) do |_snapshot, &validation|
      allow(events).to receive(:pending?).and_return(true, false)
      allow(events).to receive(:event).and_return(type: 'state', opts: { pool: 'tank', id: '101' })
      expect(validation.call).to be(false)
      recovery.instance_variable_set(:@stopping, true)
      false
    end
    recovery.send(:connected) { raise 'must not accept a stale handoff' }
    expect(model).to have_received(:reconcile).once
  end

  it 'does not acquire another frame for unchanged periodic inventory checks' do
    recovery.send(:connect)
    clock = 0.0
    allow(recovery).to receive(:now) { clock }
    allow(recovery).to receive(:pause) do |delay|
      clock += delay
      recovery.instance_variable_set(:@stopping, true) if clock >= 2.1
    end
    allow(model).to receive(:reconcile) { |_snapshot, &validate| validate.call }
    recovery.send(:connected) { nil }
    expect(model).to have_received(:reconcile).once
  end

  it 'compares only stable inventory fields, regardless of RPC list order' do
    rows = [ct.merge(counter: 1), ct.merge(id: '102', counter: 2)]
    expect(recovery.send(:inventory, rows)).to eq(recovery.send(:inventory, rows.reverse.map { |r| r.merge(counter: 3) }))
    expect(recovery.send(:pools, pools)).to eq(recovery.send(:pools, pools.map { |p| p.merge(containers: 99) }))
  end

  it 'reconciles an unchanged inventory after local run proof invalidation' do
    recovery.send(:connect)
    clock = 0.0
    allow(recovery).to receive(:now) { clock }
    allow(recovery).to receive(:pause) { |delay| clock += delay }
    allow(model).to receive(:reconciliation_needed?).and_return(true)
    handoffs = 0
    allow(model).to receive(:reconcile) { |_snapshot, &validate| validate.call }
    recovery.send(:connected) do
      handoffs += 1
      recovery.instance_variable_set(:@stopping, true) if handoffs == 2
    end
    expect(model).to have_received(:reconcile).twice
  end

  it 'backs off 1, 2 and 5 seconds, capped' do
    delays = []
    allow(recovery).to receive(:connect).and_raise(OsCtl::Client::Error)
    allow(recovery).to receive(:retire)
    allow(recovery).to receive(:pause) do |delay|
      delays << delay
      recovery.instance_variable_set(:@stopping, true) if delays.length == 4
    end
    recovery.send(:work)
    expect(delays).to eq([1, 2, 5, 5])
  end

  it 'resets retry backoff only after a successful handoff, not a connection' do
    delays = []
    attempt = 0
    allow(recovery).to receive(:connect) { attempt += 1 }
    allow(recovery).to receive(:connected) do |&ready|
      ready.call if attempt == 3
      raise OsCtl::Client::Error
    end
    allow(recovery).to receive(:retire)
    allow(recovery).to receive(:pause) do |delay|
      delays << delay
      recovery.instance_variable_set(:@stopping, true) if delays.length == 4
    end
    recovery.send(:work)
    expect(delays).to eq([1, 2, 1, 2])
  end
end
