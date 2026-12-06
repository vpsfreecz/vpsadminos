require 'rspec'

root = File.expand_path('../../../..', __dir__)
$:.unshift(File.join(root, 'test-runner/lib'))
%w[example_ordering example_configuration example_result example example_group].each do |name|
  require "test-runner/#{name}"
end

# Exercise the real family examples and runner's independent-example boundary
# without installing a package or starting a guest.
class BeamExampleContext
  include RSpec::Matchers
  attr_reader :builds, :runs

  def initialize(variant, fault: nil)
    @variant = variant
    @fault = fault
    @suite = []
    @groups = []
    @builds = []
    @runs = []
    @config = TestRunner::ExampleConfiguration.new
    @config.default_order = :defined
    @runtime = { 'id' => 'beam', 'version' => 'observed-erts', 'otp_release' => 'observed-otp',
                 'tools' => { 'erl' => '/installed/erl', 'erlc' => '/installed/erlc' } }
  end

  def before(type, &block)
    raise 'unexpected non-suite setup' unless type == :suite

    @suite << block
  end

  def describe(name, &)
    @group = TestRunner::ExampleGroup.new(name, config: @config, &)
    @groups << @group
    @group.load
  end

  def it(name, &)
    @group.add_example(TestRunner::Example.new(@group, name, &))
  end

  def runtime_setup(distro:, family:)
    raise 'wrong setup identity' unless distro == @variant && family == 'beam'

    { 'runtimes' => [@runtime] }
  end

  def runtime_source_dir = '/owned/source'
  def runtime_work_dir = '/owned/work'

  def runtime_build(argv, **options)
    @builds << [argv, options]
  end

  def runtime_run(argv, runtime:, mode:, label:)
    raise 'wrong runtime receipt' unless runtime == @runtime

    @runs << [argv, mode, label]
    control = argv.include?('+S')
    cpus = mode == :unlimited ? 4 : 2
    online = control ? 1 : cpus
    worker = { 'completed' => true, 'allocated_bytes' => 33_554_432, 'heap_terms' => 262_144,
               'retained_binary_bytes' => 2_097_152, 'process_memory_bytes' => 1_000_000,
               'heap_size_words' => 1000, 'total_heap_size_words' => 2000, 'gc_info' => {} }
    data = {
      'runtime' => 'beam', 'version' => @runtime['version'], 'otp_release' => @runtime['otp_release'],
      'cpu_count' => online, 'schedulers' => (control ? 1 : cpus + 4),
      'logical_processors' => cpus, 'logical_processors_online' => cpus, 'logical_processors_available' => cpus,
      'dirty_cpu_schedulers' => 1, 'dirty_cpu_schedulers_online' => 1,
      'dirty_io_schedulers' => 7, 'async_threads' => 3, 'word_size' => 8, 'max_heap_size' => { 'size' => 0 },
      'emulator_memory' => { 'total' => 1_000_000 }, 'workers' => 2, 'normal_worker_exits' => 2,
      'rounds' => 32, 'allocated_bytes' => 67_108_864, 'heap_terms' => 524_288, 'checksum' => 95_907_041_880,
      'gc_before' => 2, 'gc_after' => 8, 'reclaimed_words_before' => 10, 'reclaimed_words_after' => 20,
      'erl_flags' => '', 'erl_aflags' => '', 'erl_zflags' => '', 'erl_libs' => '', 'completed' => true,
      'worker_results' => [worker.merge('worker_id' => 0, 'checksum' => 40_000_000_000),
                           worker.merge('worker_id' => 1, 'checksum' => 55_907_041_880)]
    }
    result = { 'status' => 0, 'json' => data }
    if @fault && !control && mode == :constrained
      case @fault
      when :startup then result = { 'status' => 1, 'json' => nil }
      when :checksum then data['checksum'] = 1
      when :version then data['version'] = 'another-erts'
      end
    end
    result
  end

  def runtime_expect_success(result)
    expect(result.fetch('status')).to eq(0)
    expect(result.fetch('json').fetch('completed')).to be(true)
    result.fetch('json')
  end

  def execute
    source = File.read(File.join(__dir__, 'script.rb')).gsub('@DISTRO@', @variant)
    instance_eval(source, 'assembled-beam.rb')
    @suite.each(&:call)
    @groups.flat_map(&:evaluate)
  end
end

RSpec.describe BeamExampleContext do
  %w[ubuntu-24_04 ubuntu-lts arch].each do |variant|
    it "uses installed tools and clean compilation for #{variant}" do
      context = described_class.new(variant)
      expect(context.execute).to all(be_success)
      argv, options = context.builds.fetch(0)
      expect(argv).to eq(['env', '-u', 'ERL_FLAGS', '-u', 'ERL_AFLAGS', '-u', 'ERL_ZFLAGS', '-u', 'ERL_LIBS',
                          '-u', 'ERL_COMPILER_OPTIONS', '/installed/erlc', '-Werror', '-o', '/owned/work',
                          '/owned/source/beam/runtime_probe.erl'])
      expect(options).to eq(timeout: 60, label: 'beam-compile')
      expect(context.runs.length).to eq(3)
      expect(context.runs.last.first).to eq(['/installed/erl', '+S', '1:1', '-noshell', '-noinput', '-pa',
                                             '/owned/work', '-s', 'runtime_probe', 'main'])
    end
  end

  %i[startup checksum version].each do |fault|
    it "retains the named control after a default #{fault} failure" do
      context = described_class.new('arch', fault: fault)
      outcomes = context.execute
      expect(outcomes.map(&:success?)).to eq([true, false, true])
      expect(context.runs.map(&:last)).to eq(%w[beam-unlimited-default beam-constrained-default beam-schedulers-1])
    end
  end
end
