module OsCtl::Oomd
  # Capture-local, diagnostic only. An open acquisition may be stale.
  # Attribute time once, after a matched release, even across a handoff.
  class RtnlAssessment
    SECOND = 1_000_000_000
    WINDOW = 10 * SECOND
    MIN_OVERLAP = SECOND / 10

    def initialize
      @probes = {}
      @holds = []
      @tick = @count = 0
      @last = []
    end

    def observe(sample, frame)
      now = sample['sampled_ns']
      paired = sample['paired']
      run = frame&.fetch('latency_run')
      coverage = run&.dig('coverage_started_ns')
      probe = frame&.fetch('probe_sequence')
      previous = @probes[@probe]
      gap = !coverage || !paired || sample['tick'] != @tick + 1 ||
            paired['count'] != @count + paired['holds'].size ||
            (@coverage && coverage != @coverage) ||
            (@probe && probe != @probe && (probe != @probe + 1 || !previous&.last))

      @coverage = coverage
      @probe = probe
      @tick = sample['tick']
      @count = paired&.fetch('count') || 0
      if gap
        @probes.clear
        @holds.clear
        @last.clear
        @since = now
        return
      end

      start, finish, observed = frame.values_at('started_monotonic_ns', 'completed_monotonic_ns', 'observed_monotonic_ns')
      left = [sample['start_ns'], @since, coverage, now - WINDOW].compact.max
      @probes.delete_if { |_, (_, stop)| stop && stop <= left }
      @probes[probe] = [start, finish] if start
      @holds.concat(paired['holds'].select { |row| row['kind'] == 'container' })
      @holds.reject! { |row| row['ended_ns'] <= left }

      # Clip the current request to the last observed frame. A completed
      # slow probe remains relevant until the next dispatch, for at most 1s.
      slow = @probes.filter_map do |seq, (began, ended)|
        stop = [ended || observed, now].min
        next if stop - began <= run['cutoff_ns'] || stop <= left

        [seq, [began, left].max, stop]
      end
      unless slow.last&.first == probe && (!finish || now - finish <= SECOND)
        @last.clear if finish && start && finish - start <= run['cutoff_ns']
        return
      end

      total = slow.sum { |_, a, b| b - a }
      groups = @holds.group_by { |row| row.values_at('pool', 'id', 'cgroup_id') }
      ranked = groups.values.filter_map { |rows| candidate(rows, slow, total, sample['rounding_ns']) }
                     .sort_by { |row| -row[:overlap_ns] }
      targets = ranked.map { |row| row['cgroup_id'] }
      return if targets == @last

      @last.clear
      return if ranked.empty?

      decision = { mode: 'permissive', would_freeze: ranked.first['cgroup_id'], candidates: ranked,
                   evaluated_probe: probe, window_start_ns: left, slow_ns: total }
      # Retry a dropped assessment only while the same evidence still qualifies.
      delivered = yield decision
      @last = targets if delivered
      delivered
    end

    protected

    def candidate(rows, slow, total, rounding)
      overlap = 0
      matches = []
      rows.each do |row|
        slow.each do |seq, start, finish|
          ns = [finish, row['ended_ns']].min - [start, row['started_ns'] + rounding].max
          next unless ns > 0

          overlap += ns
          matches << [seq, row['acquisition_id'], [finish, row['ended_ns']].min] if ns >= MIN_OVERLAP
        end
      end
      return if overlap < SECOND || overlap * 10 < total * 3

      # Require two different holds on two different probes. The latest
      # contribution may have ended before another guest acquired RTNL.
      last = matches.last
      return unless last && slow.last.last - last[2] <= 3 * SECOND &&
                    matches.any? { |seq, id| seq != last.first && id != last[1] }

      rows.first.slice('pool', 'id', 'cgroup_id').merge(overlap_ns: overlap, last_acquisition_id: last[1], last_overlap_ns: last[2])
    end
  end
end
