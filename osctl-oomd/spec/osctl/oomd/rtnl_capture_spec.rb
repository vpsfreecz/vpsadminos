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

  def collect_report(data)
    helper("puts #{JSON.generate(data).inspect}")
    capture.run(trigger) { nil }
  end

  def queued
    reasons = { 'missing_start' => 55, 'owner_mismatch' => 0, 'invalid_timestamp' => 0, 'invalid_slot' => 0 }
    report.merge('unmatched' => 55, 'unmatched_reasons' => reasons)
  end

  def timed
    data = queued
    data['error_offsets_ns'] = { 'missing_start' => [-3, 110] }
    data['recursion_misses'] = { 'locked' => 42, 'tried' => 0, 'killable' => nil, 'releasing' => 2 }
    data['completed'].each do |row|
      row['min_total_ns'] = 45
      row['max_offsets_ns'] = [-2, 48]
      row['slices'] = [[1, 45, -2, 48]] + Array.new(4) { [0, 0, nil, nil] } + [[1, 0, nil, nil]]
    end
    data
  end

  describe 'live observations' do
    let(:settings) { OsCtl::Oomd::RtnlDiagnostics.settings(super().merge('enable' => true)) }

    def sample
      { 'version' => 1, 'tick' => 1, 'start_ns' => 1, 'scheduled_ns' => 250_000_001, 'sampled_ns' => 250_000_003,
        'rounding_ns' => 5, 'observation' => 'open',
        'active' => { 'kind' => 'container', 'pool' => 'tank', 'id' => 'ct1', 'cgroup_id' => 42, 'pid' => 80,
                      'tid' => 81, 'acquisition_id' => 2, 'started_ns' => 8, 'age_ns' => 249_999_995 } }
    end

    it 'keeps the final report alone when the interval is explicitly null' do
      settings['live_interval_ms'] = nil
      helper(<<~RUBY)
        abort if ENV.key?('RTNL_HOLD_FD') || ENV.key?('RTNL_HOLD_INTERVAL_MS')
        puts #{JSON.generate(report).inspect}
      RUBY
      result = capture.run(trigger, on_sample: ->(_) {})
      expect(result).not_to have_key('live')
      expect(result['holders'].size).to eq(5)
    end

    it 'publishes while running, rejects broken packets and keeps the final result' do
      ack = File.join(dir, 'received')
      data = report.merge('live' => { 'interval_ms' => 250, 'sent' => 3, 'skipped' => 0, 'dropped' => 0 })
      helper(<<~RUBY)
        require 'socket'
        socket = Socket.for_fd(Integer(ENV.fetch('RTNL_HOLD_FD')))
        abort unless ENV.fetch('RTNL_HOLD_INTERVAL_MS') == '250'
        warn 'Collecting RTNL holds for 1 s'
        socket.send('x' * 2049, 0)
        socket.send('{', 0)
        socket.send(#{JSON.generate(sample).inspect}, 0)
        sleep 0.01 until File.exist?(#{ack.inspect})
        puts #{JSON.generate(data).inspect}
      RUBY
      clock = 0
      allow(capture).to receive(:now) { clock }
      samples = []
      publish = lambda do |record|
        samples << record
        File.write(ack, 'ok')
        false
      end
      result = Timeout.timeout(5) { capture.run(trigger, on_sample: publish) { clock = 260_000_000 } }
      expect(samples).to eq([sample.except('version').merge('received_ns' => clock)])
      expect(result['holders'].size).to eq(5)
      expect(result['live']).to include(status: 'reported', received: 3, rejected: 2, log_drops: 1)
    end

    it 'ignores stale, inconsistent and repeated observations without losing later ticks' do
      socket, sender = Socket.pair(:UNIX, :DGRAM)
      live = { received: 0, rejected: 0, log_drops: 0, tick: 0, spawned_ns: 0 }
      seen = []
      allow(capture).to receive(:now).and_return(510_000_000)
      second = sample.merge('tick' => 2, 'scheduled_ns' => 500_000_001, 'sampled_ns' => 500_000_001,
                            'observation' => 'unobserved', 'active' => nil)
      [sample.merge('version' => 2), sample.merge('active' => sample['active'].merge('age_ns' => 1)),
       sample.merge('observation' => 'unobserved'), sample.merge('tick' => 3), sample, sample, second].each do |msg|
        sender.send(JSON.generate(msg), 0)
        capture.send(:read_sample, socket, live, ->(record) { seen << record })
      end
      allow(capture).to receive(:now).and_return(2_000_000_000)
      sender.send(JSON.generate(second.merge('tick' => 3, 'scheduled_ns' => 750_000_001, 'sampled_ns' => 750_000_001)), 0)
      capture.send(:read_sample, socket, live, ->(record) { seen << record })
      expect(seen.map { |r| r['observation'] }).to eq(%w[open unobserved])
      expect(live).to include(received: 8, rejected: 6, log_drops: 0)
    ensure
      socket&.close
      sender&.close
    end

    it 'checks paired releases and rejects replay, backwards counters, overlapping holds and future times' do
      errors = (described_class::UNMATCHED_REASONS + ['overwritten']).to_h { |key| [key, 0] }
      item = sample['active'].except('pid', 'tid', 'age_ns').merge('ended_ns' => 100_000_000)
      pairs = { 'count' => 1, 'min_ns' => 50_000_000, 'errors' => errors, 'holds' => [item] }
      live = {}
      parse = ->(data) { capture.send(:paired_holds, sample.merge('paired' => data), live, nil) }
      expect(parse.call(pairs)).to eq(pairs)
      expect { parse.call(pairs) }.to raise_error('invalid paired evidence')
      [item, item.merge('acquisition_id' => 4), item.merge('acquisition_id' => 4, 'started_ns' => 120_000_000, 'ended_ns' => 260_000_000)].each do |bad|
        expect { parse.call(pairs.merge('count' => 2, 'holds' => [bad])) }.to raise_error('inconsistent release')
      end
      expect(parse.call(pairs.merge('count' => 3, 'holds' => [], 'errors' => errors.merge('overwritten' => 2)))['count']).to eq(3)
      expect { parse.call(pairs.merge('count' => 3, 'holds' => [])) }.to raise_error('invalid paired evidence')
    end

    it 'extends twice on the same socket, validates the actual deadline and keeps the original cooldown' do
      data = report.merge('end_ns' => 3_000_000_001, 'live' => { 'interval_ms' => 250, 'sent' => 2, 'skipped' => 9, 'dropped' => 0 })
      helper(<<~RUBY)
        require 'socket'
        require 'json'
        socket = Socket.for_fd(Integer(ENV.fetch('RTNL_HOLD_FD')))
        abort unless ENV.fetch('RTNL_HOLD_PERIODS') == '3'
        warn 'Collecting RTNL holds for 1 s'
        msg = JSON.parse(#{JSON.generate(sample).inspect})
        [1, 2].each do |period|
          msg['deadline_ns'] = period * 1_000_000_000 + 1
          socket.send(JSON.generate(msg), 0)
          abort unless socket.recv(8).unpack1('Q>') == msg['deadline_ns']
          msg['tick'] += 4
          %w[scheduled_ns sampled_ns].each { |k| msg[k] += 1_000_000_000 }
          msg['active']['age_ns'] += 1_000_000_000
        end
        puts #{JSON.generate(data).inspect}
      RUBY
      clock = 0
      allow(capture).to receive(:now) { clock }
      seen = []
      publish = lambda do |record|
        clock += 1_000_000_000
        seen << record['tick']
      end
      result = Timeout.timeout(5) do
        capture.run(trigger, on_sample: publish, extend_if: ->(_, _) { true }) { clock = 260_000_000 }
      end
      expect(seen).to eq([1, 5])
      expect(result).to include('extensions' => 2, 'live' => include(status: 'reported', received: 2))
      expect { capture.send(:summarize, data, 2) }.to raise_error('bad capture duration')
      expect { capture.send(:summarize, data.merge('end_ns' => 2_500_000_001), 3) }.to raise_error('bad capture duration')
      expect(JSON.parse(File.read(lock))['started_ns']).to eq(0)
    end

    it 'still accepts an older helper and a failed optional socket' do
      helper("puts #{JSON.generate(report).inspect}")
      expect(capture.run(trigger, on_sample: ->(_) {})['live']).to include(status: 'unsupported')
      File.truncate(lock, 0)
      allow(Socket).to receive(:pair).and_raise(Errno::EMFILE)
      expect(capture.run(trigger, on_sample: ->(_) {})['live']).to include(status: 'unavailable')
    end

    it 'does not let optional metadata invalidate the final report' do
      helper("puts #{JSON.generate(report.merge('live' => [])).inspect}")
      result = capture.run(trigger, on_sample: ->(_) {})
      expect(result['live']).to include(status: 'invalid')
      expect(result['holders'].size).to eq(5)
    end
  end

  it 'retains optional diagnostic evidence without changing classification' do
    data = timed
    result = collect_report(data)
    expect(result).to include('result' => 'observed', 'recursion_misses' => data['recursion_misses'],
                              'error_offsets_ns' => data['error_offsets_ns'], 'host' => data['completed'].last)
    expect(result['holders']).to match_array(data['completed'][0...-1])
  end

  it 'rejects malformed probe and pairing evidence' do
    data = timed
    data['recursion_misses']['locked'] = -1
    expect { capture.send(:summarize, data) }.to raise_error('bad recursion counters')
    data = timed
    data['error_offsets_ns']['missing_start'] = [-6, 12]
    expect { capture.send(:summarize, data) }.to raise_error('bad error offsets')
    expect { capture.send(:summarize, timed.merge('error_offsets_ns' => {})) }.to raise_error('bad error offsets')
  end

  it 'rejects inconsistent slice counts, times, intervals and bucket assignments' do
    [[2, 45, -2, 48], [1, 44, -2, 48], [1, 45, nil, 48], [1, 45, -2, 500_000_000]].each do |slice|
      data = timed
      data['completed'].first['slices'][0] = slice
      expect { capture.send(:summarize, data) }.to raise_error('bad hold slices')
    end
    data = timed
    data['completed'].first['max_offsets_ns'] = [-2, 50]
    expect { capture.send(:summarize, data) }.to raise_error('bad longest hold interval')
  end

  it 'drains both pipes and treats legacy unmatched releases as incomplete' do
    helper("abort unless ARGV == ['1']\nwarn('e' * 100_000)\nputs #{JSON.generate(report).inspect}")
    result = capture.run(trigger) { nil }
    expect(result).to include('result' => 'incomplete', 'omitted' => 0, 'unmatched' => 1,
                              'active' => report['active'], 'host' => report['completed'].last)
    expect(result['holders'].map { |row| row['id'] }).to eq(%w[5 4 3 2 1])
  end

  it 'reports completed holds despite missing starts' do
    result = collect_report(queued.merge('active' => nil))
    expect(result).to include('result' => 'observed', 'unmatched' => 55, 'unmatched_reasons' => queued['unmatched_reasons'])
    expect(result['holders'].size).to eq(5)
  end

  it 'counts an open hold as evidence even without completed holds' do
    expect(collect_report(queued.merge('completed' => []))['result']).to eq('observed')
  end

  it 'reports only missing starts as incomplete' do
    expect(collect_report(queued.merge('completed' => [], 'active' => nil))['result']).to eq('incomplete')
  end

  it 'rejects a completed row with no holds' do
    row = { 'kind' => 'host', 'count' => 0, 'zero_count' => 0, 'max_ns' => 0, 'total_ns' => 0, 'min_total_ns' => 0 }
    data = queued.merge('completed' => [row], 'active' => nil)
    expect { collect_report(data) }.to raise_error('bad hold count')
  end

  it 'counts a hold even if its duration rounded to zero' do
    row = { 'kind' => 'host', 'count' => 1, 'zero_count' => 1, 'max_ns' => 0, 'total_ns' => 0, 'min_total_ns' => 0 }
    expect(collect_report(queued.merge('completed' => [row], 'active' => nil))['result']).to eq('observed')
  end

  it 'reports a quiet window as empty' do
    data = queued.merge('unmatched' => 0, 'completed' => [], 'active' => nil)
    data['unmatched_reasons']['missing_start'] = 0
    expect(collect_report(data)['result']).to eq('empty')
  end

  it 'keeps overwritten holds incomplete even alongside useful observations' do
    expect(collect_report(queued.merge('overwritten' => 1))['result']).to eq('incomplete')
  end

  %w[owner_mismatch invalid_timestamp invalid_slot].each do |reason|
    it "keeps #{reason} incomplete alongside missing starts" do
      data = queued.merge('unmatched' => 56)
      data['unmatched_reasons'][reason] = 1
      expect(collect_report(data)['result']).to eq('incomplete')
    end
  end

  it 'rejects a breakdown that disagrees with the total' do
    expect { collect_report(queued.merge('unmatched' => 54)) }.to raise_error('bad unmatched reasons')
  end

  it 'rejects missing counters even when the remaining counts add up' do
    data = queued
    data['unmatched_reasons'].delete('owner_mismatch')
    expect { collect_report(data) }.to raise_error('bad unmatched reasons')
  end

  it 'rejects negative counts even when the sum agrees' do
    data = queued.merge('unmatched' => 54)
    data['unmatched_reasons']['owner_mismatch'] = -1
    expect { collect_report(data) }.to raise_error('bad unmatched reasons')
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

  it 'times out startup when the child never attaches' do
    helper('sleep 30')
    allow(capture).to receive(:now).and_return(100, 100, 31_000_000_100)
    expect { capture.run(trigger) }.to raise_error('capture startup timeout')
  end

  it 'times out a missing report after attachment' do
    helper("warn 'Collecting RTNL holds for 1 s'\nsleep 30")
    clock = 0
    allow(capture).to receive(:now) { clock }
    expect { capture.run(trigger) { clock += 32_000_000_000 } }.to raise_error('capture report timeout')
  end

  it 'reports the timeout before waiting for a stuck collector to exit' do
    helper("warn 'Collecting RTNL holds for 1 s'\nsleep 30")
    clock = 0
    allow(capture).to receive(:now) { clock }
    errors = Queue.new
    terminating = Queue.new
    release = Queue.new
    allow(capture).to receive(:terminate).and_wrap_original do |terminate, pid|
      terminating << pid
      release.pop
      terminate.call(pid)
    end
    worker = Thread.new do
      capture.run(trigger, on_error: ->(e) { errors << e.message }) { clock += 32_000_000_000 }
    end
    pid = Timeout.timeout(3) { terminating.pop }
    expect(errors.pop(true)).to eq('capture report timeout')
    expect(described_class.new(settings, lock_path: lock).run(trigger)).to eq(result: 'busy')
    release << true
    expect(worker.join(2).value).to be_nil
    expect { Process.wait(pid, Process::WNOHANG) }.to raise_error(Errno::ECHILD)
  ensure
    release << true
    worker&.join(2)
  end

  it 'accepts a buffered report after the worker wakes past its deadline' do
    ready = File.join(dir, 'written')
    helper(<<~RUBY)
      warn 'Collecting RTNL holds for 1 s'
      puts #{JSON.generate(report).inspect}
      STDOUT.flush
      File.write(#{ready.inspect}, 'done')
    RUBY
    clock = 0
    allow(capture).to receive(:now) { clock }
    result = capture.run(trigger) do
      Timeout.timeout(3) { sleep(0.01) until File.exist?(ready) }
      clock += 40_000_000_000
    end
    expect(result['holders'].size).to eq(5)
  end

  it 'publishes a large snapshot while the lock is held and reaps a stuck child' do
    child = File.join(dir, 'child')
    data = timed
    data['roots'] = 1024
    row = data['completed'].first
    data['completed'] = Array.new(1024) { |i| row.merge('id' => i.to_s, 'cgroup_id' => i) }
    helper(<<~RUBY)
      File.write(#{child.inspect}, Process.pid)
      warn 'Collecting RTNL holds for 1 s'
      puts #{JSON.generate(data).inspect}
      STDOUT.flush
      sleep 30
    RUBY
    clock = 0
    allow(capture).to receive(:now) { clock }
    published = []
    receive_report = lambda do |snapshot|
      expect(described_class.new(settings, lock_path: lock).run(trigger)).to eq(result: 'busy')
      expect(Process.wait(Integer(File.read(child)), Process::WNOHANG)).to be_nil
      published << snapshot['holders'].size
      clock += 31_000_000_000
    end
    expect { capture.run(trigger, on_result: receive_report) }.to raise_error('capture cleanup timeout')
    expect(published).to eq([1024])
    expect { Process.wait(Integer(File.read(child)), Process::WNOHANG) }.to raise_error(Errno::ECHILD)
  end

  it 'never publishes a missing or unterminated report' do
    helper("print #{JSON.generate(report).inspect}")
    expect { capture.run(trigger, on_result: ->(_) { raise 'published' }) }.to raise_error('missing or incomplete capture report')
    File.truncate(lock, 0)
    helper('exit 1')
    expect { capture.run(trigger, on_result: ->(_) { raise 'published' }) }.to raise_error(/capture failed/)
  end

  it 'retains a complete report when cleanup exits unsuccessfully' do
    helper("warn 'Collecting RTNL holds for 1 s'\nputs #{JSON.generate(report).inspect}\nexit 1")
    published = []
    expect { capture.run(trigger, on_result: ->(snapshot) { published << snapshot }) }.to raise_error(/capture failed/)
    expect(published.size).to eq(1)
    expect(published.first['holders'].size).to eq(5)
  end
end
