# frozen_string_literal: true

require 'spec_helper'

RSpec.describe TestRunner::ResourcePool do
  def build_pool(env: {}, **opts)
    described_class.from_options(
      {
        max_memory_mib: nil,
        max_shm_mib: nil,
        max_cpus: nil,
        memory_reserve_mib: 0,
        shm_reserve_mib: 0,
        cpu_reserve: 0,
        resource_detector:
      }.merge(opts),
      env:
    )
  end

  it 'only lowers memory and shm capacity while refreshing assigned capacity' do
    pool = build_pool(
      max_memory_mib: 36_000,
      max_cpus: 10,
      memory_reserve_mib: 4000,
      shm_reserve_mib: 1000,
      cpu_reserve: 1,
      cpu_overcommit: 1.0,
      resource_detector: resource_detector(
        memory_mib: [40_000, 32_000],
        shm_mib: [18_000, 16_000],
        cpus: [12, 8]
      )
    )

    expect(pool.memory_mib).to eq(32_000)
    expect(pool.shm_mib).to eq(17_000)
    expect(pool.cpus).to eq(9)

    expect(pool.refresh_capacity).to be(true)
    expect(pool.memory_mib).to eq(28_000)
    expect(pool.shm_mib).to eq(15_000)
    expect(pool.cpus).to eq(7)
  end

  it 'uses initial available memory and shm as fixed capacity ceilings' do
    pool = build_pool(
      memory_reserve_mib: 1000,
      shm_reserve_mib: 500,
      resource_detector: resource_detector(
        memory_mib: [96_000, 96_000],
        memory_available_mib: [83_000, 40_000],
        shm_mib: [96_000, 96_000],
        shm_available_mib: [90_000, 30_000],
        cpus: 8
      )
    )

    expect(pool.memory_mib).to eq(82_000)
    expect(pool.shm_mib).to eq(89_500)

    expect(pool.refresh_capacity).to be(false)
    expect(pool.memory_mib).to eq(82_000)
    expect(pool.shm_mib).to eq(89_500)
  end

  it 'does not increase memory and shm capacity when assigned capacity grows' do
    pool = build_pool(
      resource_detector: resource_detector(
        memory_mib: [16_000, 32_000],
        shm_mib: [8000, 16_000]
      )
    )

    expect(pool.refresh_capacity).to be(false)
    expect(pool.memory_mib).to eq(16_000)
    expect(pool.shm_mib).to eq(8000)
  end

  it 'defaults to 8 GiB memory and shm reserves' do
    pool = described_class.from_options(
      {
        max_memory_mib: nil,
        max_shm_mib: nil,
        max_cpus: nil,
        memory_reserve_mib: nil,
        shm_reserve_mib: nil,
        cpu_reserve: nil,
        resource_detector: resource_detector(
          memory_mib: 32_000,
          shm_mib: 24_000,
          cpus: 8
        )
      },
      env: {}
    )

    expect(pool.memory_mib).to eq(32_000 - 8192)
    expect(pool.shm_mib).to eq(24_000 - 8192)
  end

  it 'falls back to explicit max values when detection fails' do
    pool = build_pool(
      max_memory_mib: 16_000,
      max_cpus: 6,
      memory_reserve_mib: 4000,
      cpu_reserve: 1,
      cpu_overcommit: 2.0,
      resource_detector: resource_detector
    )

    expect(pool.memory_mib).to eq(12_000)
    expect(pool.shm_mib).to be_nil
    expect(pool.cpus).to eq(5)
  end

  it 'overcommits detected cpu capacity by default' do
    pool = build_pool(
      resource_detector: resource_detector(
        memory_mib: 8000,
        shm_mib: 4000,
        cpus: 40
      )
    )

    expect(pool.memory_mib).to eq(8000)
    expect(pool.shm_mib).to eq(4000)
    expect(pool.cpus).to eq(60)
  end

  it 'applies configured overcommit factors before reserves and max caps' do
    pool = build_pool(
      max_memory_mib: 9000,
      max_shm_mib: 5000,
      max_cpus: 10,
      memory_reserve_mib: 1000,
      shm_reserve_mib: 500,
      cpu_reserve: 1,
      memory_overcommit: 1.25,
      shm_overcommit: 1.5,
      cpu_overcommit: 2.0,
      resource_detector: resource_detector(
        memory_mib: 8000,
        shm_mib: 3000,
        cpus: 8
      )
    )

    expect(pool.memory_mib).to eq(8000)
    expect(pool.shm_mib).to eq(4000)
    expect(pool.cpus).to eq(9)
  end

  it 'rejects non-positive overcommit factors' do
    expect do
      build_pool(cpu_overcommit: 0)
    end.to raise_error(ArgumentError, 'overcommit factors must be positive')
  end

  it 'reads overcommit factors from environment' do
    pool = build_pool(
      env: {
        'TEST_RUNNER_MEMORY_OVERCOMMIT' => '2.0',
        'TEST_RUNNER_SHM_OVERCOMMIT' => '1.5',
        'TEST_RUNNER_CPU_OVERCOMMIT' => '3.0'
      },
      resource_detector: resource_detector(
        memory_mib: 4000,
        shm_mib: 2000,
        cpus: 2
      )
    )

    expect(pool.memory_mib).to eq(8000)
    expect(pool.shm_mib).to eq(3000)
    expect(pool.cpus).to eq(6)
  end

  it 'keeps unlimited capacity when detection and explicit max values are absent' do
    pool = build_pool(resource_detector: resource_detector)

    expect(pool.memory_mib).to be_nil
    expect(pool.shm_mib).to be_nil
    expect(pool.cpus).to be_nil
  end

  it 'does not add already reserved memory and shm to refreshed capacity' do
    pool = build_pool(
      resource_detector: resource_detector(
        memory_mib: [16_000, 12_000],
        shm_mib: [8000, 6000],
        cpus: 8
      ),
      cpu_overcommit: 1.0
    )

    pool.reserve(TestRunner::TestResources.new(memory_mib: 4000, shm_mib: 2000, cpus: 4))

    expect(pool.refresh_capacity).to be(true)
    expect(pool.memory_mib).to eq(12_000)
    expect(pool.shm_mib).to eq(6000)
    expect(pool.cpus).to eq(8)
  end

  it 'does not add already reserved cpus to refreshed cpu capacity' do
    pool = build_pool(
      resource_detector: resource_detector(cpus: [8, 6]),
      cpu_overcommit: 1.0
    )

    pool.reserve(TestRunner::TestResources.new(cpus: 4))

    expect(pool.refresh_capacity).to be(true)
    expect(pool.cpus).to eq(6)
  end

  it 'uses cgroup memory limits as a ceiling for detected memory capacity' do
    allow(described_class).to receive(:detect_meminfo_mib).with('MemTotal:').and_return(128_000)
    allow(described_class).to receive(:detect_cgroup_memory_limit_mib).and_return(64_000)

    expect(described_class.detect_memory_mib).to eq(64_000)
  end

  it 'falls back to total system memory without a cgroup memory limit' do
    allow(described_class).to receive(:detect_meminfo_mib).with('MemTotal:').and_return(128_000)
    allow(described_class).to receive(:detect_cgroup_memory_limit_mib).and_return(nil)

    expect(described_class.detect_memory_mib).to eq(128_000)
  end

  it 'uses the smallest numeric cgroup v2 memory limit from current cgroup ancestors' do
    allow(described_class).to receive(:current_cgroup_path).with(nil).and_return('/machine.slice/runner')
    allow(described_class).to receive(:detect_cgroup_memory_limit_file) do |path|
      {
        '/sys/fs/cgroup/machine.slice/runner/memory.max' => nil,
        '/sys/fs/cgroup/machine.slice/memory.max' => 96_000,
        '/sys/fs/cgroup/memory.max' => 128_000
      }[path]
    end

    expect(described_class.detect_cgroup_v2_memory_limit_mib).to eq(96_000)
  end

  it 'uses the smallest cgroup v2 memory headroom from current cgroup ancestors' do
    allow(described_class).to receive(:current_cgroup_path).with(nil).and_return('/machine.slice/runner')
    allow(described_class).to receive(:detect_cgroup_memory_limit_file) do |path|
      {
        '/sys/fs/cgroup/machine.slice/runner/memory.max' => 96_000,
        '/sys/fs/cgroup/machine.slice/memory.max' => 128_000,
        '/sys/fs/cgroup/memory.max' => nil
      }[path]
    end
    allow(described_class).to receive(:detect_cgroup_memory_usage_file) do |path|
      {
        '/sys/fs/cgroup/machine.slice/runner/memory.current' => 20_000,
        '/sys/fs/cgroup/machine.slice/memory.current' => 60_000
      }[path]
    end

    expect(described_class.detect_cgroup_v2_memory_available_mib).to eq(68_000)
  end

  it 'uses cgroup headroom as a ceiling for host-available memory' do
    allow(described_class).to receive(:detect_meminfo_mib).with('MemAvailable:').and_return(80_000)
    allow(described_class).to receive(:detect_cgroup_memory_available_mib).and_return(64_000)

    expect(described_class.detect_memory_available_mib).to eq(64_000)
  end

  it 'detects /dev/shm capacity from total blocks, not available blocks' do
    status = instance_double(Process::Status, success?: true)
    output = <<~DF
      Filesystem     1024-blocks  Used Available Capacity Mounted on
      tmpfs              1048576  1024    262144       1% /dev/shm
    DF
    allow(Open3).to receive(:capture2).with('df', '-Pk', '/dev/shm').and_return([output, status])

    expect(described_class.detect_shm_mib).to eq(1024)
    expect(described_class.detect_shm_available_mib).to eq(256)
  end

  it 'sizes preparation from startup headroom and maximum before reserve, without overcommit' do
    [24_000, 64_000].each do |available|
      pool = build_pool(
        max_memory_mib: 40_000, memory_reserve_mib: 8000, memory_overcommit: 3,
        resource_detector: resource_detector(memory_mib: 96_000, memory_available_mib: available)
      )
      expect(pool.prebuild_memory_mib).to eq([available, 40_000].min - 8000)
    end
  end

  it 'needs explicit capacity when available headroom cannot be detected' do
    pool = build_pool(resource_detector: resource_detector(memory_mib: 96_000))
    expect(pool.prebuild_memory_mib).to be_nil
    explicit = build_pool(max_memory_mib: 32_000, memory_reserve_mib: 8000)
    expect(explicit.prebuild_memory_mib).to eq(24_000)
  end

  it 'samples fresh preparation headroom without changing startup or runtime monotonic capacity' do
    pool = build_pool(
      max_memory_mib: 40_000, memory_reserve_mib: 8000, memory_overcommit: 3,
      resource_detector: resource_detector(memory_mib: [96_000, 32_000, 96_000],
                                           memory_available_mib: [48_000, 16_000, 64_000])
    )
    runtime = pool.memory_mib
    startup = pool.prebuild_memory_mib
    first, status = pool.prebuild_memory_sample
    expect(first).to eq(8000)
    expect(status).to include('assigned=32000', 'available-now=16000')
    expect(pool.prebuild_memory_sample.first).to eq(32_000)
    expect(pool.memory_mib).to eq(runtime)
    expect(pool.prebuild_memory_mib).to eq(startup)
    expect(pool.prebuild_memory_status).to include('available-at-start=48000')
  end

  it 'preserves explicit-cap fallback and known-zero preparation samples' do
    expect(build_pool(resource_detector: resource_detector(memory_mib: 96_000)).prebuild_memory_sample.first).to be_nil
    expect(build_pool(max_memory_mib: 32_000, memory_reserve_mib: 8000).prebuild_memory_sample.first).to eq(24_000)
    expect(build_pool(memory_reserve_mib: 8000,
                      resource_detector: resource_detector(memory_mib: 96_000, memory_available_mib: 1000))
           .prebuild_memory_sample.first).to eq(0)
  end
end
