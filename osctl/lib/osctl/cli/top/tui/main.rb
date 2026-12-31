require 'curses'
require 'libosctl'
require 'osctl/cli/top/tui/screen'

module OsCtl::Cli::Top
  class Tui::Main < Tui::Screen
    include OsCtl::Lib::Utils::Humanize

    MIN_COLS = 75
    MIN_LINES = 12
    MIN_STATS_LINES = MIN_LINES + 6

    class Module
      attr_reader :name, :header_fmts, :header_labels, :row_fmt, :row_values,
                  :sortable_fields, :stats_iostat_values

      def initialize(name:, header_fmts:, header_labels:, row_fmt:, row_values:, sortable_fields: [], stats_iostat_values: nil)
        @name = name
        @header_fmts = header_fmts
        @header_labels = header_labels
        @row_fmt = row_fmt
        @row_values = row_values
        @sortable_fields = sortable_fields
        @stats_iostat_values = stats_iostat_values || proc { ['-'] * row_fmt.length }
      end
    end

    def initialize(model, rate, enable_procs: true)
      super()

      if Curses.cols < MIN_COLS || Curses.lines < MIN_LINES
        raise "Terminal #{Curses.cols}x#{Curses.lines} is too small, " \
              "minimum required size is #{MIN_COLS}x#{MIN_LINES}"
      end

      @rate = rate
      @last_cols = Curses.cols
      @containers = []
      @last_count = nil
      @sort_index = 0
      @sort_desc = true
      @current_row = nil
      @view_page = 0
      @search_string = ''
      @highlighted_cts = []
      @status_bar_cols = 0
      @model_thread = Tui::ModelThread.new(model, rate)
      @model_thread.start
      @enable_procs = enable_procs
      if enable_procs
        @procs_thread = Tui::ProcessThread.new(rate)
        @procs_thread.start
      end
      @last_measurement = nil
      @last_generation = -1
      @last_procs_check = nil
      @last_mode = model_thread.mode
    end

    def stop
      return if @stopped

      @stopped = true
      model_thread.stop
      procs_thread.stop if enable_procs
    end

    def open
      empty_data = { containers: [] }
      data = { containers: [] }
      procs_stats, @last_procs_check = enable_procs && procs_thread.get_stats

      # Initial render
      render(Time.now, procs_stats, empty_data) if last_generation == -1

      # At each loop pass, model is queried for data, unless `hold_data` is
      # greater than zero. In that case, `hold_data` is decremented by 1
      # on each pass.
      hold_data = 0

      loop do
        now = Time.now

        if last_generation != model_thread.generation \
           && (!last_data || hold_data == 0) \
           && !paused?
          data = get_data

        elsif hold_data > 0
          hold_data -= 1
          data = last_data
        end

        @containers =
          if search_active?
            data[:containers].select { |ct| ct[:id].include?(search_string) }
          else
            data[:containers]
          end

        if last_mode != model_thread.mode
          @header = nil
          Curses.clear
          @last_mode = model_thread.mode
        elsif last_count != @containers.count
          Curses.clear
        end

        self.last_count = @containers.count

        if enable_procs && !paused?
          procs_stats, @last_procs_check = procs_thread.get_stats
        end

        if @last_cols != Curses.cols
          @header = nil
          @modules = nil
          @last_cols = Curses.cols
        end

        render(now, procs_stats, data)
        Curses.timeout = [rate, 1].min * 1000
        input = Curses.getch

        if search_in_focus?
          case input
          when Curses::Key::ENTER, Tui::Key::ENTER
            search_end_focus
          when Tui::Key::ESCAPE
            search_cancel
          when Curses::Key::BACKSPACE, Tui::Key::BACKSPACE
            search_chop
          else
            if input && input.is_a?(String)
              search_add(input)
              Curses.clear
            end
          end

          next
        end

        case input
        when 'q'
          return

        when Curses::Key::LEFT, '<'
          Curses.clear
          sort_next(-1)
          run_sort

        when Curses::Key::RIGHT, '>'
          Curses.clear
          sort_next(+1)
          run_sort

        when Curses::Key::UP
          selection_up
          hold_data = 1

        when Curses::Key::DOWN
          selection_down
          hold_data = 1

        when ' '
          selection_highlight

        when Curses::Key::ENTER, Tui::Key::ENTER, 't'
          selection_open_top

        when Curses::Key::NPAGE # Page Down
          Curses.clear
          view_page_down

        when Curses::Key::PPAGE # Page Up
          Curses.clear
          view_page_up

        when Curses::Key::HOME
          Curses.clear
          view_page_reset

        when Curses::Key::END
          Curses.clear
          view_page_end

        when 'h'
          selection_open_htop

        when 'r', 'R'
          Curses.clear
          sort_inverse
          run_sort

        when 'm'
          modes = Model::MODES
          i = modes.index(mode)

          model_thread.mode = if i + 1 >= modes.count
                                modes[0]

                              else
                                modes[i + 1]
                              end

        when 'p'
          paused? ? unpause : pause

        when '/'
          search_start_focus

        when '?'
          return Tui::Help.new(self)

        when Curses::Key::RESIZE
          @modules = nil
          Curses.clear
        end
      end
    end

    protected

    attr_reader :rate, :model_thread, :procs_thread, :highlighted_cts, :last_measurement, :last_generation, :last_procs_check, :last_mode, :view_page, :view_page_max, :enable_procs, :search_string
    attr_accessor :last_count, :last_data, :current_row

    def setup_modules
      return if @modules

      @modules = []

      @modules << Module.new(
        name: 'ctid',
        header_fmts: ['%-14s'] * 3,
        header_labels: [
          ['Container ID'],
          [''],
          ['']
        ],
        row_fmt: ['%-14s'],
        row_values: proc do |ct|
          [format_ctid(ct[:id], unconfirmed: ct[:unconfirmed])]
        end
      )

      @modules << Module.new(
        name: 'cpu',
        header_fmts: ['%9s'] * 3,
        header_labels: [
          ['CPU'],
          [''],
          ['']
        ],
        row_fmt: ['%9s'],
        row_values: proc do |ct|
          value = rt? ? ct[:cpu_usage] : ct[:cpu_us]
          cpu = if value.nil?
                  '-'
                else
                  (rt? ? format_percent(value) : humanize_time_us(value)).to_s
                end
          cpu << "/#{ct[:cpu_package_inuse]}" if !value.nil? && ct[:cpu_package_inuse]
          [cpu]
        end,
        sortable_fields: proc do
          rt? ? :cpu_usage : :cpu_us
        end
      )

      @modules << Module.new(
        name: 'memory',
        header_fmts: ['%8s'] * 3,
        header_labels: [
          ['Memory'],
          [''],
          ['']
        ],
        row_fmt: ['%8s'],
        row_values: proc do |ct|
          [ct[:memory].nil? ? '-' : humanize_data(ct[:memory])]
        end,
        sortable_fields: :memory
      )

      @modules << Module.new(
        name: 'proc',
        header_fmts: ['%6s'] * 3,
        header_labels: [
          ['Proc'],
          [''],
          ['']
        ],
        row_fmt: ['%6s'],
        row_values: proc do |ct|
          [ct[:nproc]]
        end,
        sortable_fields: :nproc
      )

      if model_thread.zfs_enabled? && Curses.cols >= 114
        @modules << Module.new(
          name: 'zfsio',
          header_fmts: ['%27s', '%13s %13s', '%6s %6s %6s %6s'],
          header_labels: proc do
            [
              ['ZFSIO          '],
              ['Read   ', 'Write   '],
              ['Bytes', rt? ? 'IOPS' : 'IO', 'Bytes', rt? ? 'IOPS' : 'IO']
            ]
          end,
          row_fmt: ['%6s'] * 4,
          row_values: proc do |ct|
            [
              humanize_data(ct[:zfsio][:bytes][:r]),
              humanize_number(ct[:zfsio][:ios][:r]),
              humanize_data(ct[:zfsio][:bytes][:w]),
              humanize_number(ct[:zfsio][:ios][:w])
            ]
          end,
          sortable_fields: [
            %i[zfsio bytes r],
            %i[zfsio ios r],
            %i[zfsio bytes w],
            %i[zfsio ios w]
          ],
          stats_iostat_values: proc do |iostat|
            [
              humanize_data(iostat[:bytes_read]),
              humanize_data(iostat[:io_read]),
              humanize_data(iostat[:bytes_written]),
              humanize_data(iostat[:io_written])
            ]
          end
        )
      end

      if model_thread.netif_enabled?
        @modules <<
          if compact?
            Module.new(
              name: 'network',
              header_fmts: ['%18s', '', '%8s %8s'],
              header_labels: proc do
                [
                  ['Network     '],
                  [],
                  rt? ? ['TX bps', 'RX bps'] : ['TX bytes', 'RX bytes']
                ]
              end,
              row_fmt: ['%8s'] * 2,
              row_values: proc do |ct|
                [
                  humanize_data(rt? ? ct[:tx][:bytes] * 8 : ct[:tx][:bytes]),
                  humanize_data(rt? ? ct[:rx][:bytes] * 8 : ct[:rx][:bytes])
                ]
              end,
              sortable_fields: [
                %i[tx bytes],
                %i[rx bytes]
              ]
            )
          else
            Module.new(
              name: 'network',
              header_fmts: ['%27s', '%13s %13s', '%6s %6s %6s %6s'],
              header_labels: proc do
                [
                  ['Network        '],
                  ['TX    ', 'RX    '],
                  rt? ? %w[bps pps bps pps] : %w[Bytes Packet Bytes Packet]
                ]
              end,
              row_fmt: ['%6s'] * 4,
              row_values: proc do |ct|
                [
                  humanize_data(rt? ? ct[:tx][:bytes] * 8 : ct[:tx][:bytes]),
                  humanize_data(ct[:tx][:packets]),
                  humanize_data(rt? ? ct[:rx][:bytes] * 8 : ct[:rx][:bytes]),
                  humanize_data(ct[:rx][:packets])
                ]
              end,
              sortable_fields: [
                %i[tx bytes],
                %i[tx packets],
                %i[rx bytes],
                %i[rx packets]
              ]
            )
          end

      end

      @modules <<
        if compact?
          Module.new(
            name: 'loadavg',
            header_fmts: ['%12s', '', '%5s %5s'],
            header_labels: [
              ['LoadAvg  '],
              [''],
              ['1m', '5m']
            ],
            row_fmt: ['%5s'] * 2,
            row_values: proc do |ct|
              [
                format_loadavg(ct[:loadavg][0]),
                format_loadavg(ct[:loadavg][1])
              ]
            end,
            sortable_fields: [
              [:loadavg, 0],
              [:loadavg, 1]
            ]
          )
        else
          Module.new(
            name: 'loadavg',
            header_fmts: ['%17s', '%17s', '%5s %5s %5s'],
            header_labels: [
              ['LoadAvg    '],
              [''],
              ['1m', '5m', '15m']
            ],
            row_fmt: ['%5s'] * 3,
            row_values: proc do |ct|
              [
                format_loadavg(ct[:loadavg][0]),
                format_loadavg(ct[:loadavg][1]),
                format_loadavg(ct[:loadavg][2])
              ]
            end,
            sortable_fields: [
              [:loadavg, 0],
              [:loadavg, 1],
              [:loadavg, 2]
            ]
          )
        end
    end

    def render(t, procs_stats, data)
      setup_modules

      Curses.setpos(0, 0)
      Curses.clrtoeol
      title = "#{File.basename($0)} ct top - #{t.strftime('%H:%M:%S')}"
      title += format(' [%.1fs]', last_measurement - t) if last_measurement

      lavg = data[:loadavg] ? format_loadavgs(data[:loadavg]) : '?'

      title += if compact?
                 " #{model_thread.mode}, loadavg #{lavg}"
               else
                 " #{model_thread.mode} mode, load average #{lavg}"
               end
      Curses.addstr(title)

      i = status_bar(1, t, procs_stats, data)
      if Curses.lines >= MIN_STATS_LINES
        Curses.setpos(i, 0)
        Curses.clrtoeol
        i += 1
      end

      Curses.attron(Curses.color_pair(1))
      i = header(i)
      j = 0
      Curses.attroff(Curses.color_pair(1))

      ct_count = @containers.length
      @view_offset, view_ct_count, @view_page_max, @view_page =
        view_window(ct_count, Curses.lines - [stats_rows, 1].max - i, view_page)
      shown_ct_count = [view_ct_count, ct_count - @view_offset].min
      visible = @containers[@view_offset, shown_ct_count]
      @current_row = visible.index { |ct| row_key(ct) == @selection_key } if @selection_key

      visible.each do |ct|
        Curses.setpos(i, 0)

        attr = if current_row == j && highlighted_cts.include?(row_key(ct))
                 Curses.color_pair(Tui::SELECTED_HIGHLIGHTED)

               elsif current_row == j
                 Curses.color_pair(Tui::SELECTED)

               elsif highlighted_cts.include?(row_key(ct))
                 Curses.color_pair(Tui::HIGHLIGHTED)

               end

        Curses.attron(attr) if attr
        print_row(ct)
        Curses.attroff(attr) if attr

        i += 1
        j += 1

        break if i >= (Curses.lines - [stats_rows, 1].max)
      end

      stats(data, [@view_offset, shown_ct_count, ct_count]) if Curses.lines >= MIN_STATS_LINES
      footer([@view_offset, shown_ct_count, ct_count])

      Curses.refresh
    end

    # Status is sampled on every redraw, independently of held measurements.
    def connection_notice
      status = model_thread.connection_status
      text = if status[:state] == 'live'
               if status[:pending] > 0
                 "connected; #{status[:pending]} pool#{status[:pending] == 1 ? '' : 's'} pending"
               elsif status[:unconfirmed] > 0
                 "connected; #{status[:unconfirmed]} CT unconfirmed"
               end
             elsif status[:state] == 'syncing'
               'connected; refreshing containers...'
             elsif status[:state] == 'starting' && !status[:retry_at]
               'connecting...'
             else
               seconds = status[:retry_at] && (status[:retry_at] - Process.clock_gettime(Process::CLOCK_MONOTONIC)).ceil
               waiting = seconds && seconds > 0
               reconnect = waiting ? "reconnecting in #{seconds}s" : 'reconnecting...'
               message = if status[:state] == 'retry'
                           waiting ? "disconnected; #{reconnect}" : reconnect
                         else
                           "#{status[:state]}; #{reconnect}"
                         end
               message += '; verify imports, relaunch' if ['readiness unknown', 'pool readiness unknown'].include?(status[:state])
               message
             end
      "osctld: #{text}" if text
    end

    def view_window(ct_count, row_count, page)
      row_count = [row_count, 0].max

      return [0, row_count, 0, 0] if row_count == 0 || ct_count <= row_count

      page_step = [row_count / 2, 1].max
      page_max = (ct_count - row_count).fdiv(page_step).ceil
      page = page.clamp(0, page_max)
      offset = [page_step * page, ct_count - row_count].min

      [offset, row_count, page_max, page]
    end

    def status_bar(orig_pos, t, procs_stats, data)
      pos = orig_pos
      @status_bar_cols = 0

      # Processes
      if enable_procs
        Curses.setpos(pos, 0)
        Curses.addstr('Tasks')
        Curses.addstr(format(' [%.1fs]', @last_procs_check - t)) if @last_procs_check
        Curses.addstr(': ')
        bold { Curses.addstr(format('%5d', procs_stats['TOTAL'])) }
        Curses.addstr(compact? ? ' tot, ' : ' total, ')
        bold { Curses.addstr(format('%3d', procs_stats['R'])) }
        Curses.addstr(compact? ? ' run, ' : ' running, ')
        bold { Curses.addstr(format('%3d', procs_stats['D'])) }
        Curses.addstr(compact? ? ' block, ' : ' blocked, ')
        bold { Curses.addstr(format('%5d', procs_stats['S'])) }
        Curses.addstr(compact? ? ' sleep, ' : ' sleeping, ')
        bold { Curses.addstr(format('%2d', procs_stats['T'])) }
        Curses.addstr(compact? ? ' stop, ' : ' stopped, ')
        bold { Curses.addstr(format('%2d', procs_stats['Z'])) }
        Curses.addstr(compact? ? ' zom' : ' zombie ')
        pos += 1
      end

      # CPU
      cpu = data[:cpu]

      Curses.setpos(pos, 0)
      Curses.addstr('%CPU: ')

      if cpu
        bold { Curses.addstr(format('%5.1f', format_percent(cpu[:user]))) }
        Curses.addstr(' us, ')
        bold { Curses.addstr(format('%5.1f', format_percent(cpu[:system]))) }
        Curses.addstr(' sy, ')
        bold { Curses.addstr(format('%5.1f', format_percent(cpu[:nice]))) }
        Curses.addstr(' ni, ')
        bold { Curses.addstr(format('%5.1f', format_percent(cpu[:idle]))) }
        Curses.addstr(' id, ')
        bold { Curses.addstr(format('%5.1f', format_percent(cpu[:iowait]))) }
        Curses.addstr(' wa, ')
        bold { Curses.addstr(format('%5.1f', format_percent(cpu[:irq]))) }
        Curses.addstr(' hi, ')
        bold { Curses.addstr(format('%5.1f', format_percent(cpu[:softirq]))) }
        Curses.addstr(' si')

      else
        Curses.addstr('calculating')
      end

      # Memory
      mem = data[:memory]

      Curses.setpos(pos += 1, 0)
      Curses.addstr('Memory: ')

      if mem
        bold { Curses.addstr(format('%8s', humanize_data(mem[:total]))) }
        Curses.addstr(' total, ')
        bold { Curses.addstr(format('%8s', humanize_data(mem[:free]))) }
        Curses.addstr(' free, ')
        bold { Curses.addstr(format('%8s', humanize_data(mem[:used]))) }
        Curses.addstr(' used, ')
        bold { Curses.addstr(format('%8s', humanize_data(mem[:buffers] + mem[:cached]))) }
        Curses.addstr(' buff/cache')

        if mem[:swap_total] > 0
          Curses.setpos(pos += 1, 0)
          Curses.addstr('Swap:   ')

          bold { Curses.addstr(format('%8s', humanize_data(mem[:swap_total]))) }
          Curses.addstr(' total, ')
          bold { Curses.addstr(format('%8s', humanize_data(mem[:swap_free]))) }
          Curses.addstr(' free, ')
          bold { Curses.addstr(format('%8s', humanize_data(mem[:swap_used]))) }
          Curses.addstr(' used')
        end

      else
        Curses.addstr('calculating')
      end

      if model_thread.zfs_enabled?
        # ZFS ARC
        arc = data.dig(:zfs, :arcstats, :arc)

        Curses.setpos(pos += 1, 0)
        Curses.addstr('ARC:    ')

        if arc
          bold { Curses.addstr(format('%8s', humanize_data(arc[:c_max]))) }
          Curses.addstr(' c_max, ')
          bold { Curses.addstr(format('%8s', humanize_data(arc[:c]))) }
          Curses.addstr(' c,    ')
          bold { Curses.addstr(format('%8s', humanize_data(arc[:size]))) }
          Curses.addstr(compact? ? ' s, ' : ' size, ')
          bold { Curses.addstr(arc[:hit_rate] ? format('%8.2f', format_percent(arc[:hit_rate])) : format('%8s', '-')) }
          Curses.addstr(compact? ? ' hit, ' : ' hitrate, ')
          bold { Curses.addstr(arc[:misses] ? format('%6d', arc[:misses]) : format('%6s', '-')) }
          Curses.addstr(compact? ? ' mis' : ' missed ')

        else
          Curses.addstr('calculating')
        end

        l2arc = data.dig(:zfs, :arcstats, :l2arc)

        if l2arc && l2arc[:size] > 0
          Curses.setpos(pos += 1, 0)
          Curses.addstr("L2ARC:  #{' ' * 16}")

          bold { Curses.addstr(format('%8s', humanize_data(l2arc[:size]))) }
          Curses.addstr(' size, ')
          bold { Curses.addstr(format('%8s', humanize_data(l2arc[:asize]))) }
          Curses.addstr(' asize,')
          bold { Curses.addstr(l2arc[:hit_rate] ? format('%8.2f', humanize_data(l2arc[:hit_rate])) : format('%8s', '-')) }
          Curses.addstr(' hitrate, ')
          bold { Curses.addstr(l2arc[:misses] ? format('%6d', l2arc[:misses]) : format('%6s', '-')) }
          Curses.addstr(' missed ')
        end

      end

      # Containers
      Curses.setpos(pos += 1, 0)
      Curses.addstr(data[:state_counts_approximate] ? 'Containers:~' : 'Containers: ')
      counts = data[:state_counts]
      states = %w[total starting running stopping stopped]
      states << 'unknown' if counts && counts.fetch('unknown', 0) > 0
      labels = if states.include?('unknown') && compact?
                 %w[total start run stopng stop unk]
               else
                 states
               end
      states.each_with_index do |state, i|
        count = counts && (state == 'total' ? counts.values.sum : counts.fetch(state, 0))
        bold { Curses.addstr(format('%3s', count || '-')) }
        Curses.addstr(" #{labels[i]}")
        Curses.addstr(', ') if i < states.length - 1
      end

      @status_bar_cols += pos - orig_pos + 1
      pos + 1
    end

    def header(pos)
      unless @header
        ret = []

        3.times do |i|
          next if i == 1 && compact?

          ret << format(
            @modules.map { |m| m.header_fmts[i] }.join(' '),
            *@modules.map do |m|
              labels = m.header_labels
              labels.is_a?(Proc) ? labels.call[i] : labels[i]
            end.flatten
          )
        end

        # Fill to the edge of the screen
        @header = ret.map do |line|
          padding = Curses.cols - line.size

          line << (' ' * padding) if padding > 0
          line << "\n"
        end
      end

      @header.each do |line|
        Curses.setpos(pos, 0)
        Curses.addstr(line)
        pos += 1
      end

      pos
    end

    def print_row(ct)
      # Special case for container ID as that is always visible
      Curses.addstr(format("#{@modules[0].row_fmt.join(' ')} ", *@modules[0].row_values.call(ct)))

      print_row_data(@modules[1..].map do |m|
        if (m.name == 'network' && (ct[:tx].nil? || ct[:rx].nil?)) ||
           (m.name == 'zfsio' && ct[:zfsio].nil?) || (m.name == 'loadavg' && ct[:loadavg].nil?)
          ['-'] * m.row_fmt.length
        else
          values = m.row_values.call(ct)
          if ct[:approximate] && m.name != 'loadavg'
            values.map { |value| value.to_s == '-' ? value : "~#{value}" }
          else
            values
          end
        end
      end.flatten)
    end

    def print_row_data(values)
      fmts = @modules[1..].map(&:row_fmt).flatten
      w = 15 # container ID is printed in {#print_row}

      fmts.zip(values).each_with_index do |pair, i|
        f, v = pair
        s = format("#{f} ", v)
        w += s.length

        Curses.attron(Curses::A_BOLD) if i == @sort_index
        Curses.addstr(s)
        Curses.attroff(Curses::A_BOLD) if i == @sort_index
      end

      # Fill space to the edge of the screen, needed for selected rows
      Curses.addstr(' ' * (Curses.cols - w)) if Curses.cols > w
    end

    def module_totals(mod, rows, data, include_host)
      fields = mod.sortable_fields
      fields = fields.call if fields.is_a?(Proc)
      fields = [fields] unless fields.is_a?(Array)
      rows = rows.reject { |ct| ct[:id] == '[host]' } unless include_host
      node = include_host && data[:node_totals]
      fields.map do |field|
        # Independent whole-system measurements need not be reconstructed from
        # container or residual rows.
        direct = node && lookup_field(node, field)
        next format_total(field, direct) if direct

        contributors = rows.reject { |ct| lookup_field(ct, field).nil? }
        if contributors.empty?
          next format_total(field, 0) if rows.empty? && data[:inventory_complete]

          next '-'
        end
        next '-' if contributors.map { |ct| ct[:column_windows]&.[](Array(field).first) }.uniq.size > 1

        reading = format_total(field, sum(contributors, field, true))
        data[:inventory_complete] && contributors.size == rows.size ? reading : "~#{reading}"
      end
    end

    def format_total(field, value)
      case Array(field).first
      when :cpu_usage then format_percent(value).to_s
      when :cpu_us then humanize_time_us(value).to_s
      when :memory then humanize_data(value).to_s
      when :loadavg then format_loadavg(value).strip
      when :tx, :rx
        humanize_data(rt? && field.last == :bytes ? value * 8 : value).to_s
      when :zfsio
        field.include?(:bytes) ? humanize_data(value).to_s : humanize_number(value).to_s
      else value.to_s
      end
    end

    def stats_rows
      return 0 if Curses.lines < MIN_STATS_LINES

      i = 5
      i += 1 if model_thread.iostat_enabled? && @modules.detect { |m| m.name == 'zfsio' }
      i
    end

    def stats(data, ct_view)
      cts = data[:containers]
      pos = stats_rows

      Curses.setpos(Curses.lines - pos, 0)
      pos -= 1
      Curses.addstr('─' * Curses.cols)
      # Curses.addstr('-' * Curses.cols)

      Curses.setpos(Curses.lines - pos, 0)
      pos -= 1
      Curses.addstr(format('%-14s ', 'Containers:'))
      print_row_data(@modules[1..].map { |m| module_totals(m, cts, data, false) }.flatten)

      Curses.setpos(Curses.lines - pos, 0)
      pos -= 1
      Curses.addstr(format('%-14s ', 'All:'))
      print_row_data(@modules[1..].map { |m| module_totals(m, cts, data, true) }.flatten)

      if model_thread.iostat_enabled? && @modules.detect { |m| m.name == 'zfsio' }
        iostat = data[:zfs] && data[:zfs][:iostat]

        Curses.setpos(Curses.lines - pos, 0)
        pos -= 1
        Curses.addstr(format('%-14s ', 'iostat:'))

        if iostat
          print_row_data(@modules[1..].map { |m| m.stats_iostat_values.call(iostat) }.flatten)
        end
      end

      Curses.setpos(Curses.lines - pos, 0)
      pos -= 1
      Curses.addstr('─' * Curses.cols)
    end

    def footer(ct_view)
      row = Curses.lines - 1
      Curses.setpos(row, 0)
      Curses.clrtoeol
      offset, view_count, ct_count = ct_view
      view_from = view_count > 0 ? offset + 1 : 0
      page = format('[%d-%d/%d]', view_from, offset + view_count, ct_count)
      page_column = Curses.cols - page.length
      available = [page_column - 1, 0].max
      notice = connection_notice
      searching = search_in_focus? || (search_string && search_active?)
      left = if searching
               short_notice = notice&.delete_prefix('osctld: ')&.sub(/(?:pool )?readiness unknown/, 'unknown')
               budget = notice ? (available - short_notice.length - 2).clamp(9, [available / 3, 9].max) : available
               tail = search_string.to_s.chars.last([budget - 9, 0].max).join
               "Search: #{tail}"
             elsif !notice
               ct = @current_row && @containers[@view_offset + @current_row]
               selected = if !ct
                            'none'
                          elsif ct[:id] == '[host]'
                            'host system'
                          else
                            "#{ct[:pool]}:#{ct[:id]}"
                          end
               "Selected container: #{selected}"[0, available]
             end
      Curses.addstr(left) if left
      if notice
        first = left ? left.length + 2 : 0
        room = [available - first, 0].max
        notice = notice.delete_prefix('osctld: ') if notice.length > room
        notice = notice.sub('reconnecting in ', 'reconnect in ') if notice.length > room
        notice = notice.sub('refreshing containers...', 'refreshing') if notice.length > room
        if notice.length > room && notice.include?('readiness unknown')
          notice = notice.sub(/(?:pool )?readiness unknown/, 'unknown')
        end
        message = notice[0, room]
        column = first + [((room - message.length) / 2), 0].max
        Curses.setpos(row, column)
        bold { Curses.addstr(message) }
      end
      Curses.setpos(row, page_column)
      Curses.addstr(page)
      return unless search_in_focus?

      Curses.setpos(row, left.length)
    end

    def get_data
      ret, measured_at, generation = model_thread.get_data

      @last_data = ret
      @last_measurement = measured_at
      @last_generation = generation

      setup_modules
      run_sort
      ret
    end

    def sortable_value(ct)
      lookup_field(ct, sortable_fields[@sort_index])
    end

    def sort_next(n)
      next_i = @sort_index + n
      fields = sortable_fields

      if next_i < 0
        next_i = fields.count - 1

      elsif next_i >= fields.count
        next_i = 0
      end

      @sort_index = next_i
    end

    def sort_inverse
      @sort_desc = !@sort_desc
    end

    def sortable_fields
      @modules[1..].map do |m|
        if m.sortable_fields.is_a?(Proc)
          m.sortable_fields.call
        else
          m.sortable_fields
        end
      end.flatten(1)
    end

    def run_sort
      last_data[:containers].sort! do |a, b|
        av = sortable_value(a)
        bv = sortable_value(b)
        if av.nil?
          bv.nil? ? 0 : -1
        else
          (bv.nil? ? 1 : av <=> bv)
        end
      end

      last_data[:containers].reverse! if @sort_desc
    end

    def selection_up
      last_row = [max_rows - 1, @containers.size - 1].min

      if @current_row
        new_row = @current_row - 1

        @current_row = if new_row >= 0
                         new_row

                       elsif new_row == -1
                         nil

                       elsif @containers.any?
                         last_row

                       end

      elsif @containers.any?
        @current_row = last_row
      end
      remember_selection
    end

    def selection_down
      if @current_row
        new_row = @current_row + 1

        @current_row = if new_row < @containers.size && new_row < max_rows
                         new_row

                       elsif @containers.any?
                         0

                       end

      elsif @containers.any?
        @current_row = 0
      end
      remember_selection
    end

    def row_key(ct)
      ct.values_at(:pool, :id)
    end

    def remember_selection
      ct = @current_row && @containers[@view_offset + @current_row]
      @selection_key = row_key(ct) if ct
      @selection_key = nil unless ct
    end

    def selection_highlight
      return unless @current_row

      ct = @containers[@view_offset + @current_row]
      return unless ct

      key = row_key(ct)

      if highlighted_cts.include?(key)
        highlighted_cts.delete(key)

      else
        highlighted_cts << key
      end
    end

    def selection_open_top
      selection_open_program { %w[top] }
    end

    def selection_open_htop
      selection_open_program { %w[htop] }
    end

    def selection_open_program(&block)
      return unless @current_row

      ct = @containers[@view_offset + @current_row]
      return unless ct

      if ct[:id] == '[host]'
        pid = Process.fork do
          Curses.close_screen
          Process.exec(*block.call)
        end
      elsif ct[:run_verified]
        pid = open_container_program(ct, &block)
        return unless pid
      else
        return
      end

      Process.wait(pid)

      # The screen needs to be reinitialized after top
      Curses.init_screen
      Curses.start_color
      Curses.crmode
      Curses.stdscr.keypad = true
      Curses.curs_set(0) # hide cursor
      Curses.clear
    end

    def open_container_program(ct)
      sys = OsCtl::Lib::Sys.new
      unless sys.fork_in_pid_namespace_supported?
        raise 'container top requires Ruby PID namespace entry support'
      end

      begin
        ns = File.open("/proc/#{ct[:init_pid]}/ns/pid", 'r', &:dup)
      rescue Errno::ENOENT, Errno::EACCES, Errno::ESRCH
        return nil
      end
      # Pin the namespace before rechecking the process identity, rather
      # than verifying a PID and resolving it a second time in the child.
      return unless model_thread.current_run?(ct, pid_namespace: ns)

      Process.fork do
        begin
          child = sys.fork_in_pid_namespace(ns) do
            ns.close
            sys.unshare_ns(OsCtl::Lib::Sys::CLONE_NEWNS)
            sys.mount_proc('/proc')
            Curses.close_screen
            Process.exec(*yield)
          end
        ensure
          ns.close unless ns.closed?
        end
        _waited, status = Process.wait2(child)
        exit(status.exitstatus || 1)
      end
    ensure
      ns.close if ns && !ns.closed?
    end

    def view_page_down
      @view_page += 1

      return unless @view_page_max && @view_page > @view_page_max

      @view_page = @view_page_max
    end

    def view_page_up
      @view_page -= 1 if @view_page > 0
    end

    def view_page_reset
      @view_page = 0
    end

    def view_page_end
      if view_page_max
        @view_page = view_page_max
      else
        view_page_down
      end
    end

    def search_start_focus
      @search_input = true

      Curses.curs_set(1)  # show cursor
      Curses.clear
    end

    def search_in_focus?
      @search_input
    end

    def search_end_focus
      Curses.curs_set(0)  # hide cursor
      @search_input = false
    end

    def search_cancel
      search_end_focus
      @search_string = ''
    end

    def search_active?
      !@search_string.empty?
    end

    def search_add(input)
      @search_string << input
    end

    def search_chop
      @search_string.chop!
    end

    def sum(cts, field, host)
      cts.inject(0) do |acc, ct|
        if ct[:id] == '[host]' && !host
          acc

        else
          value = lookup_field(ct, field)
          value.nil? || acc.nil? ? nil : acc + value
        end
      end
    end

    def lookup_field(ct, field)
      if field.is_a?(Array)
        field.reduce(ct) { |acc, v| acc && acc[v] }

      else
        ct[field]
      end
    end

    def mode
      model_thread.mode
    end

    def rt?
      model_thread.mode == :realtime
    end

    def format_ctid(ctid, unconfirmed: false)
      # Keep the marker inside the existing fourteen-cell ID column.
      limit = unconfirmed ? 11 : 12
      label = ctid.length > limit ? "#{ctid[0, limit]}.." : ctid
      unconfirmed ? "?#{label}" : label
    end

    def format_loadavgs(lavgs)
      return '?' unless lavgs

      lavgs.map { |lavg| format_loadavg(lavg) }.join(', ')
    end

    def format_loadavg(lavg)
      return '-' if lavg.nil?

      fmt =
        if lavg < 100
          '%5.2f'
        elsif lavg < 1000
          '%5.1f'
        else
          '%4.0f'
        end

      format(fmt, lavg)
    end

    def bold
      Curses.attron(Curses::A_BOLD)
      yield
      Curses.attroff(Curses::A_BOLD)
    end

    def fill_row
      Curses.clrtoeol
      yield
    end

    # Screen without header and footer
    def max_rows
      Curses.lines - @status_bar_cols - 1 - @header.size - stats_rows - 1
    end

    def compact?
      Curses.cols < 91
    end

    def pause
      @paused = true
    end

    def unpause
      @paused = false
    end

    def paused?
      @paused
    end
  end
end
