require 'osctl/cli/top/partial_model'
require 'osctl/cli/top/recovery'

module OsCtl::Cli
  # Local sampling consumes an immutable roster, never a daemon socket. A new
  # roster and its first frame are handed off together after recovery validates
  # its channels. JSON continues to use PartialModel without this cache.
  class Top::InteractiveModel < Top::PartialModel
    # Kept with the displayed frame, including a paused one. Unlike presentation
    # hashes/arrays, this immutable value survives snapshot copying unchanged.
    InspectionRun = Data.define(:pool, :id, :group_path, :init_pid, :proof)

    Context = Struct.new(:generation, :local_revision, :inventory, :catalog, :proofs, :sources, :managed,
                         :pending, :pools, :local_pools, :subsystems, :live, :candidate, :known,
                         :host, :collector, :collector_sources, keyword_init: true)

    def initialize(**)
      @sampling_mutex = Mutex.new
      @local_revision = @reconciled_local_revision = 0
      @trusted_inventory = []
      @trusted_proofs = {}
      @trusted_sources = {}
      @local_pools = []
      @known_roster = false
      @managed = []
      @pending = []
      @status = { state: 'starting', retry_at: nil }
      @inspection_revisions = Hash.new(0)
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
        @strict_previous = nil
        # Authority changes immediately; the installed sample's readings,
        # timestamps and cumulative origins do not.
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
        sample(context, &block)
      end
    end

    def current_run?(row, pid_namespace: nil)
      displayed = row[:inspection_run]
      return false unless displayed.is_a?(InspectionRun)

      revision = sync do
        inspection_revision(row) if inspection_current?(row, displayed)
      end
      return false unless revision

      proof, = read_run(row, pid_namespace:, installed: true)
      return false unless proof && proof_key(proof) == displayed.proof

      # The namespace is already pinned by the caller. Local I/O above must not
      # hold the publication lock; lifecycle and replacement are fenced here.
      sync { revision == inspection_revision(row) && inspection_current?(row, displayed) }
    end

    def changed!(type = :lifecycle, key = nil)
      @inspection_revisions[key] += 1 if type == :lifecycle
      super
    end

    protected

    def inspection_revision(row)
      [@inspection_revisions[nil], @inspection_revisions[ident(row)]]
    end

    def inspection_current?(row, displayed)
      key = ident(row)
      live = index[key]
      fields = [displayed.pool, displayed.id, displayed.group_path, displayed.init_pid]
      row[:run_verified] && row.values_at(:pool, :id, :group_path, :init_pid) == fields &&
        row[:init_start_time_ticks] == displayed.proof[0] && live&.running? &&
        fields == [live.pool, live.id, live.group_path, live.init_pid] &&
        @trusted_proofs[key] == displayed.proof && !dirty?(@changes, :lifecycle, key) &&
        @snapshots.fetch(:realtime, {}).fetch(:containers, []).any? do |latest|
          latest[:run_verified] && latest[:inspection_run] == displayed
        end
    end

    def new_host(collector = iostat)
      Top::Host.new(collector, enable_netif: netif_enabled?, enable_zfs: zfs_enabled?, independent_zfs: true)
    end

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
                  sources: @trusted_sources.dup, managed: @managed.dup, pending: @pending.dup, pools: @pools,
                  local_pools: @local_pools, known: @known_roster,
                  subsystems: @trusted_subsystems, live: @monitor_coverage == :active, candidate: false)
    end

    def refresh_collectors(context)
      context.collector_sources = pool_sources(context)
      context.host = @host.snapshot
      if iostat && context.collector_sources != @collector_sources
        # Stage a replacement without stopping the installed reader. A rejected
        # candidate cannot replace its collector or the published baselines.
        context.collector = OsCtl::Lib::Zfs::IOStat.new(pools: context.local_pools.map { |pool| pool[:name] })
        context.collector.start
        context.host = new_host(context.collector)
      end
      context.host.pools.replace(context.local_pools.map { |pool| pool[:name] })
    end

    def pool_sources(context)
      context.local_pools.map { |pool| pool.values_at(:name, :dataset) }.sort
    end

    def host
      @sampling_thread == Thread.current && @sampling_context ? @sampling_context.host : @host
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
                    elsif !managed.include?(ct.ident)
                      index[ct.ident]&.snapshot&.netifs
                    end
        [ct.ident, ct]
      end
      local_pools = snapshot[:pools].select { |pool| active.include?(pool[:name]) } +
                    @local_pools.select { |pool| !active.include?(pool[:name]) && retained.any? { |ct| ct[:pool] == pool[:name] } }
      Context.new(generation: @generation, local_revision: @local_revision, inventory:, catalog:, proofs: @trusted_proofs.dup, managed:, pending:,
                  sources: @trusted_sources.dup, pools: snapshot[:pools], local_pools:, known: true,
                  subsystems: snapshot[:subsystems] || @trusted_subsystems, live: true, candidate: true)
    end

    def sample(context)
      retired_collector = nil
      previous_subsystems = @subsystems
      @sampling_thread = Thread.current
      @sampling_context = context
      @ended = []
      @source_changed = false
      @subsystems = context.subsystems
      refresh_collectors(context)
      sweep = acquire
      validate_sources(sweep, context)
      history = build_history(sweep, {})
      history.closed = false unless context.known
      complete_roster = context.live && context.pending.empty? && context.managed.sort == context.inventory.map { |ct| ident(ct) }.sort
      labels = context.catalog.transform_values(&:cpu_package_inuse)
      reason = complete_roster ? strict_verdict(sweep, history, sweep.generation).first : 'retained_inventory'
      frames = MODES.to_h { |mode| [mode, project_partial(sweep, history, {}, labels, mode, reason)] }
      frames.each_value do |frame|
        frame[:containers].reject! { |row| row[:pool] && @ended.include?(ident(row)) }
        restrict_frame(frame, history, live: context.live, complete: complete_roster, managed: context.managed, inventory: context.inventory)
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
          retained = @trusted_inventory.map { |ct| ident(ct) } - context.managed
          @trusted_proofs = context.proofs.slice(*retained)
          @trusted_sources = context.sources.slice(*retained)
          history.rows.each do |id, row|
            next unless context.managed.include?(id)

            @trusted_proofs[id] = proof_key(row.start_run)
            @trusted_sources[id] = measurement_sources(row)
          end
          @managed = context.managed
          @pending = context.pending
          @pools = context.pools
          @local_pools = context.local_pools
          @known_roster = true
          @trusted_subsystems = context.subsystems
          @monitor_coverage = :active
          @status = { state: 'live', retry_at: nil }
          @reconciled_local_revision = context.local_revision
        end
        frames.each_value do |frame|
          frame.update(sample_completed_monotonic_ns: completed, measurement_window_completed_monotonic_ns: completed)
        end
        @previous = history
        @previous_pool_sources = pool_sources(context)
        @strict_previous = complete_roster ? history : nil
        @snapshots = frames
        @host = context.host
        if context.collector
          retired_collector = @iostat
          @iostat = context.collector
          context.collector = nil
          @collector_sources = context.collector_sources
        end
        # A local proof change is an invalidation, even if the daemon fields
        # have not caught up yet. Unchanged control polls otherwise never sample.
        @local_revision += 1 if !context.candidate && context.live && (!@ended.empty? || @source_changed || !history.closed)
      end
      true
    ensure
      @subsystems = previous_subsystems
      @sampling_context = nil
      @sampling_thread = nil
      retired_collector&.stop
      context.collector&.stop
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

    def read_run(attrs, pid_namespace: nil, installed: false)
      # UI action checks can run during acquisition. Only the sampling owner
      # may validate a new candidate; actions must use the installed proof.
      context = @sampling_context if !installed && @sampling_thread == Thread.current
      return [nil, 'invalid_run'] unless run_fields?(attrs)

      proof = Top::RunIdentity.new(pid: attrs[:init_pid], id: attrs[:id], group_path: attrs[:group_path],
                                   v1: OsCtl::Lib::CGroup.v1?, pid_namespace:, capture_namespaces: true)
      return [nil, 'invalid_run'] unless proof.pid_namespace_identity && proof.load_namespace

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

    def row_identity(row)
      [super, proof_key(row.start_run)]
    end

    def measurement_sources(row)
      measurement = row.measurement
      { tx: measurement&.netif_sources, rx: measurement&.netif_sources, zfsio: measurement&.dataset_sources }
    end

    def validate_sources(sweep, context)
      sweep.rows.each do |id, row|
        next unless row.measurement
        next if context.candidate && context.managed.include?(id)

        actual = measurement_sources(row)
        %i[tx rx zfsio].each do |field|
          expected = context.sources.dig(id, field)
          next if expected && expected == actual[field]

          row.measurement.data[field] = nil
          @source_changed = true if expected != actual[field]
        end
      end
    end

    def source_discontinuity?(field, key, sweep, dataset_changed)
      super || (field == :zfsio && key.nil? && @previous_pool_sources != pool_sources(@sampling_context))
    end

    def source_replaced?(field, current, old)
      return super unless field == :zfsio

      current&.dataset_sources != old&.dataset_sources
    end

    def project_partial(sweep, ...)
      super.merge(zfs: sweep.machine.local_zfs_diff(@previous&.machine))
    end

    def project_row(attrs, history, ...)
      data = super
      if data[:run_verified] && (row = history.rows[ident(attrs)])
        proof = row.start_run
        data[:inspection_run] = InspectionRun.new(
          pool: attrs[:pool].dup.freeze, id: attrs[:id].dup.freeze,
          group_path: row.ct.group_path.dup.freeze, init_pid: row.ct.init_pid,
          proof: [proof.ticks, proof.pid_namespace_identity.dup.freeze, proof.load_namespace.dup.freeze].freeze
        )
      end
      data
    end

    def restrict_frame(frame, history, live:, complete: false, managed: [], inventory: nil)
      unless complete
        frame.update(complete: false, inventory_complete: false, state_counts_approximate: true)
        if inventory
          frame[:state_counts] = if @sampling_context.known
                                   inventory.map do |ct|
                                     ct[:state] == 'running' && !history.rows.has_key?(ident(ct)) ? 'unknown' : ct[:state]
                                   end.tally
                                 end
        end
        host_row = frame[:containers].find { |row| !row[:pool] }
        host_row[:approximate] = true if host_row
      end
      frame[:invalid_reason] = 'retained_inventory' unless live
      frame[:containers].each do |row|
        next unless row[:pool]

        row[:unconfirmed] = !live || !managed.include?(ident(row))
      end
    end
  end
end
