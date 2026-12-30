require 'libosctl'

module OsCtl::Cli::Top
  class Tui::ModelThread
    # @return [Time, nil]
    attr_reader :last_measurement

    # @return [Integer]
    attr_reader :generation

    # @return [:realtime, :cumulative]
    attr_reader :mode

    def initialize(model, rate)
      @model = model
      @rate = rate
      @last_measurement = nil
      @generation = 0
      @mode = model.mode
      @data = { containers: [] }
      @queue = OsCtl::Lib::Queue.new
      @mutex = Mutex.new
    end

    def start
      @thread = Thread.new { work }
    end

    def stop
      return if @stopped

      @stopped = true
      @model.stop
      @queue << [:stop]
      @thread&.join
    end

    def get_data
      @mutex.synchronize do
        [@data, @last_measurement, @generation]
      end
    end

    # @param m [:realtime, :cumulative]
    def mode=(m)
      @queue << [:mode, m]
    end

    def iostat_enabled?
      @model.iostat_enabled?
    end

    def netif_enabled?
      @model.netif_enabled?
    end

    def zfs_enabled?
      @model.zfs_enabled?
    end

    def containers
      @model.containers
    end

    def current_run?(row, **)
      @model.current_run?(row, **)
    end

    def connection_status
      @model.connection_status
    end

    protected

    def work
      measure
      next_sample = monotonic + @rate

      loop do
        cmd, *args = @queue.pop(timeout: (next_sample - monotonic).clamp(0, 1))
        return if cmd == :stop

        if cmd == :mode
          measure(mode: args[0])
        elsif monotonic >= next_sample
          measure
          next_sample = monotonic + @rate
        else
          # A recovery handoff changes the projection, not the sampling clock.
          @mutex.synchronize do
            data = @model.data
            if data != @data
              @data = data
              @generation += 1
            end
          end
        end
      end
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def measure(mode: nil)
      @model.measure unless mode

      @mutex.synchronize do
        @last_measurement = Time.now unless mode

        if mode
          @model.mode = mode
          @mode = mode
        end

        @data = @model.data
        @generation += 1
      end
    end
  end
end
