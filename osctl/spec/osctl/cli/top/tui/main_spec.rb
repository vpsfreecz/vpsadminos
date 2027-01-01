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
    model_thread = double(mode: :realtime, netif_enabled?: netif, zfs_enabled?: zfs, iostat_enabled?: zfs,
                          connection_status: { state: 'retry', retry_at: nil, pending: 0, unconfirmed: 0 })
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
      expect(screen.send(:open_container_program, ct) { ['top'] }).to be_nil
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

    [Errno::EACCES, IOError].each do |error|
      it "refuses an unreadable namespace (#{error}) without launching another tool" do
        allow(File).to receive(:open).with('/proc/123/ns/pid', 'r').and_raise(error)
        expect(Process).not_to receive(:fork)
        expect(screen.send(:open_container_program, ct) { ['top'] }).to be_nil
      end
    end

    it 'closes the pinned handle on parent fork failure' do
      allow(Process).to receive(:fork).and_raise(Errno::EAGAIN)
      expect(Process).not_to receive(:exec)
      expect(screen.send(:open_container_program, ct) { ['htop'] }).to be_nil
      expect(ns).to be_closed
    end

    %i[unshare_ns mount_proc exec].each do |operation|
      it "fails closed when #{operation} cannot set up the selected process view" do
        allow(Process).to receive(:fork).and_yield
        allow(namespace_sys).to receive(:fork_in_pid_namespace).with(ns).and_yield
        allow(namespace_sys).to receive(:unshare_ns)
        allow(namespace_sys).to receive(:mount_proc)
        allow(Curses).to receive(:close_screen)
        receiver = operation == :exec ? Process : namespace_sys
        allow(receiver).to receive(operation).and_raise(Errno::EPERM)
        expect(Process).not_to receive(:exec) unless operation == :exec
        expect(screen).to receive(:exit).with(1).and_raise(SystemExit.new(1))
        expect { screen.send(:open_container_program, ct) { ['htop'] } }.to raise_error(SystemExit)
        expect(ns).to be_closed
      end
    end

    it 'exits the helper on namespace-entry failure without launching a host tool' do
      allow(Process).to receive(:fork).and_yield
      allow(namespace_sys).to receive(:fork_in_pid_namespace).with(ns).and_raise(Errno::ESRCH)
      expect(Process).not_to receive(:exec)
      expect(screen).to receive(:exit).with(1).and_raise(SystemExit.new(1))
      expect { screen.send(:open_container_program, ct) { ['top'] } }.to raise_error(SystemExit)
      expect(ns).to be_closed
    end

    it 'closes the pinned helper FD on entry failure without changing mounts' do
      allow(Process).to receive(:fork).and_yield
      allow(namespace_sys).to receive(:fork_in_pid_namespace).with(ns).and_raise(Errno::EPERM)
      expect(namespace_sys).not_to receive(:unshare_ns)
      expect(Process).not_to receive(:exec)
      expect(screen).to receive(:exit).with(1).and_raise(SystemExit.new(1))
      expect { screen.send(:open_container_program, ct) { ['top'] } }.to raise_error(SystemExit)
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

  it 'renders reconnect status when event monitoring is lost' do
    setup_screen(netif: false, zfs: false)
    allow(Curses).to receive_messages(lines: 17, clrtoeol: nil, setpos: nil, addstr: nil, refresh: nil, attron: nil, attroff: nil, color_pair: 0)
    screen.instance_variable_set(:@containers, [])
    screen.send(:render, Time.at(1), nil, { containers: [], invalid_reason: 'monitor_unavailable' })
    expect(Curses).to have_received(:addstr).with('osctld: reconnecting...')
  end

  it 'returns status text without choosing a title or spacer position' do
    setup_screen(netif: false, zfs: false)
    [120, 91, 75].each do |width|
      allow(Curses).to receive(:cols).and_return(width)
      expect(screen.send(:connection_notice)).to eq('osctld: reconnecting...')
    end
  end

  it 'distinguishes connecting, monotonic backoff, reconnecting and connected inventory recovery' do
    setup_screen(netif: false, zfs: false)
    status = { state: 'retry', retry_at: 20.0, pending: 0, unconfirmed: 0 }
    allow(screen.send(:model_thread)).to receive(:connection_status) { status }
    now = 17.2
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
    expect(screen.send(:connection_notice)).to eq('osctld: disconnected; reconnecting in 3s')
    now = 18.2
    expect(screen.send(:connection_notice)).to eq('osctld: disconnected; reconnecting in 2s')
    [20.0, 20.2].each do |time|
      now = time
      expect(screen.send(:connection_notice)).to eq('osctld: reconnecting...')
    end
    status[:retry_at] = nil
    expect(screen.send(:connection_notice)).to eq('osctld: reconnecting...')
    status[:state] = 'starting'
    expect(screen.send(:connection_notice)).to eq('osctld: connecting...')
    status[:retry_at] = 20.0
    now = 17.2
    expect(screen.send(:connection_notice)).to eq('osctld: starting; reconnecting in 3s')
    now = 20.0
    expect(screen.send(:connection_notice)).to eq('osctld: starting; reconnecting...')
    now = 17.2
    ['readiness unknown', 'pool readiness unknown'].each do |reason|
      status[:state] = reason
      expect(screen.send(:connection_notice)).to eq("osctld: #{reason}; reconnecting in 3s; verify imports, relaunch")
      now = 20.0
      expect(screen.send(:connection_notice)).to eq("osctld: #{reason}; reconnecting...; verify imports, relaunch")
      now = 17.2
    end
    status.update(state: 'syncing', retry_at: nil)
    expect(screen.send(:connection_notice)).to eq('osctld: connected; refreshing containers...')
    status.update(state: 'live', retry_at: nil)
    expect(screen.send(:connection_notice)).to be_nil
    status.update(pending: 1, unconfirmed: 2)
    expect(screen.send(:connection_notice)).to eq('osctld: connected; 1 pool pending')
    status[:pending] = 2
    expect(screen.send(:connection_notice)).to eq('osctld: connected; 2 pools pending')
    status[:pending] = 0
    expect(screen.send(:connection_notice)).to eq('osctld: connected; 2 CT unconfirmed')
    status[:unconfirmed] = 0
    expect(screen.send(:connection_notice)).to be_nil
  end

  it 'preserves all node loads through compact/wide redraws and clears old notices' do
    setup_screen(netif: false, zfs: false)
    status = { state: 'live', retry_at: nil, pending: 1, unconfirmed: 0 }
    allow(screen.send(:model_thread)).to receive(:connection_status) { status }
    allow(Curses).to receive_messages(lines: 12, refresh: nil, attron: nil, attroff: nil, color_pair: 0)
    position = [0, 0]
    writes = []
    cleared = []
    allow(Curses).to receive(:setpos) { |row, col| position = [row, col] }
    allow(Curses).to receive(:addstr) { |text| writes << [position, text] }
    allow(Curses).to receive(:clrtoeol) { cleared << position }
    screen.instance_variable_set(:@containers, [])
    data = { containers: [], loadavg: [1.23, 4.56, 7.89] }

    [75, 140, 75].each do |width|
      allow(Curses).to receive(:cols).and_return(width)
      status[:pending] = 1
      writes.clear
      screen.send(:render, Time.at(1), nil, data)
      _, title = writes.find { |_, text| text.include?(' ct top - ') }
      expect(title).to include('1.23', '4.56', '7.89')
      expect(title.length).to be < width
      notice_at, = writes.find { |_, text| text.include?('1 pool pending') }
      expect(notice_at.first).to eq(11)

      status[:pending] = 0
      writes.clear
      cleared.clear
      screen.send(:render, Time.at(1), nil, data)
      expect(writes.none? { |_, text| text.include?('pool pending') }).to be(true)
      expect(cleared).to include([notice_at.first, 0])
    end
  end

  it 'renders the 24-row footer and page without stdin, preserving the search cursor' do
    setup_screen(netif: false, zfs: false)
    allow(screen.send(:model_thread)).to receive(:connection_status).and_return(state: 'live', pending: 0, unconfirmed: 0)
    allow(Curses).to receive_messages(cols: 140, lines: 24, attron: nil, attroff: nil, color_pair: 0)
    events = []
    position = nil
    allow(Curses).to receive(:setpos) { |row, col| events << [:position, position = [row, col]] }
    allow(Curses).to receive(:addstr) { |text| events << [:text, position, text] }
    allow(Curses).to receive(:clrtoeol) { events << [:clear, position] }
    allow(Curses).to receive(:refresh) { events << [:refresh] }
    expect($stdin).not_to receive(:raw)
    expect($stdin).not_to receive(:getc)
    expect($stdin).not_to receive(:read)
    rows = 30.times.map { |i| { pool: 'tank', id: "ct#{i}" } }
    screen.instance_variable_set(:@containers, rows)
    screen.instance_variable_set(:@highlighted_cts, [])
    screen.instance_variable_set(:@current_row, 0)
    screen.instance_variable_set(:@view_page, 1)
    screen.instance_variable_set(:@sort_index, 0)

    ['', 'ct'].each do |search|
      events.clear
      screen.instance_variable_set(:@search_string, search)
      screen.instance_variable_set(:@search_input, !search.empty?)
      screen.send(:render, Time.at(1), nil, { containers: rows, loadavg: [1.23, 4.56, 7.89] })
      offset = screen.instance_variable_get(:@view_offset)
      expect(offset).to be > 0
      footer = events.drop(events.index([:clear, [23, 0]]))
      expect(footer.first).to eq([:clear, [23, 0]])
      if search.empty?
        expect(footer[1]).to eq([:text, [23, 0], "Selected container: tank:ct#{offset}"])
      else
        expect(footer[1]).to eq([:text, [23, 0], 'Search: ct'])
        expect(footer[-2]).to eq([:position, [23, 'Search: ct'.length]])
      end
      page = footer.find { |event| event.first == :text && event.last.match?(%r{^\[\d+-\d+/30\]$}) }
      expect(page).not_to be_nil
      expect(page[1]).to eq([23, 140 - page.last.length])
      expect(footer.count { |event| event.first == :clear }).to eq(1)
      expect(footer.last).to eq([:refresh])
    end
  end

  ['readiness unknown', 'pool readiness unknown'].each do |reason|
    it "renders #{reason}, retry countdown and relaunch guidance without hiding loads" do
      setup_screen(netif: false, zfs: false)
      status = { state: reason, retry_at: 20.0, pending: 0, unconfirmed: 0 }
      allow(screen.send(:model_thread)).to receive(:connection_status) { status }
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(17.2, 18.2)
      allow(Curses).to receive_messages(lines: 12, refresh: nil, attron: nil, attroff: nil, color_pair: 0, clrtoeol: nil)
      position = [0, 0]
      writes = []
      allow(Curses).to receive(:setpos) { |row, col| position = [row, col] }
      allow(Curses).to receive(:addstr) { |text| writes << [position, text] }
      screen.instance_variable_set(:@containers, [])

      [75, 140].each_with_index do |width, index|
        allow(Curses).to receive(:cols).and_return(width)
        writes.clear
        screen.send(:render, Time.at(1), nil, { containers: [], loadavg: [1.23, 4.56, 7.89] })
        _, title = writes.find { |_, text| text.include?(' ct top - ') }
        expect(title).to include('1.23', '4.56', '7.89')
        at, notice = writes.find { |_, text| text.include?('verify imports, relaunch') }
        expect(notice).to include('unknown', "in #{3 - index}s; verify imports, relaunch")
        expect(notice).to match(/reconnect(?:ing)? in/)
        expect(notice.length).to be < width
        expect(at.first).to eq(11)
      end
    end
  end

  it 'keeps exact bare IDs and widths through loss, refresh, pending pools and rediscovery without moving rows' do
    setup_screen(netif: false, zfs: false)
    status = { state: 'live', retry_at: nil, pending: 1, unconfirmed: 2 }
    allow(screen.send(:model_thread)).to receive(:connection_status) { status }
    allow(Curses).to receive_messages(lines: 12, refresh: nil, attron: nil, attroff: nil, color_pair: 0, clrtoeol: nil)
    position = [0, 0]
    writes = []
    allow(Curses).to receive(:setpos) { |row, col| position = [row, col] }
    allow(Curses).to receive(:addstr) { |text| writes << [position, text] }
    retained = { pool: 'tank', id: 'abcdefghijklmnop', unconfirmed: true }
    rows = [{ pool: 'tank', id: 'confirmed', unconfirmed: false }, retained,
            { pool: 'waiting', id: 'pending', unconfirmed: true }] +
           4.times.map { |i| { pool: 'tank', id: "extra-#{i}" } }
    selection = screen.send(:row_key, retained)
    screen.instance_variable_set(:@containers, rows)
    screen.instance_variable_set(:@selection_key, selection)
    screen.instance_variable_set(:@highlighted_cts, [selection])
    screen.instance_variable_set(:@view_page, 0)
    screen.instance_variable_set(:@sort_index, 0)

    [[75, 'retry'], [140, 'syncing'], [75, 'live']].each do |width, state|
      status[:state] = state
      allow(Curses).to receive(:cols).and_return(width)
      screen.instance_variable_set(:@header, nil)
      screen.instance_variable_set(:@modules, nil)
      retained[:unconfirmed] = true
      writes.clear
      screen.send(:render, Time.at(1), nil, { containers: rows, loadavg: [1, 2, 3] })
      expect(writes.any? { |_, text| text.include?('pool pending') }).to eq(state == 'live')
      expect(writes.any? { |_, text| text.include?('? unconfirmed') }).to be(false)
      expect(writes.map(&:last)).to include('confirmed      ', 'abcdefghijkl.. ', 'pending        ')
      expect(writes.map(&:last)).not_to include('?abcdefghijk.. ', '?pending       ')
      row_at, = writes.find { |_, text| text == 'abcdefghijkl.. ' }
      rendered = writes.select { |at, _| at == row_at }.map(&:last).join
      expect(rendered.length).to eq(width)
      window = %i[@view_offset @view_page_max @view_page].map { |var| screen.instance_variable_get(var) }
      expect(window[1]).to be > 0
      expect(screen.instance_variable_get(:@current_row)).to eq(1)

      retained[:unconfirmed] = false
      status.update(state: 'live', pending: 0, unconfirmed: 0)
      writes.clear
      screen.send(:render, Time.at(1), nil, { containers: rows, loadavg: [1, 2, 3] })
      expect(writes.map(&:last)).to include('abcdefghijkl.. ', 'pending        ')
      expect(writes.map(&:last).join).not_to include('osctld:')
      expect(writes.map(&:last)).not_to include('?abcdefghijk.. ')
      expect(%i[@view_offset @view_page_max @view_page].map { |var| screen.instance_variable_get(var) }).to eq(window)
      expect(screen.instance_variable_get(:@selection_key)).to eq(selection)
      expect(screen.instance_variable_get(:@current_row)).to eq(1)
      expect(screen.instance_variable_get(:@highlighted_cts)).to eq([selection])
      expect(retained[:id]).to eq('abcdefghijklmnop')
      status.update(pending: 1, unconfirmed: 2)
    end
  end

  it 'preserves table capacity in every connection state and across the short/tall boundary' do
    setup_screen(netif: true, zfs: true)
    status = { state: 'retry', retry_at: nil, pending: 0, unconfirmed: 0 }
    allow(screen.send(:model_thread)).to receive(:connection_status) { status }
    allow(Curses).to receive_messages(setpos: nil, clrtoeol: nil, addstr: nil, refresh: nil, attron: nil, attroff: nil, color_pair: 0)
    rows = 30.times.map { |i| { id: "ct#{i}" } }
    screen.instance_variable_set(:@containers, rows)
    screen.instance_variable_set(:@enable_procs, true)
    screen.instance_variable_set(:@highlighted_cts, [])
    screen.instance_variable_set(:@view_page, 0)
    shown = []
    allow(screen).to receive(:print_row) { |ct| shown << ct }
    [[75, 12, 3], [80, 24, 10], [140, 24, 8], [140, 30, 14], [75, 17, 8], [75, 18, 4], [75, 17, 8]].each do |width, height, capacity|
      allow(Curses).to receive_messages(cols: width, lines: height)
      screen.instance_variable_set(:@header, nil)
      screen.instance_variable_set(:@modules, nil)
      %w[retry syncing live].each do |state|
        status[:state] = state
        shown.clear
        screen.send(:render, Time.at(1), Hash.new(0), { containers: rows, loadavg: [1, 2, 3] })
        expect(shown.size).to eq(capacity), "#{width}x#{height} #{state}: #{shown.size} slots, expected #{capacity}"
        expect(screen.send(:max_rows)).to eq(capacity)
      end
    end
    screen.instance_variable_set(:@enable_procs, false)
    allow(screen.send(:model_thread)).to receive_messages(netif_enabled?: false, zfs_enabled?: false, iostat_enabled?: false)
    screen.instance_variable_set(:@header, nil)
    screen.instance_variable_set(:@modules, nil)
    allow(Curses).to receive_messages(cols: 75, lines: 12)
    shown.clear
    screen.send(:render, Time.at(1), Hash.new(0), { containers: rows })
    expect(shown.size).to eq(5)
    expect(screen.send(:max_rows)).to eq(5)
  end

  it 'shares a cleared footer with a bounded search tail and page while status changes on held data' do
    setup_screen(netif: false, zfs: false)
    status = { state: 'pool readiness unknown', retry_at: 20, pending: 0, unconfirmed: 1 }
    allow(screen.send(:model_thread)).to receive(:connection_status) { status }
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(17)
    allow(Curses).to receive_messages(attron: nil, attroff: nil, color_pair: 0)
    screen.instance_variable_set(:@paused, true)
    screen.instance_variable_set(:@search_input, true)
    search = 'very-long-search-' * 10
    screen.instance_variable_set(:@search_string, search)
    position = nil
    writes = []
    clears = []
    allow(Curses).to receive(:setpos) { |row, col| position = [row, col] }
    allow(Curses).to receive(:addstr) { |text| writes << [position, text] }
    allow(Curses).to receive(:clrtoeol) { clears << position }
    [[75, 12], [140, 24], [75, 17], [140, 18]].each do |width, height|
      allow(Curses).to receive_messages(cols: width, lines: height)
      writes.clear
      clears.clear
      screen.send(:footer, [10, 5, 30])
      expect(clears).to eq([[height - 1, 0]])
      left = writes.first.last
      expect(left).to start_with('Search: ')
      expect(search).to end_with(left.delete_prefix('Search: '))
      expect(writes.map(&:last).join).to match(/reconnect(?:ing)? in 3s; verify imports, relaunch/)
      expect(writes.last).to eq([[height - 1, width - '[11-15/30]'.length], '[11-15/30]'])
      expect(position).to eq([height - 1, left.length])
      writes.each_cons(2) { |(a, text), (b, _)| expect(a.last + text.length).to be < b.last }
      expect(screen.instance_variable_get(:@search_string)).to eq(search)
      expect(screen.send(:paused?)).to be(true)
    end
    status.update(state: 'live', retry_at: nil, unconfirmed: 0)
    screen.instance_variable_set(:@search_input, false)
    screen.instance_variable_set(:@search_string, '')
    screen.instance_variable_set(:@containers, [])
    writes.clear
    screen.send(:footer, [0, 0, 0])
    expect(writes.map(&:last).join).to include('Selected container: none')
    expect(writes.map(&:last).join).not_to include('osctld', 'reconnect', 'unconfirmed')
  end

  it 'redraws held compact and resized footers through recovery without stale suffixes or losing search and selection' do
    setup_screen(netif: false, zfs: false)
    status = { state: 'retry', retry_at: 20, pending: 0, unconfirmed: 0 }
    model_thread = screen.send(:model_thread)
    status_reads = 0
    allow(model_thread).to receive(:connection_status) do
      status_reads += 1
      status
    end
    now = 17.2
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC) { now }
    allow(Curses).to receive_messages(attron: nil, attroff: nil, color_pair: 0)
    screen.instance_variable_set(:@paused, true)
    screen.instance_variable_set(:@search_input, true)
    search = 'very-long-search-' * 10
    screen.instance_variable_set(:@search_string, search)
    screen.instance_variable_set(:@containers, [{ pool: 'tank', id: 'ct10' }])
    screen.instance_variable_set(:@view_offset, 0)
    screen.instance_variable_set(:@current_row, 0)
    position = nil
    writes = []
    line = ''
    allow(Curses).to receive(:setpos) { |row, col| position = [row, col] }
    allow(Curses).to receive(:clrtoeol) { line[position.last..] = ' ' * (Curses.cols - position.last) }
    allow(Curses).to receive(:addstr) do |text|
      writes << [position, text]
      line[position.last, text.length] = text
      position = [position.first, position.last + text.length]
    end
    [[75, 12], [140, 24]].each do |width, height|
      allow(Curses).to receive_messages(cols: width, lines: height)
      line = 'X' * width
      frames = [
        ['retry', 17.2, 0, 0, 'disconnected; reconnecting in 3s'],
        ['retry', 18.2, 0, 0, 'disconnected; reconnecting in 2s'],
        ['retry', 20.0, 0, 0, 'reconnecting...'],
        ['syncing', 20.0, 0, 0, 'connected; refreshing containers...'],
        ['live', 20.0, 1, 2, 'connected; 1 pool pending'],
        ['live', 20.0, 0, 2, 'connected; 2 CT unconfirmed'],
        ['live', 20.0, 0, 0, nil]
      ]
      frames.each do |state, time, pending, unconfirmed, expected|
        status.update(state: state, pending: pending, unconfirmed: unconfirmed)
        now = time
        prior_reads = status_reads
        writes.clear
        screen.send(:footer, [10, 5, 30])
        expect(status_reads).to eq(prior_reads + 1)
        left = writes.first.last
        expect(left).to start_with('Search: ')
        expect(search).to end_with(left.delete_prefix('Search: '))
        if expected
          fitted = width == 75 && state == 'syncing' ? expected : "osctld: #{expected}"
          expect(writes[1].last).to eq(fitted)
        else
          expect(writes.size).to eq(2)
        end
        expect(writes.last).to eq([[height - 1, width - '[11-15/30]'.length], '[11-15/30]'])
        expect(position).to eq([height - 1, left.length])
        writes.each_cons(2) { |(a, text), (b, _)| expect(a.last + text.length).to be < b.last }
        # A persistent row must contain only this redraw, not the longer prior notice.
        current = ' ' * width
        writes.each { |(_, col), text| current[col, text.length] = text }
        expect(line).to eq(current)
        expect(screen.instance_variable_get(:@search_string)).to eq(search)
        expect(screen.send(:paused?)).to be(true)
      end
    end
    screen.instance_variable_set(:@search_input, false)
    screen.instance_variable_set(:@search_string, '')
    writes.clear
    screen.send(:footer, [10, 5, 30])
    expect(writes.first.last).to eq('Selected container: tank:ct10')
    expect(line).not_to include('osctld:', 'reconnect', 'refreshing', 'pending', 'unconfirmed')
  end

  it 'shortens whole reconnect and refreshing phrases before clipping a crowded footer' do
    setup_screen(netif: false, zfs: false)
    status = { state: 'retry', retry_at: 20, pending: 0, unconfirmed: 0 }
    allow(screen.send(:model_thread)).to receive(:connection_status) { status }
    allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(17.2)
    allow(Curses).to receive_messages(cols: 75, lines: 12, clrtoeol: nil, attron: nil, attroff: nil, color_pair: 0)
    screen.instance_variable_set(:@search_input, true)
    screen.instance_variable_set(:@search_string, 'very-long-search-' * 10)
    position = nil
    writes = []
    allow(Curses).to receive(:setpos) { |row, col| position = [row, col] }
    allow(Curses).to receive(:addstr) { |text| writes << [position, text] }
    { 'retry' => 'disconnected; reconnect in 3s', 'syncing' => 'connected; refreshing' }.each do |state, expected|
      status[:state] = state
      writes.clear
      screen.send(:footer, [1_000_000_000, 5, 9_999_999_999])
      expect(writes[1].last).to eq(expected)
      expect(writes.last.last).to eq('[1000000001-1000000005/9999999999]')
      writes.each_cons(2) { |(a, text), (b, _)| expect(a.last + text.length).to be < b.last }
      expect(position).to eq([11, writes.first.last.length])
    end
  end

  it 'marks retained counts and residuals approximate without changing independent node totals' do
    setup_screen(netif: false, zfs: false)
    allow(Curses).to receive_messages(cols: 75, setpos: nil, attron: nil, attroff: nil)
    text = []
    allow(Curses).to receive(:addstr) { |value| text << value }
    screen.send(:status_bar, 1, Time.at(1), nil, { state_counts_approximate: true, state_counts: { 'running' => 1, 'unknown' => 1 } })
    counts = text.join.split('Containers:~').last
    expect(counts).to include('  2 total', '  1 run', '  1 unk')
    expect(counts.length + 'Containers:~'.length).to be <= 75
    text.clear
    screen.instance_variable_set(:@sort_index, 0)
    screen.send(:print_row, { id: '[host]', approximate: true, memory: 1024, nproc: 3, cpu_usage: 10, loadavg: [1, 2, 3] })
    expect(text.join).to include('~1.0K', '~3', '~10')
    expect(text.join).not_to include('~1.00')
  end

  it 'renders available ARC gauges while rate counters are warming after a gap' do
    setup_screen(netif: false, zfs: true)
    allow(Curses).to receive_messages(setpos: nil, attron: nil, attroff: nil)
    text = []
    allow(Curses).to receive(:addstr) { |value| text << value }
    arcstats = { arc: { c_max: 100, c: 80, size: 70, hit_rate: nil, misses: nil },
                 l2arc: { size: 60, asize: 50, hit_rate: nil, misses: nil } }
    expect { screen.send(:status_bar, 1, Time.at(1), nil, { zfs: { arcstats: } }) }.not_to raise_error
    expect(text.join).to include('ARC:', 'L2ARC:', '70', '60', '-')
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
