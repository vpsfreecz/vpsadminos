require 'osctl/oomd/rtnl_capture'
require 'osctl/oomd/rtnl_assessment'

module OsCtl::Oomd
  # The controller supplies validated watchdog frames, never action permits.
  # At most one background capture can run. There is no queue.
  class RtnlDiagnostics
    DEFAULTS = {
      'enable' => false,
      'consecutive_slow_probes' => 3,
      'pending_seconds' => 5,
      'capture_seconds' => 30,
      'max_extensions' => 2,
      'mode' => 'permissive',
      'max_holders' => nil,
      'live_interval_ms' => 250,
      'cooldown_seconds' => 300
    }.freeze
    SECOND = 1_000_000_000

    def self.settings(value)
      raise ArgumentError, 'invalid rtnl_diagnostics' unless value.nil? || value.is_a?(Hash)

      cfg = DEFAULTS.merge(value || {})
      raise ArgumentError, 'rtnl_diagnostics.enable must be boolean' unless [true, false].include?(cfg['enable'])

      raise ArgumentError, 'invalid rtnl_diagnostics.mode' unless %w[diagnostics permissive].include?(cfg['mode'])
      unless cfg['max_extensions'].is_a?(Integer) && cfg['max_extensions'].between?(0, 2)
        raise ArgumentError, 'rtnl_diagnostics.max_extensions must be 0, 1 or 2'
      end

      interval = cfg['live_interval_ms']
      unless interval.nil? || (interval.is_a?(Integer) && [250, 500].include?(interval))
        raise ArgumentError, 'rtnl_diagnostics.live_interval_ms must be null, 250 or 500'
      end

      max_holders = cfg['max_holders']
      unless max_holders.nil? || (max_holders.is_a?(Integer) && max_holders.between?(1, RtnlCapture::MAX_ROOTS))
        raise ArgumentError, "rtnl_diagnostics.max_holders must be null or 1..#{RtnlCapture::MAX_ROOTS}"
      end

      { 'consecutive_slow_probes' => 1000, 'pending_seconds' => 3600, 'capture_seconds' => 300, 'cooldown_seconds' => 86_400 }.each do |key, limit|
        raise ArgumentError, "invalid rtnl_diagnostics.#{key}" unless cfg[key].is_a?(Integer) && cfg[key].between?(1, limit)
      end
      if cfg['cooldown_seconds'] <= cfg['capture_seconds'] + 5
        raise ArgumentError, 'rtnl_diagnostics cooldown must exceed capture plus five seconds'
      end
      if cfg['enable'] && !(cfg['program'].is_a?(String) && cfg['program'].start_with?('/') && !cfg['program'].include?("\0"))
        raise ArgumentError, 'rtnl_diagnostics.program must be an absolute path'
      end

      cfg
    end

    def self.build(value, evidence)
      cfg = settings(value)
      new(cfg, evidence) if cfg['enable']
    end

    def initialize(cfg, evidence, capture: RtnlCapture.new(cfg))
      @mode = cfg.fetch('mode', 'diagnostics')
      @count = cfg.fetch('consecutive_slow_probes')
      @pending = cfg.fetch('pending_seconds') * SECOND
      @seconds = cfg.fetch('capture_seconds')
      @cooldown = cfg.fetch('cooldown_seconds') * SECOND
      @capture = capture
      @evidence = evidence
      @next_ns = 0
      @skipped = 0
      @stopping = false
    end

    def observe(frame)
      @latest = frame
      return if @stopping || !frame

      trigger = candidate(frame)
      return unless trigger
      return if @epoch == trigger[:epoch] && @probe >= trigger[:probe]

      @epoch = trigger[:epoch]
      @probe = trigger[:probe]
      if trigger[:qualified_ns] < @next_ns || @thread&.alive?
        @skipped += 1
        return
      end

      @next_ns = trigger[:qualified_ns] + @cooldown
      trigger[:boot_id] = frame['boot_id']
      trigger[:suppressed] = @skipped
      @skipped = 0
      @thread = Thread.new { capture(trigger) }
    rescue ThreadError
      @skipped += 1
    end

    def stop
      @stopping = true
      @capture.stopping = true
      @thread&.join(1)
    end

    protected

    def candidate(frame)
      run = frame.fetch('latency_run')
      observed = frame.fetch('observed_monotonic_ns')
      start = frame['started_monotonic_ns']
      pending = %w[pending distressed].include?(frame['state']) && start && !frame['completed_monotonic_ns']
      age = observed - [start, run['coverage_started_ns']].max if pending
      if age && age >= @pending
        { epoch: frame['epoch'], probe: frame['probe_sequence'], reason: 'pending', pending_ns: age,
          qualified_ns: observed, preexisting_holder_unknown: true }
      elsif run['slow_count'] >= @count
        { epoch: frame['epoch'], probe: run['last_probe'], reason: 'slow_responses', slow_count: run['slow_count'],
          qualified_ns: run['last_completed_ns'], cutoff_ns: run['cutoff_ns'], duration_ns: frame['last_duration_ns'] }
      end
    end

    def capture(trigger)
      id = SecureRandom.hex(12)
      reported = false
      failed = false
      publish = lambda do |snapshot|
        log_result(id, trigger, snapshot)
        reported = true
      end
      failure = lambda do |e|
        # A termination error must not duplicate a timeout already logged.
        next if failed

        failed = true
        error = { error: e.class.name, message: e.message.byteslice(0, 200).scrub }
        if reported
          @evidence.diagnostic('rtnl_capture_cleanup_failed', error.merge(capture_id: id))
        else
          log_result(id, trigger, error.merge(result: 'failed'))
        end
      end
      begin
        assessment = RtnlAssessment.new if @mode == 'permissive'
        sample = ->(record) { log_sample(id, trigger, record, assessment) }
        extend_if = ->(record, deadline) { extend_capture?(trigger, record, deadline) }
        result = @capture.run(trigger, on_result: publish, on_error: failure, on_sample: sample, extend_if:) do
          @evidence.diagnostic('rtnl_capture_started', trigger.merge(capture_id: id, capture_seconds: @seconds, mode: @mode))
        end
      rescue StandardError => e
        # Errors opening or claiming the lock precede child supervision.
        failure.call(e)
        return
      end
      return if reported || !result

      # On restart, a skipped trigger must not extend the previous attempt's cooldown.
      @next_ns = result[:next_ns] if result[:result] == 'suppressed'
      log_result(id, trigger, result)
    rescue StandardError
      # oomd enables Thread.abort_on_exception. No optional output error may
      # escape this worker and bring down the policy controller.
      nil
    end

    def current_frame(trigger, record)
      frame = @latest
      return unless frame && frame['epoch'] == trigger[:epoch] && frame['boot_id'] == trigger[:boot_id] &&
                    (record['received_ns'] - frame['observed_monotonic_ns']).between?(0, SECOND)

      frame
    end

    def extend_capture?(trigger, record, deadline)
      frame = current_frame(trigger, record)
      return false unless frame

      run = frame.fetch('latency_run')
      since = deadline - ([5, @seconds].min * SECOND)
      return true if run['last_completed_ns'] && run['last_completed_ns'] > since

      start = frame['started_monotonic_ns']
      observed = frame['observed_monotonic_ns']
      start && !frame['completed_monotonic_ns'] && observed > since &&
        observed - [start, run['coverage_started_ns']].max > run['cutoff_ns']
    end

    def log_sample(id, trigger, record, assessment)
      frame = current_frame(trigger, record)
      watchdog = frame&.slice('state', 'probe_sequence', 'observed_monotonic_ns')
      context = trigger.slice(:boot_id, :epoch, :probe).merge(capture_id: id)
      logged = @evidence.rtnl_sample(record.merge(context, watchdog:))
      delivered = assessment&.observe(record, frame) do |decision|
        @evidence.rtnl_sample(decision.merge(context, tick: record['tick'], sampled_ns: record['sampled_ns']),
                              'rtnl_capture_assessment')
      end
      logged && delivered != false
    end

    def log_result(id, trigger, result)
      frame = @latest
      summary = result.merge(capture_id: id, boot_id: trigger[:boot_id], epoch: trigger[:epoch], probe: trigger[:probe], reason: trigger[:reason],
                             finished_ns: Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond),
                             watchdog_state: frame&.fetch('state'), slow_count: frame&.dig('latency_run', 'slow_count'))
      @evidence.diagnostic_batch(result_pages(summary))
    end

    def result_pages(summary)
      summary[:type] = 'rtnl_capture_result'
      rows = summary.delete('holders')
      return [summary] unless rows

      # Leave room for page numbers and the evidence envelope. Keep the
      # highest-ranked holders alongside the capture metadata on page one.
      pages = [summary.merge(holder_count: rows.size, holders: [])]
      bytes = JSON.generate(pages.first).bytesize
      rows.each do |row|
        size = JSON.generate(row).bytesize + 1
        if bytes + size > 2700
          pages << { type: 'rtnl_capture_holders', capture_id: summary[:capture_id], holders: [] }
          bytes = JSON.generate(pages.last).bytesize
        end
        pages.last[:holders] << row
        bytes += size
      end
      pages.each_with_index { |page, i| page.merge!(page: i + 1, pages: pages.size) }
      pages
    end
  end
end
