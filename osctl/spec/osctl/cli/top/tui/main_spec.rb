# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../../../../libosctl/spec/support/namespace_process_helpers'

RSpec.describe OsCtl::Cli::Top::Tui::Main do
  subject(:screen) { described_class.allocate }

  describe '#view_window' do
    it 'paginates when only one container row fits' do
      expect(screen.send(:view_window, 10, 1, 99)).to eq([9, 1, 9, 9])
    end

    it 'does not paginate when no container row fits' do
      expect(screen.send(:view_window, 10, 0, 3)).to eq([0, 0, 0, 0])
    end

    it 'does not create a negative page maximum when all containers fit' do
      expect(screen.send(:view_window, 3, 10, 2)).to eq([0, 10, 0, 0])
    end
  end

  def setup_screen(netif:, zfs:)
    allow(Curses).to receive(:cols).and_return(120)
    model_thread = double(mode: :realtime, netif_enabled?: netif, zfs_enabled?: zfs, iostat_enabled?: zfs)
    screen.instance_variable_set(:@model_thread, model_thread)
    screen.send(:setup_modules)
  end

  it 'omits disabled optional modules, sortable fields and totals' do
    setup_screen(netif: false, zfs: false)
    modules = screen.instance_variable_get(:@modules)
    expect(modules.map(&:name)).to eq(%w[ctid cpu memory proc loadavg])
    fields = screen.send(:sortable_fields)
    expect(fields).not_to include(%i[tx bytes], %i[rx bytes], %i[zfsio bytes r])
  end

  it 'preserves ordinary optional modules and renders unavailable totals as unknown' do
    setup_screen(netif: true, zfs: true)
    modules = screen.instance_variable_get(:@modules)
    expect(modules.map(&:name)).to eq(%w[ctid cpu memory proc zfsio network loadavg])
    network = modules.detect { |m| m.name == 'network' }
    rows = [{ id: 'ct1', tx: nil, rx: nil }]
    expect(screen.send(:module_totals, network, rows, {}, true)).to eq(['-'] * 4)
  end

  it 'marks a measured subtotal per field but preserves independent node totals' do
    setup_screen(netif: false, zfs: false)
    modules = screen.instance_variable_get(:@modules).to_h { |mod| [mod.name, mod] }
    data = { top_schema: 2, inventory_complete: true, node_totals: { memory: 64 * (1024**2), cpu_usage: 50 } }
    rows = [{ id: 'one', memory: 8 * (1024**2), cpu_usage: 0 }, { id: 'two', memory: 4 * (1024**2) }, { id: '[host]' }]
    expect(screen.send(:module_totals, modules.fetch('cpu'), rows, data, false)).to eq(['~0'])
    expect(screen.send(:module_totals, modules.fetch('cpu'), rows, data, true)).to eq(['50'])
    expect(screen.send(:module_totals, modules.fetch('memory'), rows, data, false)).to eq(['12.0M'])
    data[:inventory_complete] = false
    expect(screen.send(:module_totals, modules.fetch('memory'), rows, data, false)).to eq(['~12.0M'])
    expect(screen.send(:module_totals, modules.fetch('memory'), rows, data, true)).to eq(['64.0M'])
    expect(screen.send(:module_totals, modules.fetch('loadavg'), rows, data, true)).to eq(['-'] * 3)
  end

  it 'does not add cumulative readings with different origins' do
    setup_screen(netif: false, zfs: false)
    allow(screen.send(:model_thread)).to receive(:mode).and_return(:cumulative)
    cpu = screen.instance_variable_get(:@modules).find { |mod| mod.name == 'cpu' }
    rows = [{ id: 'one', cpu_us: 20, column_windows: { cpu_us: 15 } },
            { id: 'two', cpu_us: 10, column_windows: { cpu_us: 30 } }]
    expect(screen.send(:module_totals, cpu, rows, { top_schema: 2, inventory_complete: true }, false)).to eq(['-'])
  end

  it 'can sort warming core rows without inventing zero CPU usage' do
    setup_screen(netif: false, zfs: false)
    screen.instance_variable_set(:@last_data, { containers: [{ id: 'one', cpu_usage: nil }, { id: 'two', cpu_usage: 1 }] })
    screen.instance_variable_set(:@sort_index, 0)
    screen.instance_variable_set(:@sort_desc, true)
    expect { screen.send(:run_sort) }.not_to raise_error
    expect(screen.instance_variable_get(:@last_data)[:containers].map { |ct| ct[:cpu_usage] }).to eq([1, nil])
  end

  it 'does not enter the pinned namespace if the recheck fails' do
    setup_screen(netif: false, zfs: false)
    sys = instance_double(OsCtl::Lib::Sys, fork_in_pid_namespace_supported?: true)
    allow(OsCtl::Lib::Sys).to receive(:new).and_return(sys)
    ns = StringIO.new
    allow(File).to receive(:open).with('/proc/123/ns/pid', 'r').and_return(ns)
    thread = screen.send(:model_thread)
    allow(thread).to receive(:current_run?).with({ init_pid: 123 }, pid_namespace: ns).and_return(false)
    allow(Process).to receive(:fork)
    expect(screen.send(:open_container_program, { init_pid: 123 }) { ['top'] }).to be_nil
    expect(Process).not_to have_received(:fork)
  end

  describe '#open_container_program' do
    let(:namespace_sys) { instance_double(OsCtl::Lib::Sys, fork_in_pid_namespace_supported?: true) }
    let(:ns) { StringIO.new }
    let(:ct) { { init_pid: 123 } }

    before do
      setup_screen(netif: false, zfs: false)
      allow(OsCtl::Lib::Sys).to receive(:new).and_return(namespace_sys)
      allow(File).to receive(:open).with('/proc/123/ns/pid', 'r').and_return(ns)
      allow(screen.send(:model_thread)).to receive(:current_run?).with(ct, pid_namespace: ns).and_return(true)
    end

    it 'refuses a create-only Ruby before opening the namespace or forking' do
      allow(namespace_sys).to receive(:fork_in_pid_namespace_supported?).and_return(false)
      expect(File).not_to receive(:open)
      expect(Process).not_to receive(:fork)
      expect { screen.send(:open_container_program, ct) { ['top'] } }.to raise_error(
        RuntimeError, /PID namespace entry support/
      )
    end

    it 'enters the pinned PID before payload mounts and preserves helper status' do
      events = []
      allow(screen.send(:model_thread)).to receive(:current_run?) do |_, pid_namespace:|
        events << [:recheck, pid_namespace]
        true
      end
      allow(Process).to receive(:fork) { |&block|
        events << :first_fork
        block.call
        101
      }
      allow(namespace_sys).to receive(:fork_in_pid_namespace).with(ns) do |_, &block|
        events << :enter_pid
        block.call
        202
      end
      allow(namespace_sys).to receive(:unshare_ns).with(OsCtl::Lib::Sys::CLONE_NEWNS) { events << [:new_mount, ns.closed?] }
      allow(namespace_sys).to receive(:mount_proc).with('/proc') { events << :proc }
      allow(Curses).to receive(:close_screen) { events << :close_screen }
      allow(Process).to receive(:exec).with('top', '-b') { events << :exec }
      status = instance_double(Process::Status, exitstatus: 7)
      allow(Process).to receive(:wait2).with(202) {
        events << :wait_child
        [202, status]
      }
      allow(screen).to receive(:exit).with(7) { events << :helper_status }
      expect(Process).not_to receive(:setsid)
      expect(Process).not_to receive(:setpgrp)

      expect(screen.send(:open_container_program, ct) { %w[top -b] }).to eq(101)
      expect(events).to eq([
                             [:recheck, ns], :first_fork, :enter_pid, [:new_mount, true], :proc,
                             :close_screen, :exec, :wait_child, :helper_status
                           ])
      expect(ns).to be_closed
    end

    it 'ignores disappearance only while opening the pinned handle' do
      allow(File).to receive(:open).with('/proc/123/ns/pid', 'r').and_raise(Errno::ESRCH)
      expect(Process).not_to receive(:fork)
      expect(screen.send(:open_container_program, ct) { ['top'] }).to be_nil
    end

    it 'does not swallow a namespace-entry error as an identity race' do
      allow(Process).to receive(:fork).and_yield
      allow(namespace_sys).to receive(:fork_in_pid_namespace).with(ns).and_raise(Errno::ESRCH)
      expect { screen.send(:open_container_program, ct) { ['top'] } }.to raise_error(Errno::ESRCH)
      expect(ns).to be_closed
    end

    it 'closes the pinned helper FD on entry failure without changing mounts' do
      allow(Process).to receive(:fork).and_yield
      allow(namespace_sys).to receive(:fork_in_pid_namespace).with(ns).and_raise(Errno::EPERM)
      expect(namespace_sys).not_to receive(:unshare_ns)
      expect { screen.send(:open_container_program, ct) { ['top'] } }.to raise_error(Errno::EPERM)
      expect(ns).to be_closed
    end

    it 'maps signal termination to a failed helper status' do
      allow(Process).to receive(:fork).and_yield.and_return(101)
      allow(namespace_sys).to receive(:fork_in_pid_namespace).with(ns).and_return(202)
      status = instance_double(Process::Status, exitstatus: nil)
      allow(Process).to receive(:wait2).with(202).and_return([202, status])
      expect(screen).to receive(:exit).with(1)
      screen.send(:open_container_program, ct) { ['top'] }
      expect(ns).to be_closed
    end
  end

  it 'keeps host program fork, outer wait and screen restoration independent of namespace support' do
    screen.instance_variable_set(:@current_row, 0)
    screen.instance_variable_set(:@view_offset, 0)
    screen.instance_variable_set(:@containers, [{ id: '[host]' }])
    stdscr = double('keypad=': nil)
    allow(Curses).to receive_messages(close_screen: nil, init_screen: nil, start_color: nil,
                                      crmode: nil, stdscr: stdscr, curs_set: nil, clear: nil)
    allow(Process).to receive(:fork).and_yield.and_return(101)
    expect(Process).to receive(:exec).with('top')
    expect(Process).to receive(:wait).with(101)
    expect(OsCtl::Lib::Sys).not_to receive(:new)
    screen.send(:selection_open_program) { ['top'] }
    expect(Curses).to have_received(:init_screen)
  end

  it 'renders a relaunch instruction when event monitoring is lost' do
    setup_screen(netif: false, zfs: false)
    allow(Curses).to receive_messages(lines: 17, setpos: nil, addstr: nil, refresh: nil, attron: nil, attroff: nil, color_pair: 0)
    screen.instance_variable_set(:@containers, [])
    screen.send(:render, Time.at(1), nil, { containers: [], invalid_reason: 'monitor_unavailable' })
    expect(Curses).to have_received(:addstr).with('Event monitoring lost. Relaunch ct top.')
  end

  it 'renders incomplete null core and optional row values as unknown' do
    setup_screen(netif: true, zfs: true)
    allow(Curses).to receive(:addstr)
    allow(Curses).to receive(:attron)
    allow(Curses).to receive(:attroff)
    screen.instance_variable_set(:@sort_index, 0)
    row = { id: '[host]', cpu_usage: nil, memory: nil, nproc: nil, loadavg: nil,
            tx: nil, rx: nil, zfsio: nil }
    expect { screen.send(:print_row, row) }.not_to raise_error
    expect(Curses).to have_received(:addstr).with(a_string_including('-')).at_least(:once)
  end

  describe 'finite namespace helper', if: ENV['LIBOSCTL_PID_NAMESPACE_TESTS'] == '1' do
    include NamespaceProcessHelpers

    it 'executes in the pinned PID/private proc view and leaves the runner namespaces unchanged' do
      runner = %w[pid pid_for_children mnt].map { |n| File.readlink("/proc/self/ns/#{n}") }
      # Curses has not been initialized in this finite process test. Actual
      # interactive terminal behavior remains a separate integration boundary.
      allow(Curses).to receive(:close_screen)
      result = in_owned_process do
        with_live_pid_namespace do |_sys, io, init|
          target = File.readlink("/proc/#{init}/ns/pid")
          reader, writer = IO.pipe
          writer.close_on_exec = false
          model = Object.new
          model.define_singleton_method(:current_run?) do |ct, pid_namespace:|
            ct[:init_pid] == init && pid_namespace.stat.ino == io.stat.ino
          end
          main = described_class.allocate
          main.instance_variable_set(:@model_thread, model)
          code = 'io = IO.for_fd(Integer(ARGV.fetch(0))); ' \
                 'io.write([Process.pid, File.readlink("/proc/self/ns/pid"), ' \
                 'File.read("/proc/self/status")[/^NSpid:.*$/]].join("|")); io.close'
          helper = main.send(:open_container_program, { init_pid: init }) do
            [RbConfig.ruby, '-e', code, writer.fileno.to_s]
          end
          writer.close
          _waited, status = Process.wait2(helper)
          output = reader.read
          reader.close
          [target, output, status.exitstatus]
        end
      end
      target, output, status = result
      pid, namespace, nspid = output.split('|')
      expect(status).to eq(0)
      expect(pid.to_i).to be > 1
      expect(namespace).to eq(target)
      expect(nspid.split.drop(1)).to eq([pid])
      expect(%w[pid pid_for_children mnt].map { |n| File.readlink("/proc/self/ns/#{n}") }).to eq(runner)
    end
  end
end
