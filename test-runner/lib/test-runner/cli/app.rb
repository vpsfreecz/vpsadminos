require 'gli'

module TestRunner::Cli
  class App
    include GLI::App

    def self.get
      cli = new
      cli.setup
      cli
    end

    def self.run
      exit(get.run(ARGV))
    end

    def setup
      program_desc 'vpsAdminOS test suite evaluator'
      version TestRunner::VERSION
      subcommand_option_handling :normal
      preserve_argv true
      arguments :strict
      hide_commands_without_desc true

      desc 'List available tests'
      arg_name '[path-pattern]'
      command 'ls' do |c|
        c.desc 'Filter by label'
        c.flag %w[l label], multiple: true

        c.desc 'Filter by tag'
        c.flag %w[t tag], multiple: true

        c.desc 'Filter by metadata expression'
        c.flag 'filter', multiple: true

        c.desc 'Nix system to evaluate tests for'
        c.flag 'system', default_value: TestRunner::NixCli::DEFAULT_SYSTEM

        c.desc 'Path to a Nix file returning the test framework configuration'
        c.flag 'test-config'

        c.action(&Command.run(:list))
      end

      desc 'Run test'
      arg_name '[path-pattern]'
      command 'test' do |c|
        c.desc 'Filter by label'
        c.flag %w[l label], multiple: true

        c.desc 'Filter by tag'
        c.flag %w[t tag], multiple: true

        c.desc 'Filter by metadata expression'
        c.flag 'filter', multiple: true

        c.desc 'How many tests to run in parallel, or auto'
        c.flag %w[j jobs], default_value: '1'

        c.desc 'Parent test order: descending cost with random ties, or uniform random'
        c.flag 'test-order', default_value: 'cost-random', must_match: %w[cost-random random]

        c.desc 'Build selected test images before starting VMs; disabling keeps the test cache and runtime resource scheduling'
        c.switch 'prebuild', default_value: false

        c.desc 'Estimated preparation memory per Nix build job, in MiB (positive integer; CPU parallelism is unchanged)'
        c.flag 'prebuild-memory-per-job-mib', type: Integer, default_value: TestRunner::Prebuild::DEFAULT_MEMORY_PER_JOB_MIB

        c.desc 'Maximum memory available to running test VMs, in MiB'
        c.flag 'max-memory-mib', type: Integer

        c.desc 'Maximum /dev/shm space available to running test VMs, in MiB'
        c.flag 'max-shm-mib', type: Integer

        c.desc 'Maximum CPUs available to running test VMs'
        c.flag 'max-cpus', type: Integer

        c.desc 'Memory to reserve from detected capacity, in MiB'
        c.flag 'memory-reserve-mib', type: Integer

        c.desc '/dev/shm space to reserve from detected capacity, in MiB'
        c.flag 'shm-reserve-mib', type: Integer

        c.desc 'CPUs to reserve from detected capacity'
        c.flag 'cpu-reserve', type: Integer

        c.desc 'Memory overcommit factor for detected capacity'
        c.flag 'memory-overcommit'

        c.desc '/dev/shm overcommit factor for detected capacity'
        c.flag 'shm-overcommit'

        c.desc 'CPU overcommit factor for detected capacity'
        c.flag 'cpu-overcommit'

        c.desc 'Seconds between detected resource capacity refreshes'
        c.flag 'resource-refresh-interval'

        c.desc 'Seconds between suite status messages, or 0 to disable'
        c.flag 'status-interval'

        c.desc 'Show verbose diagnostic progress messages'
        c.switch %w[v verbose], default_value: false

        c.desc 'Reset managed disks before each test attempt'
        c.switch %w[f fresh], default_value: false

        c.desc 'Nix system to evaluate tests for'
        c.flag 'system', default_value: TestRunner::NixCli::DEFAULT_SYSTEM

        c.desc 'Path to a Nix file returning the test framework configuration'
        c.flag 'test-config'

        c.desc 'Default timeout for machine commands, in seconds'
        c.flag %w[timeout], type: Integer, default_value: 900

        c.desc 'Stop scheduling tests after the first unexpected result'
        c.switch 'stop-on-failure', default_value: false

        c.desc 'Delete managed disks on exit; --no-destructive keeps them'
        c.switch 'destructive', default_value: true

        c.desc 'Directory where test logs and state are stored'
        c.flag 'state-dir'

        c.action(&Command.run(:test))
      end

      desc 'Debug test'
      arg_name '<test>'
      command 'debug' do |c|
        c.desc 'Reset managed disks before opening the interactive shell'
        c.switch %w[f fresh], default_value: false

        c.desc 'Directory where test logs and state are stored'
        c.flag 'state-dir'

        c.desc 'Nix system to evaluate tests for'
        c.flag 'system', default_value: TestRunner::NixCli::DEFAULT_SYSTEM

        c.desc 'Path to a Nix file returning the test framework configuration'
        c.flag 'test-config'

        c.desc 'Default timeout for machine commands, in seconds'
        c.flag %w[t timeout], type: Integer, default_value: 900

        c.action(&Command.run(:debug))
      end

      default_command 'ls'
    end
  end
end
