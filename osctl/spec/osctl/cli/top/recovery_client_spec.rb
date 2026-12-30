# frozen_string_literal: true

require 'spec_helper'
require 'socket'
require 'tmpdir'
require 'timeout'

RSpec.describe OsCtl::Cli::Top::RecoveryClient do
  let(:client) { described_class.new }
  let(:sockets) { Socket.pair(:UNIX, :STREAM, 0) }

  before do
    stub_const('OsCtl::Cli::Top::RecoveryClient::WAIT', 0.04)
    client.instance_variable_set(:@sock, sockets[0])
  end

  after { sockets.each { |socket| socket.close unless socket.closed? } }

  it 'bounds incomplete greetings and command responses without affecting generic clients' do
    sockets[1].write('{"version":')
    expect { client.send(:bounded) { client.receive_version } }.to raise_error(described_class::Deadline)
    expect(OsCtl::Client.instance_method(:receive).owner).to eq(OsCtl::Client)
  end

  it 'keeps newline framing across coalesced and fragmented event messages' do
    sockets[1].write("{\"status\":true,\"response\":1}\n{\"status\":true,")
    expect(client.event).to eq(1)
    sockets[1].write("\"response\":2}\n")
    expect(client.event).to eq(2)
    expect(client.pending?).to be(false)
  end

  it 'does not expire an idle subscription and reports EOF independently of command health' do
    expect(client.pending?).to be(false)
    sockets[1].close
    expect(client.pending?).to be(true)
    expect { client.event }.to raise_error(OsCtl::Client::Error, /closed connection/)
  end

  it 'separates optional RPC rejection from transport loss' do
    sockets[1].write("{\"status\":false,\"message\":\"not supported\"}\n")
    expect { client.request(:netif_list) }.to raise_error(described_class::Rejected, 'not supported')
    expect { client.request(:self_status) }.to raise_error(described_class::Deadline)
  end

  it 'proves the local peer with PID and process start ticks' do
    pid, ticks = client.peer
    expect(pid).to eq(Process.pid)
    expect(ticks).to be > 0
    allow(File).to receive(:read).with("/proc/#{pid}/stat").and_return("#{pid} (daemon) Z #{'0 ' * 18}#{ticks}\n")
    expect { client.peer }.to raise_error(OsCtl::Client::Error, /identity/)
  end

  it 'connects and reads a greeting on a real local socket' do
    Dir.mktmpdir do |dir|
      server = UNIXServer.new("#{dir}/daemon.sock")
      accepted = Queue.new
      worker = Thread.new do
        socket = server.accept
        accepted << socket
        socket.write("{\"version\":\"test\"}\n")
      end
      connection = described_class.new("#{dir}/daemon.sock")
      connection.open
      expect(connection.version).to eq('test')
      expect(connection.peer.first).to eq(Process.pid)
    ensure
      connection&.close
      worker&.join
      accepted&.pop&.close unless accepted&.empty?
      server&.close
    end
  end

  it 'cancels a blocked socket read by close without killing its owning thread' do
    waiting = Queue.new
    worker = Thread.new do
      waiting << true
      begin
        client.request(:self_status)
      rescue IOError, SystemCallError, OsCtl::Client::Error
        :cancelled
      end
    end
    waiting.pop
    client.close
    expect(Timeout.timeout(1) { worker.value }).to eq(:cancelled)
  ensure
    worker&.join
  end
end
