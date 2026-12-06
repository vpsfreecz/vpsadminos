beam_runtime = nil
beam_command = nil

before(:suite) do
  receipt = runtime_setup(distro: '@DISTRO@', family: 'beam')
  beam_runtime = receipt.fetch('runtimes').find { |entry| entry.fetch('id') == 'beam' }
  raise 'BEAM installation receipt is missing' unless beam_runtime

  tools = beam_runtime.fetch('tools')
  runtime_build(
    ['env', '-u', 'ERL_FLAGS', '-u', 'ERL_AFLAGS', '-u', 'ERL_ZFLAGS', '-u', 'ERL_LIBS', '-u', 'ERL_COMPILER_OPTIONS',
     tools.fetch('erlc'), '-Werror', '-o', runtime_work_dir, File.join(runtime_source_dir, 'beam', 'runtime_probe.erl')],
    timeout: 60,
    label: 'beam-compile'
  )
  beam_command = [tools.fetch('erl'), '-noshell', '-noinput', '-pa', runtime_work_dir, '-s', 'runtime_probe', 'main']
end

def expect_beam_work(result, runtime:, cpus:)
  data = runtime_expect_success(result)
  expect(data.fetch('runtime')).to eq('beam')
  expect(data.fetch('version')).to eq(runtime.fetch('version'))
  expect(data.fetch('otp_release')).to eq(runtime.fetch('otp_release'))
  expect(data.fetch('cpu_count')).to eq(cpus)
  expect(data.fetch('schedulers')).to be >= cpus
  logical = data.values_at('logical_processors_available', 'logical_processors_online', 'logical_processors')
  logical.compact.each { |count| expect(count).to be > 0 }
  logical.each_cons(2) do |smaller, larger|
    expect(smaller).to be <= larger if smaller && larger
  end
  expect(data.fetch('dirty_cpu_schedulers')).to be_between(1, data.fetch('schedulers'))
  expect(data.fetch('dirty_cpu_schedulers_online')).to be_between(1, [cpus, data.fetch('dirty_cpu_schedulers')].min)
  expect(data.fetch('dirty_io_schedulers')).to be > 0
  expect(data.fetch('async_threads')).to be > 0
  expect(data.fetch('word_size')).to eq(8)
  # This is a per-process policy in words. Zero disables it; it is not a
  # container-wide heap ceiling and must not be equated to configured RAM.
  expect(data.fetch('max_heap_size').fetch('size')).to be >= 0
  expect(data.fetch('emulator_memory').fetch('total')).to be > 0
  expect(data.fetch('workers')).to eq(2)
  expect(data.fetch('normal_worker_exits')).to eq(2)
  expect(data.fetch('rounds')).to eq(32)
  expect(data.fetch('allocated_bytes')).to eq(67_108_864)
  expect(data.fetch('heap_terms')).to eq(524_288)
  expect(data.fetch('checksum')).to eq(95_907_041_880)
  expect(data.fetch('gc_after')).to be > data.fetch('gc_before')
  expect(data.fetch('reclaimed_words_after')).to be > data.fetch('reclaimed_words_before')
  %w[erl_flags erl_aflags erl_zflags erl_libs].each { |name| expect(data.fetch(name)).to eq('') }
  results = data.fetch('worker_results')
  expect(results.map { |worker| worker.fetch('worker_id') }).to eq([0, 1])
  results.each do |worker|
    expect(worker.fetch('completed')).to be(true)
    expect(worker.fetch('allocated_bytes')).to eq(33_554_432)
    expect(worker.fetch('heap_terms')).to eq(262_144)
    expect(worker.fetch('retained_binary_bytes')).to eq(2_097_152)
    expect(worker.fetch('process_memory_bytes')).to be > 0
    expect(worker.fetch('heap_size_words')).to be > 0
    expect(worker.fetch('total_heap_size_words')).to be >= worker.fetch('heap_size_words')
    expect(worker.fetch('gc_info')).to be_a(Hash)
  end
  expect(results.sum { |worker| worker.fetch('checksum') }).to eq(data.fetch('checksum'))
  data
end

describe '@DISTRO@ BEAM schedulers, process heaps and concurrent allocation' do
  it 'runs installed defaults against the unlimited container view' do
    result = runtime_run(beam_command, runtime: beam_runtime, mode: :unlimited, label: 'beam-unlimited-default')
    expect_beam_work(result, runtime: beam_runtime, cpus: 4)
  end

  it 'uses two online schedulers under the principal constrained defaults' do
    result = runtime_run(beam_command, runtime: beam_runtime, mode: :constrained, label: 'beam-constrained-default')
    expect_beam_work(result, runtime: beam_runtime, cpus: 2)
  end

  it 'honors the named one-scheduler control independently of default startup' do
    command = [beam_command.first, '+S', '1:1', *beam_command.drop(1)]
    result = runtime_run(command, runtime: beam_runtime, mode: :constrained, label: 'beam-schedulers-1')
    data = expect_beam_work(result, runtime: beam_runtime, cpus: 1)
    expect(data.fetch('schedulers')).to eq(1)
    # +S changes scheduler policy, not the detected logical CPU view. Unknown
    # observations stay null rather than being replaced by the control's 1.
    data.values_at('logical_processors', 'logical_processors_online', 'logical_processors_available').compact.each do |count|
      expect(count).to eq(2)
    end
  end
end
