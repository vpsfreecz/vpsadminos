require 'digest'
require 'json'
require 'tmpdir'
require 'test-runner/gc_root'

module TestRunner
  class Prebuild
    DEFAULT_MEMORY_PER_JOB_MIB = 8192
    # More than twice the observed aggregate 758 MiB/configuration, rounded
    # up to whole GiB. This sizes evaluation breadth, not local build jobs.
    EVALUATION_MEMORY_MIB = 2048
    ROOT_DIRECTORY = 'os-test-runner-prebuilds'.freeze

    attr_reader :log_path

    def initialize(test_scripts, resource_pool:, state_dir:, memory_per_job_mib: DEFAULT_MEMORY_PER_JOB_MIB,
                   system: NixCli::DEFAULT_SYSTEM, test_config_path: nil, repo_root: nil, root_directory: nil)
      @scripts = test_scripts
      @pool = resource_pool
      @state_dir = state_dir
      @memory_per_job_mib = Integer(memory_per_job_mib)
      raise ArgumentError, 'prebuild-memory-per-job-mib must be positive' if @memory_per_job_mib <= 0

      @nix = NixCli.new(system:, test_config_path:, repo_root:)
      runtime = ENV.fetch('XDG_RUNTIME_DIR', nil)
      runtime = Dir.tmpdir if runtime.nil? || runtime.empty?
      @root_directory = root_directory || File.join(runtime, "#{ROOT_DIRECTORY}-#{Process.uid}")
    end

    def open
      prepared = @scripts.empty?
      return yield({}) if prepared

      FileUtils.mkdir_p(@state_dir)
      directory = Dir.mktmpdir('prebuild-', @state_dir)
      @log_path = File.join(directory, 'build.log')
      selected = @scripts.map(&:test).uniq.group_by { |test| identity(test) }
      requests = selected.map do |id, tests|
        test = tests.first
        { id:, path: test.path, testArgs: test.test_args || {}, templateArgs: test.template_args || {} }
      end
      File.write(File.join(directory, 'selection.json'), JSON.pretty_generate(requests))
      File.write(log_path, "Preparation selection: #{JSON.generate(requests)}\n")
      @inherited_jobs = @nix.local_max_jobs
      warn "Preparing #{requests.length} selected tests; build log: #{log_path}"

      prepare_slices(requests, selected, {}, 1) do |configs|
        expected = selected.values.flatten
        unless configs.length == expected.length && expected.all? { |test| configs.has_key?(test) }
          raise 'Incomplete preparation configuration union'
        end

        warn "Preparation complete: #{configs.length} test configurations; starting runtime"
        prepared = true
        yield(configs)
      end
    rescue StandardError => e
      raise if prepared

      append_log("Preparation failed: #{e.message}") if log_path
      raise "Test preparation failed: #{e.message}#{log_path ? "; build log: #{log_path}" : ''}"
    end

    protected

    def identity(test)
      Digest::SHA256.hexdigest(JSON.generate([test.path, test.test_args || {}, test.template_args || {}]))
    end

    def prepare_slices(requests, selected, configs, number, &runtime)
      return runtime.call(configs) if requests.empty?

      available, jobs = preparation_capacity(number, 'instantiate')
      hard_width = available&.div(EVALUATION_MEMORY_MIB)
      width = if hard_width.nil?
                1
              elsif requests.length <= hard_width || requests.length - hard_width <= hard_width.div(4)
                requests.length
              else
                hard_width
              end
      slice = requests.take(width)
      ids = slice.map { |request| request.fetch(:id) }
      append_log("Preparation slice #{number}: hard width=#{hard_width.inspect}, width=#{width}, " \
                 "identities=#{JSON.generate(ids)}")

      # Nested existing root scopes retain every completed manifest through
      # later slices and runtime cleanup, without keeping evaluator clients.
      GcRoot.new(root_directory: @root_directory).open do |output_root|
        GcRoot.new(root_directory: @root_directory).open do |drv_root|
          with_cancellation do
            @nix.instantiate_test_batch(slice, drv_root, max_jobs: jobs, log_path:)
          end
          drv = File.realpath(drv_root)
          unless %r{\A/nix/store/[^/]+\.drv\z}.match?(drv) && File.file?(drv)
            raise "Invalid preparation derivation root: #{drv_root}"
          end

          append_log("Preparation slice #{number} instantiate complete: #{drv}")

          _available, jobs = preparation_capacity(number, 'realize')
          with_cancellation do
            @nix.realize_test_batch(drv, output_root, max_jobs: jobs, log_path:)
          end
          configs.merge!(load_manifest(output_root, selected.slice(*ids)))
          append_log("Preparation slice #{number} realize and manifest validation complete")
        end
        prepare_slices(requests.drop(width), selected, configs, number + 1, &runtime)
      end
    end

    def preparation_capacity(number, stage)
      available, status = @pool.prebuild_memory_sample
      message = "Preparation slice #{number} #{stage}: #{status}; usable=#{available.inspect} MiB, " \
                "evaluator estimate=#{EVALUATION_MEMORY_MIB} MiB/config, " \
                "build estimate=#{@memory_per_job_mib} MiB/job, inherited Nix local max-jobs=#{@inherited_jobs}"
      if available && available < EVALUATION_MEMORY_MIB
        raise "Insufficient preparation memory: #{message}"
      end

      if @inherited_jobs == 0
        message += '; max-jobs=0 (remote-only/substitution; remote memory is not sized)'
        message += '; unknown headroom: singleton evaluation' if available.nil?
        jobs = 0
      else
        if available.nil?
          raise 'Unable to detect preparation memory; set --max-memory-mib to a usable capacity'
        end

        jobs = [@inherited_jobs, available / @memory_per_job_mib].min
        if jobs <= 0
          raise "Insufficient preparation memory: #{message}; " \
                'adjust capacity, reserve, or --prebuild-memory-per-job-mib'
        end
      end
      message += "; preparation max-jobs=#{jobs}"
      append_log(message)
      warn message
      [available, jobs]
    end

    def append_log(message)
      File.open(log_path, 'a') { |file| file.puts(message) }
    end

    def load_manifest(path, selected)
      manifest = JSON.parse(File.read(path))
      unless manifest.is_a?(Array) && manifest.all? { |entry| entry.is_a?(Hash) }
        raise 'Invalid preparation manifest'
      end

      ids = manifest.map { |entry| entry['id'] }
      unless ids.uniq.length == ids.length && ids.sort == selected.keys.sort
        raise 'Preparation manifest has missing, duplicate, or unexpected tests'
      end

      manifest.each_with_object({}) do |entry, configs|
        json = entry.fetch('json')
        unless json.is_a?(String) && json.start_with?('/nix/store/') && File.file?(json)
          raise "Invalid prepared JSON store path for #{entry.fetch('id')}"
        end

        selected.fetch(entry.fetch('id')).each do |test|
          scripts = @scripts.select { |script| script.test == test }
          configs[test] = TestConfig.load(test, config_path: json).validate!(scripts)
        end
      end
    end

    def with_cancellation
      handlers = %w[TERM HUP].to_h do |signal|
        [signal, Signal.trap(signal) { raise SignalException, signal }]
      end
      yield
    ensure
      handlers&.each { |signal, handler| Signal.trap(signal, handler) }
    end
  end
end
