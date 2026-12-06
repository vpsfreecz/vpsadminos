node_runtime = nil
node_command = nil

before(:suite) do
  receipt = runtime_setup(distro: '@DISTRO@', family: 'node')
  node_runtime = receipt.fetch('runtimes').find { |entry| entry.fetch('id') == 'node' }
  raise 'Node installation receipt is missing' unless node_runtime

  executable = node_runtime.fetch('tools').fetch('node')
  source = File.join(runtime_source_dir, 'node', 'probe.js')
  runtime_build([executable, '--check', source], timeout: 30, label: 'node-syntax')
  node_command = [executable, source]
end

def expect_node_work(result, runtime:, cpus:, control: false)
  data = runtime_expect_success(result)
  expect(data.fetch('runtime')).to eq('node')
  expect(data.fetch('version')).to eq(runtime.fetch('version'))
  expect(data.fetch('version')).to match(/\A\d+\.\d+\.\d+\z/)
  # V8 and libuv can change with each vendor/distro update. Preserve their
  # actual identities without imposing the superseded Nix package versions.
  expect(data.fetch('v8_version')).to match(/\A\d+\.\d+\./)
  expect(data.fetch('uv_version')).to match(/\A\d+\.\d+\./)
  expect(data.fetch('cpu_count')).to eq(cpus)
  expect(data.fetch('cpus_length')).to eq(cpus)
  expect(data.fetch('workers')).to eq(2)
  expect(data.fetch('rounds')).to eq(32)
  expect(data.fetch('allocated_bytes')).to eq(134_217_728)
  expect(data.fetch('checksum')).to eq(93_760_803_800)
  expect(data.fetch('gc_collections')).to be > 0
  expect(data.fetch('node_options')).to eq('')
  expect(data.fetch('uv_threadpool_size')).to eq('')
  expect(data.fetch('exec_argv')).to eq(control ? ['--max-old-space-size=64'] : [])
  expect(data.fetch('heap_size_limit')).to be > 0
  expect(data.fetch('worker_results').length).to eq(2)
  data.fetch('worker_results').each do |worker|
    expect(worker.fetch('completed')).to be(true)
    expect(worker.fetch('version')).to eq(data.fetch('version'))
    expect(worker.fetch('v8_version')).to eq(data.fetch('v8_version'))
    expect(worker.fetch('uv_version')).to eq(data.fetch('uv_version'))
    expect(worker.fetch('cpu_count')).to eq(cpus)
    expect(worker.fetch('cpus_length')).to eq(cpus)
    expect(worker.fetch('allocated_bytes')).to eq(67_108_864)
    expect(worker.fetch('heap_elements')).to eq(4_194_304)
    expect(worker.fetch('gc_collections')).to be > 0
    expect(worker.fetch('heap_size_limit')).to eq(data.fetch('heap_size_limit'))
  end
  data
end

def expect_node_memory(data, memory_mib)
  bytes = memory_mib * 1024 * 1024
  expect(data.fetch('total_memory')).to eq(bytes)
  expect(data.fetch('available_memory')).to be_between(0, bytes)
  expect(data.fetch('heap_size_limit')).to be_between(1, bytes - 1)
  data.fetch('worker_results').each do |worker|
    expect(worker.fetch('total_memory')).to eq(bytes)
    expect(worker.fetch('available_memory')).to be_between(0, bytes)
  end
end

describe '@DISTRO@ Node/V8 CPU view, heap sizing and explicit Workers' do
  it 'runs installed defaults and both Workers against the unlimited container view' do
    result = runtime_run(node_command, runtime: node_runtime, mode: :unlimited, label: 'node-unlimited-default')
    data = expect_node_work(result, runtime: node_runtime, cpus: 4)
    expect(data.fetch('version')).to start_with('24.') if '@DISTRO@' == 'ubuntu-24_04'
    expect(data.fetch('total_memory')).to be > 1024 * 1024 * 1024
  end

  it 'sizes default heaps below each bound and reduces the 512 MiB heap' do
    # Collect both outcomes before asserting: one bad default cannot suppress
    # its paired observation or the separate explicit control below.
    large = runtime_run(node_command, runtime: node_runtime, mode: :constrained, label: 'node-default-1024mib')
    small = runtime_run(node_command, runtime: node_runtime, mode: :constrained, memory_mib: 512,
                                      label: 'node-default-512mib')
    large_data = expect_node_work(large, runtime: node_runtime, cpus: 2)
    small_data = expect_node_work(small, runtime: node_runtime, cpus: 2)
    expect_node_memory(large_data, 1024)
    expect_node_memory(small_data, 512)
    expect(small_data.fetch('heap_size_limit')).to be < large_data.fetch('heap_size_limit')
  end

  it 'runs an explicit old-space control separately from default heap sizing' do
    # Compare against this installation's own default, since V8 young-space
    # policies vary across current majors. The flag is not an RSS/whole-heap cap.
    baseline = runtime_run(node_command, runtime: node_runtime, mode: :constrained, label: 'node-control-baseline')
    result = runtime_run(
      [node_command.first, '--max-old-space-size=64', *node_command.drop(1)],
      runtime: node_runtime,
      mode: :constrained,
      label: 'node-old-space-64mib'
    )
    data = expect_node_work(result, runtime: node_runtime, cpus: 2, control: true)
    expect_node_memory(data, 1024)
    default_data = expect_node_work(baseline, runtime: node_runtime, cpus: 2)
    expect(data.fetch('heap_size_limit')).to be < default_data.fetch('heap_size_limit')
  end
end
