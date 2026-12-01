# frozen_string_literal: true

require 'spec_helper'

RSpec.describe OsCtl::ExportFS::Operations::Server::Exec do
  let(:server) { instance_double(OsCtl::ExportFS::Server, running?: true, read_pid: 4321) }
  let(:cgroup) { instance_double(OsCtl::ExportFS::Operations::Server::CGroup, enter_payload: nil) }
  let(:sys) { build_fake_sys }

  before do
    allow(OsCtl::ExportFS::Operations::Server::CGroup).to receive(:new).with(server).and_return(cgroup)
    allow(OsCtl::Lib::Sys).to receive(:new).and_return(sys)
    # Exercise process status/exception propagation without entering namespaces.
    allow(sys).to receive(:fork_in_pid_namespace) { |_io, &block| Process.fork(&block) }
  end

  it 'refuses to execute when the server is not running' do
    allow(server).to receive(:running?).and_return(false)

    expect { described_class.run(server) { nil } }.to raise_error(
      RuntimeError,
      'the server is not running'
    )
  end

  it 'refuses a missing entry capability before process or cgroup effects' do
    allow(sys).to receive(:fork_in_pid_namespace_supported?).and_return(false)
    allow(Process).to receive(:fork)
    allow(cgroup).to receive(:enter_payload)
    allow(server).to receive(:read_pid)
    expect { described_class.run(server) { nil } }.to raise_error(RuntimeError, /PID namespace entry support/)
    expect(Process).not_to have_received(:fork)
    expect(cgroup).not_to have_received(:enter_payload)
    expect(server).not_to have_received(:read_pid)
  end

  it 'pins all five handles before PID entry and joins non-PID namespaces only in the payload' do
    events = []
    ios = %w[mnt net uts ipc pid].to_h { |ns| [ns, StringIO.new] }
    ios.each do |ns, io|
      allow(File).to receive(:open).with("/proc/4321/ns/#{ns}", 'r') {
        events << [:open, ns]
        io
      }
    end
    allow(Process).to receive(:fork).and_yield.and_return(101)
    allow(sys).to receive(:fork_in_pid_namespace).with(ios['pid']) do |_, &block|
      events << :enter_pid
      block.call
      202
    end
    allow(sys).to receive(:setns_io) { |io, type| events << [:setns, ios.key(io), type] }
    allow(Process).to receive(:wait2) { |pid|
      events << [:wait, pid]
      [pid, build_wait_status(0)]
    }
    described_class.run(server) { events << [:payload, ios.values.all?(&:closed?)] }
    non_pid = %w[mnt net uts ipc].zip([
                                        OsCtl::Lib::Sys::CLONE_NEWNS, OsCtl::Lib::Sys::CLONE_NEWNET,
                                        OsCtl::Lib::Sys::CLONE_NEWUTS, OsCtl::Lib::Sys::CLONE_NEWIPC
                                      ]).map { |ns, type| [:setns, ns, type] }
    expect(events).to eq(
      %w[mnt net uts ipc pid].map { |ns| [:open, ns] } + [:enter_pid] + non_pid +
      [[:payload, true], [:wait, 202], [:wait, 101]]
    )
  end

  it 'closes already-open handles when a later namespace open fails' do
    first = StringIO.new
    allow(Process).to receive(:fork).and_yield
    allow(File).to receive(:open).with('/proc/4321/ns/mnt', 'r').and_return(first)
    allow(File).to receive(:open).with('/proc/4321/ns/net', 'r').and_raise(Errno::ENOENT)
    allow(sys).to receive(:fork_in_pid_namespace)
    expect { described_class.run(server) { nil } }.to raise_error(Errno::ENOENT)
    expect(first).to be_closed
    expect(sys).not_to have_received(:fork_in_pid_namespace)
  end

  it 'closes all handles if PID entry fails' do
    ios = %w[mnt net uts ipc pid].to_h { |ns| [ns, StringIO.new] }
    ios.each { |ns, io| allow(File).to receive(:open).with("/proc/4321/ns/#{ns}", 'r').and_return(io) }
    allow(Process).to receive(:fork).and_yield
    allow(sys).to receive(:fork_in_pid_namespace).and_raise(Errno::EPERM)
    expect { described_class.run(server) { nil } }.to raise_error(Errno::EPERM)
    expect(ios.values).to all(be_closed)
  end

  it 'closes payload handles and propagates a non-PID namespace error' do
    ios = %w[mnt net uts ipc pid].to_h { |ns| [ns, StringIO.new] }
    ios.each { |ns, io| allow(File).to receive(:open).with("/proc/4321/ns/#{ns}", 'r').and_return(io) }
    allow(Process).to receive(:fork).and_yield
    allow(sys).to receive(:fork_in_pid_namespace).with(ios['pid']).and_yield
    allow(sys).to receive(:setns_io).with(ios['mnt'], OsCtl::Lib::Sys::CLONE_NEWNS).and_raise(Errno::EPERM)
    block_ran = false
    expect { described_class.run(server) { block_ran = true } }.to raise_error(Errno::EPERM)
    expect(block_ran).to be(false)
    expect(ios.values).to all(be_closed)
  end

  it 'closes the intermediate waiter handles without running the payload in it' do
    ios = %w[mnt net uts ipc pid].to_h { |ns| [ns, StringIO.new] }
    ios.each { |ns, io| allow(File).to receive(:open).with("/proc/4321/ns/#{ns}", 'r').and_return(io) }
    allow(Process).to receive(:fork).and_yield.and_return(101)
    allow(sys).to receive(:fork_in_pid_namespace).with(ios['pid']).and_return(202)
    allow(Process).to receive(:wait2).with(202) do
      expect(ios.values).to all(be_closed)
      [202, build_wait_status(0)]
    end
    allow(Process).to receive(:wait2).with(101).and_return([101, build_wait_status(0)])
    expect { described_class.run(server) { raise 'waiter ran payload' } }.not_to raise_error
    expect(Process).to have_received(:wait2).with(202)
  end

  it 'opens namespace files, joins them, and runs a successful block' do
    ios = %w[mnt net uts ipc pid].to_h do |ns|
      [ns, StringIO.new]
    end
    %w[mnt net uts ipc pid].each do |ns|
      allow(File).to receive(:open).with("/proc/4321/ns/#{ns}", 'r').and_return(ios.fetch(ns))
    end

    pids = [101, 202]
    allow(Process).to receive(:fork) do |&block|
      pid = pids.shift
      block.call
      pid
    end
    allow(Process).to receive(:wait2).with(202).and_return([202, build_wait_status(0)])
    allow(Process).to receive(:wait2).with(101).and_return([101, build_wait_status(0)])

    block_ran = false
    described_class.run(server) { block_ran = true }

    expect(block_ran).to be(true)
    expect(sys).to have_received(:setns_io).with(ios['mnt'], OsCtl::Lib::Sys::CLONE_NEWNS)
    expect(sys).to have_received(:setns_io).with(ios['net'], OsCtl::Lib::Sys::CLONE_NEWNET)
    expect(sys).to have_received(:setns_io).with(ios['uts'], OsCtl::Lib::Sys::CLONE_NEWUTS)
    expect(sys).to have_received(:setns_io).with(ios['ipc'], OsCtl::Lib::Sys::CLONE_NEWIPC)
    expect(sys).not_to have_received(:setns_io).with(ios['pid'], OsCtl::Lib::Sys::CLONE_NEWPID)
    expect(sys).to have_received(:fork_in_pid_namespace).with(ios['pid'])
    expect(ios.values).to all(be_closed)
  end

  it 'propagates a non-zero exit status from the block' do
    allow(server).to receive(:read_pid).and_return(Process.pid)

    expect do
      described_class.run(server) { Process.exit!(7) }
    end.to raise_error(RuntimeError, 'server exec failed with exit status 7')
  end

  it 'propagates block exceptions as a failed execution' do
    allow(server).to receive(:read_pid).and_return(Process.pid)

    expect do
      described_class.run(server) { raise 'boom' }
    end.to raise_error(RuntimeError, 'server exec failed with exit status 1')
  end
end
