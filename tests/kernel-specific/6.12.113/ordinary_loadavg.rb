require 'json'
require 'shellwords'
require 'digest'

# Private admission boundaries for .113; sampling only for admitted .6/.7.
module OrdinaryLoadavg113
  # Both failures remain available to the runner/report, not just the last one.
  class BoundaryFailure < StandardError
    attr_reader :body_error, :closing_error

    def initialize(body_error, closing_error)
      @body_error = body_error
      @closing_error = closing_error
      super("example failed: #{body_error.class}: #{body_error.message}; " \
            "closing admission failed: #{closing_error.class}: #{closing_error.message}")
    end
  end

  # The shared proof is unchanged. Its two boot reads use this same adapter.
  class DeadlineMachine
    def initialize(context)
      @context = context
    end

    def succeeds(command)
      @context.ordinary_succeeds(command)
    end
  end

  def ordinary_now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  def ordinary_remaining
    raise 'ordinary load proof budget is not active' unless @ordinary_sample_deadline

    remaining = @ordinary_sample_deadline - ordinary_now
    raise 'ordinary load sample deadline exhausted' unless remaining > 0

    remaining
  end

  def ordinary_succeeds(command)
    ordinary_remaining
    result = machine.execute(command, deadline: @ordinary_sample_deadline)
    ordinary_remaining
    raise "ordinary load command failed with status #{result[0]}" unless result[0] == 0

    result
  end

  def ordinary_command(command)
    ordinary_succeeds(command)[1]
  end

  def ordinary_verify!
    ordinary_remaining
    @ordinary_admission_proof.verify!(DeadlineMachine.new(self))
    ordinary_remaining
  end

  # Bound suite admission after guest readiness, not guest startup or setup.
  def ordinary_verify_suite!
    @ordinary_sample_deadline = ordinary_now + 120.0
    ordinary_verify!
  ensure
    @ordinary_sample_deadline = nil
    @ordinary_sampling = nil
  end

  def ordinary_example(sampling:, &body)
    @ordinary_sampling = sampling
    @ordinary_sample_deadline = ordinary_now + 120.0
    ordinary_verify!
    body_completed = closing_completed = false
    begin
      if sampling
        instance_exec(&body)
      else
        # Only the added proof work shares this allowance. Do not cut the
        # unchanged growth/decay, host fallback or restart body budgets.
        unspent = ordinary_remaining
        @ordinary_sample_deadline = nil
        begin
          instance_exec(&body)
        ensure
          @ordinary_sample_deadline = ordinary_now + unspent
        end
      end
      body_completed = true
    ensure
      body_error = $! unless body_completed
      begin
        ordinary_verify!
        closing_completed = true
      ensure
        unless body_completed || closing_completed
          raise BoundaryFailure.new(body_error, $!), cause: body_error
        end
      end
    end
    nil
  ensure
    @ordinary_sample_deadline = nil
    @ordinary_sampling = nil
  end

  def ordinary_proc_fields(output)
    fields = output.strip.split
    unless fields.length == 5 && fields.first(3).all? { |v| /\A[0-9]+\.[0-9]{2}\z/.match?(v) }
      raise 'malformed tenant proc load triple'
    end

    fields.first(3)
  end

  def ordinary_raw(info, compat: false)
    raw = info.fetch('loads_raw')
    bits = compat ? 32 : 64
    unless raw.is_a?(Array) && raw.length == 3 && raw.all? { |n| n.is_a?(Integer) && n >= 0 && n < (1 << bits) && (n % 32) == 0 }
      raise 'wrong syscall raw shape, ABI range or fixed-point scale'
    end

    if compat
      raise 'wrong compat word width' unless info.fetch('word_bits') == 32
    else
      raise 'wrong native float/raw scale' unless info.fetch('loads') == raw.map { |n| n / 65_536.0 }
    end

    raw
  end

  def ordinary_uptime_fields(output)
    lines = output.lines
    pattern = /\A[^\n]*\bload averages?:\s*([0-9]+\.[0-9]{2}),\s*([0-9]+\.[0-9]{2}),\s*([0-9]+\.[0-9]{2})\s*\z/
    match = lines.length == 1 && pattern.match(lines.first)
    raise 'malformed or ambiguous BusyBox load display' unless match && output.scan(/load averages?:/).length == 1

    match.captures
  end

  def ordinary_floor_fields(raw)
    raw.map do |n|
      raise 'BusyBox integer part exceeds supported uint32' unless (n >> 16) < (1 << 32)

      format('%d.%02d', n >> 16, ((n & 65_535) * 100) >> 16)
    end
  end

  def ordinary_stable_sample(testct, compat: false, nested: false, uptime: false)
    raise 'sampler used in a proof-only example' unless @ordinary_sampling

    ordinary_verify!
    loop do
      before = ordinary_raw(JSON.parse(ordinary_command('sysinfo-to-json')))
      proc_before = ordinary_proc_fields(ordinary_command("osctl ct exec #{testct} cat /proc/loadavg"))
      if uptime
        command = "osctl ct exec #{testct} env LC_ALL=C " \
                  "#{Shellwords.escape(@ordinary_python)} -I -S -c " \
                  "#{Shellwords.escape(@ordinary_uptime_guard)} " \
                  "#{Shellwords.escape(@ordinary_busybox_target)} #{Shellwords.escape(@ordinary_busybox_digest)}"
        value = ordinary_uptime_fields(ordinary_command(command))
      elsif nested
        unit = "loadavg-snapshot-#{Process.pid}-#{rand(1_000_000)}"
        output = ordinary_command(
          "osctl ct exec #{testct} systemd-run --quiet --wait --pipe --collect " \
          "--unit #{unit} /bin/sh -c " \
          "'printf \"PROC_BEFORE \"; /run/current-system/sw/bin/cat /proc/loadavg; " \
          'printf "SYSINFO "; /run/current-system/sw/bin/sysinfo-to-json; ' \
          "printf \"PROC_AFTER \"; /run/current-system/sw/bin/cat /proc/loadavg'"
        )
        lines = output.lines.map(&:strip)
        unless lines.length == 3 && lines[0].start_with?('PROC_BEFORE ') &&
               lines[1].start_with?('SYSINFO ') && lines[2].start_with?('PROC_AFTER ')
          raise 'malformed nested-service sample'
        end

        nested_before = ordinary_proc_fields(lines[0].delete_prefix('PROC_BEFORE '))
        value = JSON.parse(lines[1].delete_prefix('SYSINFO '))
        nested_after = ordinary_proc_fields(lines[2].delete_prefix('PROC_AFTER '))
        ordinary_raw(value)
      else
        binary = compat ? 'sysinfo-compat-to-json' : 'sysinfo-to-json'
        value = JSON.parse(ordinary_command("osctl ct exec #{testct} #{binary}"))
        ordinary_raw(value, compat: compat)
      end
      proc_after = ordinary_proc_fields(ordinary_command("osctl ct exec #{testct} cat /proc/loadavg"))
      after = ordinary_raw(JSON.parse(ordinary_command('sysinfo-to-json')))
      if before == after && proc_before == proc_after && (!nested || nested_before == nested_after)
        raise 'stable nested proc differs from tenant namespace' if nested && nested_before != proc_before

        if uptime
          raise 'stable wrong-domain or rounded BusyBox triple' unless value == ordinary_floor_fields(before)
        else
          raise 'stable wrong-domain syscall raw triple' unless value.fetch('loads_raw') == before
        end
        ordinary_verify!
        ordinary_remaining
        return { proc_before: proc_before, proc_after: proc_after, host_raw: before,
                 sysinfo: value, native: value, fields: uptime ? value : nil }
      end
      ordinary_remaining
      sleep([0.2, ordinary_remaining].min)
    end
  end

  def ordinary_discriminating!(snapshot, loaded_min)
    unless snapshot.fetch(:proc_before).all? { |v| v.to_f < 1 } &&
           snapshot.fetch(:host_raw).all? { |n| n / 65_536.0 >= loaded_min } &&
           raw_sysinfo_loads_to_proc(snapshot.fetch(:host_raw)) != snapshot.fetch(:proc_before)
      raise 'quiet sibling and loaded host do not discriminate domains'
    end
  end

  def ordinary_load_snapshot(testct, discriminate: nil)
    result = {
      native: ordinary_stable_sample(testct),
      compat: ordinary_stable_sample(testct, compat: true)
    }
    result.each_value { |s| ordinary_discriminating!(s, discriminate) } if discriminate
    ordinary_remaining
    result
  end

  def ordinary_sysinfo_bound(testct, index, relation, threshold, discriminate: nil)
    ordinary_load_snapshot(testct, discriminate: discriminate).each_value do |sample|
      proc_value = sample.fetch(:proc_before).fetch(index).to_f
      raise 'tenant proc bound violated' unless proc_value.public_send(relation, threshold)

      # Global syscalls retain positive loaded thresholds, but are not required
      # to become low/reset/decay merely because the tracked tenant does.
      if relation == :>=
        raw_value = sample.fetch(:host_raw).fetch(index) / 65_536.0
        raise 'positive global syscall threshold violated' unless raw_value >= threshold
      end
    end
    ordinary_remaining
  end

  def ordinary_busybox_loadavg(testct)
    values = ordinary_stable_sample(testct, uptime: true).fetch(:fields).map(&:to_f)
    ordinary_remaining
    values
  end

  def ordinary_quiet_uptime(testct, loaded_min: nil)
    sample = ordinary_stable_sample(testct, uptime: true)
    raise 'tenant proc is not low after initial/reset/quiet scenario' unless sample.fetch(:proc_before).all? { |v| v.to_f < 1 }

    ordinary_discriminating!(sample, loaded_min) if loaded_min
    ordinary_remaining
    sample
  end
end
