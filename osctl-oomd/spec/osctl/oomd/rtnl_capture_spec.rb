# frozen_string_literal: true

require 'spec_helper'
require 'rbconfig'
require 'timeout'

RSpec.describe OsCtl::Oomd::RtnlCapture do
  let(:dir) { Dir.mktmpdir('rtnl-hold-') }
  let(:lock) { File.join(dir, 'capture.lock') }
  let(:settings) { { 'program' => program, 'capture_seconds' => 1, 'cooldown_seconds' => 10 } }
  let(:trigger) { { epoch: 'observer', probe: 3, qualified_ns: Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond) } }
  let(:capture) { described_class.new(settings, lock_path: lock) }

  after { FileUtils.remove_entry(dir) }

  def program = File.join(dir, 'fake hold')

  def helper(code)
    File.write(program, "#!#{RbConfig.ruby}\n#{code}\n")
    File.chmod(0o700, program)
  end

  def report
    row = { 'kind' => 'container', 'pool' => 'tank', 'count' => 2, 'zero_count' => 1, 'max_ns' => 50, 'total_ns' => 50 }
    rows = (1..5).map { |i| row.merge('id' => i.to_s, 'cgroup_id' => i, 'min_total_ns' => i) }
    rows << row.except('pool').merge('kind' => 'host', 'min_total_ns' => 1)
    { 'start_ns' => 1, 'end_ns' => 1_000_000_001, 'rounding_ns' => 5, 'roots' => 5,
      'unmatched' => 1, 'overwritten' => 0, 'completed' => rows,
      'active' => { 'kind' => 'unmapped', 'age_ns' => 212, 'pid' => 7, 'tid' => 8 } }
  end

  it 'drains both pipes and preserves all holders, active and incomplete evidence by default' do
    helper("abort unless ARGV == ['1']\nwarn('e' * 100_000)\nputs #{JSON.generate(report).inspect}")
    result = capture.run(trigger) { nil }
    expect(result).to include('result' => 'incomplete', 'omitted' => 0, 'unmatched' => 1,
                              'active' => report['active'], 'host' => report['completed'].last)
    expect(result['holders'].map { |row| row['id'] }).to eq(%w[5 4 3 2 1])
  end

  it 'applies the configured limit to completed containers only and breaks ties by count' do
    settings['max_holders'] = 2
    data = report
    data['completed'].first.merge!('min_total_ns' => 4, 'count' => 8)
    helper("puts #{JSON.generate(data).inspect}")
    result = capture.run(trigger) { nil }
    expect(result['holders'].map { |row| row['id'] }).to eq(%w[5 1])
    expect(result).to include('omitted' => 3, 'host' => data['completed'].last, 'active' => data['active'])
  end

  it 'keeps the cooldown on failure and refuses old evidence after a restart' do
    expect { capture.run(trigger) { raise 'premature readiness' } }.to raise_error(Errno::ENOENT)
    restarted = described_class.new(settings, lock_path: lock)
    deadline = JSON.parse(File.read(lock)).fetch('started_ns') + 10_000_000_000
    expected = { result: 'suppressed', next_ns: deadline }
    expect(restarted.run(trigger.merge(probe: 4))).to eq(expected)
    expect(restarted.run(trigger.merge(qualified_ns: deadline))).to eq(expected)
  end

  it 'announces attachment once after the complete readiness line arrives' do
    ready = File.join(dir, 'attached')
    helper(<<~RUBY)
      warn 'loading probes'
      $stderr.write('Collecting RTNL holds')
      File.write(#{ready.inspect}, 'ready')
      warn ' for 1 s'
      warn 'Collecting RTNL holds for 1 s'
      puts #{JSON.generate(report).inspect}
    RUBY
    notifications = []
    capture.run(trigger) { notifications << File.read(ready) }
    expect(notifications).to eq(['ready'])
  end

  it 'leaves a busy lock untouched and rejects unsafe state' do
    File.open(lock, 'w', 0o600) do |file|
      file.flock(File::LOCK_EX)
      expect(capture.run(trigger)).to eq(result: 'busy')
    end
    File.chmod(0o644, lock)
    expect { capture.run(trigger) }.to raise_error('unsafe capture lock')
  end

  it 'rejects malformed or oversized reports' do
    helper("puts 'not json'")
    expect { capture.run(trigger) { nil } }.to raise_error(JSON::ParserError)
    File.truncate(lock, 0)
    helper("puts 'x' * 2_500_000")
    expect { capture.run(trigger) { nil } }.to raise_error('excessive capture output')
  end

  it 'terminates and reaps a hung child on shutdown even when it ignores TERM' do
    ready = File.join(dir, 'ready')
    helper("trap('TERM', 'IGNORE')\nFile.write(#{ready.inspect}, Process.pid)\nsleep 30")
    worker = Thread.new do
      capture.run(trigger) { nil }
    rescue RuntimeError => e
      e.message
    end
    Timeout.timeout(4) { sleep(0.01) until File.exist?(ready) }
    capture.stopping = true
    expect(worker.join(2).value).to eq('shutdown')
    expect { Process.wait(Integer(File.read(ready)), Process::WNOHANG) }.to raise_error(Errno::ECHILD)
  ensure
    capture.stopping = true
    worker&.join(2)
  end

  it 'times out an overdue capture without waiting for it to write' do
    helper('sleep 30')
    allow(capture).to receive(:now).and_return(100, 100, 7_000_000_100)
    expect { capture.run(trigger) { nil } }.to raise_error('capture timeout')
  end
end
