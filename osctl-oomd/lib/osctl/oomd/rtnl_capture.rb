require 'json'
require 'socket'

module OsCtl::Oomd
  # Only the diagnostic worker owns or waits for this child. The inherited
  # lock survives an oomd crash until the kernel has released the helper.
  class RtnlCapture
    LOCK = '/run/osctl-oomd-rtnl-hold.lock'.freeze
    MAX_OUTPUT = 2 * 1024 * 1024
    MAX_ROOTS = 1024
    UNMATCHED_REASONS = %w[missing_start owner_mismatch invalid_timestamp invalid_slot].freeze
    PROBES = %w[locked killable tried releasing].freeze
    SLICES = 6
    GRACE_SECONDS = 30
    SECOND = 1_000_000_000

    def initialize(settings, lock_path: LOCK)
      @path = lock_path
      @program = settings.fetch('program')
      @seconds = settings.fetch('capture_seconds')
      @max_holders = settings['max_holders']
      @interval = settings['live_interval_ms'] * 1_000_000 if settings['live_interval_ms']
      cooldown = settings.fetch('cooldown_seconds')
      @cooldown = cooldown * SECOND
      @periods = [settings.fetch('max_extensions', 0) + 1, 300 / @seconds, (cooldown - 6) / @seconds].min
      @stopping = false
    end

    attr_writer :stopping

    def run(trigger, on_result: nil, on_error: nil, on_sample: nil, extend_if: nil, &on_ready)
      File.open(@path, File::RDWR | File::CREAT | File::NOFOLLOW | File::NONBLOCK, 0o600) do |lock|
        stat = lock.stat
        raise 'unsafe capture lock' unless stat.file? && stat.uid == Process.euid && stat.mode.nobits?(0o077)

        return { result: 'busy' } unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        next_ns = claim(lock, trigger)
        return { result: 'suppressed', next_ns: } if next_ns
        return { result: 'shutdown' } if @stopping

        collect(lock, on_result, on_error, on_sample, extend_if, &on_ready)
      end
    end

    protected

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)

    def claim(lock, trigger)
      # /run is boot-local. Never unlink the inode shared with a running child.
      stamp = now
      unless lock.eof?
        raise 'invalid capture state' if lock.size > 1024

        previous = JSON.parse(lock.read)
        start = previous.fetch('started_ns')
        raise 'invalid capture time' unless start.is_a?(Integer) && start.between?(0, stamp)

        next_ns = start + @cooldown
        return next_ns if trigger[:qualified_ns] < next_ns
        return next_ns if previous.fetch('epoch') == trigger[:epoch] && previous.fetch('probe') >= trigger[:probe]
      end

      lock.rewind
      lock.write(JSON.generate(trigger.slice(:epoch, :probe).merge(started_ns: stamp)))
      lock.truncate(lock.pos)
      lock.flush
      nil
    end

    def collect(lock, on_result, on_error, on_sample, extend_if)
      phase = 'startup'
      deadline = now + (GRACE_SECONDS * SECOND)
      reader, writer = IO.pipe
      errors, stderr = IO.pipe
      options = { in: lock, out: writer, err: stderr, close_others: true }
      env = { 'RTNL_HOLD_FD' => nil, 'RTNL_HOLD_INTERVAL_MS' => nil, 'RTNL_HOLD_PERIODS' => nil }
      if @interval && on_sample
        samples, sender = sample_socket
        if sender
          options[sender.fileno] = sender
          env['RTNL_HOLD_FD'] = sender.fileno.to_s
          env['RTNL_HOLD_INTERVAL_MS'] = (@interval / 1_000_000).to_s
          env['RTNL_HOLD_PERIODS'] = @periods.to_s if extend_if
          live = { seconds: @seconds, received: 0, rejected: 0, log_drops: 0, tick: 0, spawned_ns: now }
        end
      end
      pid = Process.spawn(env, @program, @seconds.to_s, options)
      sender&.close
      writer.close
      stderr.close
      streams = [reader, errors]
      output = ''.b
      error_output = ''.b
      readiness = "Collecting RTNL holds for #{@seconds} s\n"
      result = nil
      total = 0
      loop do
        raise 'shutdown' if @stopping

        if streams.empty?
          if (finished = Process.wait2(pid, Process::WNOHANG))
            pid = nil
            unless finished.last.success?
              reason = error_output.force_encoding('UTF-8').scrub.strip
              raise "capture failed (#{finished.last}) #{reason}"
            end

            raise 'missing or incomplete capture report' unless result

            return result
          end
          raise "capture #{phase} timeout" if now >= deadline

          sleep(0.02)
          next
        end

        # Drain buffered data first if the worker woke up late. Even a
        # continuously writing helper is bounded by MAX_OUTPUT.
        remaining = deadline - now
        # Progress is optional. Only poll it between readiness and the
        # report deadline, and never wait for socket EOF or drain a backlog.
        poll = samples && phase == 'report' && remaining > 0 && live[:received] < expected_ticks(live[:seconds])
        ready = IO.select(poll ? streams + [samples] : streams, nil, nil, remaining > 0 ? 0.1 : 0)
        unless ready
          raise "capture #{phase} timeout" if now >= deadline

          next
        end

        if poll && ready.first == [samples]
          previous = live[:seconds]
          read_sample(samples, live, on_sample, extend_if)
          deadline += (live[:seconds] - previous) * SECOND
          next
        end

        ready.first.each do |stream|
          next if stream == samples

          chunk = stream.read_nonblock(16_384, exception: false)
          case chunk
          when nil then streams.delete(stream)
          when String
            total += chunk.bytesize
            raise 'excessive capture output' if total > MAX_OUTPUT

            if stream == reader
              raise 'unexpected output after capture report' if result

              output << chunk
            else
              error_output << chunk
              # The collector publishes this line only after enabling all links.
              # Keep enough trailing bytes for a line split across pipe reads.
              if readiness && error_output.include?(readiness)
                readiness = nil
                phase = 'report'
                deadline = now + ((@seconds + GRACE_SECONDS) * SECOND)
                yield if block_given?
              end
              error_output = error_output.byteslice(-256..) if error_output.bytesize > 256
            end
          end
        end

        # Stdout and the readiness pipe can be readable in either order.
        # A complete line commits the snapshot independently of child exit.
        next if result || !output.end_with?("\n")
        next if readiness && streams.include?(errors)

        data = JSON.parse(output)
        result = summarize(data, live ? live[:seconds] : @seconds)
        result['live'] = live_summary(data, live) if @interval && on_sample
        phase = 'cleanup'
        deadline = now + (GRACE_SECONDS * SECOND)
        on_result&.call(result)
      end
    rescue StandardError => e
      # Report the failure while the worker still owns the child. Even
      # after SIGKILL the wait in terminate can take an unbounded time.
      raise unless on_error

      on_error.call(e)
      nil
    ensure
      [reader, writer, errors, stderr, sender, samples].compact.each(&:close)
      terminate(pid) if pid
    end

    def sample_socket
      Socket.pair(:UNIX, :DGRAM)
    rescue SystemCallError, IOError
      nil
    end

    def expected_ticks(seconds) = ((seconds * SECOND) - 1) / @interval

    def read_sample(socket, live, publish, extend_if = nil)
      raw = socket.recv_nonblock(2049, exception: false)
      return if raw == :wait_readable

      live[:received] += 1
      received = now
      raise 'oversize sample' if raw.bytesize > 2048

      msg = JSON.parse(raw)
      raise 'bad sample' unless msg.is_a?(Hash) && msg['version'].eql?(1)

      times = msg.slice('tick', 'start_ns', 'scheduled_ns', 'sampled_ns', 'rounding_ns')
      raise 'bad sample times' unless times.size == 5 && times.values.all? { |n| counter?(n) }

      start = times['start_ns']
      tick = times['tick']
      at = times['sampled_ns']
      due = start + (tick * @interval)
      seconds = live.fetch(:seconds, @seconds)
      limit = start + (seconds * SECOND)
      unless tick.between?(live[:tick] + 1, expected_ticks(seconds)) && start >= live[:spawned_ns] &&
             (!live[:start] || live[:start] == [start, times['rounding_ns']]) &&
             times['scheduled_ns'] == due && at.between?(due, due + @interval - 1) &&
             received.between?(at, at + SECOND - 1) && received < limit
        raise 'invalid or late sample'
      end

      if msg.has_key?('deadline_ns')
        deadline = msg['deadline_ns']
        unless counter?(deadline) && deadline.between?(at + 1, limit) && (deadline - start) % (@seconds * SECOND) == 0
          raise 'invalid collector deadline'
        end

        times['deadline_ns'] = deadline
      end

      active = sample_owner(msg)
      paired = paired_holds(msg, live, active) if msg['paired']
      live[:start] ||= [start, times['rounding_ns']]
      live[:tick] = tick
      record = times.merge('observation' => msg['observation'], 'active' => active, 'received_ns' => received)
      record['paired'] = paired if paired
      # Request only this deadline. A missed request leaves the original
      # report valid, even if the worker has reserved more time for it.
      if msg['deadline_ns'].eql?(limit) && seconds < @periods * @seconds &&
         at >= limit - ([5, @seconds].min * SECOND) && extend_if&.call(record, limit) &&
         socket.sendmsg_nonblock([limit].pack('Q>'), 0, nil, exception: false) == 8
        live[:seconds] += @seconds
      end
      live[:log_drops] += 1 unless publish.call(record)
    rescue StandardError
      # Invalid optional data or a failed callback must not lose the report.
      live[:rejected] += 1
    end

    def paired_holds(msg, live, active)
      data = msg.fetch('paired')
      count, minimum, rows, errors = data.values_at('count', 'min_ns', 'holds', 'errors')
      unless counter?(count) && minimum.eql?(50_000_000) && rows.is_a?(Array) && rows.size <= 16 &&
             count >= live.fetch(:count, 0) + rows.size && errors.is_a?(Hash) &&
             errors.keys.sort == (UNMATCHED_REASONS + ['overwritten']).sort &&
             errors.all? { |key, n| counter?(n) && n >= live.dig(:errors, key).to_i }
        raise 'invalid paired evidence'
      end

      last_id = live.fetch(:last_id, 0)
      last_end = live.fetch(:last_end, msg['start_ns'])
      holds = rows.map do |row|
        item = owner(row, %w[acquisition_id started_ns ended_ns])
        id, start, finish = item.values_at('acquisition_id', 'started_ns', 'ended_ns')
        unless id.even? && id > last_id && start + msg['rounding_ns'] >= last_end &&
               finish - start >= minimum + msg['rounding_ns'] && finish <= msg['sampled_ns']
          raise 'inconsistent release'
        end

        last_id = id
        last_end = finish
        item
      end
      if active && (active['acquisition_id'] <= last_id || active['started_ns'] + msg['rounding_ns'] < last_end)
        raise 'inconsistent handoff'
      end

      live.merge!(count:, errors:, last_id:, last_end:)
      { 'count' => count, 'min_ns' => minimum, 'holds' => holds, 'errors' => errors }
    end

    def sample_owner(msg)
      case msg['observation']
      when 'open'
        item = owner(msg.fetch('active'), %w[pid tid acquisition_id started_ns age_ns])
        unless item['pid'].between?(1, 0xffff_ffff) && item['tid'].between?(1, 0xffff_ffff) &&
               item['acquisition_id'] > 0 && item['acquisition_id'].even? &&
               item['started_ns'] >= msg['start_ns'] - msg['rounding_ns'] &&
               item['started_ns'] + item['age_ns'] == msg['sampled_ns']
          raise 'inconsistent owner'
        end

        item
      when 'unobserved', 'unavailable'
        raise 'unexpected owner' unless msg.fetch('active').nil?
      else
        raise 'unknown observation'
      end
    end

    def live_summary(data, live)
      return { status: 'unavailable' } unless live

      summary = live.slice(:received, :rejected, :log_drops)
      stats = data['live']
      return summary.merge(status: 'unsupported') if stats.nil?

      if stats.is_a?(Hash) && stats['interval_ms'] == @interval / 1_000_000 &&
         %w[sent skipped dropped].all? { |key| counter?(stats[key]) } &&
         stats['sent'] + stats['skipped'] + stats['dropped'] == expected_ticks((data['end_ns'] - data['start_ns']) / SECOND) &&
         stats['sent'] >= live[:received] &&
         (!live[:start] || live[:start] == data.values_at('start_ns', 'rounding_ns'))
        summary.merge(stats.slice('interval_ms', 'sent', 'skipped', 'dropped')).merge(status: 'reported')
      else
        summary.merge(status: 'invalid')
      end
    end

    def terminate(pid)
      Process.kill('TERM', pid)
      10.times do
        return if Process.wait(pid, Process::WNOHANG)

        sleep(0.05)
      end
      Process.kill('KILL', pid)
      # Even SIGKILL can be delayed by a kernel wait. Keep the worker busy.
      Process.wait(pid)
    rescue Errno::ECHILD, Errno::ESRCH
      nil
    end

    def summarize(data, allowed = @seconds)
      result = data.slice('start_ns', 'end_ns', 'rounding_ns', 'roots', 'unmatched', 'overwritten')
      raise 'bad capture fields' unless result.size == 6 && result.values.all? { |n| counter?(n) }

      duration = result['end_ns'] - result['start_ns']
      raise 'bad capture duration' unless duration.between?(@seconds * SECOND, allowed * SECOND) && (duration % (@seconds * SECOND)) == 0

      result['extensions'] = (duration / (@seconds * SECOND)) - 1 if allowed > @seconds

      if data.has_key?('unmatched_reasons')
        reasons = data['unmatched_reasons']
        unless reasons.is_a?(Hash) && reasons.size == UNMATCHED_REASONS.size &&
               UNMATCHED_REASONS.all? { |key| counter?(reasons[key]) } && reasons.values.sum == result['unmatched']
          raise 'bad unmatched reasons'
        end

        result['unmatched_reasons'] = reasons
      end

      offsets = -result['rounding_ns']...duration
      probe_diagnostics(data, result, offsets)
      rows = data.fetch('completed')
      raise 'bad capture rows' unless rows.is_a?(Array) && rows.size <= result['roots'] + 2 && result['roots'] <= MAX_ROOTS

      active = data.fetch('active')
      result['active'] = owner(active, %w[pid tid age_ns]) if active
      containers = []
      rows.each do |row|
        item = owner(row, %w[count zero_count total_ns min_total_ns max_ns])
        raise 'bad hold count' if item['count'] == 0
        raise 'bad hold totals' if item['zero_count'] > item['count'] || item['min_total_ns'] > item['total_ns'] || item['max_ns'] > item['total_ns']

        timing(row, item, offsets)

        if item['kind'] == 'container'
          containers << item
        else
          result[item['kind']] = item
        end
      end
      raise 'too many container rows' if containers.size > result['roots']

      result['holders'] = containers.max_by(@max_holders || containers.size) { |row| [row['min_total_ns'], row['count']] }
      result['omitted'] = containers.size - result['holders'].size
      result['result'] = capture_result(result, active || !rows.empty?)
      result
    end

    def capture_result(result, observed)
      # Older collectors cannot distinguish missing starts from pairing errors.
      missing = result.dig('unmatched_reasons', 'missing_start') || 0
      return 'incomplete' if result['overwritten'] > 0 || result['unmatched'] > missing
      return 'observed' if observed

      missing > 0 ? 'incomplete' : 'empty'
    end

    def counter?(value) = value.is_a?(Integer) && value.between?(0, (1 << 64) - 1)

    def offset?(value, range) = value.is_a?(Integer) && range.cover?(value)

    def pair?(pair, offsets)
      pair.is_a?(Array) && pair.size == 2 && pair.all? { |n| offset?(n, offsets) }
    end

    def probe_diagnostics(data, result, offsets)
      if data.has_key?('recursion_misses')
        skips = data['recursion_misses']
        unless skips.is_a?(Hash) && skips.keys.sort == PROBES.sort && skips.values.all? { |value| value.nil? || counter?(value) }
          raise 'bad recursion counters'
        end

        result['recursion_misses'] = skips
      end
      return unless data.has_key?('error_offsets_ns')

      errors = data['error_offsets_ns']
      counts = result.fetch('unmatched_reasons').merge('overwritten' => result['overwritten'])
      expected = counts.select { |_, n| n > 0 }.keys
      # Different clock domains can make the last error appear slightly earlier.
      unless errors.is_a?(Hash) && errors.keys.sort == expected.sort && errors.values.all? { |pair| pair?(pair, offsets) }
        raise 'bad error offsets'
      end

      result['error_offsets_ns'] = errors
    end

    def timing(row, item, offsets)
      return unless row.has_key?('max_offsets_ns') || row.has_key?('slices')

      longest = row['max_offsets_ns']
      unless pair?(longest, offsets) && longest.last - longest.first == item['max_ns']
        raise 'bad longest hold interval'
      end

      slices = row['slices']
      unless slices.is_a?(Array) && slices.size == SLICES &&
             slices.each_with_index.all? { |slice, i| valid_slice?(slice, i, offsets) } &&
             slices.sum(&:first) == item['count'] && slices.sum { |s| s[1] } == item['min_total_ns'] &&
             includes_longest?(slices, longest, offsets)
        raise 'bad hold slices'
      end

      item['max_offsets_ns'] = longest
      item['slices'] = slices
    end

    def includes_longest?(slices, longest, offsets)
      count, minimum, first, last = slices[[longest.last, 0].max * SLICES / offsets.end]
      contribution = longest.last - longest.first + offsets.begin
      count > 0 && (contribution <= 0 || (minimum >= contribution && first <= longest.first && last >= longest.last))
    end

    def valid_slice?(slice, index, offsets)
      return false unless slice.is_a?(Array) && slice.size == 4

      count, minimum, first, last = slice
      return false unless counter?(count) && counter?(minimum)
      return first.nil? && last.nil? if minimum == 0

      count > 0 && offset?(first, offsets) && offset?(last, offsets) &&
        last - first >= minimum && [last, 0].max * SLICES / offsets.end == index
    end

    def owner(row, counters)
      item = row.slice('kind', *counters)
      raise 'invalid counters' unless counters.all? { |key| counter?(item[key]) }

      case item['kind']
      when 'container'
        raise 'invalid cgroup' unless counter?(row['cgroup_id'])

        item['cgroup_id'] = row['cgroup_id']
        %w[pool id].each do |key|
          name = row.fetch(key)
          raise 'invalid owner' unless name.is_a?(String) && !name.empty?

          item[key] = name
        end
      when 'host', 'unmapped'
        # No container identity.
      else
        raise 'unknown owner'
      end
      item
    end
  end
end
