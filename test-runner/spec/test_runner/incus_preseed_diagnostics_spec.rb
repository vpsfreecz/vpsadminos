# frozen_string_literal: true

require 'rspec'
require 'json'
require 'open3'
require 'shellwords'
require 'tmpdir'
require_relative '../../../osvm/lib/osvm/exceptions'
require_relative '../../../osvm/lib/osvm/machine'
require_relative '../../../osvm/lib/osvm/vpsadminos_machine'

# Render the owning fixture, then execute its real setup/rescue/ensure with no VM.
RSpec.describe 'Incus preseed failure diagnostics' do # rubocop:disable RSpec/DescribeClass
  def fixture_script
    expression = <<~NIX
      ((import #{File.expand_path('../../..', __dir__)}/tests/suite/incus/base.nix {
        distribution = "fixture";
        tests = [{ version = "fixture"; mapBase = 1000000; setup = ""; }];
      }) { pkgs = #{ENV.fetch('TEST_RUNNER_NIXPKGS_PATH')}; configuration = null; })
        .config.testScripts.fixture.script
    NIX
    output, error, status = Open3.capture3('nix-instantiate', '--eval', '--strict', '--json', '--expr', expression)
    raise error unless status.success?

    JSON.parse(output)
  end

  let(:harness) do
    script = fixture_script
    Class.new do
      attr_accessor :machine

      def get_container_id(*)
        'incus-fixture'
      end
    end.new.tap do |instance|
      instance.machine = machine
      instance.define_singleton_method(:run_fixture) { instance_eval(script, 'incus/base.nix') }
    end
  end

  let(:machine) { instance_double(OsVm::VpsadminosMachine) }
  let(:commands) { [] }
  let(:primary_error) { OsVm::TimeoutError.new('preseed deadline').tap { |e| e.set_backtrace(['preseed:original']) } }
  let(:settings) { { preseed_error: primary_error, capture_error: nil, capture_status: 0 } }

  before do
    allow(machine).to receive_messages(
      running?: true, all_succeed: nil, wait_for_osctl_pool: nil,
      wait_until_online: nil, wait_until_container_online: nil, wait_until_succeeds: nil
    )
    allow(machine).to receive(:succeeds) do |command, **options|
      commands << [:succeeds, command, options]
      raise settings[:preseed_error] if command.include?('incus\\ admin\\ init') && settings[:preseed_error]

      if command.include?('incus image list')
        [0, '[{"type":"container","aliases":[{"name":"debian/13"}]}]']
      elsif command.end_with?('incus info i1')
        [0, "Status: RUNNING\nType: container\n"]
      else
        [0, '']
      end
    end
    allow(machine).to receive(:execute) do |command, **options|
      commands << [:execute, command, options]
      if options[:timeout] == 45
        raise settings[:capture_error] if settings[:capture_error]

        [settings[:capture_status], '']
      else
        [0, '0']
      end
    end
    allow(harness).to receive(:puts)
  end

  def captures
    commands.select { |kind, _, options| kind == :execute && options[:timeout] == 45 }
  end

  def diagnostic_script
    harness.run_fixture
  rescue OsVm::TimeoutError
    Shellwords.split(captures.fetch(0)[1]).last
  end

  context 'when preseed succeeds' do
    before { settings[:preseed_error] = nil }

    it 'keeps the original payload, 300-second timeout, later assertion and cleanup without capture' do
      harness.run_fixture
      preseed = commands.find { |_, command, _| command.include?('incus\\ admin\\ init') }

      expect(preseed[2]).to eq(timeout: 300)
      expect(Shellwords.split(preseed[1]).last).to eq(<<~SH)
        cat <<'EOF' | incus admin init --preseed
        storage_pools:
        - name: default
          driver: dir
        profiles:
        - name: default
          devices:
            root:
              path: /
              pool: default
              type: disk
        EOF
      SH
      expect(captures).to be_empty
      expect(commands.map { |_, command, _| command }).to include('osctl ct exec incus-fixture incus exec i1 -- true')
      expect(commands.last(3).map { |_, command, _| command }).to eq([
                                                                       'osctl ct del -f --prune incus-fixture', 'osctl user del incus-fixture', 'osctl repository images prune'
                                                                     ])
    end
  end

  it 'captures exactly once before cleanup and rethrows the identical error and backtrace' do
    expect { harness.run_fixture }.to(raise_error { |e| expect(e).to equal(primary_error) })

    expect(primary_error.backtrace).to eq(['preseed:original'])
    expect(captures.length).to eq(1)
    expect(commands.index(captures.first)).to be < commands.index { |_, command, _| command.start_with?('osctl ct del ') }
    expect(harness).to have_received(:puts).with(/diagnostics elapsed=/)
  end

  [OsVm::CommandFailed, OsVm::TimeoutError].each do |error_class|
    context "when capture raises #{error_class}" do
      before { settings[:capture_error] = error_class.new('capture failed') }

      it 'preserves the original error/backtrace and cleanup' do
        expect { harness.run_fixture }.to(raise_error { |e| expect(e).to equal(primary_error) })
        expect(primary_error.backtrace).to eq(['preseed:original'])
        expect(captures.length).to eq(1)
        expect(commands.last[1]).to eq('osctl repository images prune')
      end
    end
  end

  context 'when capture returns nonzero' do
    before { settings[:capture_status] = 124 }

    it 'reports the capture status without replacing the preseed failure or cleanup' do
      expect { harness.run_fixture }.to(raise_error { |e| expect(e).to equal(primary_error) })
      expect(harness).to have_received(:puts).with('Incus preseed diagnostics command status=124')
      expect(commands.last[1]).to eq('osctl repository images prune')
    end
  end

  [OsVm::UnrecoverableTimeoutError, OsVm::MachineShellClosed].each do |error_class|
    context "when the original shell failure is #{error_class}" do
      before { settings[:preseed_error] = error_class.new('closed stream') }

      it 'skips capture and propagates the original without opening another shell' do
        expect { harness.run_fixture }.to(raise_error { |e| expect(e).to equal(settings[:preseed_error]) })
        expect(captures).to be_empty
        expect(harness).to have_received(:puts).with(/diagnostics skipped/)
      end
    end
  end

  it 'skips a stopped machine without restarting it or changing existing cleanup semantics' do
    allow(machine).to receive(:running?).and_return(false)

    expect { harness.run_fixture }.to(raise_error { |e| expect(e).to equal(primary_error) })
    expect(captures).to be_empty
    expect(commands.none? { |_, command, _| command.start_with?('osctl ct del ') }).to be(true)
  end

  def run_diagnostics(script, journal_bytes: 0, pid: '123', api_status: 0)
    Dir.mktmpdir('incus-diagnostic-spec') do |dir|
      %w[incus systemctl journalctl ps].each do |name|
        path = File.join(dir, name)
        File.write(path, <<~SH)
          #!/bin/sh
          printf '%s %s\n' '#{name}' "$*" >> "$CALLS"
          case '#{name}: '"$*" in
            'systemctl: show -p MainPID --value incus.service') printf '%s\n' "$PID_VALUE" ;;
            'journalctl: '*) head -c "$JOURNAL_BYTES" /dev/zero | tr '\\000' x ;;
            'incus: query /1.0') echo discarded-api-body; echo bounded-api-error >&2; exit "$API_STATUS" ;;
            *) printf 'fixture output\n' ;;
          esac
        SH
        File.chmod(0o755, path)
      end
      calls = File.join(dir, 'calls')
      output, error, status = Open3.capture3(
        { 'PATH' => "#{dir}:#{ENV.fetch('PATH')}", 'CALLS' => calls, 'PID_VALUE' => pid,
          'JOURNAL_BYTES' => journal_bytes.to_s, 'API_STATUS' => api_status.to_s },
        'sh', '-c', script
      )
      expect(status.success?).to be(true), error
      [output, File.read(calls)]
    end
  end

  it 'bounds the actual fixed capture, limits unit/process fields and discards the API body' do
    script = diagnostic_script
    output, calls = run_diagnostics(script, api_status: 7)

    expect(script.scan(/timeout -k 1 (\d+)/).flatten.map(&:to_i)).to eq([3, 3, 4, 8, 3, 3, 5])
    expect(calls.lines.grep(/incus query/).length).to eq(1)
    expect(calls).to include('journalctl --no-pager -n 80 -u incus.service -u incus.socket -o short-precise')
    expect(calls).to include('ps -p 123 -o pid=,ppid=,stat=,wchan=,comm=')
    expect(script).not_to match(%r{Environment|ExecStart|restart|kill\s|/proc/|mktemp})
    expect(output).to include('status=7', 'bounded-api-error')
    expect(output).not_to include('discarded-api-body')
    expect(output.bytesize).to be < 65_536
  end

  it 'drains clipped output so the later API is attempted while staying under the total cap' do
    output, calls = run_diagnostics(diagnostic_script, journal_bytes: 70_000)

    expect(output.bytesize).to be < 65_536
    expect(output).to include('Incus diagnostics clipped:', 'later output unavailable')
    expect(calls.lines.grep(/incus query/).length).to eq(1)
  end

  it 'does not turn a nonnumeric MainPID into a process query' do
    output, calls = run_diagnostics(diagnostic_script, pid: '123; unexpected')

    expect(output).to include('process state unavailable: no positive numeric MainPID')
    expect(calls.lines.grep(/^ps /)).to be_empty
  end
end
