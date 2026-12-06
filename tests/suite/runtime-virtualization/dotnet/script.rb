dotnet_regression = '@FAMILY@' == 'dotnet-regression'
dotnet_runtime_ids = dotnet_regression ? %w[dotnet-10.0.11 dotnet-10.0.12] : %w[dotnet-current]
dotnet_control_ids = dotnet_regression ? %w[dotnet-10.0.12] : %w[dotnet-current]

before(:suite) do
  receipt = runtime_setup(distro: '@DISTRO@', family: '@FAMILY@')
  @dotnet_runtimes = receipt.fetch('runtimes').to_h { |entry| [entry.fetch('id'), entry] }
  sdk = @dotnet_runtimes.fetch('dotnet-sdk').fetch('tools').fetch('dotnet')
  versions = dotnet_runtime_ids.map { |id| @dotnet_runtimes.fetch(id).fetch('version') }
  @dotnet_build_dir = File.join(runtime_work_dir, 'dotnet')
  source = File.join(runtime_source_dir, 'dotnet')

  # Setup is cpuset-only (two physical CPUs), 2 GiB and no finite CPU quota.
  # A compiler startup failure must remain a build/setup result, independent of
  # the later strict Server-GC compatibility examples under quota virtualization.
  runtime_build(
    ['/bin/bash', File.join(source, 'build.sh'), sdk, source, @dotnet_build_dir, *versions],
    timeout: 180,
    label: 'dotnet-compile'
  )
end

def self.dotnet_command(runtime, gc_mode = 'server')
  [
    runtime.fetch('tools').fetch('dotnet'),
    'exec',
    '--runtimeconfig',
    File.join(@dotnet_build_dir, 'config', "#{runtime.fetch('version')}-#{gc_mode}.runtimeconfig.json"),
    File.join(@dotnet_build_dir, 'output', 'RuntimeProbe.dll')
  ]
end

dotnet_runtime_ids.each do |runtime_id|
  describe "#{runtime_id} Server GC with automatic sizing" do
    it 'starts and completes allocation and parallel work with native unlimited interfaces' do
      runtime = @dotnet_runtimes.fetch(runtime_id)
      result = runtime_run(
        dotnet_command(runtime), runtime: runtime, mode: :unlimited, label: "#{runtime_id}-server-unlimited"
      )
      expect_dotnet(result, runtime: runtime, cpu_count: 4, server_gc: true)
    end

    it 'starts and uses two virtual CPUs and the 1 GiB memory limit' do
      runtime = @dotnet_runtimes.fetch(runtime_id)
      # Strict positive even when this stable kernel's short affinity ABI fails.
      result = runtime_run(
        dotnet_command(runtime), runtime: runtime, mode: :constrained, label: "#{runtime_id}-server-constrained"
      )
      expect_dotnet(result, runtime: runtime, cpu_count: 2, server_gc: true, memory_mib: 1024)
    end
  end
end

unless dotnet_regression
  describe 'current CoreCLR plain console default' do
    it 'uses Workstation GC without a GC-mode setting' do
      runtime = @dotnet_runtimes.fetch('dotnet-current')
      result = runtime_run(
        dotnet_command(runtime, 'default'), runtime: runtime, mode: :constrained, label: 'dotnet-default-constrained'
      )
      expect_dotnet(result, runtime: runtime, cpu_count: 2, server_gc: false, memory_mib: 1024)
    end
  end
end

dotnet_control_ids.each do |runtime_id|
  describe "#{runtime_id} independent named controls" do
    it 'completes with explicit Workstation GC and automatic CPU/memory discovery' do
      runtime = @dotnet_runtimes.fetch(runtime_id)
      result = runtime_run(
        dotnet_command(runtime, 'workstation'),
        runtime: runtime,
        mode: :constrained,
        label: "#{runtime_id}-workstation-control"
      )
      expect_dotnet(result, runtime: runtime, cpu_count: 2, server_gc: false, memory_mib: 1024)
    end

    it 'completes with ProcessorCount=1, allowing Server GC to fall back to Workstation' do
      runtime = @dotnet_runtimes.fetch(runtime_id)
      result = runtime_run(
        dotnet_command(runtime),
        runtime: runtime,
        mode: :constrained,
        environment: { 'DOTNET_PROCESSOR_COUNT' => '1' },
        label: "#{runtime_id}-processor-count-control"
      )
      expect_dotnet(result, runtime: runtime, cpu_count: 1, server_gc: false, memory_mib: 1024)
    end
  end
end
