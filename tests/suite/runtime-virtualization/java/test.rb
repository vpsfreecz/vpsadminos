# Nix substitutes only the image variant/family; installed tools and versions
# come from this script's own live installation receipt.
java_variant = '@DISTRO@'
java_family = '@FAMILY@'
java_ids = if java_family == 'hotspot'
             java_variant == 'arch' ? ['hotspot-current'] : %w[hotspot-21 hotspot-25]
           else
             [java_family]
           end
java_installed = {}
java_cases = {}
java_jar = nil
java_executable = nil

before(:suite) do
  receipt = runtime_setup(distro: java_variant, family: java_family)
  entries = receipt.fetch('runtimes')
  java_ids.each do |id|
    java_installed[id] = entries.find { |entry| entry.fetch('id') == id } || raise("missing installed runtime #{id}")
  end

  # Ubuntu's oldest selected JDK compiles once for both HotSpot rows. Each
  # separately selectable Graal script performs its own install and build.
  tools = java_installed.fetch(java_ids.first).fetch('tools')
  classes = File.join(runtime_work_dir, 'classes')
  java_jar = File.join(runtime_work_dir, 'runtime-probe.jar')
  runtime_build(['mkdir', '-p', classes], timeout: 30, label: 'java-class-directory')
  runtime_build([tools.fetch('javac'), '--release', '21', '-Xlint:all', '-Werror', '-d', classes,
                 File.join(runtime_source_dir, 'java', 'RuntimeProbe.java')], timeout: 120, label: 'java-compile')
  runtime_build([tools.fetch('jar'), '--create', '--file', java_jar, '--main-class', 'RuntimeProbe', '-C', classes, '.'],
                timeout: 60, label: 'java-jar')

  if java_family == 'native-image'
    java_executable = File.join(runtime_work_dir, 'runtime-probe-native')
    # -J sizes only the builder JVM. No runtime heap/CPU choice is baked in.
    # The helper owns heavy-build locking, limit restoration and child reaping.
    runtime_build([tools.fetch('native-image'), '--no-fallback', '-march=compatibility', '--parallelism=2', '-J-Xmx6g',
                   '-jar', java_jar, '-o', java_executable], heavy: true, timeout: 1200, label: 'native-image-compile')
  end
end

def expect_java_work(result, installed, cpus:, native:)
  data = runtime_expect_success(result)
  expect(data.fetch('version')).to eq(installed.fetch('version'))
  expect(data.fetch('cpu_count')).to eq(cpus)
  expect(data.fetch('java_feature')).to be >= 21
  expect(data.fetch('runtime')).to eq(native ? 'native-image' : 'java')
  expect(data.fetch('image_code')).to eq(native ? 'runtime' : nil)
  expect(data.fetch('runtime_version')).to be_a(String)
  expect(data.fetch('vm_name')).to be_a(String)
  expect(data.fetch('workers')).to eq(2)
  expect(data.fetch('allocated_bytes')).to eq(256 * 1024 * 1024)
  expect(data.fetch('checksum')).to eq(64_719_506_880)
  # Record actual pool policy: rolling JDKs/VMs need not share one formula.
  expect(data.fetch('common_pool_parallelism')).to be > 0
  expect(data.fetch('max_heap_bytes')).to be > 0
  expect(data.fetch('total_heap_bytes')).to be > 0
  expect(data.fetch('free_heap_bytes')).to be >= 0
  expect(data.fetch('gc_names')).not_to be_empty
  expect(data.fetch('gc_names')).to all(be_a(String))
  expect(data.fetch('gc_collections_before')).to be >= 0
  expect(data.fetch('gc_collections_after')).to be > data.fetch('gc_collections_before')
  expect(data.fetch('java_threads')).to be > 0
  expect(data.fetch('java_threads_peak')).to be >= 2
  # Even a coincidentally correct CPU count must not hide an affinity fallback.
  expect(result.fetch('stdout') + result.fetch('stderr')).not_to match(/sched_getaffinity failed/i)
  data
end

java_ids.each do |id|
  describe "#{java_variant} #{id} CPU, GC and memory virtualization" do
    native = java_family == 'native-image'
    run_java = lambda do |mode, label:, memory_mib: 1024, control: false|
      installed = java_installed.fetch(id)
      options = control ? %w[-XX:ActiveProcessorCount=1 -Xmx128m] : []
      argv = if native
               [java_executable, *options]
             else
               [installed.fetch('tools').fetch('java'), '-XshowSettings:system',
                '-Xlog:os+container=trace,gc+init=info:stderr', *options, '-cp', java_jar, 'RuntimeProbe']
             end
      runtime_run(argv, runtime: installed, mode: mode, memory_mib: memory_mib, label: "#{id}-#{label}")
    end

    # No positive measurement assertion in setup: independently named controls
    # remain runnable when a default hits a runtime/kernel failure.
    before(:context) do
      java_cases[id] = {
        unlimited: run_java.call(:unlimited, label: 'unlimited-default'),
        large: run_java.call(:constrained, label: 'default-1024'),
        small: run_java.call(:constrained, memory_mib: 512, label: 'default-512'),
        control: run_java.call(:constrained, control: true, label: 'explicit-control')
      }
    end

    it 'starts against the unlimited container view with default ergonomics' do
      data = expect_java_work(java_cases.fetch(id).fetch(:unlimited), java_installed.fetch(id), cpus: 4, native: native)
      expect(data.fetch('java_feature')).to eq(21) if id == 'hotspot-21'
      expect(data.fetch('java_feature')).to eq(25) if %w[hotspot-25 graal-jvm native-image].include?(id)
    end

    it 'starts with principal constrained defaults and a bounded heap ceiling' do
      data = expect_java_work(java_cases.fetch(id).fetch(:large), java_installed.fetch(id), cpus: 2, native: native)
      expect(data.fetch('max_heap_bytes')).to be < 1024 * 1024 * 1024
    end

    it 'starts with the lower memory limit and default heap sizing' do
      data = expect_java_work(java_cases.fetch(id).fetch(:small), java_installed.fetch(id), cpus: 2, native: native)
      expect(data.fetch('max_heap_bytes')).to be < 512 * 1024 * 1024
    end

    it 'reduces its default heap ceiling when the memory limit is halved' do
      large = expect_java_work(java_cases.fetch(id).fetch(:large), java_installed.fetch(id), cpus: 2, native: native)
      small = expect_java_work(java_cases.fetch(id).fetch(:small), java_installed.fetch(id), cpus: 2, native: native)
      expect(small.fetch('max_heap_bytes')).to be < large.fetch('max_heap_bytes')
    end

    it 'honors explicit processor and heap controls while collecting under pressure' do
      data = expect_java_work(java_cases.fetch(id).fetch(:control), java_installed.fetch(id), cpus: 1, native: native)
      expect(data.fetch('max_heap_bytes')).to be <= 128 * 1024 * 1024
    end
  end
end
