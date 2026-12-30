require 'osctl/cli/top/partial_model'
require 'osctl/cli/top/recovery'

module OsCtl::Cli
  # Local sampling consumes an immutable roster, never a daemon socket. A new
  # roster and its first frame are handed off together after recovery validates
  # its channels. JSON continues to use PartialModel without this cache.
  class Top::InteractiveModel < Top::PartialModel
    Context = Struct.new(:generation, :local_revision, :inventory, :catalog, :proofs, :managed,
                         :pending, :pools, :subsystems, :live, :candidate, keyword_init: true)

    def initialize(**)
      @sampling_mutex = Mutex.new
      @local_revision = @reconciled_local_revision = 0
      @trusted_inventory = []
      @trusted_proofs = {}
      @managed = []
      @pending = []
      @status = { state: 'starting', retry_at: nil }
      super(json: false, **)
    end

    def setup
      @nproc = `nproc`.strip.to_i
      monitor.start
      measure
    end

    def connection_status
      sync { @status.merge(pending: @pending.length, unconfirmed: @trusted_inventory.count { |ct| !@managed.include?(ident(ct)) }) }
    end

    def reconciliation_needed?
      sync { @local_revision != @reconciled_local_revision }
    end

    def stop
      return if @stopped

      @stopped = true
      super
    end

    def connection_lost(state = 'retry', retry_at: nil)
      sync do
        @generation += 1
        @monitor_coverage = :unavailable
        @status = { state:, retry_at: }
        # Invalidate old attribution immediately without restamping samples.
        @snapshots.each_value { |frame| restrict_frame(frame, nil, live: false) }
      end
    end

    def measure
      @sampling_mutex.synchronize do
        context = sync { current_context }
        sample(context)
      end
    end

    def reconcile(snapshot, &block)
      @sampling_mutex.synchronize do
        context = sync { candidate_context(snapshot) }
        # Collector replacement is outside the publication lock. Samples from
        # the previous pool set cannot survive the generation/source fence.
        refresh_collectors(context)
        sample(context, &block)
      end
    end

    def current_run?(row, pid_namespace: nil)
      return false unless sync { @monitor_coverage == :active && @managed.include?(ident(row)) }

      super
    end

    protected

    def new_monitor
      Top::Recovery.new(self)
    end

    def open
      @containers = []
      @subsystems = {}
      @trusted_subsystems = {}
      @pools = []
      rebuild_index
    end

    def current_context
      Context.new(generation: @generation, local_revision: @local_revision, inventory: copy_data(@trusted_inventory),
                  catalog: containers.to_h { |ct| [ct.ident, ct.snapshot] }, proofs: @trusted_proofs.dup,
                  managed: @managed.dup, pending: @pending.dup, pools: @pools,
                  subsystems: @trusted_subsystems, live: @monitor_coverage == :active, candidate: false)
    end

    def refresh_collectors(context)
      return unless iostat

      pools = context.pools.select { |pool| pool[:state] == 'active' }
      sources = [context.generation, pools.map { |pool| pool.values_at(:name, :dataset) }]
      return if sources == @collector_sources

      replacement = OsCtl::Lib::Zfs::IOStat.new(pools: pools.map { |pool| pool[:name] })
      iostat.stop
      replacement.start
      @iostat = replacement
      @host = Top::Host.new(replacement, enable_netif: netif_enabled?, enable_zfs: zfs_enabled?)
      @collector_sources = sources
    end

    def candidate_context(snapshot)
      active = snapshot[:pools].select { |pool| pool[:state] == 'active' }.map { |pool| pool[:name] }
      fresh = snapshot[:inventory].select { |ct| active.include?(ct[:pool]) }
      managed = fresh.map { |ct| ident(ct) }
      retained = @trusted_inventory.reject { |ct| managed.include?(ident(ct)) }.select do |ct|
        !active.include?(ct[:pool]) || (ct[:state] == 'running' && @trusted_proofs.has_key?(ident(ct)))
      end
      inventory = fresh + retained
      pending = (snapshot[:pools].reject { |pool| active.include?(pool[:name]) }.map { |pool| pool[:name] } +
                 retained.reject { |ct| active.include?(ct[:pool]) }.map { |ct| ct[:pool] }).uniq
      catalog = inventory.to_h do |attrs|
        ct = new_container(attrs)
        netifs = snapshot[:netifs]
        ct.netifs = if netif_enabled? && managed.include?(ct.ident) && netifs
                      netifs.select { |i| i[:pool] == ct.pool && i[:ctid] == ct.id }.map { |i| Top::Container::NetIf.new(i) }
                    end
        [ct.ident, ct]
      end
      Context.new(generation: @generation, local_revision: @local_revision, inventory:, catalog:, proofs: @trusted_proofs.dup, managed:, pending:,
                  pools: snapshot[:pools], subsystems: snapshot[:subsystems] || {}, live: true, candidate: true)
    end

    def sample(context)
      @sampling_thread = Thread.current
      @sampling_context = context
      @ended = []
      @subsystems = context.subsystems
      @host.pools.replace(context.pools.map { |pool| pool[:name] })
      key = [context.generation, context.live, context.inventory.map { |ct| ct.values_at(:pool, :id, :state, :init_pid, :group_path, :dataset) },
             context.pools.map { |pool| pool.values_at(:name, :dataset, :state) }]
      if @history_key != key
        @previous = @strict_previous = nil
        @history_key = key
      end
      sweep = acquire
      if sweep.rows.any? { |id, row| row.start_run && context.proofs[id] != proof_key(row.start_run) }
        @previous = @strict_previous = nil
      end
      history = build_history(sweep, {})
      complete_roster = context.live && context.pending.empty? && context.managed.sort == context.inventory.map { |ct| ident(ct) }.sort
      history.closed = false unless complete_roster
      labels = context.catalog.transform_values(&:cpu_package_inuse)
      reason = complete_roster ? strict_verdict(sweep, history, sweep.generation).first : 'retained_inventory'
      frames = MODES.to_h { |mode| [mode, project_partial(sweep, history, {}, labels, mode, reason)] }
      frames.each_value do |frame|
        frame[:containers].reject! { |row| row[:pool] && @ended.include?(ident(row)) }
        restrict_frame(frame, history, live: context.live, complete: complete_roster, managed: context.managed)
      end
      return false if block_given? && !yield

      completed = monotonic_ns
      sync do
        return false unless context.generation == @generation

        if context.candidate
          active = context.pools.select { |pool| pool[:state] == 'active' }.map { |pool| pool[:name] }
          pruned = context.inventory.filter_map do |ct|
            id = ident(ct)
            id if active.include?(ct[:pool]) && !context.managed.include?(id) && @ended.include?(id)
          end
          @trusted_inventory = copy_data(context.inventory.reject { |ct| pruned.include?(ident(ct)) })
          @containers = context.catalog.except(*pruned).values
          rebuild_index
          @trusted_proofs = context.proofs.except(*pruned)
          history.rows.each do |id, row|
            @trusted_proofs[id] = proof_key(row.start_run) if context.managed.include?(id)
          end
          @managed = context.managed
          @pending = context.pending
          @pools = context.pools
          @trusted_subsystems = context.subsystems
          @monitor_coverage = :active
          @status = { state: 'live', retry_at: nil }
          @reconciled_local_revision = context.local_revision
        end
        frames.each_value do |frame|
          frame.update(sample_completed_monotonic_ns: completed, measurement_window_completed_monotonic_ns: completed)
        end
        @previous = history
        @strict_previous = complete_roster ? history : nil
        @snapshots = frames
        # A local proof change is an invalidation, even if the daemon fields
        # have not caught up yet. Unchanged control polls otherwise never sample.
        @local_revision += 1 if !context.candidate && context.live && !@ended.empty?
      end
      true
    ensure
      @sampling_context = nil
      @sampling_thread = nil
    end

    def sample_inventory
      [@sampling_context.inventory, nil]
    end

    def acquire
      sweep = super
      sweep.rows.each_value do |row|
        next unless row.start_run && row.finish_run
        next if proof_key(row.start_run) == proof_key(row.finish_run)

        row.finish_run = nil
        row.read_error = 'run_changed'
      end
      sweep
    end

    def prepare_catalog(_inventory, _catalog, **)
      @sampling_context.catalog.transform_values(&:snapshot)
    end

    def read_run(attrs, pid_namespace: nil)
      # UI action checks can run during acquisition. Only the sampling owner
      # may validate a new candidate; actions must use the installed proof.
      context = @sampling_thread == Thread.current ? @sampling_context : nil
      return [nil, 'invalid_run'] unless run_fields?(attrs)

      proof = Top::RunIdentity.new(pid: attrs[:init_pid], id: attrs[:id], group_path: attrs[:group_path],
                                   v1: OsCtl::Lib::CGroup.v1?, pid_namespace:, capture_namespaces: true)
      unless context&.candidate && context.managed.include?(ident(attrs))
        expected = context ? context.proofs[ident(attrs)] : sync { @trusted_proofs[ident(attrs)] }
        unless expected && expected == proof_key(proof)
          @ended << ident(attrs) if expected && context
          return [nil, 'run_changed']
        end
      end
      [proof, nil]
    rescue Errno::ENOENT, Errno::ESRCH
      @ended << ident(attrs) if context
      [nil, 'run_ended']
    rescue Top::RunIdentity::Invalid, SystemCallError, IOError
      [nil, 'invalid_run']
    end

    def proof_key(proof)
      [proof.ticks, proof.pid_namespace_identity, proof.load_namespace]
    end

    def restrict_frame(frame, history, live:, complete: false, managed: [])
      unless complete
        frame.update(complete: false, inventory_complete: false, state_counts: nil)
        frame[:zfs] = nil
        clear_attribution(frame[:node_totals], :zfsio, history, nil) if frame[:node_totals]
        host_row = frame[:containers].find { |row| !row[:pool] }
        %i[memory nproc cpu_usage cpu_us tx rx zfsio].each { |field| host_row[field] = nil } if host_row
      end
      frame[:invalid_reason] = 'retained_inventory' unless live
      frame[:containers].each do |row|
        next unless row[:pool]

        row[:unconfirmed] = !live || !managed.include?(ident(row))
        next if live && managed.include?(ident(row))

        %i[tx rx zfsio].each { |field| clear_attribution(row, field, history, ident(row)) }
        # On an asynchronous loss the last displayed rate is no longer current.
        next if history

        row[:cpu_usage] = nil
        clear_attribution(row, :cpu_us, nil, ident(row))
        row.update(cpu_baseline_sequence: nil, cpu_window_started_monotonic_ns: nil)
      end
      return if live

      frame[:zfs] = nil
      [frame[:node_totals], *frame[:containers].reject { |row| row[:pool] }].compact.each do |row|
        %i[tx rx zfsio].each { |field| clear_attribution(row, field, history, nil) }
      end
    end

    def clear_attribution(row, field, history, key)
      row[field] = nil
      row[:column_windows]&.delete(field)
      history&.origins&.delete([key, field])
    end
  end
end
