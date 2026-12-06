# frozen_string_literal: true

require 'spec_helper'

RSpec.describe TestRunner::Prebuild do
  let(:nix) { instance_double(TestRunner::NixCli, local_max_jobs: 20) }
  let(:pool) do
    TestRunner::ResourcePool.from_options(
      {
        resource_detector: resource_detector(memory_mib: 64_000, memory_available_mib: 48_000),
        memory_reserve_mib: 8000
      }, env: {}
    )
  end

  before do
    allow(TestRunner::NixCli).to receive(:new).and_return(nix)
  end

  def prepare(scripts, dir, **opts, &block)
    described_class.new(
      scripts, resource_pool: pool, state_dir: dir,
               root_directory: File.join(dir, 'roots'), **opts
    ).open(&block)
  end

  def stub_batch(before_stage: nil, &change)
    manifests = {}
    allow(File).to receive(:read).and_call_original
    allow(File).to receive(:file?).and_call_original
    allow(File).to receive(:realpath).and_call_original
    allow(nix).to receive(:instantiate_test_batch) do |requests, root, **options|
      before_stage&.call(:instantiate_test_batch, requests, options)
      drv = "/nix/store/#{requests.first.fetch(:id)}-manifest.drv"
      manifests[drv] = requests
      File.write(root, drv)
      allow(File).to receive(:realpath).with(root).and_return(drv)
      allow(File).to receive(:file?).with(drv).and_return(true)
    end
    allow(nix).to receive(:realize_test_batch) do |drv, root, **options|
      requests = manifests.fetch(drv)
      before_stage&.call(:realize_test_batch, requests, options)
      entries = requests.map do |request|
        path = "/nix/store/prepared-#{request.fetch(:id)}.json"
        data = JSON.generate(
          'machines' => {},
          'testScripts' => { 'default' => { 'script' => '' }, 'extra' => { 'script' => '' } }
        )
        allow(File).to receive(:read).with(path).and_return(data)
        allow(File).to receive(:file?).with(path).and_return(true)
        { 'id' => request.fetch(:id), 'json' => path }
      end
      change&.call(entries, requests, options)
      File.write(root, JSON.generate(entries))
    end
  end

  it 'prepares only selected tests once, preserving arguments and retaining its root through runtime cleanup' do
    test = build_test(test_args: { 'variant' => 'a' }, scripts: { 'default' => {}, 'extra' => {} })
    template = build_test(path: 'template@a', type: 'template', template_args: { 'version' => 'a' })
    stub_batch
    with_tmpdir do |dir|
      prepare([*test.test_scripts.values, template.test_scripts.fetch('default')], dir) do |configs|
        expect(configs.keys).to contain_exactly(test, template)
        expect(configs.fetch(test)['testScripts'].keys).to include('default', 'extra')
        expect(Dir.glob(File.join(dir, 'roots/*.root')).length).to eq(1)
        # This block represents runtime, including its ensure/cleanup path.
        begin
          raise 'runtime error'
        ensure
          expect(Dir.glob(File.join(dir, 'roots/*.root')).length).to eq(1)
        end
      end
    rescue RuntimeError => e
      expect(e.message).to eq('runtime error')
      expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
    end
    expect(nix).to have_received(:instantiate_test_batch) do |requests, _root, max_jobs:, log_path:|
      expect(requests.size).to eq(2)
      expect(requests.map { |request| request.fetch(:path) }).to contain_exactly(test.path, template.path)
      expect(requests.first.fetch(:testArgs)).to eq('variant' => 'a')
      expect(requests.last.fetch(:templateArgs)).to eq('version' => 'a')
      expect(max_jobs).to eq(4)
      expect(File.basename(log_path)).to eq('build.log')
    end
  end

  it 'skips all preparation for an empty selection' do
    allow(nix).to receive(:instantiate_test_batch)
    with_tmpdir { |dir| prepare([], dir) { |configs| expect(configs).to eq({}) } }
    expect(nix).not_to have_received(:instantiate_test_batch)
  end

  it 'does not classify an empty runtime failure as preparation failure' do
    with_tmpdir do |dir|
      expect { prepare([], dir) { raise 'runtime failure' } }.to raise_error('runtime failure')
    end
  end

  it 'fails preparation before runtime and keeps selection/build diagnostics' do
    test = build_test(expect_failure: true)
    allow(nix).to receive(:instantiate_test_batch) do |_requests, _root, **options|
      File.write(options.fetch(:log_path), 'builder died with signal 9 (KILL)')
      raise 'signal 9 (KILL)'
    end
    with_tmpdir do |dir|
      expect do
        prepare([build_test_script(test)], dir) { raise 'runtime was entered' }
      end.to raise_error(/Test preparation failed: signal 9 \(KILL\); build log:/)
      expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
      expect(File.read(Dir.glob(File.join(dir, 'prebuild-*/build.log')).first)).to include('signal 9')
      expect(JSON.parse(File.read(Dir.glob(File.join(dir, 'prebuild-*/selection.json')).first)).size).to eq(1)
      expect(Dir.glob(File.join(dir, '**/test-result.txt'))).to be_empty
    end
  end

  %w[missing duplicate unexpected].each do |kind|
    it "rejects a #{kind} manifest identity before runtime" do
      stub_batch do |entries|
        entries.clear if kind == 'missing'
        entries << entries.first if kind == 'duplicate'
        entries.first['id'] = 'wrong' if kind == 'unexpected'
      end
      with_tmpdir do |dir|
        expect do
          prepare([build_test_script], dir) { raise 'runtime was entered' }
        end.to raise_error(/manifest has missing, duplicate, or unexpected/)
      end
    end
  end

  it 'validates selected scripts before entering runtime' do
    test = build_test(scripts: { 'missing' => {} })
    stub_batch
    with_tmpdir do |dir|
      expect do
        prepare(test.test_scripts.values, dir) { raise 'runtime was entered' }
      end.to raise_error(/Missing or invalid prepared script/)
    end
  end

  it 'releases its own root after cancellation without entering runtime' do
    allow(nix).to receive(:instantiate_test_batch).and_raise(Interrupt)
    with_tmpdir do |dir|
      expect { prepare([build_test_script], dir) { raise 'runtime was entered' } }.to raise_error(Interrupt)
      expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
    end
  end

  it 'honors remote-only max-jobs even with unknown headroom' do
    allow(nix).to receive(:local_max_jobs).and_return(0)
    allow(pool).to receive(:prebuild_memory_sample).and_return([nil, 'unknown'])
    stub_batch
    with_tmpdir { |dir| prepare([build_test_script], dir) { |configs| expect(configs.size).to eq(1) } }
    expect(nix).to have_received(:instantiate_test_batch).with(anything, anything, max_jobs: 0, log_path: anything)
  end

  it 'rejects unknown local headroom instead of selecting unbounded jobs' do
    allow(pool).to receive(:prebuild_memory_sample).and_return([nil, 'unknown'])
    with_tmpdir do |dir|
      expect { prepare([build_test_script], dir) { raise 'runtime was entered' } }.to raise_error(/Unable to detect preparation memory/)
    end
  end

  it 'rejects insufficient local headroom instead of coercing zero jobs into one' do
    allow(pool).to receive(:prebuild_memory_sample).and_return([8191, 'low'])
    with_tmpdir do |dir|
      expect { prepare([build_test_script], dir) { raise 'runtime was entered' } }.to raise_error(/Insufficient preparation memory/)
    end
  end

  it 'uses the positive estimate and inherited numeric max-jobs without a CPU clamp' do
    allow(nix).to receive(:local_max_jobs).and_return(30)
    allow(pool).to receive(:prebuild_memory_sample).and_return([64_000, 'known'])
    stub_batch
    with_tmpdir { |dir| prepare([build_test_script], dir, memory_per_job_mib: 1000) { |configs| expect(configs.size).to eq(1) } }
    expect(nix).to have_received(:instantiate_test_batch).with(anything, anything, max_jobs: 30, log_path: anything)
  end

  it 'rejects a non-positive estimate' do
    expect do
      described_class.new([], resource_pool: pool, state_dir: '/tmp/state', memory_per_job_mib: 0)
    end.to raise_error(ArgumentError, /must be positive/)
  end

  def selected_scripts(count)
    Array.new(count) { |i| build_test_script(build_test(path: "suite/test-#{i}")) }
  end

  it 'uses the incident budget as43+43+26, separately from ten builder jobs' do
    scripts = selected_scripts(112)
    allow(pool).to receive(:prebuild_memory_sample).and_return([89_355, 'incident capacity'])
    stub_batch
    with_tmpdir do |dir|
      prepare(scripts, dir) do |configs|
        expect(configs.keys).to eq(scripts.map(&:test))
        expect(Dir.glob(File.join(dir, 'roots/*.root')).size).to eq(3)
      end
      expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
    end
    widths = []
    expect(nix).to have_received(:instantiate_test_batch).exactly(3).times do |requests, _root, **options|
      widths << requests.size
      expect(options.fetch(:max_jobs)).to eq(10)
    end
    expect(widths).to eq([43, 43, 26])
    expect(nix).to have_received(:realize_test_batch).with(anything, anything, max_jobs: 10, log_path: anything).exactly(3).times
  end

  it 'refreshes before both stages, changes consecutive widths and waits for each manifest' do
    scripts = selected_scripts(8)
    samples = [4096, 10_000, 8192, 20_000, 2048, 10_000, 4096, 10_000]
    allow(pool).to receive(:prebuild_memory_sample) { [samples.shift, 'changing capacity'] }
    events = []
    before_stage = lambda do |stage, requests, opts|
      events << if stage == :instantiate_test_batch
                  [:instantiate, requests.size, opts.fetch(:max_jobs)]
                else
                  [:realize, opts.fetch(:max_jobs)]
                end
    end
    stub_batch(before_stage:) { |_entries, requests| events << [:manifest, requests.size] }
    with_tmpdir { |dir| prepare(scripts, dir, memory_per_job_mib: 2048) { |configs| expect(configs.size).to eq(8) } }
    expect(samples).to be_empty
    expect(events).to eq([
                           [:instantiate, 2, 2], [:realize, 4], [:manifest, 2],
                           [:instantiate, 4, 4], [:realize, 9], [:manifest, 4],
                           [:instantiate, 1, 1], [:realize, 4], [:manifest, 1],
                           [:instantiate, 1, 2], [:realize, 4], [:manifest, 1]
                         ])
  end

  it 'retains all completed output roots during later preparation and runtime exceptions' do
    scripts = selected_scripts(3)
    allow(pool).to receive(:prebuild_memory_sample).and_return([2048, 'one configuration'])
    calls = 0
    stub_batch do
      calls += 1
    end
    with_tmpdir do |dir|
      expect do
        prepare(scripts, dir, memory_per_job_mib: 2048) do
          expect(calls).to eq(3)
          expect(Dir.glob(File.join(dir, 'roots/*.root')).size).to eq(3)
          raise 'runtime cleanup exception'
        end
      end.to raise_error('runtime cleanup exception')
      expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
    end
  end

  it 'keeps argument-distinct identities and groups duplicate selected scripts' do
    first = build_test(path: 'same', test_args: { value: 1 }, scripts: { 'default' => {}, 'extra' => {} })
    second = build_test(path: 'same', test_args: { value: 2 })
    stub_batch
    with_tmpdir do |dir|
      prepare([*first.test_scripts.values, build_test_script(second)], dir) do |configs|
        expect(configs.keys).to contain_exactly(first, second)
      end
    end
    expect(nix).to have_received(:instantiate_test_batch) do |requests, *_args|
      expect(requests.map { |r| r.fetch(:testArgs) }).to eq([{ value: 1 }, { value: 2 }])
    end
  end

  [0, 2047].each do |available|
    it "refuses known evaluator capacity #{available} even with remote-only builders" do
      allow(nix).to receive(:local_max_jobs).and_return(0)
      allow(pool).to receive(:prebuild_memory_sample).and_return([available, 'known low'])
      with_tmpdir do |dir|
        expect { prepare([build_test_script], dir) { raise 'runtime entered' } }.to raise_error(/Insufficient preparation memory/)
      end
    end
  end

  it 'uses singleton slices for unknown remote-only headroom and retains max-jobs zero' do
    allow(nix).to receive(:local_max_jobs).and_return(0)
    allow(pool).to receive(:prebuild_memory_sample).and_return([nil, 'unknown'])
    stub_batch
    with_tmpdir do |dir|
      prepare(selected_scripts(3), dir) { |configs| expect(configs.size).to eq(3) }
      expect(File.read(Dir.glob(File.join(dir, 'prebuild-*/build.log')).first)).to include('singleton evaluation')
    end
    expect(nix).to have_received(:instantiate_test_batch).exactly(3).times do |requests, _root, **options|
      expect(requests.size).to eq(1)
      expect(options.fetch(:max_jobs)).to eq(0)
    end
  end

  it 'stops after evaluation if fresh realization headroom cannot admit a local builder' do
    allow(pool).to receive(:prebuild_memory_sample).and_return([16_384, 'evaluation'], [8191, 'realization'])
    stub_batch
    with_tmpdir do |dir|
      expect { prepare([build_test_script], dir) { raise 'runtime entered' } }.to raise_error(/Insufficient preparation memory.*realize/)
      expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
    end
    expect(nix).not_to have_received(:realize_test_batch)
  end

  %i[instantiate_test_batch realize_test_batch].each do |stage|
    [1, 2].each do |failed_slice|
      it "stops on #{stage} failure in slice#{failed_slice}, without a later slice or runtime" do
        allow(pool).to receive(:prebuild_memory_sample).and_return([2048, 'singleton'])
        count = 0
        before_stage = lambda do |current, _requests, _opts|
          next unless current == stage

          count += 1
          raise 'infrastructure error' if count == failed_slice
        end
        stub_batch(before_stage:)
        with_tmpdir do |dir|
          expect { prepare(selected_scripts(3), dir, memory_per_job_mib: 2048) { raise 'runtime entered' } }
            .to raise_error(/Test preparation failed: infrastructure error/)
          expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
        end
        expect(nix).to have_received(stage).exactly(failed_slice).times
      end
    end
  end

  it 'rejects an invalid derivation root before realization' do
    stub_batch
    allow(nix).to receive(:instantiate_test_batch) { |_requests, root, **_opts| File.write(root, 'not a drv') }
    with_tmpdir do |dir|
      expect { prepare([build_test_script], dir) { raise 'runtime entered' } }.to raise_error(/Invalid preparation derivation root/)
    end
    expect(nix).not_to have_received(:realize_test_batch)
  end

  %i[instantiate_test_batch realize_test_batch].each do |stage|
    it "releases held roots only after #{stage} cancellation has returned from its direct-client call" do
      allow(pool).to receive(:prebuild_memory_sample).and_return([2048, 'singleton'])
      with_tmpdir do |dir|
        count = 0
        before_stage = lambda do |current, _requests, _opts|
          next unless current == stage

          count += 1
          next unless count == 2

          # Slice1 output remains rooted while the second direct client owns
          # its stage. Returning cancellation represents its completed join.
          expect(Dir.glob(File.join(dir, 'roots/*.root')).size).to be >= 1
          raise Interrupt
        end
        stub_batch(before_stage:)
        expect { prepare(selected_scripts(3), dir, memory_per_job_mib: 2048) { raise 'runtime entered' } }
          .to raise_error(Interrupt)
        expect(count).to eq(2)
        expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
      end
    end
  end

  it 'retains each earlier manifest root while a later slice instantiates' do
    allow(pool).to receive(:prebuild_memory_sample).and_return([2048, 'singleton'])
    with_tmpdir do |dir|
      count = 0
      before_stage = lambda do |stage, _requests, _opts|
        next unless stage == :instantiate_test_batch

        expect(Dir.glob(File.join(dir, 'roots/*.root')).size).to eq(count)
        count += 1
      end
      stub_batch(before_stage:)
      prepare(selected_scripts(3), dir, memory_per_job_mib: 2048) { |configs| expect(configs.size).to eq(3) }
    end
  end

  [
    [10, 11, [11]], [10, 12, [12]], [10, 13, [10, 3]],
    [43, 87, [43, 44]],
    [1, 2, [1, 1]], [2, 3, [2, 1]], [3, 4, [3, 1]],
    [4, 5, [5]], [4, 6, [4, 2]]
  ].each do |width, total, expected|
    it "coalesces only the bounded final tail for #{total} configurations at hard width#{width}" do
      allow(nix).to receive(:local_max_jobs).and_return(0)
      allow(pool).to receive(:prebuild_memory_sample).and_return([width * 2048, 'tail capacity'])
      scripts = selected_scripts(total)
      actual = []
      identities = []
      before_stage = lambda do |stage, requests, _opts|
        next unless stage == :instantiate_test_batch

        actual << requests.size
        identities.concat(requests.map { |r| r.fetch(:path) })
      end
      stub_batch(before_stage:)
      with_tmpdir do |dir|
        prepare(scripts, dir) do |configs|
          expect(configs.keys).to eq(scripts.map(&:test))
          expect(Dir.glob(File.join(dir, 'roots/*.root')).size).to eq(expected.size)
        end
        expect(Dir.glob(File.join(dir, 'roots/*.root'))).to be_empty
        expect(File.read(Dir.glob(File.join(dir, 'prebuild-*/build.log')).first))
          .to include("hard width=#{width}, width=#{expected.first}")
      end
      expect(actual).to eq(expected)
      expect(identities).to eq(scripts.map { |script| script.test.path })
    end
  end

  it 'recomputes the final-tail allowance from changed capacity without balancing earlier slices' do
    samples = [10 * 2048, 10 * 2048, 8 * 2048, 8 * 2048, 5 * 2048, 5 * 2048]
    allow(pool).to receive(:prebuild_memory_sample) { [samples.shift, 'changing tail capacity'] }
    widths = []
    before_stage = lambda do |stage, requests, _opts|
      widths << requests.size if stage == :instantiate_test_batch
    end
    stub_batch(before_stage:)
    with_tmpdir do |dir|
      prepare(selected_scripts(23), dir) do |configs|
        expect(configs.size).to eq(23)
        expect(Dir.glob(File.join(dir, 'roots/*.root')).size).to eq(3)
      end
    end
    expect(widths).to eq([10, 8, 5])
    expect(samples).to be_empty
  end
end
