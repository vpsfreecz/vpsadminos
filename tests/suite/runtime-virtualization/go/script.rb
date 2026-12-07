go_runtime = nil
go_command = nil

before(:suite) do
  receipt = runtime_setup(distro: '@DISTRO@', family: 'go')
  go_runtime = receipt.fetch('runtimes').find { |entry| entry.fetch('id') == 'go' }
  raise 'Go installation receipt is missing' unless go_runtime

  compiler = go_runtime.fetch('tools').fetch('go')
  source = File.join(runtime_source_dir, 'go', 'probe.go')
  executable = File.join(runtime_work_dir, 'go-probe')
  runtime_build(
    ['env', 'CGO_ENABLED=0', 'GO111MODULE=off', 'GOTOOLCHAIN=local', 'GOPROXY=off', 'GOSUMDB=off',
     "GOCACHE=#{File.join(runtime_work_dir, 'go-cache')}", compiler, 'build', '-p', '2', '-trimpath', '-o', executable, source],
    timeout: 180,
    label: 'go-build'
  )
  go_command = [executable]
end

def expect_go_work(result, runtime:, cpus:)
  data = runtime_expect_success(result)
  expect(data.fetch('runtime')).to eq('go')
  expect(data.fetch('version')).to eq(runtime.fetch('version'))
  # Official builds can report experiments; retain the full identity in both equalities.
  expect(data.fetch('version')).to match(/\Ago[0-9]+\.[0-9]+\.[0-9]+(?:-X:[a-z][a-z0-9]*(?:,[a-z][a-z0-9]*)*)?\z/)
  expect(data.fetch('build_version')).to eq(data.fetch('version'))
  expect(data.fetch('cpu_count')).to eq(cpus)
  expect(data.fetch('gomaxprocs')).to eq(cpus)
  expect(data.fetch('workers')).to eq(2)
  expect(data.fetch('rounds')).to eq(64)
  expect(data.fetch('allocated_bytes')).to eq(134_217_728)
  expect(data.fetch('checksum')).to eq(93_754_461_528)
  expect(data.fetch('total_allocated')).to be >= data.fetch('allocated_bytes')
  expect(data.fetch('gc_after_work')).to be > data.fetch('gc_before')
  expect(data.fetch('gc_after_forced')).to be > data.fetch('gc_after_work')
  expect(data.fetch('heap_allocated')).to be > 0
  expect(data.fetch('gc_percent')).to eq('')
  expect(data.fetch('gomaxprocs_override')).to eq('')
  expect(data.fetch('godebug')).to eq('')
  data
end

describe '@DISTRO@ Go runtime CPU view and bounded concurrent allocation' do
  it 'runs installed defaults and records the unlimited container soft memory policy' do
    result = runtime_run(go_command, runtime: go_runtime, mode: :unlimited, label: 'go-unlimited-default')
    data = expect_go_work(result, runtime: go_runtime, cpus: 4)
    expect(data.fetch('version')).to start_with('go1.26.') if '@DISTRO@' == 'ubuntu-24_04'
    expect(data.fetch('memory_override')).to eq('')
    expect(data.fetch('memory_limit')).to be > 0
  end

  it 'uses two virtual CPUs and records the default soft memory policy' do
    result = runtime_run(go_command, runtime: go_runtime, mode: :constrained, label: 'go-constrained-default')
    data = expect_go_work(result, runtime: go_runtime, cpus: 2)
    expect(data.fetch('memory_override')).to eq('')
    limit = data.fetch('memory_limit')
    # Current Go has no automatic ceiling (MaxInt64). A rolling release may
    # add one; accept a positive finite ceiling only within the configured RAM.
    expect(limit).to be > 0
    expect(limit == 9_223_372_036_854_775_807 || limit <= 1024 * 1024 * 1024).to be(true)
  end

  it 'honors the named GOMEMLIMIT control separately from defaults' do
    result = runtime_run(
      go_command,
      runtime: go_runtime,
      mode: :constrained,
      environment: { 'GOMEMLIMIT' => '96MiB' },
      label: 'go-gomemlimit-96mib'
    )
    data = expect_go_work(result, runtime: go_runtime, cpus: 2)
    expect(data.fetch('memory_override')).to eq('96MiB')
    expect(data.fetch('memory_limit')).to eq(100_663_296)
  end
end
