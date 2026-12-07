# frozen_string_literal: true

require 'spec_helper'
require 'timeout'

RSpec.describe TestRunner::Executor do
  let(:executor_state_dir) { Dir.mktmpdir('executor-spec') }

  after do
    FileUtils.remove_entry(executor_state_dir)
  end

  def build_executor(test_scripts, **opts)
    described_class.new(
      test_scripts,
      state_dir: executor_state_dir,
      jobs: 1,
      jobs_auto: false,
      max_memory_mib: nil,
      max_shm_mib: nil,
      max_cpus: nil,
      memory_reserve_mib: nil,
      shm_reserve_mib: nil,
      cpu_reserve: nil,
      resource_detector: resource_detector,
      default_timeout: 60,
      stop_on_failure: false,
      destructive: false,
      recreate_disks: false,
      system: 'x86_64-linux',
      test_config_path: nil,
      **opts
    )
  end

  it 'refuses occupied state before touching logs or disks' do
    test = build_test
    executor = build_executor([test.test_scripts['default']])
    dir = executor.send(:test_state_dir, test)
    TestRunner::TestState.with_lock(dir) do
      marker = File.join(dir, 'test-result.txt')
      File.write(marker, 'retained result')
      expect do
        executor.send(:run_test, test, [test.test_scripts['default']], prefix: '[1/1]')
      end.to raise_error(RuntimeError, /already in use/)
      expect(File.read(marker)).to eq('retained result')
      expect(File.exist?(File.join(dir, 'test-runner.log'))).to be(false)
    end
  end

  it 'joins the other workers before propagating a worker failure' do
    executor = build_executor([])
    completed = false
    failing = Thread.new do
      Thread.current.report_on_exception = false
      raise 'busy test state'
    end
    other = Thread.new { completed = true }
    executor.instance_variable_set(:@workers, [failing, other])

    expect { executor.send(:wait_for_workers) }.to raise_error(RuntimeError, 'busy test state')
    expect(completed).to be(true)
    expect(other).not_to be_alive
  end

  def run_test_with_output(executor, test, scripts, lines:, exitstatus: 0, writer_close_delay: 0, attempt: 0)
    dir = executor.send(:test_state_dir, test)
    FileUtils.mkdir_p(dir)

    reader, writer = IO.pipe
    writer_copy = writer.dup
    child_pid = fork { exit exitstatus }
    writer_thread = Thread.new do
      lines.each { |line| writer_copy.puts(line) }
      sleep(writer_close_delay) if writer_close_delay > 0
      writer_copy.close
    end
    actual_wait = Process.method(:wait)
    logs = []

    allow(IO).to receive(:pipe).and_return([reader, writer])
    allow(Process).to receive(:fork).and_return(child_pid)
    allow(Process).to receive(:wait) { |pid| actual_wait.call(pid) }
    allow(OsVm::PortReservation).to receive(:get_ports).and_return([10_000, 10_001, 10_002, 10_003])
    allow(OsVm::PortReservation).to receive(:release_ports)
    allow(executor).to receive(:log) { |msg = ''| logs << msg }

    result = executor.send(:run_test, test, scripts, prefix: '[1/1]', attempt:)

    writer_thread.join
    [result, logs, dir]
  end

  def run_test_with_captured_evaluator(marker_prefix:, payload:, status:, error: nil)
    test = build_test
    script = test.test_scripts.fetch('default')
    executor = build_executor([script])
    evaluator = Class.new do
      define_method(:initialize) { |*_args, **_kwargs| nil }
      define_method(:run) do |&block|
        raise 'captured stdout is not synchronous' unless $stdout.sync
        raise 'captured stderr is not synchronous' unless $stderr.sync

        $stdout.puts("#{marker_prefix}#{payload}")
        $stderr.write("#{status}\n")
        raise error if error

        block.call(
          'type' => 'script',
          'script' => 'default',
          'success' => true,
          'elapsed_time' => 0.1,
          'expected_to_succeed' => true,
          'expected_result' => true
        )
      end
    end
    stub_const('TestRunner::TestEvaluator', evaluator)
    allow(OsVm::PortReservation).to receive(:get_ports).and_return([10_000, 10_001, 10_002, 10_003])
    allow(OsVm::PortReservation).to receive(:release_ports)
    allow(executor).to receive(:log)

    original_stdout_sync = $stdout.sync
    original_stderr_sync = $stderr.sync
    $stdout.sync = false
    $stderr.sync = true

    begin
      result = executor.send(:run_test, test, [script], prefix: '[1/1]')
    ensure
      $stdout.sync = original_stdout_sync
      $stderr.sync = original_stderr_sync
    end

    [result, executor.send(:test_state_dir, test)]
  end

  {
    'generic livepatch' => 'VPSADMINOS_LIVEPATCH_GENERIC_RESULT ',
    'NFS livepatch oracle' => 'VPSADMINOS_LIVEPATCH_ORACLE_RESULT '
  }.each do |consumer, marker_prefix|
    it "keeps a large #{consumer} marker separate from evaluator status" do
      payload_object = {
        'schemaVersion' => 1,
        'contract' => consumer,
        'padding' => 'x' * 12_000
      }
      payload = JSON.generate(payload_object)
      marker = "#{marker_prefix}#{payload}"
      status = "[2026-11-15 17:00:00 +0100] [1/1] '#{consumer}' succeeded in 0.1s"

      expect(marker.bytesize + 1).to be > 11_197

      result, dir = run_test_with_captured_evaluator(marker_prefix:, payload:, status:)
      log = File.binread(File.join(dir, 'test-runner.log'))
      records = log.lines(chomp: true)

      expect(log).to eq("#{marker}\n#{status}\n")
      expect(records).to eq([marker, status])
      expect(JSON.parse(records.fetch(0).delete_prefix(marker_prefix))).to eq(payload_object)
      expect(result).to be_successful
      expect(result.script_results.fetch(0)).to be_successful
      expect(File.read(File.join(dir, 'test-result.txt')).strip).to eq('expected_success')
    end
  end

  it 'propagates an evaluator failure after writing captured output' do
    result, dir = run_test_with_captured_evaluator(
      marker_prefix: 'VPSADMINOS_LIVEPATCH_GENERIC_RESULT ',
      payload: JSON.generate('padding' => 'x' * 12_000),
      status: "[2026-11-15 17:00:00 +0100] [1/1] 'failure' failed in 0.1s",
      error: RuntimeError.new('synthetic evaluator failure')
    )

    expect(result).to be_failed
    expect(result.script_results.fetch(0)).to be_failed
    expect(File.read(File.join(dir, 'test-result.txt')).strip).to eq('unexpected_failure')
  end

  it 'fills the pending queue with scripts grouped by test' do
    test_a = build_test(path: 'suite/a', name: 'a', scripts: { 'smoke' => {}, 'full' => {} })
    test_b = build_test(path: 'suite/b', name: 'b')
    executor = build_executor(
      [test_a.test_scripts['smoke'], test_a.test_scripts['full'], test_b.test_scripts['default']]
    )
    queued = executor.send(:pending)

    grouped = queued.to_h { |_index, test, scripts| [test.path, scripts.map(&:name).sort] }
    expect(grouped).to eq(
      'suite/a' => %w[full smoke],
      'suite/b' => ['default']
    )
  end

  describe 'parent ordering' do
    def seeded_executor(scripts, seed:, **opts)
      previous_seed = srand(seed)
      build_executor(scripts, **opts)
    ensure
      srand(previous_seed)
    end

    let(:ranked_tests) do
      [5, 50, 20, 10, 50, 20, 20].each_with_index.map do |cost, index|
        build_test(path: "suite/#{index}", scheduling_cost: cost)
      end
    end

    it 'orders exact cost groups descending and uniformly shuffles each group once' do
      scripts = ranked_tests.map { |test| build_test_script(test) }
      random = Random.new(1234)
      expected = [50, 20, 10, 5].flat_map do |cost|
        ranked_tests.select { |test| test.scheduling_cost == cost }.shuffle(random:)
      end
      executor = seeded_executor(scripts, seed: 1234)
      queued = executor.send(:pending).map { |_index, test, _scripts| test }

      expect(queued).to eq(expected)
      expect(queued.map(&:scheduling_cost)).to eq([50, 50, 20, 20, 20, 10, 5])
      orders = (0...6).map do |seed|
        seeded_executor(scripts, seed:).send(:pending).map { |_index, test, _scripts| test.path }
      end
      expect(orders.uniq.length).to be > 1
    end

    it 'restores uniform parent ordering when requested' do
      scripts = ranked_tests.map { |test| build_test_script(test) }
      executor = seeded_executor(scripts, seed: 1234, test_order: 'random')
      queued = executor.send(:pending).map { |_index, test, _scripts| test }

      expect(queued).to eq(ranked_tests.shuffle(random: Random.new(1234)))
      expect(queued.map(&:scheduling_cost)).not_to eq([50, 50, 20, 20, 20, 10, 5])
    end

    it 'keeps one whole-parent rank for a focused script subset' do
      parent = build_test(
        scheduling_cost: 50,
        scripts: { 'first' => {}, 'selected' => {}, 'last' => {} }
      )
      script = parent.test_scripts.fetch('selected')
      executor = build_executor([script])

      expect(executor.send(:pending)).to eq([[0, parent, [script]]])
      expect(parent.scheduling_cost).to eq(50)
    end

    it 'rejects unknown ordering modes' do
      expect do
        build_executor([], test_order: 'invalid')
      end.to raise_error(ArgumentError, /test-order must be cost-random or random/)
    end
  end

  it 'starts the configured number of workers during a run' do
    test = build_test
    executor = build_executor([test.test_scripts['default']], jobs: 3)
    allow(executor).to receive(:start_worker)
    allow(executor).to receive(:wait_for_workers)
    allow(executor).to receive(:log)

    executor.run

    expect(executor).to have_received(:start_worker).with(0)
    expect(executor).to have_received(:start_worker).with(1)
    expect(executor).to have_received(:start_worker).with(2)
  end

  it 'retries test attempts with stop_on_failure until the result matches expectations' do
    test = build_test(attempts: 3)
    script = test.test_scripts['default']
    unexpected = TestRunner::TestResult.new(
      test,
      [TestRunner::TestScriptResult.new(script, false, 0.1)],
      true,
      0.1,
      '/tmp/state'
    )
    expected = TestRunner::TestResult.new(
      test,
      [TestRunner::TestScriptResult.new(script, true, 0.2)],
      true,
      0.2,
      '/tmp/state'
    )
    executor = build_executor([script], stop_on_failure: true)
    executor.instance_variable_set(:@pending, [[0, test, [script]]])
    allow(executor).to receive(:run_test_attempt).and_return(unexpected, expected)
    allow(executor).to receive(:preserve_test_attempt_logs).and_return(true)
    allow(executor).to receive(:sleep)

    executor.send(:run_worker, 0)

    expect(executor).to have_received(:run_test_attempt).twice
    expect(executor).to have_received(:preserve_test_attempt_logs).with(test, 1).once
    expect(executor.results.first).to be_successful
    expect(executor.results.first.elapsed_time).to be_within(0.001).of(0.3)
    expect(executor.send(:stop_work?)).to be(false)
  end

  it 'retries only scripts with unexpected results' do
    test = build_test(
      scripts: {
        'stable' => {},
        'flaky' => { 'attempts' => 3 }
      }
    )
    stable = test.test_scripts['stable']
    flaky = test.test_scripts['flaky']
    first = TestRunner::TestResult.new(
      test,
      [
        TestRunner::TestScriptResult.new(stable, true, 0.1),
        TestRunner::TestScriptResult.new(flaky, false, 0.2)
      ],
      true,
      0.3,
      '/tmp/state'
    )
    second = TestRunner::TestResult.new(
      test,
      [TestRunner::TestScriptResult.new(flaky, true, 0.4)],
      true,
      0.4,
      '/tmp/state'
    )
    executor = build_executor([stable, flaky])
    executor.instance_variable_set(:@pending, [[0, test, [stable, flaky]]])
    allow(executor).to receive(:run_test_attempt).and_return(first, second)
    allow(executor).to receive(:preserve_test_attempt_logs).and_return(true)
    allow(executor).to receive(:sleep)

    executor.send(:run_worker, 0)

    expect(executor).to have_received(:run_test_attempt).with(0, test, [stable, flaky], 0)
    expect(executor).to have_received(:run_test_attempt).with(0, test, [flaky], 1)
    expect(executor.results.first.script_results.map(&:test_script)).to eq([stable, flaky])
    expect(executor.results.first).to be_successful
  end

  it 'retains attempt logs without duplicating results, copying disks or following symlinks' do
    test = build_test

    Dir.mktmpdir('test-runner-attempt-') do |root|
      executor = build_executor([test.test_scripts['default']], state_dir: root)
      dir = executor.send(:test_state_dir, test)
      FileUtils.mkdir_p(dir)
      File.binwrite(File.join(dir, 'test-runner.log'), "first failure\n\x00")
      File.write(File.join(dir, 'machine-shell.log'), 'failed command')
      File.write(File.join(dir, 'test-result.txt'), 'unexpected_failure')
      File.write(File.join(dir, 'disk.img'), 'not a log')
      FileUtils.mkdir_p(File.join(dir, 'shared-dir'))
      File.write(File.join(dir, 'shared-dir', 'nested.log'), 'not a standard log')
      File.symlink('machine-shell.log', File.join(dir, 'linked.log'))

      expect(executor.send(:preserve_test_attempt_logs, test, 1)).to be(true)
      archive = Dir.glob(File.join(dir, 'attempt-1-*')).fetch(0)
      expect(Dir.children(archive).sort).to eq(%w[machine-shell.log outcome.txt test-runner.log])
      expect(File.binread(File.join(archive, 'test-runner.log'))).to eq("first failure\n\x00")
      expect(File.read(File.join(archive, 'outcome.txt'))).to eq('unexpected_failure')

      File.write(File.join(dir, 'test-runner.log'), 'second attempt')
      File.write(File.join(dir, 'test-result.txt'), 'expected_success')
      expect(File.binread(File.join(archive, 'test-runner.log'))).to eq("first failure\n\x00")
      expect(Dir.glob(File.join(dir, '**', 'test-result.txt'))).to eq([File.join(dir, 'test-result.txt')])
    end
  end

  it 'retains attempt logs without replacing an existing archive' do
    test = build_test

    Dir.mktmpdir('test-runner-attempt-') do |root|
      executor = build_executor([test.test_scripts['default']], state_dir: root)
      dir = executor.send(:test_state_dir, test)
      FileUtils.mkdir_p(File.join(dir, 'attempt-1'))
      File.write(File.join(dir, 'attempt-1', 'test-runner.log'), 'retained')
      File.write(File.join(dir, 'test-runner.log'), 'current')
      allow(executor).to receive(:log)

      expect(executor.send(:preserve_test_attempt_logs, test, 1)).to be(true)
      expect(File.read(File.join(dir, 'attempt-1', 'test-runner.log'))).to eq('retained')
      expect(File.read(File.join(dir, 'test-runner.log'))).to eq('current')
      archive = Dir.glob(File.join(dir, 'attempt-1-*')).fetch(0)
      expect(File.read(File.join(archive, 'test-runner.log'))).to eq('current')
    end
  end

  it 'retains original attempt logs when a copy fails' do
    test = build_test

    Dir.mktmpdir('test-runner-attempt-') do |root|
      executor = build_executor([test.test_scripts['default']], state_dir: root)
      dir = executor.send(:test_state_dir, test)
      FileUtils.mkdir_p(dir)
      File.write(File.join(dir, 'test-runner.log'), 'retained failure')
      allow(FileUtils).to receive(:cp).and_raise(Errno::ENOSPC)
      allow(executor).to receive(:log)

      expect(executor.send(:preserve_test_attempt_logs, test, 1)).to be(false)
      expect(File.read(File.join(dir, 'test-runner.log'))).to eq('retained failure')
    end
  end

  it 'does not retry or lose the failed result when attempt logs cannot be retained' do
    test = build_test(attempts: 3)
    script = test.test_scripts['default']
    failed = TestRunner::TestResult.new(
      test, [TestRunner::TestScriptResult.new(script, false, 0.1)], true, 0.1, '/tmp/state'
    )
    executor = build_executor([script])
    allow(executor).to receive(:run_test_attempt).and_return(failed)
    allow(executor).to receive(:preserve_test_attempt_logs).with(test, 1).and_return(false)
    allow(executor).to receive(:sleep)

    result = executor.send(:run_test_with_retries, 0, test, [script])

    expect(executor).to have_received(:run_test_attempt).once
    expect(executor).not_to have_received(:sleep)
    expect(result).not_to be_successful
    expect(result.script_results.first).to eq(failed.script_results.first)
  end

  it 'does not retry a test after a guest kernel failure' do
    test = build_test(attempts: 3)
    script = test.test_scripts.fetch('default')
    kernel_failure = TestRunner::TestResult.new(
      test,
      [TestRunner::TestScriptResult.new(script, false, 0.1)],
      false,
      0.1,
      '/tmp/state',
      kernel_failure: true
    )
    executor = build_executor([script], stop_on_failure: true)
    executor.instance_variable_set(:@pending, [[0, test, [script]]])
    allow(executor).to receive(:run_test_attempt).and_return(kernel_failure)

    executor.send(:run_worker, 0)

    expect(executor).to have_received(:run_test_attempt).once
    expect(executor.results.first).to be_kernel_failure
    expect(executor.send(:stop_work?)).to be(true)
  end

  it 'does not retry after another worker stops work' do
    test = build_test(attempts: 3)
    script = test.test_scripts.fetch('default')
    unexpected = TestRunner::TestResult.new(
      test,
      [TestRunner::TestScriptResult.new(script, false, 0.1)],
      true,
      0.1,
      '/tmp/state'
    )
    executor = build_executor([script], stop_on_failure: true)
    allow(executor).to receive(:run_test_attempt) do
      executor.send(:stop_work!)
      unexpected
    end

    result = executor.send(:run_test_with_retries, 0, test, [script])

    expect(executor).to have_received(:run_test_attempt).once
    expect(result).to have_attributes(successful?: false, elapsed_time: 0.1)
  end

  it 'runs a smaller pending test when the first pending test does not fit resources' do
    large = build_test(
      path: 'suite/large',
      scheduling_cost: 50,
      resources: {
        'machines' => 2,
        'memoryMiB' => 12_000,
        'shmMiB' => 12_000,
        'maxMachineMemoryMiB' => 6000,
        'cpus' => 8
      }
    )
    small = build_test(
      path: 'suite/small',
      scheduling_cost: 1,
      resources: {
        'machines' => 1,
        'memoryMiB' => 1000,
        'shmMiB' => 1000,
        'maxMachineMemoryMiB' => 1000,
        'cpus' => 1
      }
    )
    executor = build_executor(
      [large.test_scripts['default'], small.test_scripts['default']],
      max_memory_mib: 10_000,
      max_shm_mib: 10_000,
      memory_reserve_mib: 0,
      shm_reserve_mib: 0
    )
    pool = executor.send(:resource_pool)
    pool.reserve(TestRunner::TestResources.new(memory_mib: 9000, shm_mib: 9000))
    expect(executor.send(:pending).map { |_i, test, _scripts| test }).to eq([large, small])
    allow(executor).to receive(:log)

    _i, test, = executor.send(:reserve_next_test)

    expect(test).to eq(small)
    expect(pool.used.memory_mib).to eq(10_000)
  end

  it 'runs a smaller pending test when the first pending test exceeds the cpu cap' do
    cpu_heavy = build_test(
      path: 'suite/cpu-heavy',
      resources: {
        'machines' => 2,
        'memoryMiB' => 2000,
        'shmMiB' => 2000,
        'maxMachineMemoryMiB' => 1000,
        'cpus' => 8
      }
    )
    small = build_test(
      path: 'suite/small',
      resources: {
        'machines' => 1,
        'memoryMiB' => 1000,
        'shmMiB' => 1000,
        'maxMachineMemoryMiB' => 1000,
        'cpus' => 2
      }
    )
    executor = build_executor(
      [cpu_heavy.test_scripts['default'], small.test_scripts['default']],
      max_memory_mib: 16_000,
      max_shm_mib: 16_000,
      max_cpus: 4,
      memory_reserve_mib: 0,
      shm_reserve_mib: 0,
      cpu_reserve: 0
    )
    pool = executor.send(:resource_pool)
    pool.reserve(TestRunner::TestResources.new(cpus: 2))
    executor.instance_variable_set(
      :@pending,
      [
        [0, cpu_heavy, [cpu_heavy.test_scripts['default']]],
        [1, small, [small.test_scripts['default']]]
      ]
    )
    allow(executor).to receive(:log)

    _i, test, = executor.send(:reserve_next_test)

    expect(test).to eq(small)
    expect(pool.used.cpus).to eq(4)
  end

  it 'does not refresh resource capacity from waiting scheduler workers' do
    pending_test = build_test(
      path: 'suite/pending',
      resources: {
        'machines' => 1,
        'memoryMiB' => 2000,
        'shmMiB' => 1000,
        'maxMachineMemoryMiB' => 2000,
        'cpus' => 1
      }
    )
    executor = build_executor(
      [pending_test.test_scripts['default']],
      memory_reserve_mib: 0,
      shm_reserve_mib: 0,
      resource_detector: resource_detector(
        memory_mib: [4000, 6000],
        shm_mib: 2000,
        cpus: 2
      )
    )
    pool = executor.send(:resource_pool)
    pool.reserve(TestRunner::TestResources.new(memory_mib: 3000, shm_mib: 0))
    cv = instance_double(ConditionVariable)
    allow(executor).to receive(:log)
    allow(cv).to receive(:wait) do
      executor.instance_variable_set(:@stop_work, true)
    end
    executor.instance_variable_set(:@scheduler_cv, cv)

    reserved = executor.send(:reserve_next_test)

    expect(reserved).to be_nil
    expect(pool.memory_mib).to eq(4000)
  end

  it 'runs a pending test after the resource monitor refreshes cpu capacity' do
    pending_test = build_test(
      path: 'suite/pending',
      resources: {
        'machines' => 1,
        'memoryMiB' => 2000,
        'shmMiB' => 1000,
        'maxMachineMemoryMiB' => 2000,
        'cpus' => 1
      }
    )
    executor = build_executor(
      [pending_test.test_scripts['default']],
      memory_reserve_mib: 0,
      shm_reserve_mib: 0,
      resource_refresh_interval: 0.01,
      resource_detector: resource_detector(
        memory_mib: 6000,
        shm_mib: 2000,
        cpus: [1, 2]
      )
    )
    pool = executor.send(:resource_pool)
    pool.reserve(TestRunner::TestResources.new(memory_mib: 3000, shm_mib: 0, cpus: 1))
    allow(executor).to receive(:log)

    thread = Thread.new { executor.send(:reserve_next_test) }
    begin
      executor.send(:start_resource_monitor)
      _i, test, = Timeout.timeout(1) { thread.value }
    ensure
      executor.send(:stop_resource_monitor)
      executor.send(:stop_work!)
      thread.join
    end

    expect(test).to eq(pending_test)
    expect(pool.used.memory_mib).to eq(5000)
    expect(pool.used.cpus).to eq(2)
  end

  it 'does not start another test when refreshed cpu capacity decreases below current usage' do
    small = build_test(
      path: 'suite/small',
      resources: {
        'machines' => 1,
        'memoryMiB' => 1000,
        'shmMiB' => 1000,
        'maxMachineMemoryMiB' => 1000,
        'cpus' => 1
      }
    )
    executor = build_executor(
      [small.test_scripts['default']],
      resource_detector: resource_detector(cpus: [8, 2])
    )
    pool = executor.send(:resource_pool)
    pool.reserve(TestRunner::TestResources.new(cpus: 4))
    allow(executor).to receive(:log)

    executor.send(:refresh_resource_capacity)

    expect(executor.send(:schedulable_test_index)).to be_nil
  end

  it 'logs refreshed resource limits only when formatted limits change' do
    test = build_test
    executor = build_executor(
      [test.test_scripts['default']],
      resource_detector: resource_detector(cpus: [2, 2, 4, 4])
    )
    logs = []
    allow(executor).to receive(:log) { |msg| logs << msg }

    3.times { executor.send(:refresh_resource_capacity) }

    expect(logs).to contain_exactly(
      a_string_starting_with('Resource limits updated:').and(including('cpus=0/6'))
    )
  end

  it 'logs passing suite status with expected result categories and progress counts' do
    expected_successful = instance_double(
      TestRunner::TestResult,
      expected_to_succeed?: true,
      successful?: true,
      expected_to_fail?: false,
      failed?: false,
      kernel_failure?: false,
      script_results: []
    )
    expected_failed = instance_double(
      TestRunner::TestResult,
      expected_to_succeed?: false,
      successful?: false,
      expected_to_fail?: true,
      failed?: true,
      kernel_failure?: false,
      script_results: []
    )
    running_test = build_test(path: 'suite/running', name: 'running')
    pending_test = build_test(path: 'suite/pending', name: 'pending')
    executor = build_executor([running_test.test_scripts['default'], pending_test.test_scripts['default']])
    logs = []
    allow(executor).to receive(:log) { |msg| logs << msg }
    executor.instance_variable_set(:@results, [expected_successful, expected_failed])
    executor.send(:mark_test_running, 0, running_test)
    executor.instance_variable_set(:@pending, [[1, pending_test, [pending_test.test_scripts['default']]]])

    executor.send(:log_status)

    expect(logs).to contain_exactly(
      'Status: passing; 1 succeeded as expected, 1 failed as expected, ' \
      '0 unexpectedly failed, 0 unexpectedly succeeded; 1 running, 1 remaining'
    )
  end

  it 'logs failed suite status with unexpected result categories and progress counts' do
    expected_successful = instance_double(
      TestRunner::TestResult,
      expected_to_succeed?: true,
      successful?: true,
      expected_to_fail?: false,
      failed?: false,
      kernel_failure?: false,
      script_results: []
    )
    expected_failed = instance_double(
      TestRunner::TestResult,
      expected_to_succeed?: false,
      successful?: false,
      expected_to_fail?: true,
      failed?: true,
      kernel_failure?: false,
      script_results: []
    )
    unexpected_failed = instance_double(
      TestRunner::TestResult,
      expected_to_succeed?: true,
      successful?: false,
      expected_to_fail?: false,
      failed?: true,
      kernel_failure?: false,
      script_results: [
        instance_double(
          TestRunner::TestScriptResult,
          unexpected_result?: true,
          successful?: false,
          failed?: true,
          test_script: instance_double(TestRunner::TestScript, path: 'suite/unexpected-failed')
        )
      ]
    )
    unexpected_successful = instance_double(
      TestRunner::TestResult,
      expected_to_succeed?: false,
      successful?: true,
      expected_to_fail?: true,
      failed?: false,
      kernel_failure?: false,
      script_results: [
        instance_double(
          TestRunner::TestScriptResult,
          unexpected_result?: true,
          successful?: true,
          failed?: false,
          test_script: instance_double(TestRunner::TestScript, path: 'suite/unexpected-successful')
        )
      ]
    )
    running_test = build_test(path: 'suite/running', name: 'running')
    pending_test = build_test(path: 'suite/pending', name: 'pending')
    executor = build_executor([running_test.test_scripts['default'], pending_test.test_scripts['default']])
    logs = []
    allow(executor).to receive(:log) { |msg| logs << msg }
    executor.instance_variable_set(
      :@results,
      [expected_successful, expected_failed, unexpected_failed, unexpected_successful]
    )
    executor.send(:mark_test_running, 0, running_test)
    executor.instance_variable_set(:@pending, [[1, pending_test, [pending_test.test_scripts['default']]]])

    executor.send(:log_status)

    expect(logs).to contain_exactly(
      'Status: failed; 1 succeeded as expected, 1 failed as expected, ' \
      '1 unexpectedly failed, 1 unexpectedly succeeded; 1 running, 1 remaining',
      'Unexpectedly failed test scripts: suite/unexpected-failed',
      'Unexpectedly successful test scripts: suite/unexpected-successful'
    )
  end

  it 'classifies mixed unexpected script paths by their own outcomes' do
    test = build_test(
      path: 'suite/mixed',
      scripts: {
        'unexpected-failed' => {},
        'unexpected-successful' => { 'expectFailure' => true }
      }
    )
    failed_script = test.test_scripts.fetch('unexpected-failed')
    successful_script = test.test_scripts.fetch('unexpected-successful')
    result = TestRunner::TestResult.new(
      test,
      [
        TestRunner::TestScriptResult.new(failed_script, false, 0.1),
        TestRunner::TestScriptResult.new(successful_script, true, 0.1)
      ],
      false,
      0.2,
      '/tmp/state'
    )
    executor = build_executor([failed_script, successful_script])
    logs = []
    allow(executor).to receive(:log) { |msg| logs << msg }
    executor.instance_variable_set(:@results, [result])
    executor.instance_variable_set(:@pending, [])

    executor.send(:log_status)

    expect(logs).to contain_exactly(
      'Status: failed; 0 succeeded as expected, 0 failed as expected, ' \
      '1 unexpectedly failed, 0 unexpectedly succeeded; 0 running, 0 remaining',
      'Unexpectedly failed test scripts: suite/mixed#unexpected-failed',
      'Unexpectedly successful test scripts: suite/mixed#unexpected-successful'
    )
  end

  it 'does not start the suite status monitor when the interval is disabled' do
    test = build_test
    executor = build_executor([test.test_scripts['default']], status_interval: 0)
    allow(executor).to receive(:start_worker)
    allow(executor).to receive(:wait_for_workers)
    allow(executor).to receive(:log)

    executor.run

    expect(executor.instance_variable_get(:@status_monitor)).to be_nil
  end

  it 'stops the suite status monitor without waiting for the full interval' do
    executor = build_executor([], status_interval: 60)
    allow(executor).to receive(:log_status)

    executor.send(:start_status_monitor)

    expect do
      Timeout.timeout(1) { executor.send(:stop_status_monitor) }
    end.not_to raise_error
    expect(executor.instance_variable_get(:@status_monitor)).to be_nil
  end

  {
    'RAM' => { 'memoryMiB' => 12_000, 'shmMiB' => 8000, 'cpus' => 2 },
    '/dev/shm' => { 'memoryMiB' => 8000, 'shmMiB' => 12_000, 'cpus' => 2 },
    'RAM and /dev/shm' => { 'memoryMiB' => 12_000, 'shmMiB' => 12_000, 'cpus' => 2 },
    'CPUs' => { 'memoryMiB' => 8000, 'shmMiB' => 8000, 'cpus' => 128 }
  }.each do |constraint, resources|
    it "waits for running tests, then runs an oversized #{constraint} test alone without changing its requests" do
      test = build_test(resources:)
      executor = build_executor(
        [build_test_script(test)], max_memory_mib: 10_000, max_shm_mib: 10_000, max_cpus: 4,
                                   memory_reserve_mib: 0, shm_reserve_mib: 0, cpu_reserve: 0,
                                   cpu_overcommit: 1, resource_detector: resource_detector(cpus: 4)
      )
      pool = executor.send(:resource_pool)
      active = TestRunner::TestResources.new(memory_mib: 1000, shm_mib: 1000, cpus: 1)
      pool.reserve(active)
      waiting = Queue.new
      cv = executor.send(:scheduler_cv)
      allow(cv).to receive(:wait).and_wrap_original do |original, *args|
        waiting << true
        original.call(*args)
      end
      allow(executor).to receive(:log)
      worker = Thread.new { executor.send(:reserve_next_test) }
      begin
        Timeout.timeout(1) { waiting.pop }
        expect(pool.running).to eq(1)
        expect(pool.used.memory_mib).to eq(1000)
        expect(executor).not_to have_received(:log).with(/WARNING:/)

        executor.send(:release_test_resources, active)
        _i, selected, _scripts, reserved = Timeout.timeout(1) { worker.value }
        expect(selected).to equal(test)
        expect(reserved).to equal(test.resources)
        expect(pool.used).to have_attributes(memory_mib: resources.fetch('memoryMiB'), shm_mib: resources.fetch('shmMiB'), cpus: resources.fetch('cpus'))
        expect(pool.running).to eq(1)
        expect(pool.can_reserve?(active)).to be(false)
        expect(executor).to have_received(:log).with(a_string_including(
                                                       'WARNING: Test suite/example requests resources beyond the scheduler limits',
                                                       "requested: #{test.resources.summary}", 'running it alone may exhaust the host'
                                                     ))
      ensure
        executor.send(:stop_work!)
        worker.join
      end
    end
  end

  it 'uses an injected startup pool without resampling post-build availability' do
    pool = TestRunner::ResourcePool.from_options(
      { resource_detector: resource_detector(memory_mib: [48_000, 40_000], memory_available_mib: [40_000, 1000]),
        memory_reserve_mib: 8000 }, env: {}
    )
    allow(TestRunner::ResourcePool).to receive(:from_options)
    executor = build_executor([], resource_pool: pool)
    expect(TestRunner::ResourcePool).not_to have_received(:from_options)
    expect(executor.send(:resource_pool)).to equal(pool)
    expect(pool.memory_mib).to eq(32_000)
    executor.send(:refresh_resource_capacity)
    expect(pool.memory_mib).to eq(32_000)
  end

  it 'requires prepared configs and reuses the exact object across retries' do
    test = build_test(attempts: 2)
    config = instance_double(TestRunner::TestConfig)
    executor = build_executor([build_test_script(test)], prepared_configs: { test => config })
    2.times { expect(executor.send(:prepared_config_options, test)).to eq(prepared_config: config) }
    expect { executor.send(:prepared_config_options, build_test) }.to raise_error(KeyError)
  end

  it 'releases reserved resources after a test finishes' do
    test = build_test(
      resources: {
        'machines' => 1,
        'memoryMiB' => 1000,
        'shmMiB' => 1000,
        'maxMachineMemoryMiB' => 1000,
        'cpus' => 1
      }
    )
    script = test.test_scripts['default']
    result = TestRunner::TestResult.new(
      test,
      [TestRunner::TestScriptResult.new(script, true, 0.1)],
      true,
      0.1,
      '/tmp/state'
    )
    executor = build_executor(
      [script],
      max_memory_mib: 1000,
      max_shm_mib: 1000,
      memory_reserve_mib: 0,
      shm_reserve_mib: 0
    )
    allow(executor).to receive(:run_test_with_retries).and_return(result)
    allow(executor).to receive(:log)

    executor.send(:run_worker, 0)

    expect(executor.send(:resource_pool).used.memory_mib).to eq(0)
    expect(executor.send(:resource_pool).used.shm_mib).to eq(0)
    expect(executor.send(:resource_pool).running).to eq(0)
  end

  it 'stops work after unexpected results when stop_on_failure is enabled' do
    test = build_test
    script = test.test_scripts['default']
    result = TestRunner::TestResult.new(
      test,
      [TestRunner::TestScriptResult.new(script, false, 1.0)],
      true,
      1.0,
      '/tmp/state'
    )
    executor = build_executor([script], stop_on_failure: true)
    executor.instance_variable_set(:@pending, [[0, test, [script]]])
    allow(executor).to receive(:run_test_with_retries).and_return(result)
    allow(executor).to receive(:log)

    executor.send(:run_worker, 0)

    expect(executor.send(:stop_work?)).to be(true)
  end

  it 'honors script retries before stopping work on failure' do
    test = build_test(attempts: 2)
    script = build_test_script(test)
    failed = TestRunner::TestResult.new(
      test, [TestRunner::TestScriptResult.new(script, false, 0.1)], false, 0.1, executor_state_dir
    )
    passed = TestRunner::TestResult.new(
      test, [TestRunner::TestScriptResult.new(script, true, 0.2)], true, 0.2, executor_state_dir
    )
    executor = build_executor([script], stop_on_failure: true)
    FileUtils.mkdir_p(executor.send(:test_state_dir, test))
    allow(executor).to receive(:run_test).and_return(failed, passed)
    allow(executor).to receive(:sleep)
    allow(executor).to receive(:log)

    result = executor.send(:run_test_with_retries, 0, test, [script])

    expect(result).to be_successful
    expect(result.elapsed_time).to be_within(0.001).of(0.3)
    expect(executor).to have_received(:run_test).with(test, [script], prefix: '[1/1]', attempt: 0)
    expect(executor).to have_received(:run_test).with(test, [script], prefix: '[1/1]', attempt: 1)
    expect(executor.send(:stop_work?)).to be(false)
  end

  it 'stops work once a failing script exhausts its retries' do
    test = build_test(attempts: 2)
    script = build_test_script(test)
    failed = TestRunner::TestResult.new(
      test, [TestRunner::TestScriptResult.new(script, false, 0.1)], false, 0.1, executor_state_dir
    )
    executor = build_executor([script], stop_on_failure: true)
    FileUtils.mkdir_p(executor.send(:test_state_dir, test))
    allow(executor).to receive(:run_test).and_return(failed)
    allow(executor).to receive(:sleep)
    allow(executor).to receive(:log)

    result = executor.send(:run_test_with_retries, 0, test, [script])

    expect(result).to be_unexpected_result
    expect(executor).to have_received(:run_test).twice
    expect(executor.send(:stop_work?)).to be(true)
  end

  it 'stops for an exhausted script even when a sibling has retries left' do
    test = build_test(scripts: { 'once' => {}, 'retryable' => { 'attempts' => 3 } })
    scripts = test.test_scripts.values
    failed = TestRunner::TestResult.new(
      test, scripts.map { |script| TestRunner::TestScriptResult.new(script, false, 0.1) },
      false, 0.2, executor_state_dir
    )
    executor = build_executor(scripts, stop_on_failure: true)
    allow(executor).to receive(:run_test).and_return(failed)
    allow(executor).to receive(:log)

    executor.send(:run_test_with_retries, 0, test, scripts)

    expect(executor).to have_received(:run_test).once
    expect(executor.send(:stop_work?)).to be(true)
  end

  it 'stops immediately on kernel failure even with retries remaining' do
    test = build_test(attempts: 3)
    script = build_test_script(test)
    failed = TestRunner::TestResult.new(
      test, [TestRunner::TestScriptResult.new(script, false, 0.1)], false, 0.1,
      executor_state_dir, kernel_failure: true
    )
    executor = build_executor([script], stop_on_failure: true)
    allow(executor).to receive(:run_test).and_return(failed)
    allow(executor).to receive(:log)

    result = executor.send(:run_test_with_retries, 0, test, [script])

    expect(result).to be_kernel_failure
    expect(executor).to have_received(:run_test).once
    expect(executor.send(:stop_work?)).to be(true)
  end

  [0, 1].each do |attempt|
    [false, true].each do |expect_failure|
      it "stops on streamed unexpected result only after retries: attempt #{attempt}, expect_failure #{expect_failure}" do
        test = build_test(
          scripts: { 'retryable' => { 'attempts' => 2, 'expectFailure' => expect_failure }, 'sibling' => {} }
        )
        script = test.test_scripts.fetch('retryable')
        executor = build_executor(test.test_scripts.values, stop_on_failure: true)
        unexpected = TestRunner::TestScriptResult.new(script, expect_failure, 0.1)

        run_test_with_output(
          executor, test, [script], lines: [unexpected.to_json], exitstatus: 1, attempt:
        )

        expect(executor.send(:stop_work?)).to eq(attempt == 1)
      end
    end
  end

  it 'parses example and script json lines from run_test' do
    test = build_test
    script = test.test_scripts['default']
    executor = build_executor([script])
    result, logs, dir = run_test_with_output(
      executor,
      test,
      [script],
      lines: [
        JSON.dump(
          'type' => 'example',
          'script' => 'default',
          'example' => 'suite/example works',
          'progress' => 1,
          'total' => 1,
          'success' => true,
          'pending' => false,
          'skip' => false,
          'elapsed_time' => 0.1
        ),
        JSON.dump(
          'type' => 'script',
          'script' => 'default',
          'success' => true,
          'elapsed_time' => 0.2,
          'expected_to_succeed' => true,
          'expected_result' => true
        )
      ]
    )

    expect(result.script_results.length).to eq(1)
    expect(result.script_results.first).to be_successful
    expect(logs.any? { |msg| msg.include?("Example [1/1] 'suite/example works' succeeded") }).to be(true)
    expect(File.read(File.join(dir, 'test-result.txt')).strip).to eq('expected_success')
  end

  it 'hides the per-test heartbeat by default' do
    test = build_test
    script = test.test_scripts['default']
    executor = build_executor([script])
    stub_const('TestRunner::Executor::TEST_HEARTBEAT_INTERVAL', 0.01)

    _result, logs = run_test_with_output(
      executor,
      test,
      [script],
      lines: [],
      writer_close_delay: 0.05
    )

    expect(logs.grep(/still running after/)).to be_empty
  end

  it 'logs the per-test heartbeat in verbose mode' do
    test = build_test
    script = test.test_scripts['default']
    executor = build_executor([script], verbose: true)
    stub_const('TestRunner::Executor::TEST_HEARTBEAT_INTERVAL', 0.01)

    _result, logs = run_test_with_output(
      executor,
      test,
      [script],
      lines: [],
      writer_close_delay: 0.05
    )

    expect(logs.any? { |msg| msg.include?("Test 'suite/example' still running after") }).to be(true)
  end

  it 'complements missing script results with failed placeholders' do
    test = build_test
    script = test.test_scripts['default']
    executor = build_executor([script])
    result, = run_test_with_output(executor, test, [script], lines: [], exitstatus: 1)

    expect(result.script_results.length).to eq(1)
    expect(result.script_results.first).to be_failed
    expect(result.script_results.first.elapsed_time).to eq(-1)
  end

  it 'classifies the kernel-failure child status as unconditionally unexpected' do
    test = build_test(expect_failure: true)
    script = test.test_scripts.fetch('default')
    executor = build_executor([script])
    result, _logs, dir = run_test_with_output(
      executor,
      test,
      [script],
      lines: [
        JSON.dump(
          'type' => 'script',
          'script' => 'default',
          'success' => false,
          'elapsed_time' => 0.1
        )
      ],
      exitstatus: described_class::KERNEL_FAILURE_EXIT_STATUS
    )

    expect(result).to be_kernel_failure
    expect(result).to be_unexpected_result
    expect(executor.send(:classify_results, [result]).fetch(:unexpected_failed)).to eq([result])
    expect(File.read(File.join(dir, 'test-result.txt')).strip).to eq('unexpected_failure')
  end

  it 'returns the last non-empty line from a file and tolerates missing files' do
    with_tmpdir do |dir|
      path = File.join(dir, 'test.log')
      File.write(path, "first\n\nsecond\n")
      executor = build_executor([])

      expect(executor.send(:last_nonempty_line, path)).to eq('second')
      expect(executor.send(:last_nonempty_line, File.join(dir, 'missing.log'))).to be_nil
    end
  end

  it 'serializes log output through the mutex' do
    executor = build_executor([])
    mutex = instance_double(Mutex)
    allow(mutex).to receive(:synchronize).and_yield
    executor.instance_variable_set(:@mutex, mutex)

    output = capture_stdout { executor.send(:log, 'hello') }

    expect(mutex).to have_received(:synchronize)
    expect(output).to include('hello')
  end

  it 'derives unique state directories from the test path, not only the display name' do
    executor = build_executor([], state_dir: '/tmp/os-test-runner')
    first = instance_double(TestRunner::Test, name: 'v1', path: 'osctl/ct-exec-v1')
    second = instance_double(TestRunner::Test, name: 'v1', path: 'osctl/ct-runscript-v1')

    expect(executor.send(:test_state_dir, first)).not_to eq(executor.send(:test_state_dir, second))
  end

  it 'uses the test path as the multicast reservation key' do
    test = build_test(path: 'osctl/ct-exec-v1', name: 'v1')
    script = test.test_scripts['default']
    executor = build_executor([script])

    run_test_with_output(executor, test, [script], lines: [])

    expect(OsVm::PortReservation).to have_received(:get_ports).with(key: 'test:osctl/ct-exec-v1', size: 4)
    expect(OsVm::PortReservation).to have_received(:release_ports).with(key: 'test:osctl/ct-exec-v1')
  end

  it 'runs an actual prepared evaluator through retry without any Nix calls' do
    with_tmpdir do |dir|
      counter = File.join(dir, 'attempts')
      test = build_test(attempts: 2)
      path = File.join(dir, 'prepared.json')
      script = <<~RUBY
        count = File.exist?(#{counter.inspect}) ? File.read(#{counter.inspect}).to_i : 0
        File.write(#{counter.inspect}, (count + 1).to_s)
        raise 'first attempt fails' if count == 0
      RUBY
      File.write(path, JSON.generate('machines' => {}, 'testScripts' => { 'default' => { 'script' => script } }))
      config = TestRunner::TestConfig.load(test, config_path: path)
      executor = build_executor([build_test_script(test)], prepared_configs: { test => config }, status_interval: 0)
      allow(executor).to receive(:sleep)
      allow(executor).to receive(:log)
      allow(OsVm::PortReservation).to receive(:get_ports).and_return([10_000, 10_001, 10_002, 10_003])
      allow(OsVm::PortReservation).to receive(:release_ports)
      allow(TestRunner::TestConfig).to receive(:build).and_call_original
      allow(TestRunner::NixCli).to receive(:new).and_call_original
      results = executor.run
      expect(TestRunner::TestConfig).not_to have_received(:build)
      expect(TestRunner::NixCli).not_to have_received(:new)
      expect(results.first).to be_expected_result
      expect(File.read(counter)).to eq('2')
      expect(File.realpath(File.join(results.first.state_dir, 'config.json'))).to eq(path)
    end
  end
end
