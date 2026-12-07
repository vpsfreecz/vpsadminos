require 'spec_helper'

$:.unshift(File.join(REPO_ROOT, 'osctld', 'lib'))

module OsCtld
  Container = Class.new

  # Registration is outside these validation-only calls; no daemon is started.
  class Command
    def self.register(_name, _klass); end
  end

  module Utils; end
  module DB; end

  module Commands
    module User; end
  end
end

require 'osctld/exceptions'
require 'osctld/utils/switch_user'
require 'osctld/container/dataset_builder'
require 'osctld/container/builder'
require 'osctld/commands/user/create'

RSpec.describe TestRunner::TestEvaluator do
  let(:machine) { instance_spy(OsVm::VpsadminosMachine, running?: true, can_execute?: true) }
  let(:context) do
    guest = machine
    Object.new.tap do |object|
      object.define_singleton_method(:machine) { guest }
      source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb'))
      object.instance_eval(source.gsub('@CGROUP_VERSION@', '2'))
      object.instance_variable_set(:@runtime_ct, 'owned-container')
      object.instance_variable_set(:@runtime_create_attempted, true)
      object.instance_variable_set(:@runtime_sequence, 0)
      object.instance_variable_set(:@runtime_host_possible, '0-255')
    end
  end

  # Compact R3 receipts from frozen 5109271, rv-9ffb, 2026-12-06. Only the
  # controller settings are projected here, with identity/attach normalized;
  # usage/counters have separate scoped tests. Observed unlimited swap=0 is
  # deliberately retained as the defect. Physical exec rows and virtual CPU-list
  # views below are synthetic controls, not additional R3/V5 live observations.
  # V1 modes below are source-derived;
  # the separate setup fixture projects the later native V4 receipt.
  def controller_fixture(name = :setup, id: 'owned-container', v2: true, task_quota: nil)
    memory, swap, quota, cpus, payload_memory, payload_swap, total_kib, online = {
      setup: %w[2147483648 0 max 2-3 max max 2097152 4],
      constrained: %w[1073741824 0 200000 2-3 1073741824 0 1048576 2],
      small: %w[536870912 0 200000 2-3 536870912 0 524288 2],
      cpuset: %w[1073741824 0 max 2-3 1073741824 0 1048576 4],
      quota150: %w[1073741824 0 150000 0-3 1073741824 0 1048576 2],
      unlimited: %w[max 0 max 0-3 max 0 16317404 4],
      heavy: %w[8589934592 0 max 2-3 8589934592 0 8388608 4]
    }.fetch(name)
    all = 'cpuset cpu memory hugetlb pids rdma misc'
    base = "/osctl/pool.tank/group.default/user.#{id}/ct.#{id}"
    root = "#{base}/user-owned/lxc.payload.#{id}"
    settings = { 'cgroup.controllers' => all, 'cgroup.subtree_control' => all, 'cpu.max' => 'max 100000',
                 'cpuset.cpus' => '', 'cpuset.cpus.effective' => '0-3', 'memory.max' => 'max', 'memory.swap.max' => 'max' }
    parts = root.split('/').reject(&:empty?)
    host = (1..parts.length).to_h { |i| ["/#{parts.first(i).join('/')}", settings.dup] }
    host['/'] = { 'cgroup.controllers' => all, 'cgroup.subtree_control' => all, 'cpuset.cpus.effective' => '0-3' }
    host.fetch(base).merge!('memory.max' => memory, 'memory.swap.max' => swap, 'cpu.max' => "#{quota} 100000",
                            'cpuset.cpus' => cpus, 'cpuset.cpus.effective' => cpus)
    host.fetch("#{base}/user-owned")['cpuset.cpus.effective'] = cpus
    host.fetch(root).merge!('memory.max' => payload_memory, 'memory.swap.max' => payload_swap, 'cpu.max' => "#{quota} 100000",
                            'cpuset.cpus' => cpus, 'cpuset.cpus.effective' => cpus, 'cgroup.subtree_control' => 'memory pids')
    guest = { '/' => host.fetch(root).dup, '/osctl.attach.receipt' => {
      'cgroup.controllers' => 'memory pids', 'cgroup.subtree_control' => '', 'memory.max' => 'max', 'memory.swap.max' => 'max'
    } }
    if task_quota
      # A valid CPU delegation variant of the captured memory-only leaf.
      host.fetch(root)['cgroup.subtree_control'] = 'cpu memory pids'
      guest.fetch('/')['cgroup.subtree_control'] = 'cpu memory pids'
      guest.fetch('/osctl.attach.receipt').merge!('cgroup.controllers' => 'cpu memory pids', 'cpu.max' => "#{task_quota} 100000")
    end
    row = { 'base' => base, 'root' => root, 'init' => "#{root}/init.scope", 'task' => '/osctl.attach.receipt',
            'physical_task' => "#{root}/osctl.attach.receipt", 'private_root' => '/run/osctl/cgroup', 'guest_mount' => '/sys/fs/cgroup', 'guest_mount_root' => '/', 'host' => host, 'guest' => guest }
    # The old capture did not read this physical descendant.
    host[row.fetch('physical_task')] = Marshal.load(Marshal.dump(guest.fetch('/osctl.attach.receipt')))
    if quota != 'max'
      guest.each_value do |values|
        %w[cpuset.cpus cpuset.cpus.effective].each { |key| values[key] = '0-1' if values.has_key?(key) }
      end
    end
    controllers = { 'unified' => row }
    unless v2
      # Source-backed v1 units/sentinels and separate mounts; this is a fixture,
      # not a claim that v2's live evidence qualifies v1.
      controllers = %w[cpu,cpuacct cpuset memory].to_h do |controller|
        copy = Marshal.load(Marshal.dump(row))
        %w[host guest].each do |scope|
          copy.fetch(scope).transform_values! do |values|
            cap = values.fetch('memory.max', 'max')
            cap = '9223372036854771712' if cap == 'max'
            q, period = values.fetch('cpu.max', 'max 100000').split
            case controller
            when 'memory' then { 'memory.limit_in_bytes' => cap, 'memory.memsw.limit_in_bytes' => cap }
            when 'cpu,cpuacct' then { 'cpu.cfs_quota_us' => q == 'max' ? '-1' : q, 'cpu.cfs_period_us' => period }
            else { 'cpuset.cpus' => scope == 'guest' && quota != 'max' ? '0-1' : values.fetch('cpuset.cpus.effective', cpus) }
            end
          end
        end
        copy['private_root'] += "/#{controller}"
        copy['guest_mount'] += "/#{controller}"
        [controller, copy]
      end
    end
    { 'identity' => { 'id' => id, 'pool' => 'tank', 'user' => id, 'group' => '/default', 'init_pid' => 3026,
                      'group_path' => "#{base.delete_prefix('/')}/user-owned" },
      'host_possible' => '0-255', 'controllers' => controllers, 'namespace' => 'cgroup:[4026532448]', 'host_memory' => '16709021696',
      'views' => { 'namespace' => 'cgroup:[4026532448]', 'MemTotal' => (Integer(total_kib) * 1024).to_s,
                   'pages' => (Integer(total_kib) / 4).to_s, 'page_size' => '4096', 'cpus' => online } }
  end

  def v1_setup_fixture
    # V4 rv-5701, 2026-12-06, source 4489eaaf: identity/attach normalized,
    # controller settings retained; usage/counters have separate scoped tests.
    snapshot = controller_fixture(:setup, v2: false)
    snapshot.fetch('identity')['init_pid'] = 2901
    snapshot['namespace'] = 'cgroup:[4026532565]'
    snapshot.fetch('views')['namespace'] = snapshot.fetch('namespace')
    snapshot['host_memory'] = '16709013504'
    %w[cpu,cpuacct cpuset].each do |controller|
      row = snapshot.fetch('controllers').fetch(controller)
      row['init'] = row.fetch('root')
    end
    row = snapshot.fetch('controllers').fetch('cpuset')
    row.fetch('host').each do |path, values|
      values['cpuset.cpus'] = path == row.fetch('root') || path.start_with?("#{row.fetch('root')}/") ? '2-3' : '0-3'
    end
    snapshot
  end

  def controller_stream(snapshot, scope)
    lines = snapshot.fetch('controllers').flat_map do |controller, row|
      row.fetch(scope).flat_map do |path, values|
        [['path', scope, controller, path].join("\t")] + values.map do |field, value|
          ['value', scope, controller, path, field, value].join("\t")
        end
      end
    end
    "#{lines.join("\n")}\n"
  end

  before do
    allow(machine).to receive(:execute) { |command, **| [0, controller_reply(command, machine.instance_variable_get(:@controller_reply_snapshot) || controller_fixture)] }
  end

  def controller_reply(command, snapshot)
    machine.instance_variable_set(:@controller_reply_snapshot, snapshot)
    argv = Shellwords.split(command)
    rows = snapshot.fetch('controllers')
    v2 = rows.has_key?('unified')
    case argv.first
    when 'realpath' then argv.last
    when 'findmnt' then "#{v2 ? 'cgroup2' : 'cgroup'} / #{argv[3]}"
    when 'readlink' then argv.last.end_with?('/pid') ? 'pid:[4026532440]' : snapshot.fetch('namespace')
    when 'cat'
      if argv.last.end_with?('/cgroup')
        rows.map.with_index { |(controller, row), i| "#{v2 ? 0 : i + 1}:#{v2 ? '' : controller}:#{row.fetch('init')}\n" }.join
      elsif argv.last.end_with?('/stat')
        "3026 (init) S #{((['0'] * 18) + ['123']).join(' ')}"
      else
        rows.map do |controller, row|
          "157 147 0:36 #{row.fetch('root')} #{row.fetch('guest_mount')} rw - #{v2 ? 'cgroup2' : 'cgroup'} none rw,#{controller}\n"
        end.join
      end
    when 'awk' then snapshot.fetch('host_memory')
    when '/bin/sh'
      _stdout, stderr, status = Open3.capture3('/bin/sh', '-n', stdin_data: argv.last)
      raise "invalid host capture shell: #{stderr}" unless status.success?

      controller_stream(snapshot, 'host')
    when 'timeout'
      return '' unless argv.last.include?('capture_host_pid')

      _stdout, stderr, status = Open3.capture3('bash', '-n', stdin_data: argv.last)
      raise "invalid local capture shell: #{stderr}" unless status.success?

      mounts = rows.map { |controller, row| ['mount', '/', row.fetch('guest_mount'), v2 ? 'cgroup2' : 'cgroup', "rw,#{controller}"].join("\t") }
      members = rows.flat_map { |controller, row| [['member', controller, row.fetch('task')].join("\t"), ['physical_member', controller, row.fetch('physical_task')].join("\t")] }
      lines = mounts + members + snapshot.fetch('views').map { |key, value| "#{key}\t#{value}" }
      token = argv.last[%r{/tmp/([a-z0-9_-]+)\.XXXXXX}, 1]
      proof = { 'capture_guest_pid' => '3222', 'capture_pid_namespace' => 'pid:[4026532440]',
                'capture_ready' => token, 'capture_host_pid' => '4001', 'capture_startticks' => '123',
                'capture_mapping_status' => '0', 'capture_mapping_stdout' => ["4001 3222\n"].pack('m0'),
                'capture_mapping_stderr' => '', 'capture_mapping_outcome' => 'matched',
                'capture_guest_exit' => "3222\t0", 'capture_status' => '0', 'capture_reaped' => '1', 'capture_stderr' => '' }
      "#{lines.join("\n")}\n#{controller_stream(snapshot, 'host')}#{controller_stream(snapshot, 'guest')}#{proof.map { |key, value| "#{key}\t#{value}\n" }.join}"
    else ''
    end
  end

  # Native producer: only /proc paths/enumeration are redirected. NSpid parsing,
  # pool:ID scope, non-TTY listing, columns and rendering all run unchanged.
  def native_mapping_source
    <<~'RUBY'
      require 'libosctl'
      require 'osctl/cli/command'
      module OsCtl::Cli::Ps; end
      require 'osctl/cli/ps/columns'
      require 'osctl/cli/ps/filter'
      require 'osctl/cli/ps/main'
      require 'fileutils'

      root, pid_file, id, fault, wrong_pid, selector = ARGV
      target = Integer(File.read(pid_file))
      entries = [
        [810001, [810001], 'tank', id],
        [target, [target, target], 'tank', id],
        [810002, [810002, target], 'other-pool', id],
        [810003, [810003, target], 'tank', 'other-container'],
        [810004, [810004, target], 'tank', id]
      ]
      entries.reject! { |pid,| pid == target } if fault == 'absent'
      entries << [810005, [810005, target], 'tank', id] if fault == 'duplicate'
      entries[1] = [Integer(wrong_pid), [Integer(wrong_pid), target], 'tank', id] if fault == 'wrong_pid'
      entries[1][1] << 999 if fault == 'nested_namespace'
      entries.each do |pid, nspid, pool, ctid|
        path = File.join(root, pid.to_s)
        FileUtils.mkdir_p(path)
        File.write(File.join(path, 'cgroup'), "0::/osctl/pool.#{pool}/group.default/ct.#{ctid}/user-owned/payload/task\n")
        next if pid == 810004 # Vanished between enumeration/cgroup and status.

        fields = %w[S 10 20 0 0 0 0 0 0 0 0 200 100 0 0 0 5 3 0 50 4096 2]
        File.write(File.join(path, 'stat'), "#{pid} (held shell) #{fields.join(' ')}\n")
        File.write(File.join(path, 'status'), "Name:\theld-shell\nUid:\t0\t0\t0\t0\nGid:\t0\t0\t0\t0\nNSpid:\t#{nspid.join("\t")}\n")
        File.write(File.join(path, 'cmdline'), "bash\0capture\0")
      end
      translate = lambda do |path|
        path.is_a?(String) && path.match?(%r{\A/proc/[0-9]+(?:/|\z)}) ? path.sub('/proc', root) : path
      end
      original_open = File.method(:open)
      original_read = File.method(:read)
      original_foreach = Dir.method(:foreach)
      original_exist = Dir.method(:exist?)
      File.define_singleton_method(:open) { |path, *args, **opts, &block| original_open.call(translate.call(path), *args, **opts, &block) }
      File.define_singleton_method(:read) { |path, *args, **opts| original_read.call(translate.call(path), *args, **opts) }
      Dir.define_singleton_method(:foreach) { |path, &block| original_foreach.call(path == '/proc' ? root : path, &block) }
      Dir.define_singleton_method(:exist?) { |path| original_exist.call(translate.call(path)) }
      raise 'native output must be non-TTY' if $stdout.tty?

      OsCtl::Cli::Ps::Main.new({}, { parameter: [], output: 'pid,ctpid', 'hide-header' => true }, [selector]).run
      puts if fault == 'blank_rows'
      puts 'malformed row extra' if fault == 'mapping_malformed'
      puts '0 1' if fault == 'mapping_zero'
      puts '1 0' if fault == 'mapping_zero_ct'
      if fault == 'mapping_status'
        warn 'native mapping command failed'
        exit 19
      end
    RUBY
  end

  # Real pipes/processes, native ct-ps producer above, fixture cgroup paths.
  def local_capture(fault = nil)
    with_tmpdir do |directory|
      id = "capture-spec-#{Process.pid}-#{File.basename(directory).gsub(/[^a-z0-9]/, '')}"
      context.instance_variable_set(:@runtime_ct, id)
      bin = File.join(directory, 'bin')
      FileUtils.mkdir_p(bin)
      real_cat = ENV.fetch('PATH').split(':').map { |path| File.join(path, 'cat') }.find { |path| File.executable?(path) }
      real_readlink = ENV.fetch('PATH').split(':').map { |path| File.join(path, 'readlink') }.find { |path| File.executable?(path) }
      pid_file = File.join(directory, 'guest-pid')
      cli_file = File.join(directory, 'cli-pid')
      count_file = File.join(directory, 'reads')
      native_source = File.join(directory, 'native-ps.rb')
      proc_root = File.join(directory, 'proc')
      File.write(native_source, native_mapping_source)
      FileUtils.mkdir_p(proc_root)
      membership = '0::/owned/payload/task'
      init_membership = File.read("/proc/#{Process.pid}/cgroup").strip
      init_ticks = File.read("/proc/#{Process.pid}/stat").sub(/\A.*\) /, '').split.fetch(19)
      pid_ns = File.readlink("/proc/#{Process.pid}/ns/pid")
      cgroup_ns = File.readlink("/proc/#{Process.pid}/ns/cgroup")
      shim = <<~SH
        #!/usr/bin/env bash
        set -eu
        if [ "$2" = exec ]; then
          printf '%s\\n' "$$" > #{Shellwords.escape(cli_file)}
          shift 3
          args=("$@")
          for i in "${!args[@]}"; do [ "${args[$i]}" != /bin/bash ] || args[$i]=$(command -v bash); done
          exec "${args[@]}"
        fi
        [ "$#" = 6 ] && [ "$1" = ct ] && [ "$2" = ps ] && [ "$3" = -H ] && [ "$4" = -o ] && [ "$5" = pid,ctpid ] || exit 98
        #{'sleep 2.5' if fault == :mapping_delay}
        exec ruby #{Shellwords.join([native_source, proc_root, pid_file, id, fault.to_s, Process.pid.to_s])} "$6"
      SH
      File.write(File.join(bin, 'osctl'), shim)
      File.write(File.join(bin, 'cat'), <<~SH)
        #!/usr/bin/env bash
        set -eu
        if [ "$#" = 0 ] && [ #{Shellwords.escape(fault.to_s)} = reap_delay ]; then
          #{real_cat}
          sleep 2.5
          exit 0
        fi
        [ "$#" != 0 ] || exec #{real_cat}
        if [ "$1" = /proc/#{Process.pid}/cgroup ]; then exec #{real_cat} "$@"; fi
        if [[ "$1" = /proc/*/cgroup ]]; then
          n=0; [ ! -f #{count_file}-membership ] || n=$(#{real_cat} #{count_file}-membership)
          echo "$((n+1))" > #{count_file}-membership
          if [ #{Shellwords.escape(fault.to_s)} = membership ] && [ "$n" -ge 2 ]; then echo '0::/peer'; else echo #{Shellwords.escape(membership)}; fi
          exit 0
        fi
        if [[ "$1" = /proc/*/stat ]] && [ "$1" != /proc/#{Process.pid}/stat ] && [ #{Shellwords.escape(fault.to_s)} = startticks ]; then
          n=0; [ ! -f #{count_file}-ticks ] || n=$(#{real_cat} #{count_file}-ticks)
          echo "$((n+1))" > #{count_file}-ticks
          if [ "$n" -ge 2 ]; then awk '{$22++; print}' "$1"; else #{real_cat} "$1"; fi
          exit 0
        fi
        exec #{real_cat} "$@"
      SH
      File.write(File.join(bin, 'readlink'), <<~SH)
        #!/usr/bin/env bash
        if [[ "$1" = /proc/*/ns/cgroup ]] && [ "$1" != /proc/#{Process.pid}/ns/cgroup ] && [ #{Shellwords.escape(fault.to_s)} = namespace ]; then echo 'cgroup:[1]'; else exec #{real_readlink} "$@"; fi
      SH
      real_awk = ENV.fetch('PATH').split(':').map { |path| File.join(path, 'awk') }.find { |path| File.executable?(path) }
      File.write(File.join(bin, 'awk'), <<~SH)
        #!/usr/bin/env bash
        if [ #{Shellwords.escape(fault.to_s)} = nested_namespace ] && [[ "${!#}" = /proc/*/status ]]; then
          args=("$@")
          args[$#-1]=#{Shellwords.escape(proc_root)}/$(#{real_cat} #{Shellwords.escape(pid_file)})/status
          exec #{real_awk} "${args[@]}"
        fi
        exec #{real_awk} "$@"
      SH
      real_rm = ENV.fetch('PATH').split(':').map { |path| File.join(path, 'rm') }.find { |path| File.executable?(path) }
      File.write(File.join(bin, 'rm'), <<~SH)
        #!/usr/bin/env bash
        #{'sleep 2.5' if fault == :cleanup_delay}
        exec #{real_rm} "$@"
      SH
      FileUtils.chmod(0o755, Dir[File.join(bin, '*')])
      guest = <<~SH
        printf '%s\\n' "$$" > #{Shellwords.escape(pid_file)}
        printf 'namespace\\t%s\\nmember\\tunified\\t/task\\n' #{Shellwords.escape(cgroup_ns)}
        #{'exit 7' if fault == :early_exit}
        #{"printf 'native fixture warning' >&2" if fault == :stderr}
        #{"printf 'capture_surprise\\tunknown\\n'" if fault == :unknown_record}
        #{"printf 'capture_phase\\tunknown\\tentry\\tbash_seconds_elapsed_coarse\\t0\\tunavailable\\n'" if fault == :unknown_phase}
        #{"printf 'capture_phase\\tmapping\\texit\\tbash_seconds_elapsed_coarse\\tbogus\\t0\\n'" if fault == :malformed_phase}
        #{'exec 0<&-' if fault == :eof}
        #{'sleep 2' if fault == :guest_timeout}
        #{"printf 'capture_guest_pid\\\\t999\\\\n'" if fault == :malformed}
      SH
      # This read is synchronous while the exact shell PID is still alive.
      capture = <<~SH
        #{'printf() { case "$1" in capture_phase*) return 9;; *) builtin printf "$@";; esac; }' if fault == :diagnostic_failure}
        capture() {
          kill -0 "$(#{real_cat} #{pid_file})" || return 1
          #{'echo original-controller-read-error >&2; return 7' if %i[read diagnostic_failure].include?(fault)}
          #{'kill -TERM "$$"' if fault == :signal_read}
          #{'sleep 2' if fault == :host_timeout}
          #{'sleep 2.5' if fault == :physical_read_delay}
          printf 'held\\t%s\\n' "$(#{real_cat} #{pid_file})"
        }
      SH
      output = nil
      cancellation = Interrupt.new('capture cancelled')
      allow(machine).to receive(:execute) do |command, **|
        argv = Shellwords.split(command)
        env = { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}",
                'RUBYLIB' => [File.join(REPO_ROOT, 'osctl', 'lib'), File.join(REPO_ROOT, 'libosctl', 'lib'), ENV.fetch('RUBYLIB', nil)].compact.join(':') }
        Open3.popen3(env, *argv, pgroup: true) do |input, stdout, stderr, waiter|
          input.close
          if fault == :cancel
            interrupt = Thread.new do
              sleep 0.1
              Process.kill('TERM', -waiter.pid)
            rescue Errno::ESRCH
              nil
            end
          end
          readers = [stdout, stderr].map { |io| Thread.new { io.read } }
          status = waiter.value
          interrupt&.join
          output = readers.map(&:value).join
          raise cancellation if fault == :cancel

          [status.exitstatus || (128 + status.termsig), output]
        end
      end
      # Leave enough time for the real Ruby producer to load before injecting a
      # late phase. These test deadlines do not change production 30/45/60s.
      host_seconds = if %i[mapping_delay physical_read_delay reap_delay cleanup_delay].include?(fault)
                       2
                     else
                       fault == :host_timeout ? 0.2 : 6
                     end
      begin
        result = context.runtime_capture(guest, capture, { 'unified' => { 'root' => '/owned/payload', 'private_root' => directory } },
                                         fields: [], init_pid: Process.pid, init_ticks:, init_membership:, pid_namespace: pid_ns,
                                         namespace: cgroup_ns, guest_seconds: fault == :guest_timeout ? 0.2 : 4,
                                         host_seconds:, outer_seconds: 8)
        yield(result, nil, output, cancellation)
      rescue StandardError, Interrupt => e
        yield(nil, e, output, cancellation)
      ensure
        [pid_file, cli_file].each do |file|
          next unless File.exist?(file)

          expect { Process.kill(0, Integer(File.read(file))) }.to raise_error(Errno::ESRCH)
        end
        expect(Dir.glob("/tmp/#{id}-*.??????")).to be_empty
      end
    end
  end

  describe 'same-live-exec physical capture' do
    %i[mapping_delay physical_read_delay reap_delay cleanup_delay].each do |fault|
      it "rejects a host timeout at #{fault} without confusing reaping with success" do
        local_capture(fault) do |result, error, output, _cancel|
          expect(result).to be_nil
          expect(error.message).to include('native controller capture failed (124)')
          expect(error.message).to include(output)
          expect(output).to include("capture_reaped\t1\n")
          phase = { mapping_delay: 'mapping', physical_read_delay: 'physical_read', reap_delay: 'release_reap', cleanup_delay: 'final_cleanup' }.fetch(fault)
          markers = output.lines.grep(/^capture_phase\t/).map { |line| line.chomp.split("\t") }
          expect(markers.map { |row| row[1, 2] }).to include([phase, 'entry'], %w[finish entry], %w[finish exit])
          expect(markers.map { |row| row[4].to_i }).to eq(markers.map { |row| row[4].to_i }.sort)
          expect(output).not_to include("capture_phase\t#{phase}\texit") if %i[mapping_delay physical_read_delay].include?(fault)
          if %i[reap_delay cleanup_delay].include?(fault)
            expect(output).to match(/capture_guest_exit\t\d+\t0\n/)
            expect(output).to include("capture_status\t0\n", "capture_mapping_outcome\tmatched\n")
            expect(markers.last.values_at(1, 2, 5)).to eq(%w[finish exit 0])
          end
          expect(context.instance_variable_get(:@runtime_capture_failure)).to be_nil
          expect(machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)).to be_nil
          allow(machine).to receive(:succeeds).and_return([0, 'peer ran'])
          peer = context.clone
          peer.instance_variable_set(:@runtime_ct, 'healthy-peer')
          expect(peer.runtime_exec(['true'])).to eq('peer ran')
          expect { context.runtime_limits(:setup) }.not_to raise_error
        end
      end
    end

    it 'holds the same shell through physical read then releases and reaps both processes' do
      local_capture do |result, error, output, _cancel|
        expect(error).to be_nil
        records, proof = result
        expect(records).to include("held\t")
        expect(proof.fetch('capture_status')).to eq(['0'])
        table = proof.fetch('capture_mapping_stdout').first.unpack1('m0')
        expect(table.lines.map(&:split)).to contain_exactly(['810001', '-'], [proof.fetch('capture_host_pid').first, proof.fetch('capture_guest_pid').first])
        expect(proof.fetch('capture_mapping_stderr').first.unpack1('m0')).to eq("2 processes\n")
        expect(proof.fetch('capture_mapping_status')).to eq(['0'])
        expect(proof.fetch('capture_mapping_outcome')).to eq(['matched'])
        expect(output).to include("capture_reaped\t1")
        phases = output.lines.grep(/^capture_phase\t/).map { |line| line.chomp.split("\t") }
        expected_phases = [
          %w[mapping entry], %w[mapping exit], %w[physical_read entry], %w[physical_read exit],
          %w[release_reap entry], %w[finish entry], %w[release_reap exit],
          %w[final_cleanup entry], %w[final_cleanup exit], %w[finish exit]
        ]
        expect(phases.map { |row| row[1, 2] }).to eq(expected_phases)
        expect(phases.map { |row| row[3] }.uniq).to eq(['bash_seconds_elapsed_coarse'])
        expect(phases.map { |row| row[4].to_i }).to eq(phases.map { |row| row[4].to_i }.sort)
        expect(phases.last.last).to eq('0')
        expect(records).not_to include('capture_phase')
        expect(proof).not_to have_key('capture_phase')
      end
    end

    it 'accepts blank native rows without losing their exact bytes' do
      local_capture(:blank_rows) do |result, error, _output, _cancel|
        expect(error).to be_nil
        proof = result.last
        expect(proof.fetch('capture_mapping_stdout').first.unpack1('m0')).to end_with("\n\n")
      end
    end

    it 'keeps native stderr separate from the controller record stream' do
      local_capture(:stderr) do |result, error, _output, _cancel|
        expect(error).to be_nil
        records, proof = result
        expect(records).not_to include('native fixture warning')
        expect(proof.fetch('capture_stderr')).to eq([['native fixture warning'].pack('m0')])
      end
    end

    %i[early_exit eof absent duplicate wrong_pid nested_namespace mapping_malformed mapping_zero mapping_zero_ct mapping_status malformed unknown_record unknown_phase malformed_phase startticks membership namespace read diagnostic_failure signal_read guest_timeout host_timeout cancel].each do |fault|
      it "preserves #{fault} failure and reaps its exact owned pipe/processes" do
        local_capture(fault) do |_result, error, output, cancellation|
          expect(error).not_to be_nil
          expect(error).to equal(cancellation) if fault == :cancel
          if %i[read diagnostic_failure].include?(fault)
            expect(error.message).to include('original-controller-read-error', 'native controller capture failed (7)')
          end
          expect(output).not_to include("capture_phase\t") if fault == :diagnostic_failure
          if %i[read mapping_status].include?(fault)
            code = fault == :read ? 7 : 19
            expect(output).to match(/capture_phase\tfinish\texit\tbash_seconds_elapsed_coarse\t\d+\t#{code}\n/)
          end
          expect(error.message).to include('native task mapping missing') if fault == :absent
          expect(error.message).to include('native task mapping duplicate') if fault == :duplicate
          expect(error.message).to include('native task mapping malformed') if %i[mapping_malformed mapping_zero mapping_zero_ct].include?(fault)
          expect(error.message).to include('native task mapping command failed', 'native controller capture failed (19)') if fault == :mapping_status
          expect(error.message).to include('capture identity changed') if %i[startticks membership namespace wrong_pid nested_namespace].include?(fault)
          expect(error.message).to include('capture ended before ready') if %i[early_exit guest_timeout].include?(fault)
          expect(error.message).to include('unknown capture receipt') if fault == :unknown_record
          expect(error.message).to include('malformed capture phase diagnostic') if %i[unknown_phase malformed_phase].include?(fault)
          if fault == :signal_read
            expect(error.message).to include('native controller capture failed (143)')
            expect(output).to match(/capture_phase\ttrap_TERM\tentry\tbash_seconds_elapsed_coarse\t\d+\t143\n/)
            expect(output).to match(/capture_phase\tfinish\texit\tbash_seconds_elapsed_coarse\t\d+\t143\n/)
          end
          expect(output).to include("capture_guest_exit\t") unless fault == :cancel
          expect(output).to include('capture_status')
          if %i[absent duplicate mapping_malformed mapping_zero mapping_zero_ct mapping_status nested_namespace].include?(fault)
            receipt = output.lines.grep(/^capture_mapping_/).to_h { |line| line.chomp.split("\t", 2) }
            table = receipt.fetch('capture_mapping_stdout').unpack1('m0')
            native_error = receipt.fetch('capture_mapping_stderr').unpack1('m0')
            expect(table).to include('810001')
            expect(table.lines.map(&:split)).to include(%w[810001 -])
            expect(native_error).to include('process')
            expected_status = fault == :mapping_status ? '19' : '0'
            expect(receipt.fetch('capture_mapping_status')).to eq(expected_status)
            expect(receipt.fetch('capture_mapping_outcome')).to eq({ absent: 'missing', duplicate: 'duplicate', mapping_status: 'command_failed', nested_namespace: 'matched' }.fetch(fault, 'malformed'))
            if fault == :mapping_status
              expect(native_error).to end_with("native mapping command failed\n")
              expect(table).not_to include('native mapping command failed')
            elsif fault == :mapping_malformed
              expect(table).to end_with("malformed row extra\n")
            end
          end
          if fault == :cancel || !output.include?("capture_reaped\t1")
            expect(machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)).to include('completion unverified')
            expect { context.runtime_setup(distro: 'arch', family: 'interfaces') }.to raise_error(/setup blocked by incomplete cleanup/)
          else
            expect(machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)).to be_nil
            expect { context.runtime_limits(:setup) }.not_to raise_error
          end
        end
      end
    end
  end

  it 'fences only the uncertain owner before further native work and leaves host cleanup and a healthy peer available' do
    original = OsVm::TimeoutError.new('capture transport lost')
    original.set_backtrace(['capture.rb:7'])
    allow(machine).to receive(:execute).and_raise(original)
    args = ['true', '', {}, { fields: [], init_pid: 1, init_ticks: '1', init_membership: '',
                              pid_namespace: 'pid:[1]', namespace: 'cgroup:[1]' }]
    expect { context.runtime_capture(*args.first(3), **args.last) }.to raise_error(original)
    reason = context.instance_variable_get(:@runtime_capture_failure)
    expect(reason).to be_frozen
    expect(original.backtrace).to eq(['capture.rb:7'])
    expect { context.runtime_limits(:setup) }.to raise_error(/owner blocked/)
    expect { context.runtime_snapshot }.to raise_error(/owner blocked/)
    expect { context.runtime_capture(*args.first(3), **args.last) }.to raise_error(/owner blocked/)
    expect { context.runtime_exec(['true']) }.to raise_error(/owner blocked/)
    expect { context.runtime_observe(['true'], timeout: 1, label: 'blocked') }.to raise_error(/owner blocked/)
    expect { context.runtime_network_diagnostics }.to raise_error(/owner blocked/)
    expect(machine).not_to have_received(:succeeds)
    expect(machine).not_to have_received(:osctl_json)
    expect(machine).to have_received(:execute).once
    expect(context.instance_variable_get(:@runtime_capture_failure)).to equal(reason)

    peer = Object.new
    peer.define_singleton_method(:machine) { instance_variable_get(:@peer_machine) }
    peer.instance_variable_set(:@peer_machine, machine)
    peer.instance_eval(File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb')).gsub('@CGROUP_VERSION@', '2'))
    peer.instance_variable_set(:@runtime_ct, 'healthy-peer')
    allow(machine).to receive(:succeeds).and_return([0, 'peer ran'])
    expect { peer.runtime_limits(:setup) }.not_to raise_error
    expect(peer.runtime_exec(['true'])).to eq('peer ran')
    expect(machine).to have_received(:succeeds).with('osctl ct exec healthy-peer true', timeout: 60)
    context.instance_variable_set(:@runtime_memory_path, '/owned/base')
    allow(machine).to receive(:succeeds).with(a_string_including('memory.current'), timeout: 30)
                                        .and_return([0, "memory.current\t1024;\nmemory.peak\t2048;\nmemory.events\tmax 0;oom 0;oom_kill 0;\n"])
    expect(context.runtime_memory_accounting.fetch('failure_count')).to eq(0)

    with_tmpdir do |directory|
      commands = []
      archive = File.join(directory, 'empty.tar')
      system('tar', '-cf', archive, '--files-from', File::NULL, exception: true)
      allow(machine).to receive_messages(osctl_json: { 'rootfs' => directory }, pull_file: archive)
      allow(machine).to receive(:succeeds) { |command, **|
        commands << command
        [0, '']
      }
      context.instance_variable_set(:@runtime_host_output, directory)
      expect { context.runtime_cleanup }.not_to raise_error
      expect(commands).to include('osctl ct del -f --prune owned-container')
      expect(machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)).to equal(reason)
    end
  end

  it 'preserves an uncertain capture primary error when exact-owned cleanup also fails' do
    with_tmpdir do |directory|
      commands = []
      prepare_guest(directory, commands, delete_error: RuntimeError.new('owned delete failed'))
      original = OsVm::TimeoutError.new('capture reply lost')
      calls = 0
      allow(machine).to receive(:execute) do |command, **|
        if command.include?('capture_host_pid')
          calls += 1
          raise original if calls == 2
        end
        [0, controller_reply(command, controller_fixture(id: commands.grep(/ ct new /).first.split.last))]
      end
      body = "before(:suite) { runtime_setup(distro: 'arch', family: 'interfaces'); runtime_snapshot }; describe('x') { it('unrun') {} }"
      evaluator = actual_evaluator(directory, { 'owned' => body })
      expect { evaluator.send(:test_script, 'owned') }.to raise_error(original)
      expect(commands.grep(/\Aosctl ct del /).length).to eq(1)
    end
  end

  it 'resets setup to a physical cpuset and 2GiB without quota virtualization' do
    context.runtime_limits(:setup)
    expect(machine).to have_received(:all_succeed).with(
      'osctl ct unset cpu-limit owned-container',
      'osctl ct unset memory owned-container'
    )
    expect(machine).to have_received(:succeeds).with('osctl ct set memory owned-container 2147483648 0')
    expect(machine).to have_received(:succeeds).with('osctl ct cgparams set owned-container cpuset.cpus 2-3')
    expect(machine).not_to have_received(:succeeds).with(a_string_including('set cpu-limit'))
  end

  it 'removes all limits for the unlimited control and keeps its original process failure observable' do
    allow(context).to receive(:runtime_verify_limits)
    allow(context).to receive(:runtime_save)
    allow(machine).to receive(:succeeds).and_return([0, ''])
    allow(machine).to receive(:succeeds).with('dmesg').and_return([0, ''])
    failure = { 'status' => 134, 'stdout' => '', 'stderr' => 'GC startup failed' }
    allow(context).to receive_messages(runtime_snapshot: {}, runtime_observe: failure)

    expect do
      result = context.runtime_run(['/installed/dotnet'], runtime: { 'id' => 'dotnet-current' }, mode: :unlimited, label: 'default')
      expect(result.fetch('status')).to eq(134)
      expect(result.fetch('json')).to be_nil
    end.to output.to_stdout
    expect(machine).not_to have_received(:succeeds).with(a_string_including('set memory'))
    expect(context).to have_received(:runtime_observe).with(
      ['env', '-i', 'PATH=/usr/bin:/bin:/usr/sbin:/sbin', 'HOME=/opt/runtime-test/work', 'LANG=C.UTF-8', '/installed/dotnet'],
      timeout: 45, label: 'default', tasks: 128, memory_guard: 2_147_483_648
    )
  end

  context 'with the fixed runtime task watchdog' do
    before do
      context.extend(RSpec::Matchers)
      allow(context).to receive_messages(runtime_limits: nil, runtime_snapshot: {}, runtime_verify_limits: nil,
                                         runtime_save: nil, runtime_memory_accounting: { 'failure_count' => 0 })
      allow(machine).to receive(:succeeds).with('dmesg').and_return([0, ''])
      allow(machine).to receive(:execute).and_return([0, JSON.generate(successful_observation(1))])
    end

    def successful_observation(peak)
      { 'status' => 0, 'timed_out' => false, 'runaway' => false, 'memory_exceeded' => false,
        'truncated' => false, 'cancelled' => false, 'task_peak' => peak,
        'failure_count_before' => 0, 'failure_count_after' => 0, 'stderr' => '',
        'stdout' => JSON.generate('completed' => true, 'checksum' => 95_907_041_880, 'allocated_bytes' => 67_108_864) }
    end

    def run_with_task_peak(id, peak)
      allow(machine).to receive(:execute).and_return([0, JSON.generate(successful_observation(peak))])
      result = nil
      expect do
        result = context.runtime_run(['/installed/runtime'], runtime: { 'id' => id }, mode: :unlimited, label: 'task-policy')
      end.to output.to_stdout
      result
    end

    { 'beam' => 640, 'go' => 128, 'node' => 128, 'dotnet-current' => 128,
      'hotspot-21' => 128, 'graal-jvm' => 128, 'native-image' => 128, 'beam-other' => 128 }.each do |id, limit|
      it "carries #{id}'s fixed #{limit} through the native argv, saved result and success assertion" do
        result = run_with_task_peak(id, limit)
        expect(machine).to have_received(:execute).with(a_string_including("--supervise 2 45 #{limit} 2147483648"), timeout: 105)
        expect(result.fetch('task_limit')).to eq(limit)
        expect(context).to have_received(:runtime_save).with('result-1.json', a_string_including("\"task_limit\": #{limit}"))
        expect(context.runtime_expect_success(result)).to include('completed' => true)
        expect(context).not_to respond_to(:runtime_task_limit)
      end
    end

    { 'peak above 640' => ->(r) { r['task_peak'] = 641 },
      'missing limit' => ->(r) { r.delete('task_limit') },
      'another family limit' => ->(r) { r['task_limit'] = 128 },
      'arbitrary raised limit' => ->(r) { r['task_limit'] = 1024 },
      'noninteger limit' => ->(r) { r['task_limit'] = 640.0 },
      'missing runtime identity' => ->(r) { r.fetch('runtime').delete('id') },
      'nonzero status' => ->(r) { r['status'] = 137 },
      'base memory pressure' => ->(r) { r.fetch('base_memory')['failure_delta'] = 1 },
      'kernel warning' => ->(r) { r['kernel_delta'] = 'WARNING: guard failure' } }.each do |name, change|
      it "rejects #{name} even with a completed checksum at the BEAM boundary" do
        result = run_with_task_peak('beam', 640)
        change.call(result)
        error = ['missing limit', 'missing runtime identity'].include?(name) ? KeyError : RSpec::Expectations::ExpectationNotMetError
        expect { context.runtime_expect_success(result) }.to raise_error(error)
      end
    end

    %w[timed_out runaway memory_exceeded truncated cancelled].each do |flag|
      it "preserves sticky #{flag} failure despite exit zero and a correct checksum" do
        result = run_with_task_peak('beam', 640)
        result[flag] = true
        expect { context.runtime_expect_success(result) }.to raise_error(RSpec::Expectations::ExpectationNotMetError)
      end
    end

    it 'keeps build supervision at 1024 and records its requested limit' do
      result = context.runtime_build(['/installed/compiler'], timeout: 60, label: 'task-policy')
      expect(machine).to have_received(:execute).with(a_string_including('--supervise 2 60 1024 0'), timeout: 120)
      expect(result.fetch('task_limit')).to eq(1024)
    end
  end

  it 'admits a heavy build only in its dedicated registration with verified 8GiB and no swap' do
    source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb'))
    context.instance_eval(source.gsub('@CGROUP_VERSION@', '2').gsub('@NATIVE_IMAGE_ONLY@', 'true'))
    allow(context).to receive(:runtime_save)
    allow(context).to receive_messages(runtime_snapshot: controller_fixture(:heavy), runtime_memory_accounting: { 'failure_count' => 0 })
    result = { 'status' => 1, 'timed_out' => false, 'runaway' => false }
    allow(machine).to receive(:execute).and_return([0, JSON.generate(result)])

    expect do
      context.runtime_build(['/installed/native-image', '-J-Xmx6g'], heavy: true, timeout: 1200, label: 'compile')
    end.to raise_error(/setup build failed/)
    expect(machine).to have_received(:succeeds).with('osctl ct set memory owned-container 8589934592 0')
    expect(machine).to have_received(:execute).with(a_string_including('--supervise', '-J-Xmx6g'), timeout: 1260)
    expect(context).to have_received(:runtime_save).with('build-compile.json', a_string_including('"status": 1'))
  end

  it 'rejects heavy compilation in ordinary registrations before changing limits' do
    expect do
      context.runtime_build(['/installed/native-image'], heavy: true, timeout: 1200, label: 'compile')
    end.to raise_error(/dedicated Native Image registration/)
    expect(machine).not_to have_received(:all_succeed)
    expect(machine).not_to have_received(:execute)
  end

  it 'rejects a successful memory setter when the effective heavy limit remains wrong' do
    source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb'))
    context.instance_eval(source.gsub('@CGROUP_VERSION@', '2').gsub('@NATIVE_IMAGE_ONLY@', 'true'))
    allow(context).to receive(:runtime_save)
    allow(context).to receive(:runtime_snapshot).and_return(controller_fixture)
    expect do
      context.runtime_build(['/installed/native-image'], heavy: true, timeout: 1200, label: 'compile')
    end.to raise_error(/memory controller mismatch/)
    expect(machine).not_to have_received(:execute)
    expect(context).to have_received(:runtime_save).with('build-compile-controllers.json', a_string_including('2147483648'))
  end

  it 'fails a successful build when the configured base records pressure despite unchanged guest counters' do
    source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb'))
    context.instance_eval(source.gsub('@CGROUP_VERSION@', '2').gsub('@NATIVE_IMAGE_ONLY@', 'true'))
    allow(context).to receive_messages(runtime_save: nil, runtime_snapshot: controller_fixture(:heavy))
    allow(context).to receive(:runtime_memory_accounting).and_return({ 'failure_count' => 0 }, { 'failure_count' => 1 })
    build = { 'status' => 0, 'timed_out' => false, 'runaway' => false, 'failure_count_before' => 0, 'failure_count_after' => 0 }
    allow(machine).to receive(:execute).and_return([0, JSON.generate(build)])
    expect do
      context.runtime_build(['/installed/native-image'], heavy: true, timeout: 1200, label: 'pressure')
    end.to raise_error(/setup build failed.*failure_delta.*1/)
  end

  it 'rejects a hidden finite memory limit in an unlimited control' do
    expect { context.runtime_verify_limits(controller_fixture, :unlimited, 1024) }
      .to raise_error(/memory controller mismatch/)
  end

  { setup: [:setup, 2048], constrained: [:constrained, 1024], small: [:constrained, 512],
    cpuset: [:cpuset, 1024], quota150: [:quota150, 1024], unlimited: [:unlimited, 1024], heavy: [:setup, 8192] }.each do |name, (mode, memory)|
    it "replays actual #{name} native ancestry and guest views through the snapshot parser" do
      fixture = controller_fixture(name)
      allow(machine).to receive(:osctl_json).and_return(fixture.fetch('identity'))
      allow(machine).to receive(:succeeds) { |command, **| [0, controller_reply(command, fixture)] }
      snapshot = context.runtime_snapshot
      expect(snapshot.fetch('controllers')).to eq(fixture.fetch('controllers'))
      expect(snapshot.fetch('views')).to eq(fixture.fetch('views'))
      if name == :unlimited
        expect { context.runtime_verify_limits(snapshot, mode, memory) }.to raise_error(/swap controller mismatch/)
      else
        expect { context.runtime_verify_limits(snapshot, mode, memory) }.not_to raise_error
      end
    end
  end

  describe 'native v1 setup placement' do
    before do
      source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb')).gsub('@CGROUP_VERSION@', '1')
      context.instance_eval(source)
    end

    let(:snapshot) { v1_setup_fixture }

    it 'replays the actual payload-root init, broad base and restricted task through the parser' do
      allow(machine).to receive(:osctl_json).and_return(snapshot.fetch('identity'))
      allow(machine).to receive(:succeeds) { |command, **| [0, controller_reply(command, snapshot)] }
      actual = context.runtime_snapshot
      expect(actual.fetch('controllers')).to eq(snapshot.fetch('controllers'))
      expect(actual.fetch('views')).to eq(snapshot.fetch('views'))
      expect { context.runtime_verify_limits(actual, :setup, 2048) }.not_to raise_error
    end

    it 'also accepts component-boundary init descendants' do
      snapshot.fetch('controllers').each_value { |row| row['init'] = "#{row.fetch('root')}/init.scope" }
      expect { context.runtime_verify_limits(snapshot, :setup, 2048) }.not_to raise_error
    end

    {
      'base as namespace root' => ->(r) { r['root'] = r['init'] = r.fetch('base') },
      'sibling namespace root' => ->(r) { r['root'] = r['init'] = "#{r.fetch('root')}-peer" },
      'base as init' => ->(r) { r['init'] = r.fetch('base') },
      'sibling-prefix init' => ->(r) { r['init'] = "#{r.fetch('root')}-peer" },
      'escaped init' => ->(r) { r['init'] = "#{r.fetch('root')}/../peer" },
      'escaped task' => ->(r) { r['task'] = '/../peer' }
    }.each do |name, change|
      it "rejects #{name} despite matching controller values" do
        change.call(snapshot.fetch('controllers').fetch('cpu,cpuacct'))
        expect { context.runtime_verify_limits(snapshot, :setup, 2048) }.to raise_error(StandardError)
      end
    end

    {
      'unrestricted payload' => lambda { |r|
        r.fetch('host').fetch(r.fetch('root'))['cpuset.cpus'] = '0-3'
        r.fetch('guest').fetch('/')['cpuset.cpus'] = '0-3'
      },
      'wrong payload' => lambda { |r|
        r.fetch('host').fetch(r.fetch('root'))['cpuset.cpus'] = '0-1'
        r.fetch('guest').fetch('/')['cpuset.cpus'] = '0-1'
      },
      'tighter task' => ->(r) { r.fetch('guest').fetch('/osctl.attach.receipt')['cpuset.cpus'] = '2' },
      'wrong task' => ->(r) { r.fetch('guest').fetch('/osctl.attach.receipt')['cpuset.cpus'] = '0-1' },
      'empty task mask' => ->(r) { r.fetch('guest').fetch('/osctl.attach.receipt')['cpuset.cpus'] = '' },
      'missing task mask' => ->(r) { r.fetch('guest').fetch('/osctl.attach.receipt').delete('cpuset.cpus') },
      'missing base mask' => ->(r) { r.fetch('host').fetch(r.fetch('base')).delete('cpuset.cpus') },
      'missing ancestor' => ->(r) { r.fetch('host').delete('/osctl/pool.tank') },
      'limiting base' => ->(r) { r.fetch('host').fetch(r.fetch('base'))['cpuset.cpus'] = '0-2' },
      'limiting intermediate ancestor' => ->(r) { r.fetch('host').fetch("#{r.fetch('base')}/user-owned")['cpuset.cpus'] = '3' }
    }.each do |name, change|
      it "rejects #{name} instead of accepting only the final cpuset" do
        change.call(snapshot.fetch('controllers').fetch('cpuset'))
        expect { context.runtime_verify_limits(snapshot, :setup, 2048) }.to raise_error(/cpuset|CPU-list|key not found/)
      end
    end
  end

  # These nine projections retain V5's observed view/root values. The physical
  # exec descendants are explicitly synthetic: the closed run omitted them.
  [[:setup, 2048], [:unlimited, 512], [:unlimited, 1024], [:cpuset, 512], [:cpuset, 1024],
   [:constrained, 512], [:constrained, 1024], [:quota150, 512], [:quota150, 1024]].each do |mode, memory|
    it "verifies observed V5 #{mode}/#{memory} views against synthetic physical descendants" do
      source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb')).gsub('@CGROUP_VERSION@', '1')
      context.instance_eval(source)
      snapshot = controller_fixture(mode == :setup ? :setup : mode, v2: false)
      snapshot['host_memory'] = '16709033984'
      cpuset = snapshot.fetch('controllers').fetch('cpuset')
      cpuset.fetch('host').each do |path, values|
        values['cpuset.cpus'] = '0-3' unless path == cpuset.fetch('root') || path.start_with?("#{cpuset.fetch('root')}/")
      end
      if mode == :unlimited
        snapshot.fetch('views').merge!('MemTotal' => '16709033984', 'pages' => '4079354')
      else
        cap = (memory * 1024 * 1024).to_s
        row = snapshot.fetch('controllers').fetch('memory')
        row.fetch('host').fetch(row.fetch('base')).merge!('memory.limit_in_bytes' => cap, 'memory.memsw.limit_in_bytes' => cap)
        unless mode == :setup
          %w[host guest].each do |scope|
            row.fetch(scope).each do |path, values|
              next unless (scope == 'guest' && path == '/') || (scope == 'host' && path == row.fetch('root'))

              values.merge!('memory.limit_in_bytes' => cap, 'memory.memsw.limit_in_bytes' => cap)
            end
          end
        end
        snapshot.fetch('views').merge!('MemTotal' => cap, 'pages' => (memory * 256).to_s)
      end
      snapshot.fetch('controllers').each do |name, controller_row|
        controller_row['init'] = controller_row.fetch('root') unless name == 'memory'
      end
      expect { context.runtime_verify_limits(snapshot, mode, memory) }.not_to raise_error
    end
  end

  {
    'wrong virtual CPU-list' => ->(r) { r.fetch('guest').fetch('/')['cpuset.cpus.effective'] = '2-3' },
    'wrong physical task' => ->(r) { r.fetch('host').fetch(r.fetch('physical_task'))['cpuset.cpus.effective'] = '2' },
    'wrong physical payload' => ->(r) { r.fetch('host').fetch(r.fetch('root'))['cpuset.cpus.effective'] = '0-3' },
    'tighter physical ancestor' => ->(r) { r.fetch('host').fetch('/osctl')['cpuset.cpus.effective'] = '2' },
    'missing governing controller' => ->(r) { r.fetch('host').fetch(r.fetch('root')).delete('cpu.max') },
    'missing physical descendant' => ->(r) { r.fetch('host').delete(r.fetch('physical_task')) },
    'wrong task mapping' => ->(r) { r['physical_task'] = '/osctl/peer/task' },
    'non-CPU-list memory mismatch' => ->(r) { r.fetch('guest').fetch('/')['memory.swap.max'] = '1' }
  }.each do |name, change|
    it "rejects #{name} with a plausible virtual view" do
      snapshot = controller_fixture(:constrained)
      change.call(snapshot.fetch('controllers').fetch('unified'))
      expect { context.runtime_verify_limits(snapshot, :constrained, 1024) }.to raise_error(StandardError)
    end
  end

  it 'retains the v2 init-descendant requirement' do
    snapshot = controller_fixture
    row = snapshot.fetch('controllers').fetch('unified')
    row['init'] = row.fetch('root')
    expect { context.runtime_verify_limits(snapshot, :setup, 2048) }.to raise_error(/namespace outside exact configured base/)
  end

  it 'explicitly restores v2 unlimited swap and requires both base and payload readback' do
    context.runtime_limits(:unlimited)
    expect(machine).to have_received(:succeeds).with('osctl ct cgparams set -v 2 owned-container memory.swap.max max')
    snapshot = controller_fixture(:unlimited)
    row = snapshot.fetch('controllers').fetch('unified')
    row.fetch('host').fetch(row.fetch('base'))['memory.swap.max'] = 'max'
    expect { context.runtime_verify_limits(snapshot, :unlimited, 1024) }.to raise_error(/effective swap ancestor mismatch/)
    row.fetch('host').fetch(row.fetch('root'))['memory.swap.max'] = 'max'
    row.fetch('guest').fetch('/')['memory.swap.max'] = 'max'
    expect { context.runtime_verify_limits(snapshot, :unlimited, 1024) }.not_to raise_error
  end

  [1, 2].each do |version|
    [
      [:constrained, '50000', 2, false],
      [:quota150, '149999', 2, false],
      [:cpuset, '50000', 4, false],
      [:unlimited, '50000', 4, false],
      [:constrained, '200000', 2, true],
      [:constrained, '300000', 2, true],
      [:quota150, '200000', 2, true],
      [:unlimited, 'max', 4, true]
    ].each do |mode, task_quota, reported, valid|
      it "#{valid ? 'accepts' : 'rejects'} delegated task CPU quota #{task_quota}/100000 in v#{version} #{mode} with reporting still #{reported}" do
        source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb')).gsub('@CGROUP_VERSION@', version.to_s)
        context.instance_eval(source)
        snapshot = controller_fixture(mode, v2: version == 2, task_quota:)
        if version == 2 && mode == :unlimited
          # Intended state after the explicit native unlimited-swap reset.
          row = snapshot.fetch('controllers').fetch('unified')
          %w[host guest].each do |scope|
            row.fetch(scope).each_value { |values| values['memory.swap.max'] = 'max' if values.has_key?('memory.swap.max') }
          end
        end
        expect(snapshot.fetch('views').fetch('cpus')).to eq(reported.to_s)
        if valid
          expect { context.runtime_verify_limits(snapshot, mode, 1024) }.not_to raise_error
        else
          expect { context.runtime_verify_limits(snapshot, mode, 1024) }.to raise_error(/effective task CPU quota mismatch/)
        end
      end
    end
  end

  it 'accepts a memory-only task leaf with valid inherited CPU enforcement' do
    snapshot = controller_fixture(:constrained)
    leaf = snapshot.fetch('controllers').fetch('unified').fetch('guest').fetch('/osctl.attach.receipt')
    expect(leaf.fetch('cgroup.controllers')).to eq('memory pids')
    expect(leaf).not_to have_key('cpu.max')
    expect { context.runtime_verify_limits(snapshot, :constrained, 1024) }.not_to raise_error
  end

  {
    'private mount' => ['findmnt', 'cgroup2 / /sys/fs/cgroup'],
    'canonical base' => ['realpath', '/run/osctl/cgroup/osctl/peer'],
    'init membership' => ['cat /proc/3026/cgroup', "0::/osctl/peer\n"]
  }.each do |name, (prefix, output)|
    it "rejects a wrong native #{name} before combining host and guest ancestry" do
      fixture = controller_fixture
      allow(machine).to receive(:osctl_json).and_return(fixture.fetch('identity'))
      allow(machine).to receive(:succeeds) { |command, **| [0, command.start_with?(prefix) ? output : controller_reply(command, fixture)] }
      expect { context.runtime_snapshot }.to raise_error(/private controller mount|noncanonical configured base|init outside namespace/)
    end
  end

  {
    'wrong native identity' => ->(s, _r) { s.fetch('identity')['id'] = 'peer' },
    'wrong native base' => ->(s, _r) { s.fetch('identity')['group_path'] = 'osctl/pool.tank/group.default/user.peer/ct.peer/user-owned' },
    'wrong namespace ownership' => ->(_s, r) { r['root'] = '/osctl/peer' },
    'unrelated init placement' => ->(_s, r) { r['init'] = '/osctl/peer/init.scope' },
    'escaped task path' => ->(_s, r) { r['task'] = '/../peer' },
    'incomplete ancestor chain' => ->(_s, r) { r.fetch('host').delete('/osctl/pool.tank') },
    'tighter memory ancestor' => ->(_s, r) { r.fetch('host').fetch('/osctl')['memory.max'] = '536870912' },
    'missing configured cap despite leaf max' => ->(_s, r) { r.fetch('host').fetch(r.fetch('base'))['memory.max'] = 'max' },
    'tighter CPU ancestor' => ->(_s, r) { r.fetch('host').fetch('/osctl')['cpu.max'] = '100000 100000' },
    'wrong quota with the same ceiling' => ->(_s, r) { r.fetch('host').fetch(r.fetch('base'))['cpu.max'] = '200000 100000' },
    'missing advertised CPU controller' => ->(_s, r) { r.fetch('host').fetch('/osctl').delete('cpu.max') },
    'incomplete inherited CSS proof' => ->(_s, r) { r.fetch('guest').fetch('/osctl.attach.receipt')['cgroup.controllers'] = 'cpu memory pids' },
    'tighter task cpuset' => ->(_s, r) { r.fetch('guest').fetch('/osctl.attach.receipt')['cpuset.cpus.effective'] = '2' },
    'missing controller inventory' => ->(s, _r) { s['controllers'] = {} },
    'different guest namespace' => ->(s, _r) { s.fetch('views')['namespace'] = 'cgroup:[1]' },
    'incorrect virtual RAM' => ->(s, _r) { s.fetch('views')['MemTotal'] = '1' }
  }.each do |name, change|
    it "rejects #{name} rather than accepting a delegated max leaf" do
      snapshot = controller_fixture(:quota150)
      change.call(snapshot, snapshot.fetch('controllers').fetch('unified'))
      expect { context.runtime_verify_limits(snapshot, :quota150, 1024) }.to raise_error(StandardError)
    end
  end

  it 'reads accounting at the checked configured base, separately from guest-root counters' do
    path = '/run/osctl/cgroup/osctl/pool.tank/group.default/user.owned-container/ct.owned-container'
    context.instance_variable_set(:@runtime_memory_path, path)
    allow(machine).to receive(:succeeds).and_return([0, "memory.current\t1024;\nmemory.peak\t2048;\nmemory.events\tmax 2;oom 1;oom_kill 0;\n"])
    accounting = context.runtime_memory_accounting
    expect(accounting).to include('path' => path, 'scope' => 'configured container base', 'failure_count' => 3)
    expect(machine).to have_received(:succeeds).with(a_string_including(path, 'memory.events'), timeout: 30)
    allow(machine).to receive(:succeeds).and_return([0, "memory.current\t1024;\nmemory.peak\t2048;\n"])
    expect { context.runtime_memory_accounting }.to raise_error(/incomplete base accounting/)
  end

  [0, 134].each do |status|
    it "retains workload status #{status} and authoritative base event deltas with unchanged guest counters" do
      allow(context).to receive(:runtime_save)
      allow(context).to receive(:runtime_memory_accounting).and_return({ 'failure_count' => 0 }, { 'failure_count' => 1 })
      allow(machine).to receive(:execute).and_return([0, JSON.generate('status' => status, 'failure_count_before' => 0, 'failure_count_after' => 0)])
      result = context.runtime_observe(['/workload'], timeout: 1, label: 'counter')
      expect(result.fetch('status')).to eq(status)
      expect(result.fetch('base_memory').fetch('failure_delta')).to eq(1)
      expect(result.fetch('observer_accounting_scope')).to include('guest cgroup namespace root')
    end

    it "preserves the primary workload failure when base evidence fails for status #{status}" do
      allow(context).to receive(:runtime_save)
      reads = 0
      allow(context).to receive(:runtime_memory_accounting) do
        reads += 1
        raise 'native counter unavailable' if reads > 1

        { 'failure_count' => 0 }
      end
      allow(machine).to receive(:execute).and_return([0, JSON.generate('status' => status)])
      if status == 0
        expect { context.runtime_observe(['/workload'], timeout: 1, label: 'missing') }.to raise_error(/native counter unavailable/)
      else
        result = context.runtime_observe(['/workload'], timeout: 1, label: 'missing')
        expect(result.fetch('status')).to eq(134)
        expect(result.fetch('base_memory').fetch('error')).to include('native counter unavailable')
      end
    end
  end

  it 'preserves infrastructure exception identity and backtrace when accounting also fails' do
    allow(context).to receive(:runtime_save)
    reads = 0
    allow(context).to receive(:runtime_memory_accounting) do
      reads += 1
      raise('counter failure') if reads > 1

      { 'failure_count' => 0 }
    end
    original = OsVm::TimeoutError.new('workload transport failure')
    original.set_backtrace(['transport.rb:9'])
    allow(machine).to receive(:execute).and_raise(original)
    expect { context.runtime_observe(['/workload'], timeout: 1, label: 'transport') }.to raise_error(original)
    expect(original.backtrace).to eq(['transport.rb:9'])
  end

  it 'deletes only its owned container even when evidence collection fails' do
    allow(machine).to receive(:osctl_json).with('ct show owned-container').and_raise('snapshot unavailable')

    expect { context.runtime_cleanup }.to output(/evidence collection incomplete/).to_stderr
    expect(machine).to have_received(:succeeds).with('osctl ct del -f --prune owned-container', timeout: 120)
    expect(context.instance_variable_get(:@runtime_ct)).to be_nil
  end

  def actual_evaluator(directory, bodies, jobs: 1)
    source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb')).gsub('@CGROUP_VERSION@', '2')
    test = build_test(scripts: bodies.transform_values { {} }, test_script_jobs: jobs)
    data = { 'machines' => {}, 'testScripts' => bodies.transform_values { |body| { 'script' => source + body } } }
    config = instance_double(TestRunner::TestConfig)
    allow(config).to receive(:[]) { |key| data[key] }
    allow(TestRunner::TestConfig).to receive(:build).and_return(config)
    guest = machine
    evaluator = described_class.new(test, test.test_scripts.values, state_dir: directory, sock_dir: directory,
                                                                    default_timeout: 5, destructive: false, recreate_disks: false)
    evaluator.define_singleton_method(:machine) { guest }
    evaluator
  end

  context 'with the actual Go family release version assertions' do
    # These are synthetic observer/installation records, not guest qualification.
    # The real script, common success assertions and all three examples execute;
    # only setup/build/workload transport is replaced, not their asserted fields.
    def run_go_family(version, receipt_version: version, build_version: version, data_changes: {}, result_changes: {})
      outcomes = []
      runs = []
      builds = []
      receipt_runtime = { 'id' => 'go', 'version' => receipt_version, 'tools' => { 'go' => '/installed/go' } }
      with_tmpdir do |directory|
        body = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/go/script.rb')).gsub('@DISTRO@', 'arch')
        evaluator = actual_evaluator(directory, { 'arch-go' => body })
        evaluator.define_singleton_method(:runtime_setup) do |distro:, family:|
          raise 'wrong Go setup identity' unless distro == 'arch' && family == 'go'

          { 'runtimes' => [receipt_runtime] }
        end
        evaluator.define_singleton_method(:runtime_build) { |argv, **options| builds << [argv, options] }
        evaluator.define_singleton_method(:runtime_run) do |argv, runtime:, mode:, label:, environment: {}|
          cpus = mode == :unlimited ? 4 : 2
          data = {
            'runtime' => 'go', 'version' => version, 'build_version' => build_version,
            'cpu_count' => cpus, 'gomaxprocs' => cpus, 'workers' => 2, 'rounds' => 64,
            'allocated_bytes' => 134_217_728, 'checksum' => 93_754_461_528, 'total_allocated' => 134_218_752,
            'gc_before' => 0, 'gc_after_work' => 2, 'gc_after_forced' => 3, 'heap_allocated' => 8_388_608,
            'gc_percent' => '', 'gomaxprocs_override' => '', 'godebug' => '',
            'memory_override' => environment.fetch('GOMEMLIMIT', ''),
            'memory_limit' => environment.empty? ? 9_223_372_036_854_775_807 : 100_663_296,
            'completed' => true
          }.merge(data_changes)
          result = {
            'status' => 0, 'timed_out' => false, 'runaway' => false, 'memory_exceeded' => false,
            'truncated' => false, 'cancelled' => false, 'task_peak' => 8, 'task_limit' => 128,
            'failure_count_before' => 0, 'failure_count_after' => 0, 'base_memory' => { 'failure_delta' => 0 },
            'kernel_delta' => '', 'stdout' => JSON.generate(data), 'stderr' => '', 'json' => data, 'runtime' => runtime
          }.merge(result_changes)
          runs << { argv: argv, mode: mode, label: label, environment: environment, result: result }
          result
        end
        capture_output do
          evaluator.send(:test_script, 'arch-go') { |event| outcomes << event.fetch(:result) if event[:type] == :example }
        rescue RuntimeError => e
          raise unless e.message == 'One or more examples failed'
        end
      end
      expect(outcomes.length).to eq(3)
      expect(runs.map { |run| run.fetch(:mode) }.sort).to eq(%i[constrained constrained unlimited])
      control = runs.find { |run| run.fetch(:label) == 'go-gomemlimit-96mib' }
      expect(control.fetch(:environment)).to eq('GOMEMLIMIT' => '96MiB')
      expect(runs.reject { |run| run == control }.map { |run| run.fetch(:environment) }).to eq([{}, {}])
      expect(runs.map { |run| run.fetch(:argv) }).to all(eq(['/opt/runtime-test/work/go-probe']))
      expect(builds.length).to eq(1)
      expect(builds.first.first).to include('/installed/go', 'GOTOOLCHAIN=local', 'GOPROXY=off', 'GOSUMDB=off')
      outcomes
    end

    ['go1.26.8', 'go1.27.4-X:nodwarf5', 'go1.27.4-X:alpha2,beta3'].each do |version|
      it "accepts verbatim #{version} across unlimited, constrained and named-control examples" do
        expect(run_go_family(version)).to all(be_success)
      end
    end

    # Multi-name positives are grammar fixtures, not a feature whitelist or a
    # claim that these experiment combinations are shipped by any Go producer.
    [
      '', 'devel go1.28', 'go1.27', 'go1.27.4rc1', 'go1.27.4beta1', 'go1.27.4-rc1',
      'go1.27.4-vendor', 'go1.27.4+metadata', 'go1.27.4-X:', 'go1.27.4-X:,alpha',
      'go1.27.4-X:alpha,', 'go1.27.4-X:alpha,,beta', 'go1.27.4-X:alpha-X:beta',
      'go1.27.4-X:Alpha', 'go1.27.4-X:2alpha', 'go1.27.4-X:alpha_beta',
      'go1.27.4-X:alpha-beta', 'go1.27.4-X:alpha.beta', "go1.27.4-X:alph\u00e1",
      ' go1.27.4', 'go1.27.4 ', "go1.27.4\n", "go1.27.4-X:alpha\n",
      "go1.27.4-X:alpha\nbeta", "go1.27.4-X:alpha\tbeta", 'go1.27.4-X:alpha beta',
      "go1.27.4-X:alpha\0", 'go1.27.4-X:alpha!'
    ].each do |version|
      it "rejects malformed release identity #{version.inspect} even when all identity fields agree" do
        expect(run_go_family(version)).to all(be_failure)
      end
    end

    [
      ['go1.27.4-X:nodwarf5', 'go1.27.4-X:other'],
      ['go1.27.4-X:alpha,beta', 'go1.27.4-X:beta,alpha'],
      ['go1.27.4', 'go1.27.4-X:nodwarf5'],
      ['go1.27.4-X:nodwarf5', 'go1.27.4']
    ].each do |version, other|
      it "rejects receipt identity #{other} differing from runtime #{version}" do
        expect(run_go_family(version, receipt_version: other)).to all(be_failure)
      end

      it "rejects build identity #{other} differing from runtime #{version}" do
        expect(run_go_family(version, build_version: other)).to all(be_failure)
      end
    end

    { 'checksum' => 1, 'gomaxprocs' => 0, 'total_allocated' => 1 }.each do |field, value|
      it "still rejects a bad #{field} after accepting the complete experiment version" do
        outcomes = run_go_family('go1.27.4-X:nodwarf5', data_changes: { field => value })
        expect(outcomes).to all(be_failure)
        expect(outcomes.map(&:error).join).not_to include('to match', 'build_version')
      end
    end

    it 'keeps the common task resource boundary strict for valid experiment identities' do
      expect(run_go_family('go1.27.4-X:nodwarf5', result_changes: { 'task_peak' => 129 })).to all(be_failure)
    end
  end

  def prepare_guest(directory, commands, fault: nil, delete_error: nil)
    snapshots = {}.compare_by_identity
    archive = File.join(directory, 'empty.tar')
    system('tar', '-cf', archive, '--files-from', File::NULL, exception: true)
    allow(machine).to receive_messages(console_log_path: File.join(directory, 'machine-console.log'), pull_file: archive)
    allow(machine).to receive(:osctl_json) do |command|
      snapshot = controller_fixture(id: command.split.last)
      snapshots[Thread.current] = snapshot
      snapshot.fetch('identity').merge('rootfs' => directory, 'dns_resolvers' => ['192.168.1.1'])
    end
    allow(machine).to receive(:all_succeed) { |*argv| argv.each { |command| machine.succeeds(command) } }
    allow(machine).to receive(:succeeds) do |command, **|
      commands << command
      raise fault if fault && command.include?(' ct new ')

      if delete_error && command.start_with?('osctl ct del ')
        error = delete_error.respond_to?(:call) ? delete_error.call(command) : delete_error
        raise error if error
      end

      output = case command
               when '@HOST_PROBE@' then JSON.generate('possible' => '0-255', 'online' => '0-3')
               when 'uname -r' then '@KERNEL_VERSION@'
               when %r{install/install\.json} then JSON.generate('runtimes' => [], 'os_release' => { 'VERSION_ID' => '24.04' })
               else
                 if command.include?('memory.current') && !command.include?('capture')
                   "memory.current\t1024;\nmemory.peak\t2048;\nmemory.events\tmax 0;oom 0;oom_kill 0;\n"
                 else
                   controller_reply(command, snapshots.fetch(Thread.current, controller_fixture))
                 end
               end
      [0, output]
    end
    allow(machine).to receive(:execute) do |command, **|
      [0, controller_reply(command, snapshots.fetch(Thread.current, controller_fixture))]
    end
  end

  it 'passes both native validators for all 30 allocated cases and reproduces the 13 old user-name failures' do
    pool = Struct.new(:name).new('tank')
    pools = stub_const('OsCtld::DB::Pools', Class.new { def self.get_or_default(_name); end })
    users = stub_const('OsCtld::DB::Users', Class.new { def self.contains?(_name, _pool); end })
    user_class = stub_const('OsCtld::User', Class.new do
      attr_reader :name

      def initialize(_pool, name, load:)
        @name = name
      end
    end)
    allow(pools).to receive(:get_or_default).with('tank').and_return(pool)
    allow(users).to receive(:contains?).and_return(false)
    dataset = instance_double(OsCtl::Lib::Zfs::Dataset, on_pool?: true)
    cases = { 1 => ['ubuntu-24_04'], 2 => %w[ubuntu-24_04 ubuntu-lts arch] }.flat_map do |mode, variants|
      variants.flat_map do |variant|
        families = %w[interfaces dotnet go node hotspot graal-jvm native-image]
        families += ['dotnet-regression'] if variant == 'ubuntu-24_04'
        families.map { |family| [mode, variant, family] }
      end
    end

    with_tmpdir do |directory|
      allocator = actual_evaluator(directory, { 'allocator' => '' })
      invalid_old_names = 0
      ids = cases.map do |_mode, variant, family|
        id = allocator.get_container_id('rv')
        old_id = allocator.get_container_id("rv-#{variant}-#{family}")
        [id, old_id].each do |candidate|
          ctrc = Struct.new(:id, :pool, :dataset).new(candidate, pool, dataset)
          expect(OsCtld::Container::Builder.new(ctrc).valid?).to be(true), candidate
        end
        native_user = OsCtld::Commands::User::Create.new({ pool: 'tank', name: id }, {})
        expect(native_user.find).to be_a(user_class)
        expect(native_user.find.name).to eq(id)
        old_user = OsCtld::Commands::User::Create.new({ pool: 'tank', name: old_id }, {})
        begin
          old_user.find
        rescue OsCtld::CommandFailed => e
          expect(e.message).to include('invalid name')
          invalid_old_names += 1
        end
        id
      end
      expect(ids.length).to eq(30)
      expect(ids.uniq.length).to eq(30)
      expect(ids.map(&:length).uniq).to eq([7])
      expect(invalid_old_names).to eq(13)
    end
  end

  it 'retains the early full identity and admits a queued peer after a pre-submission failure' do
    with_tmpdir do |directory|
      commands = []
      prepare_guest(directory, commands)
      starts = 0
      allow(machine).to receive(:start) do |**|
        starts += 1
        raise 'boot unavailable before create' if starts == 1
      end
      bodies = {
        'failing' => "before(:suite) { runtime_setup(distro: 'ubuntu-lts', family: 'interfaces') }; describe('x') { it('unrun') {} }",
        'peer' => "before(:suite) { runtime_setup(distro: 'arch', family: 'node') }; describe('peer') { it('works') {} }"
      }
      results = actual_evaluator(directory, bodies).run
      expect(results.fetch('failing')).not_to be_successful
      expect(results.fetch('peer')).to be_successful
      identities = Dir[File.join(directory, 'runtime/*/identity.json')].map { |file| JSON.parse(File.read(file)) }
      failed = identities.find { |identity| identity.fetch('variant') == 'ubuntu-lts' }
      expect(failed.fetch('family')).to eq('interfaces')
      expect(failed.fetch('container_id')).to match(/\Arv-[0-9a-f]{4}\z/)
      expect(commands.grep(/ ct new /).length).to eq(1)
      expect(commands.grep(/\Aosctl ct del /).length).to eq(1)
      expect(commands.grep(/\Aosctl ct del /).first).not_to include(failed.fetch('container_id'))
      expect(machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)).to be_nil
    end
  end

  [
    ['failed creation and empty registry', RuntimeError, []],
    ['timed-out creation and empty registry', OsVm::TimeoutError, []],
    ['unparseable creation and malformed registry', JSON::ParserError, {}],
    ['failed creation and unavailable registry', RuntimeError, OsVm::MachineShellClosed.new('channel closed')]
  ].each do |name, error_class, registry|
    it "retains attempted ownership and blocks queued setup after #{name}" do
      with_tmpdir do |directory|
        commands = []
        original = error_class.new('creation outcome unknown')
        original.set_backtrace(['create.rb:19'])
        prepare_guest(directory, commands, fault: original, delete_error: RuntimeError.new('container not found'))
        allow(machine).to receive(:osctl_json) do |_command|
          raise registry if registry.is_a?(Exception)

          registry
        end
        body = "before(:suite) { runtime_setup(distro: 'arch', family: 'interfaces') }; describe('x') { it('unrun') {} }"
        evaluator = actual_evaluator(directory, { 'failing' => body, 'queued' => body })
        contexts = []
        allow(evaluator).to(receive(:clone).and_wrap_original do |clone|
          contexts << clone.call
          contexts.last
        end)
        results = evaluator.run
        expect(results.values).to all(be_failed)
        id = contexts.first.instance_variable_get(:@runtime_ct)
        expect(id).to match(/\Arv-[0-9a-f]{4}\z/)
        expect(original.backtrace).to eq(['create.rb:19'])
        expect(contexts.last.instance_variable_get(:@runtime_ct)).to be_nil
        expect(commands.grep(/ ct new /).length).to eq(1)
        expect(commands.grep(/\Aosctl ct del /)).to eq(["osctl ct del -f --prune #{id}"])
        expect(machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)).to include(id)
      end
    end
  end

  it 'keeps failed creation uncertain even when the subsequent native deletion succeeds' do
    with_tmpdir do |directory|
      commands = []
      prepare_guest(directory, commands, fault: RuntimeError.new('partial user allocation'))
      body = "before(:suite) { runtime_setup(distro: 'arch', family: 'interfaces') }; describe('x') { it('unrun') {} }"
      evaluator = actual_evaluator(directory, { 'failing' => body, 'queued' => body })
      expect(evaluator.run.values).to all(be_failed)
      expect(machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)).to include('creation outcome unverified')
      expect(commands.grep(/ ct new /).length).to eq(1)
      expect(commands.grep(/\Aosctl ct del /).length).to eq(1)
    end
  end

  it 'configures and records the bridge resolver before starting DHCP networking' do
    with_tmpdir do |directory|
      commands = []
      prepare_guest(directory, commands)
      allow(machine).to receive(:wait_until_container_online) { commands << 'network-ready' }
      body = "before(:suite) { runtime_setup(distro: 'arch', family: 'interfaces') }; describe('x') { it('works') {} }"
      evaluator = actual_evaluator(directory, { 'owned' => body })
      evaluator.send(:test_script, 'owned')
      id = commands.grep(/ ct new /).first.split.last
      resolver = "osctl ct set dns-resolver #{id} 192.168.1.1"
      expect(commands).to include("osctl ct netif new bridge --link lxcbr0 #{id} eth0", resolver)
      expect(commands.index(resolver)).to be < commands.index("osctl ct start #{id}")
      expect(commands.index("osctl ct start #{id}")).to be < commands.index('network-ready')
      expect(commands.grep(/netif (ip|addr)|--disable-dhcp|--enable-dhcp/)).to be_empty
      network = JSON.parse(File.read(File.join(directory, 'runtime', id, 'network-configuration.json')))
      expect(network.fetch('dns_resolvers')).to eq(['192.168.1.1'])
    end
  end

  it 'rejects a successful resolver setter whose receipt still has no resolver before starting' do
    with_tmpdir do |directory|
      commands = []
      prepare_guest(directory, commands)
      allow(machine).to receive(:osctl_json).and_return({ 'rootfs' => directory, 'dns_resolvers' => nil })
      body = "before(:suite) { runtime_setup(distro: 'arch', family: 'interfaces') }; describe('x') { it('unrun') {} }"
      evaluator = actual_evaluator(directory, { 'owned' => body })
      expect { evaluator.send(:test_script, 'owned') }.to raise_error(/bridge DNS resolver/)
      expect(commands.grep(/\Aosctl ct start /)).to be_empty
      expect(commands.grep(/\Aosctl ct del /).length).to eq(1)
    end
  end

  [false, true].each do |capture_fails|
    it "captures owned network evidence before cleanup and preserves readiness failure when capture fails=#{capture_fails}" do
      with_tmpdir do |directory|
        commands = []
        prepare_guest(directory, commands)
        original = OsVm::TimeoutError.new('DNS readiness failed')
        original.set_backtrace(['readiness.rb:7'])
        allow(machine).to receive(:wait_until_container_online).and_raise(original)
        allow(machine).to receive(:execute) do |command, **options|
          commands << command
          expect(options.fetch(:timeout)).to eq(25)
          raise 'diagnostic channel failed' if capture_fails

          [0, 'owned addresses routes resolver journal lease']
        end
        body = "before(:suite) { runtime_setup(distro: 'arch', family: 'interfaces') }; describe('x') { it('unrun') {} }"
        evaluator = actual_evaluator(directory, { 'owned' => body })
        expect { evaluator.send(:test_script, 'owned') }.to raise_error(original)
        expect(original.backtrace).to eq(['readiness.rb:7'])
        diagnostic = commands.find { |command| command.start_with?('timeout -k 2 20 osctl ct exec ') }
        argv = Shellwords.split(diagnostic)
        id = commands.grep(/ ct new /).first.split.last
        expect(argv[0, 9]).to eq(['timeout', '-k', '2', '20', 'osctl', 'ct', 'exec', id, '/bin/sh'])
        expect(argv.last).to include('ip -o addr', 'ip -4 route', 'readlink -f /etc/resolv.conf',
                                     'cat /etc/resolv.conf', 'networkctl', 'journalctl', '/run/systemd/netif/leases/*')
        expect(commands.index(diagnostic)).to be < commands.index("osctl ct del -f --prune #{id}")
        unless capture_fails
          expect(File.read(File.join(directory, 'runtime', id, 'network-readiness.log'))).to include('status: 0', 'owned addresses')
        end
      end
    end
  end

  [
    ['successful examples', '', "it('works') { expect(true).to eq(true) }", nil],
    ['post-setup receipt lookup', "{}.fetch('missing tool')", "it('unrun') { raise 'unrun' }", KeyError],
    ['compiler failure', "runtime_build(['/compiler'], timeout: 1, label: 'compile')", "it('unrun') { raise 'unrun' }", RuntimeError],
    ['before-context failure', '', "before(:context) { raise 'context fault' }; it('unrun') { raise 'unrun' }", RuntimeError],
    ['assertion failure', '', "it('fails') { expect(1).to eq(2) }", RuntimeError]
  ].each do |name, tail, examples, error|
    it "cleans the actual evaluator boundary after #{name}" do
      with_tmpdir do |directory|
        commands = []
        prepare_guest(directory, commands)
        if name == 'compiler failure'
          allow(machine).to receive(:execute).with(a_string_including('--supervise'), anything)
                                             .and_return([0, JSON.generate('status' => 1, 'timed_out' => false, 'runaway' => false)])
        end
        body = <<~RUBY
          before(:suite) do
            runtime_setup(distro: 'ubuntu-24_04', family: 'interfaces')
            #{tail}
          end
          describe('boundary') { #{examples} }
        RUBY
        evaluator = actual_evaluator(directory, { 'owned' => body })
        if error
          expect { evaluator.send(:test_script, 'owned') }.to raise_error(error)
        else
          evaluator.send(:test_script, 'owned')
        end
        deleted = commands.grep(/\Aosctl ct del -f --prune rv-[0-9a-f]{4}\z/)
        expect(deleted.length).to eq(1)
        evaluator.runtime_cleanup
        expect(commands.grep(/\Aosctl ct del /)).to eq(deleted)
      end
    end
  end

  it 'preserves partial setup error identity/backtrace when deletion also fails and retains ownership' do
    with_tmpdir do |directory|
      commands = []
      original = RuntimeError.new('original partial create fault')
      original.set_backtrace(['original-setup.rb:42'])
      prepare_guest(directory, commands, fault: original, delete_error: RuntimeError.new('delete refused'))
      body = "before(:suite) { runtime_setup(distro: 'ubuntu-24_04', family: 'interfaces') }; describe('x') { it('unrun') {} }"
      evaluator = actual_evaluator(directory, { 'owned' => body })

      expect do
        expect { evaluator.send(:test_script, 'owned') }.to raise_error(original)
      end.to output(/owned runtime cleanup incomplete.*delete refused/m).to_stderr
      expect(original.backtrace).to eq(['original-setup.rb:42'])
      expect(machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)).to include('delete refused')
      expect(evaluator.instance_variable_get(:@runtime_ct)).to match(/\Arv-[0-9a-f]{4}\z/)
    end
  end

  it 'fails a successful script when native deletion fails' do
    with_tmpdir do |directory|
      commands = []
      prepare_guest(directory, commands, delete_error: RuntimeError.new('delete refused'))
      body = "before(:suite) { runtime_setup(distro: 'ubuntu-24_04', family: 'interfaces') }; describe('x') { it('works') { expect(1).to eq(1) } }"
      evaluator = actual_evaluator(directory, { 'owned' => body })

      expect do
        expect { evaluator.send(:test_script, 'owned') }.to raise_error(/delete refused/)
      end.to output(/owned runtime cleanup incomplete/).to_stderr
      expect(evaluator.instance_variable_get(:@runtime_ct)).not_to be_nil
    end
  end

  it 'retains ownership and blocks later setup when the guest channel is unavailable' do
    allow(machine).to receive(:can_execute?).and_return(false)
    expect { context.runtime_cleanup }.to raise_error(/owned-container.*native cleanup unverified/)
    expect(context.instance_variable_get(:@runtime_ct)).to eq('owned-container')
    expect { context.runtime_setup(distro: 'ubuntu-24_04', family: 'go') }.to raise_error(/setup blocked/)
    expect(machine).not_to have_received(:succeeds)
  end

  it 'runs queued peer scripts after one setup tail fails without deleting their resources' do
    with_tmpdir do |directory|
      commands = []
      prepare_guest(directory, commands)
      bodies = {
        'failing' => "before(:suite) { runtime_setup(distro: 'ubuntu-24_04', family: 'go'); raise 'post-setup fault' }; describe('x') { it('unrun') {} }",
        'peer' => "before(:suite) { runtime_setup(distro: 'ubuntu-24_04', family: 'node') }; describe('peer') { it('runs') { expect(2).to eq(2) } }"
      }
      evaluator = actual_evaluator(directory, bodies)
      results = evaluator.run
      expect(results.fetch('failing')).not_to be_successful
      expect(results.fetch('peer')).to be_successful
      deleted = commands.grep(/\Aosctl ct del /)
      expect(deleted.length).to eq(2)
      identities = deleted.map do |command|
        JSON.parse(File.read(File.join(directory, 'runtime', command.split.last, 'identity.json')))
      end
      expect(identities.map { |identity| identity.fetch('family') }).to eq(%w[go node])
      expect(deleted.uniq.length).to eq(2)
    end
  end

  it 'resets v1 cpus to the online mask after a constrained case, including fractional quota' do
    source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb')).gsub('@CGROUP_VERSION@', '1')
    context.instance_eval(source)
    cpus = '2-3'
    snapshot = controller_fixture(:constrained, v2: false)
    allow(machine).to receive(:osctl_json) { snapshot.fetch('identity') }
    allow(machine).to receive(:succeeds) do |command, **|
      if command.include?('cgparams set owned-container cpuset.cpus')
        cpus = command.split.last
        raise 'offline CPU mask rejected' unless %w[0-3 2-3].include?(cpus)
      end
      [0, controller_reply(command, snapshot)]
    end
    %i[constrained unlimited quota150].each do |mode|
      snapshot = controller_fixture(mode, v2: false)
      context.runtime_limits(mode)
      actual = context.runtime_snapshot
      expect { context.runtime_verify_limits(actual, mode, 1024) }.not_to raise_error
      expect(cpus).to eq(mode == :constrained ? '2-3' : '0-3')
    end
    expect(machine).not_to have_received(:all_succeed).with(a_string_including('cgparams unset'), any_args)
  end

  it 'keeps v1 memsw units distinct from v2 swap bytes' do
    source = File.read(File.join(REPO_ROOT, 'tests/suite/runtime-virtualization/common.rb')).gsub('@CGROUP_VERSION@', '1')
    context.instance_eval(source)
    snapshot = controller_fixture(:constrained, v2: false)
    row = snapshot.fetch('controllers').fetch('memory')
    row.fetch('host').fetch(row.fetch('base'))['memory.memsw.limit_in_bytes'] = '0'
    expect { context.runtime_verify_limits(snapshot, :constrained, 1024) }.to raise_error(/swap controller mismatch/)
  end

  it 'blocks queued allocation after failed deletion while an existing peer finishes untouched' do
    with_tmpdir do |directory|
      commands = []
      peer_ready = Queue.new
      release_peer = Queue.new
      results_ready = Queue.new
      delete_error = lambda do |command|
        identity = JSON.parse(File.read(File.join(directory, 'runtime', command.split.last, 'identity.json')))
        RuntimeError.new('go cleanup refused') if identity.fetch('family') == 'go'
      end
      prepare_guest(directory, commands, delete_error:)
      allow(machine).to receive(:succeeds).with('peer-ready') {
        peer_ready << true
        release_peer.pop
        [0, '']
      }
      allow(machine).to receive(:succeeds).with('wait-peer') {
        peer_ready.pop
        [0, '']
      }
      bodies = {
        'failing' => "before(:suite) { runtime_setup(distro: 'ubuntu-24_04', family: 'go'); machine.succeeds('wait-peer'); raise 'body fault' }; describe('x') { it('unrun') {} }",
        'peer' => "before(:suite) { runtime_setup(distro: 'ubuntu-24_04', family: 'node'); machine.succeeds('peer-ready') }; describe('peer') { it('works') { expect(true).to eq(true) } }",
        'queued' => "before(:suite) { runtime_setup(distro: 'ubuntu-24_04', family: 'hotspot') }; describe('queued') { it('unrun') {} }"
      }
      evaluator = actual_evaluator(directory, bodies, jobs: 2)
      worker = Thread.new do
        evaluator.run do |event|
          results_ready << event.test_script.name if event.is_a?(TestRunner::TestScriptResult)
        end
      end
      begin
        Timeout.timeout(5) { loop { break if results_ready.pop == 'queued' } }
        expect(commands.grep(/ ct new /).length).to eq(2)
        deleted = commands.grep(/\Aosctl ct del /)
        expect(deleted.length).to eq(1)
        reason = machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)
        expect(reason).to include(deleted.first.split.last, 'go cleanup refused')
      ensure
        release_peer << true
        worker.join
      end
      results = worker.value
      expect(results.fetch('peer')).to be_successful
      expect(results.fetch('queued')).not_to be_successful
      deleted = commands.grep(/\Aosctl ct del /)
      expect(deleted.length).to eq(2)
      expect(deleted.uniq.length).to eq(2)
    end
  end

  context 'with the native probe', :native_probe do
    let(:probe_directory) { Dir.mktmpdir('runtime-probe-spec-') }
    let(:probe) { compile_probe('probe.c') }
    let(:parser) { compile_probe('probe_test.c') }

    after { FileUtils.remove_entry(probe_directory) }

    def compile_probe(file)
      source = File.join(REPO_ROOT, 'tests/suite/runtime-virtualization', file)
      output = File.join(probe_directory, File.basename(file, '.c'))
      stdout, stderr, status = Open3.capture3('cc', '-O2', '-Wall', '-Wextra', '-Werror', source, '-o', output)
      raise "probe compilation failed: #{stdout}#{stderr}" unless status.success?

      output
    end

    it 'excludes aggregate and malformed proc/stat rows while keeping numbered CPUs' do
      path = File.join(probe_directory, 'stat')
      File.write(path, "cpu 100 200 300\ncpu0 12 23 34\ncpu1 4 5 6\nintr 12\ncpu 999\ncpufoo 8\n")
      stdout, stderr, status = Open3.capture3(parser, path)
      expect(status).to be_success, stderr
      expect(JSON.parse(stdout)).to eq([0, 1])
    end

    it 'counts same-group main/helper threads at N and N+1, excludes a peer, and reaps TERM or KILL outcomes' do
      fixture = File.join(probe_directory, 'task-fixture')
      # Three threads in the main process plus one child = four OS tasks.
      # No proc redirection: the production supervisor samples real Threads.
      source = <<~'C'
        #include <fcntl.h>
        #include <pthread.h>
        #include <signal.h>
        #include <stdio.h>
        #include <stdlib.h>
        #include <sys/wait.h>
        #include <unistd.h>
        static volatile sig_atomic_t stopped;
        static int marker, ignore_term;
        static void term(int signal) {
          (void)signal;
          ssize_t written = write(marker, "TERM\n", 5);
          (void)written;
          if (!ignore_term) stopped = 1;
        }
        static void *thread(void *unused) {
          (void)unused;
          while (!stopped) usleep(1000);
          return NULL;
        }
        int main(int argc, char **argv) {
          if (argc != 4) return 2;
          ignore_term = atoi(argv[3]);
          marker = open(argv[2], O_WRONLY | O_CREAT | O_TRUNC, 0600);
          if (marker < 0) return 2;
          pid_t child = fork();
          if (child < 0) return 2;
          if (!child) {
            if (ignore_term) signal(SIGTERM, SIG_IGN);
            for (;;) pause();
          }
          signal(SIGTERM, term);
          FILE *pids = fopen(argv[1], "w");
          if (!pids) return 2;
          fprintf(pids, "%ld %ld\n", (long)getpid(), (long)child);
          fclose(pids);
          pthread_t workers[2];
          for (int i = 0; i < 2; ++i)
            if (pthread_create(&workers[i], NULL, thread, NULL)) return 2;
          if (ignore_term) {
            while (!stopped) usleep(1000);
          } else {
            for (int i = 0; i < 250 && !stopped; ++i) usleep(1000);
          }
          stopped = 1;
          for (int i = 0; i < 2; ++i) pthread_join(workers[i], NULL);
          kill(child, SIGTERM);
          waitpid(child, NULL, 0);
          puts("{\"completed\":true,\"checksum\":95907041880}");
          return 0;
        }
      C
      stdout, stderr, status = Open3.capture3('cc', '-O2', '-Wall', '-Wextra', '-Werror', '-pthread', '-x', 'c', '-', '-o', fixture, stdin_data: source)
      expect(status).to be_success, stdout + stderr
      peer = Process.spawn('sleep', '30', pgroup: true)
      begin
        # The exact-four case also proves the observer and unrelated peer are
        # excluded. A TERM-cooperative zero exit must keep runaway sticky;
        # ignoring TERM exercises the unchanged five-second KILL escalation.
        [[4, false, 0], [3, false, 0], [3, true, 137]].each_with_index do |(limit, ignore_term, expected_status), i|
          prefix = File.join(probe_directory, "tasks-#{i}")
          pids = "#{prefix}.pids"
          marker = "#{prefix}.term"
          supervisor = Process.spawn(probe, '--supervise', '2', '12', limit.to_s, '0', prefix, probe_directory,
                                     '--', fixture, pids, marker, ignore_term ? '1' : '0', out: "#{prefix}.json")
          begin
            _pid, status = Timeout.timeout(12) { Process.wait2(supervisor) }
            supervisor = nil
            expect(status).to be_success
            result = JSON.parse(File.read("#{prefix}.json"))
            expect(result).to include('status' => expected_status, 'task_peak' => 4, 'runaway' => (limit < 4),
                                      'cancelled' => false, 'timed_out' => false, 'memory_exceeded' => false, 'truncated' => false)
            expect(File.read(marker)).to eq(limit < 4 ? "TERM\n" : '')
            expect(result.fetch('elapsed_seconds')).to be >= 5 if ignore_term
            expect(JSON.parse(result.fetch('stdout'))).to include('completed' => true, 'checksum' => 95_907_041_880) unless ignore_term
            File.read(pids).split.each { |pid| expect(File.exist?("/proc/#{pid}")).to be(false) }
            expect(Process.getpgid(peer)).to eq(peer)
            puts JSON.generate('native_task_limit' => limit, 'ignore_term' => ignore_term, 'result' => result,
                               'owned_pids_absent' => true, 'peer_alive' => true)
          ensure
            if supervisor
              Process.kill('TERM', supervisor)
              Timeout.timeout(8) { Process.wait(supervisor) }
            end
          end
        end
      ensure
        Process.kill('TERM', peer)
        Process.wait(peer)
      end
    end

    it 'handles TERM by terminating and reaping the actual child and grandchild before returning' do
      prefix = File.join(probe_directory, 'cancel')
      pid_file = File.join(probe_directory, 'children')
      child_script = "sleep 30 & echo $$ $! > #{Shellwords.escape(pid_file)}; wait"
      output = File.join(probe_directory, 'observer.json')
      supervisor = Process.spawn(probe, '--supervise', '2', '30', '128', '0', prefix, probe_directory,
                                 '--', '/bin/sh', '-c', child_script, out: output)
      begin
        Timeout.timeout(5) { sleep(0.01) until File.exist?(pid_file) && File.read(pid_file).split.length == 2 }
        children = File.read(pid_file).split.map(&:to_i)
        Process.kill('TERM', supervisor)
        _pid, status = Timeout.timeout(10) { Process.wait2(supervisor) }
        supervisor = nil
        expect(status).to be_success
        result = JSON.parse(File.read(output))
        expect(result.fetch('cancelled')).to be(true)
        expect(result.fetch('status')).to eq(143)
        children.each { |pid| expect(File.exist?("/proc/#{pid}")).to be(false) }
      ensure
        if supervisor
          Process.kill('KILL', supervisor)
          Process.wait(supervisor)
        end
      end
    end
  end
end
