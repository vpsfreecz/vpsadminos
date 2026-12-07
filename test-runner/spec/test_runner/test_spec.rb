# frozen_string_literal: true

require 'spec_helper'

RSpec.describe TestRunner::Test do
  it 'exposes test metadata' do
    test = build_test(
      path: 'suite/example',
      name: 'example',
      description: 'An example',
      attempts: 2,
      expect_failure: true,
      test_script_jobs: 3,
      scheduling_cost: 20,
      resources: {
        'machines' => 2,
        'memoryMiB' => 16 * 1024,
        'shmMiB' => 16 * 1024,
        'maxMachineMemoryMiB' => 8 * 1024,
        'cpus' => 8
      },
      tags: ['smoke'],
      labels: { 'tier' => '1' }
    )

    expect(test.path).to eq('suite/example')
    expect(test.name).to eq('example')
    expect(test.description).to eq('An example')
    expect(test.attempts).to eq(2)
    expect(test.expect_failure).to be(true)
    expect(test.test_script_jobs).to eq(3)
    expect(test.scheduling_cost).to eq(20)
    expect(test.resources.machines).to eq(2)
    expect(test.resources.memory_mib).to eq(16 * 1024)
    expect(test.resources.shm_mib).to eq(16 * 1024)
    expect(test.resources.max_machine_memory_mib).to eq(8 * 1024)
    expect(test.resources.cpus).to eq(8)
    expect(test.tags).to eq(['smoke'])
    expect(test.labels).to eq('tier' => '1')
  end

  it 'defaults missing legacy scheduling metadata to the middle rank' do
    expect(described_class.new(path: 'suite/legacy', test_scripts: {}).scheduling_cost).to eq(10)
  end

  [nil, 0, -1, 1.5, '20', true].each do |cost|
    it "rejects an explicit invalid scheduling cost #{cost.inspect}" do
      expect do
        build_test(path: 'suite/invalid', scheduling_cost: cost)
      end.to raise_error(ArgumentError, %r{suite/invalid.*schedulingCost must be a positive integer})
    end
  end

  it 'collapses a lone default script to a singleton path' do
    test = build_test

    expect(test.test_scripts['default'].singleton?).to be(true)
    expect(test.test_scripts['default'].path).to eq('suite/example')
  end

  it 'reports templates and their file paths' do
    template = build_test(type: 'template', template: 'templates/base')
    regular = build_test(path: 'suite/example')

    expect(template.template?).to be(true)
    expect(template.file_path).to eq('templates/base.nix')
    expect(regular.file_path).to eq('suite/example.nix')
  end
end
