require 'osctl/cli/top/recovery_client'

module OsCtl::Cli
  # The only owner of the replaceable command/event pair. Events invalidate a
  # candidate; they never replay catalog mutations from an older observation.
  class Top::Recovery
    Invalid = Class.new(OsCtl::Client::Error)
    NotReady = Class.new(OsCtl::Client::Error)
    RETRY_DELAYS = [1, 2, 5].freeze
    RELEVANT_EVENTS = %w[osctld_shutdown state db ct_netif ct_scheduled ct_init_pid].freeze

    def initialize(model)
      @model = model
      @lock = Mutex.new
      @wakeup = ConditionVariable.new
      @stopping = false
      @clients = []
      @revision = 0
    end

    # Model construction does not block the UI on an unavailable daemon.
    def subscribe; end

    def start
      @thread = Thread.new { work }
    end

    def stop
      clients = @lock.synchronize do
        @stopping = true
        @wakeup.broadcast
        @clients.dup
      end
      clients.each { |client| close(client) }
      @thread&.join
    end

    protected

    def work
      failures = 0
      until stopping?
        begin
          connect
          connected { failures = 0 }
        rescue StandardError => e
          break if stopping?

          delay = RETRY_DELAYS[[failures, RETRY_DELAYS.length - 1].min]
          failures += 1
          @model.connection_lost(e.is_a?(NotReady) ? e.message : 'retry', retry_at: now + delay)
          retire
          pause(delay)
        ensure
          retire if stopping?
        end
      end
    ensure
      retire
    end

    def connect
      @command = open_client
      status = @command.request(:self_status)
      require_ready(status)
      @peer = @command.peer
      @events = open_client
      raise Invalid, 'daemon changed' unless @events.peer == @peer
      raise Invalid, 'subscription rejected' unless @events.request(:event_subscribe) == 'subscribed'

      @revision += 1
      @model.connection_lost('syncing')
    end

    def connected
      installed = nil
      installed_revision = nil
      until stopping?
        drain_events
        revision = @revision
        snapshot = read_snapshot
        next unless drain_events == 0 && revision == @revision

        unless installed == snapshot && installed_revision == revision && !@model.reconciliation_needed?
          reconciled = @model.reconcile(snapshot) do
            # Sampling is local and can take time. Fence it against the channels,
            # readiness and all invalidations observed since authoritative reads.
            require_ready(@command.request(:self_status))
            valid = @command.peer == @peer && @events.peer == @peer
            valid && read_snapshot == snapshot && drain_events == 0 && revision == @revision && !stopping?
          end
          if reconciled
            installed = snapshot
            installed_revision = revision
            yield
          end
        end
        deadline = now + 1
        while !stopping? && now < deadline
          break if drain_events > 0

          pause([0.1, deadline - now].min)
        end
      end
    end

    def read_snapshot
      require_ready(@command.request(:self_status))
      before = pools(@command.request(:pool_list))
      subsystems = @command.request(:group_cgsubsystems) if OsCtl::Lib::CGroup.v1?
      first = inventory(@command.request(:ct_list, read_hostname: false))
      netifs = read_netifs if @model.netif_enabled?
      last = inventory(@command.request(:ct_list, read_hostname: false))
      after = pools(@command.request(:pool_list))
      raise Invalid, 'inventory changed' unless first == last && before == after
      raise Invalid, 'inventory outside pools' unless last.all? { |ct| after.any? { |pool| pool[:name] == ct[:pool] } }
      raise Invalid, 'invalid cgroup metadata' if OsCtl::Lib::CGroup.v1? && !subsystems.is_a?(Hash)

      { pools: after, inventory: last, netifs:, subsystems: }
    end

    def read_netifs
      rows = @command.request(:netif_list)
      return nil unless rows.is_a?(Array)

      keys = []
      return nil unless rows.all? do |row|
        next false unless row.is_a?(Hash) && %i[pool ctid name].all? { |k| row[k].is_a?(String) && !row[k].empty? }
        next false unless row[:veth].nil? || row[:veth].is_a?(String)

        key = row.values_at(:pool, :ctid, :name)
        unique = !keys.include?(key)
        keys << key
        unique
      end

      rows.map { |row| row.slice(:pool, :ctid, :name, :veth) }.sort_by { |row| row.values_at(:pool, :ctid, :name) }
    rescue Top::RecoveryClient::Rejected
      # An RPC rejection may mean an optional collector is unavailable. A
      # transport loss/deadline must retire both streams instead.
      nil
    end

    def require_ready(status)
      raise NotReady, 'readiness unknown' unless status.is_a?(Hash) && [true, false].include?(status[:initialized])
      raise NotReady, 'starting' unless status[:initialized] == true
    end

    def pools(rows)
      raise Invalid, 'invalid pool inventory' unless rows.is_a?(Array)

      names = []
      rows.each do |pool|
        unless pool.is_a?(Hash) && %i[name dataset state].all? { |k| pool[k].is_a?(String) && !pool[k].empty? }
          raise NotReady, 'pool readiness unknown'
        end
        raise Invalid, 'duplicate pool' if names.include?(pool[:name])

        names << pool[:name]
      end
      rows.map { |pool| pool.slice(:name, :dataset, :state) }.sort_by { |pool| pool[:name] }
    end

    def inventory(rows)
      raise Invalid, 'invalid container inventory' unless rows.is_a?(Array)

      keys = []
      rows.each do |ct|
        unless ct.is_a?(Hash) && %i[pool id state].all? { |k| ct[k].is_a?(String) && !ct[k].empty? }
          raise Invalid, 'invalid container inventory'
        end

        key = ct.values_at(:pool, :id)
        raise Invalid, 'duplicate container' if keys.include?(key) || ct[:id] == '[host]'

        keys << key
        if ct[:state] == 'running' && !(ct[:init_pid].is_a?(Integer) && ct[:init_pid] > 0 && ct[:group_path].is_a?(String) && !ct[:group_path].empty?)
          raise Invalid, 'invalid container run'
        end
      end
      rows.map { |ct| ct.slice(:pool, :id, :state, :init_pid, :group_path, :dataset, :cpu_package_inuse) }
          .sort_by { |ct| ct.values_at(:pool, :id) }
    end

    def drain_events
      count = 0
      scanned = 0
      while @events.pending?
        raise Invalid, 'event overflow' if scanned >= 4096

        scanned += 1
        event = @events.event
        raise Invalid, 'invalid event' unless event.is_a?(Hash) && event[:type].is_a?(String) && event[:opts].is_a?(Hash)
        next unless RELEVANT_EVENTS.include?(event[:type])
        next if event[:type] == 'db' && !%w[pool container].include?(event[:opts][:object])
        raise Invalid, 'daemon shutdown' if event[:type] == 'osctld_shutdown'

        count += 1
        @revision += 1
        @model.connection_lost('syncing')
      end
      count
    end

    def open_client
      client = Top::RecoveryClient.new
      @lock.synchronize do
        raise Invalid, 'stopping' if @stopping

        @clients << client
      end
      client.open
      raise Invalid, 'stopping' if stopping?

      client
    end

    def retire
      clients = @lock.synchronize { @clients.shift(@clients.length) }
      clients.each { |client| close(client) }
    end

    def close(client)
      client.close if client.socket && !client.socket.closed?
    rescue IOError, SystemCallError
      nil
    end

    def stopping?
      @lock.synchronize { @stopping }
    end

    def pause(seconds)
      @lock.synchronize { @wakeup.wait(@lock, seconds) unless @stopping || seconds <= 0 }
    end

    def now
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
