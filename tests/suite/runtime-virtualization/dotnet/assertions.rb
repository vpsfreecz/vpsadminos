def self.expect_dotnet(result, runtime:, cpu_count:, server_gc:, memory_mib: nil)
  data = runtime_expect_success(result)
  expect(data.fetch('runtime')).to eq('dotnet')
  expect(data.fetch('version')).to eq(runtime.fetch('version'))
  expect(data.fetch('cpu_count')).to eq(cpu_count)
  expect(data.fetch('server_gc')).to eq(server_gc)
  expect(data.fetch('payload_bytes')).to eq(80 * 1024 * 1024)
  expect(data.fetch('allocated_bytes')).to be >= data.fetch('payload_bytes')
  expect(data.fetch('allocated_bytes')).to be <= 256 * 1024 * 1024
  expect(data.fetch('checksum')).to eq(1_320_960)
  expect(data.fetch('completed_iterations')).to eq(128)
  expect(data.fetch('max_parallelism')).to be_between(1, 128)
  expect(data.fetch('full_collections')).to be >= 2
  expect(data.fetch('gc_index')).to be > 0
  expect(data.fetch('gc_generation')).to eq(2)
  expect(data.fetch('gc_heap_bytes')).to be > 0
  expect(data.fetch('gc_committed_bytes')).to be >= data.fetch('gc_heap_bytes')
  expect(data.fetch('process_threads_before')).to be > 0
  expect(data.fetch('process_threads_after')).to be > 0

  if memory_mib
    memory_bytes = memory_mib * 1024 * 1024
    expect(data.fetch('gc_budget_bytes')).to be_between(1, memory_bytes - 1)
    # .NET 10's restricted default is exactly 75%. Arch's current major may
    # advance; record its actual budget without imposing an older GC policy.
    if runtime.fetch('version').start_with?('10.')
      expect(data.fetch('gc_budget_bytes')).to eq(memory_bytes * 75 / 100)
    end
    expect(data.fetch('gc_committed_bytes')).to be <= data.fetch('gc_budget_bytes')
  else
    expect(data.fetch('gc_budget_bytes')).to be > 1024 * 1024 * 1024
  end

  data
end
