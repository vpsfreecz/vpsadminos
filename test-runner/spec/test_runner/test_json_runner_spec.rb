# frozen_string_literal: true

require 'spec_helper'

RSpec.describe TestRunner::Test do
  let(:data) do
    {
      'name' => 'image-scripts/test@nixos-26.11',
      'description' => 'A container image test',
      'attempts' => 1,
      'expectFailure' => false,
      'testScriptJobs' => 1,
      'tags' => [],
      'labels' => {},
      'testScripts' => { 'default' => { 'script' => '' } }
    }
  end

  def resource_handoff(json)
    with_tmpdir do |dir|
      path = File.join(dir, 'test.json')
      File.write(path, JSON.generate(json))
      stub_const('ARGV', [path, File.join(dir, 'state')])
      stub_const('TestRunner::TestConfig', Class.new)

      test = nil
      executor = instance_double(TestRunner::Executor, run: [])
      allow(TestRunner::Executor).to receive(:new) do |scripts, **_opts|
        test = scripts.fetch(0).test
        executor
      end

      expect { load File.join(REPO_ROOT, 'test-runner/bin/test-json-runner') }
        .to raise_error(SystemExit) { |error| expect(error.status).to eq(0) }
      expect(test).to be_an_instance_of(TestRunner::Test)
      expect(test.resources).to be_an_instance_of(TestRunner::TestResources)
      test.resources
    end
  end

  it 'forwards all JSON resource fields to the executor' do
    data['resources'] = {
      'machines' => 1,
      'memoryMiB' => 24_576,
      'shmMiB' => 24_576,
      'maxMachineMemoryMiB' => 24_576,
      'cpus' => 4
    }

    expect(resource_handoff(data)).to have_attributes(
      machines: 1,
      memory_mib: 24_576,
      shm_mib: 24_576,
      max_machine_memory_mib: 24_576,
      cpus: 4
    )
  end

  it 'preserves default resources when the optional field is absent' do
    expect(resource_handoff(data)).to have_attributes(
      machines: 0,
      memory_mib: 0,
      shm_mib: 0,
      max_machine_memory_mib: 0,
      cpus: 0
    )
  end
end
