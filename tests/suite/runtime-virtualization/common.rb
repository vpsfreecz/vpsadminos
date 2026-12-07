require 'cgi'
require 'fileutils'
require 'json'
require 'shellwords'

# Each script is evaluated on its own cloned TestEvaluator. Keep its ownership
# here, rather than in shared machine state or a worker-number namespace.
extend(Module.new do
  def runtime_source_dir
    '/opt/runtime-test/source'
  end

  def runtime_work_dir
    '/opt/runtime-test/work'
  end

  def runtime_output_dir
    '/opt/runtime-test/output'
  end

  def runtime_require_quiescence
    raise "runtime owner blocked by uncertain capture: #{@runtime_capture_failure}" if @runtime_capture_failure
  end

  def runtime_exec(argv, timeout: 60)
    runtime_require_quiescence
    machine.succeeds(Shellwords.join(['osctl', 'ct', 'exec', @runtime_ct, *argv]), timeout:)[1]
  end

  def runtime_save(name, content)
    File.write(File.join(@runtime_host_output, name), content)
  end

  def runtime_setup(distro:, family:)
    # Scripts clone the evaluator but share the same Machine object. MRI makes
    # publishing this immutable reason one atomic reference assignment. An
    # already-started peer finishes; later setup acquires no further resources.
    failure = machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)
    raise "runtime suite setup blocked by incomplete cleanup: #{failure}" if failure

    selection = {
      'ubuntu-lts' => %w[ubuntu lts],
      'ubuntu-24_04' => ['ubuntu', '24.04'],
      'arch' => %w[arch latest]
    }.fetch(distro)
    @runtime_ct = get_container_id('rv')
    @runtime_create_attempted = false
    @runtime_sequence = 0
    @runtime_host_output = File.join(File.dirname(machine.send(:console_log_path)), 'runtime', @runtime_ct)
    FileUtils.mkdir_p(@runtime_host_output)
    runtime_save('identity.json', JSON.pretty_generate({ variant: distro, family:, container_id: @runtime_ct }))
    machine.start(wait_for_boot: true)
    machine.wait_for_osctl_pool('tank')
    host = runtime_host_interfaces
    raise "wrong host possible/online topology: #{host.inspect}" unless host.values_at('possible', 'online') == %w[0-255 0-3]

    @runtime_host_possible = host.fetch('possible')
    release = machine.succeeds('uname -r')[1].strip
    raise "expected stable kernel @KERNEL_VERSION@, got #{release}" unless release == '@KERNEL_VERSION@'

    create = Shellwords.join(['osctl', 'ct', 'new', '--distribution', selection[0], '--version', selection[1], @runtime_ct])
    begin
      @runtime_create_attempted = true
      machine.succeeds(create, timeout: 600)
    rescue StandardError => e
      # Registry absence cannot exclude partial implicit-user allocation.
      machine.instance_variable_set(:@runtime_virtualization_cleanup_failure, "#{@runtime_ct}: creation outcome unverified: #{e.message}".freeze)
      raise
    end
    runtime_save('image.json', JSON.pretty_generate({
      variant: distro, requested_distribution: selection[0], requested_version: selection[1],
      resolved: machine.osctl_json("ct show #{@runtime_ct}"), kernel_release: release,
      kernel_source: '@KERNEL_REVISION@', cgroup_version: '@CGROUP_VERSION@'.to_i,
      source_archive: '@SOURCE_ARCHIVE@', host_probe: '@HOST_PROBE@', source_revision: ENV.fetch('TEST_RUNNER_REPO_REV', nil)
    }))
    machine.all_succeed(
      "osctl ct unset start-menu #{@runtime_ct}",
      "osctl ct netif new bridge --link lxcbr0 #{@runtime_ct} eth0",
      Shellwords.join(['osctl', 'ct', 'set', 'dns-resolver', @runtime_ct, '192.168.1.1'])
    )
    network = machine.osctl_json("ct show #{@runtime_ct}")
    runtime_save('network-configuration.json', JSON.pretty_generate(network))
    raise 'bridge DNS resolver was not configured' unless network.fetch('dns_resolvers') == ['192.168.1.1']

    runtime_limits(:setup)
    machine.succeeds("osctl ct start #{@runtime_ct}", timeout: 180)
    machine.wait_for_osctl_container(@runtime_ct)
    begin
      machine.wait_until_container_online(@runtime_ct, timeout: 120)
    rescue StandardError
      begin
        runtime_network_diagnostics
      rescue StandardError => e
        warn "network evidence incomplete for #{@runtime_ct}: #{e.message}"
      end
      raise
    end
    setup = runtime_snapshot
    runtime_save('setup-controllers.json', JSON.pretty_generate(setup))
    runtime_verify_limits(setup, :setup, 2048)
    runtime_exec(['/bin/mkdir', '-p', runtime_source_dir, runtime_work_dir, runtime_output_dir])
    # One immutable archive path in the VM, copied to a script-owned destination.
    archive = "/tmp/#{@runtime_ct}-sources.tar"
    machine.succeeds(Shellwords.join(['cp', '@SOURCE_ARCHIVE@', archive]))
    root = machine.osctl_json("ct show #{@runtime_ct}").fetch('rootfs')
    machine.succeeds(Shellwords.join(['cp', archive, "#{root}/opt/runtime-test/sources.tar"]))
    machine.succeeds(Shellwords.join(['rm', '-f', archive]))
    runtime_exec(['/bin/tar', '-xf', '/opt/runtime-test/sources.tar', '-C', runtime_source_dir])
    runtime_exec(['/bin/chmod', '-R', 'a-w', runtime_source_dir])
    install = ['/bin/bash', File.join(runtime_source_dir, 'install.sh'), selection[0], family, '/opt/runtime-test/install']
    status, output = machine.execute(Shellwords.join(['osctl', 'ct', 'exec', @runtime_ct, 'timeout', '-k', '10', '900', *install]), timeout: 930)
    runtime_save('installation.log', output)
    raise "setup installation failed: #{distro}/#{family}: status=#{status}" unless status == 0

    receipt = JSON.parse(runtime_exec(['cat', '/opt/runtime-test/install/install.json']))
    if distro == 'ubuntu-24_04' && receipt.fetch('os_release').fetch('VERSION_ID') != '24.04'
      raise 'explicit Ubuntu 24.04 image resolved to another release'
    end

    runtime_save('installation.json', JSON.pretty_generate(receipt))
    runtime_save('os-release', runtime_exec(['cat', '/etc/os-release']))
    runtime_save('image-identity.json', JSON.pretty_generate(machine.osctl_json("ct show #{@runtime_ct}")))
    runtime_exec(['cc', '-O2', '-Wall', '-Wextra', '-Werror', '-o', File.join(runtime_work_dir, 'probe'), File.join(runtime_source_dir, 'probe.c')], timeout: 60)
    receipt
  end

  def runtime_network_diagnostics
    runtime_require_quiescence
    script = <<~'SH'
      set +e
      printf '\n--- addresses and routes ---\n'
      ip -o addr show dev eth0
      ip -4 route show table all
      printf '\n--- resolver file and symlink ---\n'
      ls -l /etc/resolv.conf
      readlink -f /etc/resolv.conf
      cat /etc/resolv.conf
      printf '\n--- networkd state and journal ---\n'
      networkctl --no-pager status eth0
      journalctl --no-pager -n 50 -u systemd-networkd.service
      printf '\n--- DHCP leases ---\n'
      for file in /run/systemd/netif/leases/* /var/lib/dhcp/*.leases; do
        [ -f "$file" ] || continue
        printf '\n%s\n' "$file"
        head -c 8192 "$file"
      done
    SH
    command = ['timeout', '-k', '2', '20', 'osctl', 'ct', 'exec', @runtime_ct, '/bin/sh', '-c', script]
    status, output = machine.execute(Shellwords.join(command), timeout: 25)
    runtime_save('network-readiness.log', "status: #{status}\n#{output}")
  end

  def runtime_limits(mode, memory_mib: 1024)
    runtime_require_quiescence
    machine.all_succeed(
      "osctl ct unset cpu-limit #{@runtime_ct}",
      "osctl ct unset memory #{@runtime_ct}"
    )
    if mode == :unlimited && '@CGROUP_VERSION@'.to_i == 2
      machine.succeeds("osctl ct cgparams set -v 2 #{@runtime_ct} memory.swap.max max")
    end
    if mode != :unlimited
      memory = mode == :setup ? 2048 : memory_mib
      machine.succeeds("osctl ct set memory #{@runtime_ct} #{memory * 1024 * 1024} 0")
    end
    # v1's unset reset writes "all", which includes offline possible CPUs.
    # Set the validated host-online mask explicitly so a previous cpuset cannot
    # survive a rejected reset on this 256-possible/four-online fixture.
    cpus = %i[setup cpuset constrained].include?(mode) ? '2-3' : '0-3'
    machine.succeeds("osctl ct cgparams set #{@runtime_ct} cpuset.cpus #{cpus}")
    quota = { quota150: 150, constrained: 200 }[mode]
    machine.succeeds("osctl ct set cpu-limit #{@runtime_ct} #{quota}") if quota
  end

  # One native exec stays alive until its physical host rows have been read.
  # The independent guest deadline also bounds a lost CLI/host connection.
  def runtime_capture(guest_view, capture, controllers, fields:, init_pid:, init_ticks:, init_membership:, pid_namespace:, namespace:,
                      guest_seconds: 30, host_seconds: 45, outer_seconds: 60)
    runtime_require_quiescence
    raise 'invalid native capture identity' unless init_ticks.match?(/\A[1-9][0-9]*\z/) && pid_namespace.match?(/\Apid:\[\d+\]\z/) && namespace.match?(/\Acgroup:\[\d+\]\z/)

    @runtime_capture_sequence = (@runtime_capture_sequence || 0) + 1
    token = "#{@runtime_ct}-#{@runtime_capture_sequence}"
    guest = <<~SH
      set -eu
      trap 'exit 143' TERM
      trap 'exit 130' INT
      trap 'status=$?; printf "capture_guest_exit\\t%s\\t%s\\n" "$$" "$status"' EXIT
      printf 'capture_guest_pid\\t%s\\n' "$$"
      printf 'capture_pid_namespace\\t'; readlink /proc/$$/ns/pid
      #{guest_view}
      printf 'capture_ready\\t%s\\n' #{Shellwords.escape(token)}
      IFS= read -r release || exit 65
      [ "$release" = #{Shellwords.escape(token)} ] || exit 65
    SH
    reads = controllers.map do |controller, row|
      match = controller == 'unified' ? '$1 == "0" && $2 == ""' : "$2 ~ /(^|,)#{controller.split(',').first}(,|$)/"
      <<~SH
        relative=$(awk -F '\\t' #{Shellwords.escape("$1 == \"member\" && $2 == \"#{controller}\" {n++; p=$3} END {if(n != 1) exit 1; print p}")} "$tmp/guest")
        [[ "$relative" = / || "$relative" =~ ^(/[a-zA-Z0-9_.-]+)+$ ]] || exit 1
        case "$relative/" in */../*|*/./*) exit 1;; esac
        actual=$(printf '%s\\n' "$membership" | awk -F: #{Shellwords.escape("#{match} {n++; p=$3} END {if(n != 1) exit 1; print p}")})
        expected=#{Shellwords.escape(row.fetch('root'))}
        [ "$relative" = / ] || expected="$expected$relative"
        [ "$actual" = "$expected" ] || { echo 'physical task membership differs' >&2; exit 1; }
        printf 'physical_member\\t%s\\t%s\\n' #{Shellwords.escape(controller)} "$actual"
        capture host #{Shellwords.escape(controller)} #{Shellwords.escape(row.fetch('private_root'))} "$actual" #{Shellwords.escape(fields.join(' '))}
      SH
    end.join
    script = <<~SH
      set -euo pipefail
      capture_started=$SECONDS
      # Wrapper-relative, coarse Bash seconds: boundary diagnostics only, never
      # completion proof. No timer process or change to the native stderr bytes.
      capture_phase() {
        printf 'capture_phase\\t%s\\t%s\\tbash_seconds_elapsed_coarse\\t%s\\t%s\\n' "$1" "$2" "$((SECONDS - capture_started))" "$3" || :
      }
      #{capture}
      tmp=$(mktemp -d #{Shellwords.escape("/tmp/#{token}.XXXXXX")})
      child=; writer=; reader=; physical_pid=; ticks=; releasing=0
      finish() {
        primary=$?
        trap - EXIT
        trap '' INT TERM
        set +e
        capture_phase finish entry "$primary"
        [ "$releasing" = 1 ] || capture_phase release_reap entry unavailable
        [ -z "$writer" ] || exec {writer}>&-
        if [ -n "$reader" ]; then
          cat <&"$reader" | tee -a "$tmp/guest"
          exec {reader}<&-
        fi
        status=1
        [ -z "$child" ] || { wait "$child"; status=$?; }
        ended=$(awk -F '\\t' '$1 == "capture_guest_exit" {n++; pid=$2; s=$3} END {if(n == 1) print pid " " s}' "$tmp/guest")
        started=$(awk -F '\\t' '$1 == "capture_guest_pid" {n++; pid=$2} END {if(n == 1) print pid}' "$tmp/guest")
        reaped=0
        [ -n "$child" ] || { reaped=1; status=0; }
        if [[ "$started" =~ ^[1-9][0-9]*$ ]] && { [ "$ended" = "$started $status" ] || { [ "$status" = 124 ] && [ "$ended" = "$started 143" ]; }; }; then
          reaped=1
          if [ -n "$physical_pid" ] && [ -r "/proc/$physical_pid/stat" ]; then
            current=$(startticks "$physical_pid")
            [ "$current" != "$ticks" ] || reaped=0
          fi
        fi
        printf 'capture_status\\t%s\\ncapture_reaped\\t%s\\n' "$status" "$reaped"
        printf 'capture_stderr\\t'; base64 -w 0 "$tmp/error"; printf '\\n'
        capture_phase release_reap exit "$status"
        capture_phase final_cleanup entry unavailable
        cleanup_status=0
        rm -f -- "$tmp/in" "$tmp/out" "$tmp/error" "$tmp/guest" "$tmp/mapping" "$tmp/mapping-error" || cleanup_status=$?
        if [ "$cleanup_status" = 0 ]; then rmdir -- "$tmp" || cleanup_status=$?; fi
        if [ "$cleanup_status" != 0 ]; then
          [ "$primary" != 0 ] || primary=1
        fi
        capture_phase final_cleanup exit "$cleanup_status"
        [ "$primary" != 0 ] || primary=$status
        [ "$reaped" = 1 ] || { [ "$primary" != 0 ] || primary=1; }
        capture_phase finish exit "$primary"
        exit "$primary"
      }
      startticks() {
        stat=$(cat "/proc/$1/stat") || return 1
        stat=${stat##*) }
        set -- $stat
        printf '%s\\n' "${20}"
      }
      check_identity() {
        [ "$(startticks #{init_pid})" = #{Shellwords.escape(init_ticks)} ] || return 1
        [ "$(readlink /proc/#{init_pid}/ns/pid)" = #{Shellwords.escape(pid_namespace)} ] || return 1
        [ "$(readlink /proc/#{init_pid}/ns/cgroup)" = #{Shellwords.escape(namespace)} ] || return 1
        [ "$(cat /proc/#{init_pid}/cgroup)" = #{Shellwords.escape(init_membership)} ] || return 1
        [ "$(startticks "$physical_pid")" = "$ticks" ] || return 1
        [ "$(readlink /proc/$physical_pid/ns/pid)" = #{Shellwords.escape(pid_namespace)} ] || return 1
        [ "$(readlink /proc/$physical_pid/ns/cgroup)" = #{Shellwords.escape(namespace)} ] || return 1
        [ "$(awk '/^NSpid:/ {print $NF}' /proc/$physical_pid/status)" = "$guest_pid" ] || return 1
        [ "$(cat /proc/$physical_pid/cgroup)" = "$membership" ] || return 1
      }
      trap finish EXIT
      trap 'capture_phase trap_INT entry 130; exit 130' INT
      trap 'capture_phase trap_TERM entry 143; exit 143' TERM
      : > "$tmp/guest"; : > "$tmp/error"
      mkfifo "$tmp/in" "$tmp/out"
      #{Shellwords.join(['osctl', 'ct', 'exec', @runtime_ct, 'timeout', '-k', '2', guest_seconds.to_s, '/bin/bash', '-c', guest])} < "$tmp/in" > "$tmp/out" 2> "$tmp/error" &
      child=$!
      exec {writer}> "$tmp/in"
      exec {reader}< "$tmp/out"
      ready=0
      while IFS= read -r line <&"$reader"; do
        printf '%s\\n' "$line" | tee -a "$tmp/guest"
        if [ "$line" = $'capture_ready\\t'#{Shellwords.escape(token)} ]; then ready=1; break; fi
      done
      [ "$ready" = 1 ] || { echo 'capture ended before ready' >&2; exit 1; }
      guest_pid=$(awk -F '\\t' '$1 == "capture_guest_pid" {n++; p=$2} END {if(n != 1) exit 1; print p}' "$tmp/guest")
      guest_ns=$(awk -F '\\t' '$1 == "capture_pid_namespace" {n++; p=$2} END {if(n != 1) exit 1; print p}' "$tmp/guest")
      [[ "$guest_pid" =~ ^[1-9][0-9]*$ ]] && [ "$guest_ns" = #{Shellwords.escape(pid_namespace)} ]
      # Native cgroup selection also includes helpers outside the CT PID ns.
      # Their ctpid is rendered as "-"; retain the exact table before parsing it.
      capture_phase mapping entry unavailable
      mapping_status=0
      osctl ct ps -H -o pid,ctpid #{Shellwords.escape("tank:#{@runtime_ct}")} > "$tmp/mapping" 2> "$tmp/mapping-error" || mapping_status=$?
      printf 'capture_mapping_status\\t%s\\n' "$mapping_status"
      printf 'capture_mapping_stdout\\t'; base64 -w 0 "$tmp/mapping"; printf '\\n'
      printf 'capture_mapping_stderr\\t'; base64 -w 0 "$tmp/mapping-error"; printf '\\n'
      capture_phase mapping exit "$mapping_status"
      if [ "$mapping_status" != 0 ]; then
        printf 'capture_mapping_outcome\\tcommand_failed\\n'
        echo 'native task mapping command failed' >&2
        exit "$mapping_status"
      fi
      mapping_result=0
      physical_pid=$(awk -v p="$guest_pid" '
        NF && (NF != 2 || $1 !~ /^[1-9][0-9]*$/ || ($2 != "-" && $2 !~ /^[1-9][0-9]*$/)) {bad=1; next}
        NF && $2 != "-" && $2 == p {n++; id=$1}
        END {if(bad) exit 2; if(n == 0) exit 3; if(n != 1) exit 4; print id}
      ' "$tmp/mapping") || mapping_result=$?
      case "$mapping_result" in
        0) outcome=matched;;
        2) outcome=malformed;;
        3) outcome=missing;;
        4) outcome=duplicate;;
        *) outcome=parser_failed;;
      esac
      printf 'capture_mapping_outcome\\t%s\\n' "$outcome"
      [ "$mapping_result" = 0 ] || { echo "native task mapping $outcome" >&2; exit "$mapping_result"; }
      capture_phase physical_read entry unavailable
      ticks=$(startticks "$physical_pid")
      membership=$(cat /proc/$physical_pid/cgroup)
      check_identity || { echo 'capture identity changed' >&2; exit 1; }
      printf 'capture_host_pid\\t%s\\ncapture_startticks\\t%s\\n' "$physical_pid" "$ticks"
      #{reads}
      check_identity || { echo 'capture identity changed' >&2; exit 1; }
      capture_phase physical_read exit 0
      releasing=1
      capture_phase release_reap entry unavailable
      printf '%s\\n' #{Shellwords.escape(token)} >&"$writer"
    SH
    begin
      status, output = machine.execute(Shellwords.join(['timeout', '-k', '5', host_seconds.to_s, 'bash', '-c', script]), timeout: outer_seconds)
      completed = output.lines.count { |line| line == "capture_reaped\t1\n" } == 1
      raise "native controller capture failed (#{status}): #{output}" unless status == 0 && completed

      proof = {}
      records = output.lines.reject do |line|
        if line.start_with?("capture_phase\t")
          _key, phase, event, clock, elapsed, phase_status, *extra = line.chomp.split("\t", -1)
          phases = %w[mapping physical_read release_reap final_cleanup finish trap_INT trap_TERM]
          unless extra.empty? && phases.include?(phase) && %w[entry exit].include?(event) &&
                 (!phase.start_with?('trap_') || event == 'entry') && clock == 'bash_seconds_elapsed_coarse' &&
                 elapsed&.match?(/\A[0-9]+\z/) && phase_status&.match?(/\A(?:[0-9]+|unavailable)\z/)
            raise 'malformed capture phase diagnostic'
          end

          next true
        end
        next false unless line.start_with?('capture_')

        key, *values = line.chomp.split("\t", -1)
        unless %w[capture_guest_pid capture_pid_namespace capture_ready capture_host_pid capture_startticks capture_guest_exit capture_status capture_reaped capture_stderr capture_mapping_status capture_mapping_stdout capture_mapping_stderr capture_mapping_outcome].include?(key)
          raise 'unknown capture receipt'
        end
        raise 'duplicate capture receipt' if proof.has_key?(key)

        proof[key] = values
        true
      end.join
      raise 'incomplete capture identity' unless %w[capture_guest_pid capture_host_pid capture_startticks].all? { |key| proof.fetch(key).one? && proof.fetch(key).first.match?(/\A[1-9][0-9]*\z/) }
      raise 'capture PID namespace differs' unless proof.fetch('capture_pid_namespace') == [pid_namespace]
      raise 'capture ready token differs' unless proof.fetch('capture_ready') == [token]
      raise 'malformed capture stderr' unless proof.fetch('capture_stderr').one?
      raise 'capture mapping differs' unless proof.fetch('capture_mapping_status') == ['0'] && proof.fetch('capture_mapping_outcome') == ['matched']
      raise 'malformed capture mapping output' unless %w[capture_mapping_stdout capture_mapping_stderr].all? { |key| proof.fetch(key).one? }
      raise 'capture completion differs' unless proof.fetch('capture_status') == ['0'] && proof.fetch('capture_guest_exit') == [proof.fetch('capture_guest_pid').first, '0']

      [records, proof]
    rescue StandardError, Interrupt => e
      unless completed
        @runtime_capture_failure ||= "#{@runtime_ct}: native capture completion unverified: #{e.message}".freeze
        unless machine.instance_variable_get(:@runtime_virtualization_cleanup_failure)
          machine.instance_variable_set(:@runtime_virtualization_cleanup_failure, @runtime_capture_failure)
        end
      end
      raise
    end
  end

  # A task's cgroup files can omit inherited CPU controllers, and the guest
  # mount hides the configured base above its namespace root. Keep both views.
  def runtime_snapshot
    runtime_require_quiescence
    metadata = machine.osctl_json("ct show #{@runtime_ct}")
    base = runtime_owned_base(metadata).delete_prefix('/')
    delegated = "#{base}/user-owned"
    pid = Integer(metadata.fetch('init_pid'))
    raise 'invalid native init PID' unless pid > 0

    membership_raw = machine.succeeds("cat /proc/#{pid}/cgroup")[1].strip
    membership = membership_raw.lines.map { |line| line.strip.split(':', 3) }
    init_ticks = machine.succeeds("cat /proc/#{pid}/stat")[1].sub(/\A.*\) /, '').split.fetch(19)
    pid_namespace = machine.succeeds("readlink /proc/#{pid}/ns/pid")[1].strip
    mounts = machine.succeeds("cat /proc/#{pid}/mountinfo")[1].lines.map(&:split)
    namespace = machine.succeeds("readlink /proc/#{pid}/ns/cgroup")[1].strip
    v2 = '@CGROUP_VERSION@'.to_i == 2
    fields = if v2
               %w[cgroup.controllers cgroup.subtree_control cpu.max cpuset.cpus cpuset.cpus.effective memory.max memory.swap.max memory.current memory.peak memory.events]
             else
               %w[cpu.cfs_quota_us cpu.cfs_period_us cpuset.cpus memory.limit_in_bytes memory.memsw.limit_in_bytes memory.usage_in_bytes memory.failcnt]
             end
    controllers = (v2 ? ['unified'] : %w[cpu,cpuacct cpuset memory]).to_h do |controller|
      mount = mounts.find do |row|
        separator = row.index('-')
        separator && if v2
                       row[4] == '/sys/fs/cgroup' && row[separator + 1] == 'cgroup2'
                     else
                       row[separator + 1] == 'cgroup' && row[separator + 3].split(',').include?(controller.split(',').first)
                     end
      end
      raise "missing native #{controller} mount" unless mount

      root = mount[3]
      runtime_cgroup_parts(root)
      raise 'namespace root outside exact container' unless root == "/#{delegated}/lxc.payload.#{@runtime_ct}"

      init = membership.find { |row| v2 ? row[0] == '0' && row[1].empty? : row[1].split(',').include?(controller.split(',').first) }&.last
      runtime_cgroup_parts(init)
      raise 'init outside namespace root' unless init == root || init.start_with?("#{root}/")

      private_root = "/run/osctl/cgroup#{v2 ? '' : "/#{controller}"}"
      actual_mount = machine.succeeds(Shellwords.join(['findmnt', '-rn', '-T', private_root, '-o', 'FSTYPE,FSROOT,TARGET']))[1].split
      raise 'wrong private controller mount' unless actual_mount == [v2 ? 'cgroup2' : 'cgroup', '/', private_root]

      canonical = machine.succeeds(Shellwords.join(['realpath', '-e', "#{private_root}/#{base}"]))[1].strip
      raise 'noncanonical configured base' unless canonical == "#{private_root}/#{base}"

      [controller, { 'base' => "/#{base}", 'root' => root, 'init' => init, 'private_root' => private_root,
                     'guest_mount' => mount[4], 'host' => {}, 'guest' => {} }]
    end
    capture = <<~'SH'
      set -eu
      capture() {
        scope=$1; controller=$2; root=$3; path=$4; fields=$5
        while :; do
          [ -d "$root$path" ] || exit 1
          printf 'path\t%s\t%s\t%s\n' "$scope" "$controller" "$path"
          for field in $fields; do
            [ -f "$root$path/$field" ] || continue
            printf 'value\t%s\t%s\t%s\t%s\t' "$scope" "$controller" "$path" "$field"
            tr '\n' ';' < "$root$path/$field"; printf '\n'
          done
          [ "$path" = / ] && break
          path=${path%/*}; [ -n "$path" ] || path=/
        done
      }
    SH
    guest_commands = controllers.map do |controller, row|
      match = v2 ? '$1 == "0"' : "$2 ~ /(^|,)#{controller.split(',').first}(,|$)/"
      "path=$(awk -F: #{Shellwords.escape("#{match} {print $3}")} /proc/$$/cgroup); " \
        "printf 'member\t%s\t%s\n' #{Shellwords.escape(controller)} \"$path\"; " \
        "capture guest #{Shellwords.escape(controller)} #{Shellwords.escape(row.fetch('guest_mount'))} \"$path\" #{Shellwords.escape(fields.join(' '))}"
    end
    guest_script = <<~SH
      #{capture}
      printf 'namespace\\t'; readlink /proc/$$/ns/cgroup
      awk '/ - cgroup/ {printf "mount\\t%s\\t%s\\t%s\\t%s\\n", $4, $5, $(NF-2), $NF}' /proc/$$/mountinfo
      #{guest_commands.join("\n")}
      printf 'MemTotal\\t'; awk '/^MemTotal:/ {printf "%.0f\\n", $2 * 1024}' /proc/meminfo
      printf 'pages\\t'; getconf _PHYS_PAGES
      printf 'page_size\\t'; getconf PAGE_SIZE
      printf 'cpus\\t'; getconf _NPROCESSORS_ONLN
    SH
    records, proof = runtime_capture(guest_script, capture, controllers, fields:, init_pid: pid, init_ticks:, init_membership: membership_raw, pid_namespace:, namespace:)
    scalars = {}
    records.each_line do |line|
      type, *values = line.chomp.split("\t", -1)
      case type
      when 'path', 'value'
        raise 'malformed controller row' unless values.length == (type == 'path' ? 3 : 5)

        scope, controller, path, field, value = values
        raise 'wrong controller scope' unless %w[host guest].include?(scope)

        runtime_cgroup_parts(path)
        row = controllers.fetch(controller)
        rows = row.fetch(scope)
        if type == 'path'
          raise 'duplicate controller path' if rows.has_key?(path)

          rows[path] = {}
        else
          data = rows.fetch(path)
          raise 'invalid controller field' unless fields.include?(field) && !data.has_key?(field)

          data[field] = value.delete_suffix(';')
        end
      when 'physical_member'
        raise 'malformed physical membership receipt' unless values.length == 2

        controller, path = values
        runtime_cgroup_parts(path)
        row = controllers.fetch(controller)
        raise 'duplicate physical membership' if row.has_key?('physical_task')

        row['physical_task'] = path
      when 'member'
        raise 'malformed membership receipt' unless values.length == 2

        controller, path = values
        runtime_cgroup_parts(path)
        raise 'duplicate membership receipt' if controllers.fetch(controller).has_key?('task')

        controllers.fetch(controller)['task'] = path
      when 'namespace', 'MemTotal', 'pages', 'page_size', 'cpus'
        raise 'malformed scalar receipt' unless values.length == 1 && !scalars.has_key?(type)

        scalars[type] = values.fetch(0)
      when 'mount'
        raise 'malformed mount receipt' unless values.length == 4

        root, target, type, options = values
        controller = v2 ? 'unified' : controllers.keys.find { |key| options.split(',').include?(key.split(',').first) }
        next unless controller

        row = controllers.fetch(controller)
        raise 'duplicate guest controller mount' if row.has_key?('guest_mount_root')

        unless root == '/' && target == row.fetch('guest_mount') && type == (v2 ? 'cgroup2' : 'cgroup')
          raise 'guest controller mount differs'
        end

        row['guest_mount_root'] = root
      else
        raise "malformed controller receipt: #{line.inspect}"
      end
    end
    raise 'guest cgroup namespace differs' unless scalars.fetch('namespace') == namespace

    controllers.each_value do |row|
      expected = row.fetch('root') + (row.fetch('task') == '/' ? '' : row.fetch('task'))
      raise 'physical task mapping differs' unless row.fetch('physical_task') == expected
    end
    @runtime_memory_path = controllers.fetch(v2 ? 'unified' : 'memory').values_at('private_root', 'base').join
    { 'identity' => metadata, 'controllers' => controllers, 'namespace' => namespace, 'views' => scalars, 'raw' => records, 'capture' => proof, 'host_possible' => @runtime_host_possible,
      'host_memory' => machine.succeeds("awk '/^MemTotal:/ {printf \"%.0f\\n\", $2 * 1024}' /proc/meminfo")[1].strip }
  end

  def runtime_cgroup_parts(path)
    raise 'invalid controller path' unless path.is_a?(String) && path.start_with?('/') && !path.include?("\n")

    parts = path.split('/').reject(&:empty?)
    raise 'escaped controller path' if parts.any? { |part| !part.match?(/\A[a-zA-Z0-9_.-]+\z/) || %w[. ..].include?(part) }
    raise 'noncanonical controller path' unless path == "/#{parts.join('/')}"

    parts
  end

  def runtime_owned_base(metadata)
    unless metadata.values_at('id', 'pool', 'user', 'group') == [@runtime_ct, 'tank', @runtime_ct, '/default']
      raise 'wrong native container identity'
    end

    base = "/osctl/pool.tank/group.default/user.#{@runtime_ct}/ct.#{@runtime_ct}"
    runtime_cgroup_parts(base)
    raise 'wrong native configured base' unless metadata.fetch('group_path') == "#{base.delete_prefix('/')}/user-owned"

    base
  end

  def runtime_ancestry(path, rows)
    parts = runtime_cgroup_parts(path)
    (0..parts.length).map { |i| rows.fetch("/#{parts.first(i).join('/')}") }
  end

  def runtime_cpu_list(mask)
    raise 'invalid cpuset mask' unless mask.match?(/\A\d+(?:-\d+)?(?:,\d+(?:-\d+)?)*\z/)

    mask.split(',').each do |range|
      first, last = range.split('-').map { |cpu| Integer(cpu) }
      raise 'invalid cpuset range' if last && first > last
    end
    OsCtl::Lib::CpuMask.new(mask).to_a
  end

  def runtime_quotas(rows, v2)
    rows.filter_map do |values|
      next if v2 && !values.has_key?('cpu.max')

      q, period = v2 ? values.fetch('cpu.max').split : [values.fetch('cpu.cfs_quota_us'), values.fetch('cpu.cfs_period_us')]
      raise 'invalid CPU period' unless Integer(period) > 0
      next if %w[max -1].include?(q)

      raise 'invalid CPU quota' unless Integer(q) > 0

      Rational(Integer(q), Integer(period))
    end
  end

  def runtime_verify_limits(snapshot, mode, memory_mib)
    v2 = '@CGROUP_VERSION@'.to_i == 2
    quota = { quota150: 150, constrained: 200 }[mode]
    bytes = memory_mib * 1024 * 1024
    cpus = %i[setup constrained cpuset].include?(mode) ? '2-3' : '0-3'
    runtime_owned_base(snapshot.fetch('identity'))
    controllers = snapshot.fetch('controllers')
    raise 'missing controller inventory' unless controllers.keys.sort == (v2 ? ['unified'] : %w[cpu,cpuacct cpuset memory]).sort
    raise 'guest cgroup namespace differs' unless snapshot.fetch('namespace').match?(/\Acgroup:\[\d+\]\z/) && snapshot.fetch('namespace') == snapshot.fetch('views').fetch('namespace')

    cpu_row = controllers.fetch(v2 ? 'unified' : 'cpu,cpuacct')
    reported_quota = runtime_quotas(runtime_ancestry(cpu_row.fetch('root'), cpu_row.fetch('host')), v2).min
    possible = runtime_cpu_list(snapshot.fetch('host_possible'))
    virtual_mask = possible.first(reported_quota.ceil) if reported_quota
    raise 'insufficient possible CPUs' if virtual_mask && virtual_mask.length != reported_quota.ceil

    controllers.each do |controller, row|
      base, root, task = row.values_at('base', 'root', 'task')
      init = row.fetch('init')
      runtime_cgroup_parts(init)
      unless base == runtime_owned_base(snapshot.fetch('identity')) && root == "#{base}/user-owned/lxc.payload.#{@runtime_ct}" &&
             (init.start_with?("#{root}/") || (!v2 && init == root)) && row.fetch('guest_mount_root') == '/'
        raise 'namespace outside exact configured base'
      end

      expected_task = root + (task == '/' ? '' : task)
      raise 'physical task mapping differs' unless row.fetch('physical_task') == expected_task

      host = runtime_ancestry(root, row.fetch('host'))
      chain = runtime_ancestry(expected_task, row.fetch('host'))
      runtime_ancestry(task, row.fetch('guest'))
      settings = if v2
                   %w[cgroup.controllers cgroup.subtree_control cpu.max memory.max memory.swap.max]
                 else
                   %w[cpu.cfs_quota_us cpu.cfs_period_us memory.limit_in_bytes memory.memsw.limit_in_bytes]
                 end
      cpu_lists = v2 ? %w[cpuset.cpus cpuset.cpus.effective] : %w[cpuset.cpus]
      row.fetch('guest').each do |relative, guest_values|
        runtime_cgroup_parts(relative)
        physical = row.fetch('host').fetch(root + (relative == '/' ? '' : relative))
        raise 'guest controller settings differ' unless guest_values.slice(*settings) == physical.slice(*settings)

        cpu_lists.each do |key|
          raise 'guest CPU-list controller presence differs' unless guest_values.has_key?(key) == physical.has_key?(key)
          next unless physical.has_key?(key)

          valid = virtual_mask ? runtime_cpu_list(guest_values.fetch(key)) == virtual_mask : guest_values.fetch(key) == physical.fetch(key)
          raise 'guest CPU-list view differs' unless valid
        end
      end
      if v2
        chain.each_with_index do |values, index|
          available = values.fetch('cgroup.controllers').split
          if index > 0 && available.sort != chain.fetch(index - 1).fetch('cgroup.subtree_control').split.sort
            raise 'incomplete controller delegation chain'
          end

          { 'cpu' => %w[cpu.max], 'cpuset' => %w[cpuset.cpus.effective], 'memory' => %w[memory.max memory.swap.max] }.each do |name, keys|
            next if index == 0 || !available.include?(name)

            keys.each { |key| values.fetch(key) }
          end
        end
      end
      configured = row.fetch('host').fetch(base)
      if v2 || controller == 'memory'
        memory_key = v2 ? 'memory.max' : 'memory.limit_in_bytes'
        swap_key = v2 ? 'memory.swap.max' : 'memory.memsw.limit_in_bytes'
        unlimited = v2 ? 'max' : row.fetch('host').fetch('/').fetch(memory_key)
        swap_unlimited = v2 ? 'max' : row.fetch('host').fetch('/').fetch(swap_key)
        raise 'memory controller mismatch' unless configured.fetch(memory_key) == (mode == :unlimited ? unlimited : bytes.to_s)

        expected_swap = v2 ? '0' : bytes.to_s
        expected_swap = swap_unlimited if mode == :unlimited
        raise 'swap controller mismatch' unless configured.fetch(swap_key) == expected_swap

        limits = chain.drop(1).map { |values| values.fetch(memory_key) }
        finite = limits.filter_map { |value| Integer(value) if value != unlimited }
        raise 'effective memory ancestor mismatch' unless mode == :unlimited ? finite.empty? : finite.min == bytes

        swap_limits = chain.drop(1).filter_map do |values|
          value = values.fetch(swap_key)
          Integer(value) if value != swap_unlimited
        end
        if mode == :unlimited
          raise 'effective swap ancestor mismatch' unless swap_limits.empty?
        else
          raise 'effective swap ancestor mismatch' unless swap_limits.min == Integer(expected_swap)
        end
      end
      if v2 || controller == 'cpu,cpuacct'
        # Virtual CPU reporting starts at the namespace root. Scheduler
        # enforcement also includes task descendants; absent CPU files inherit
        # the governing CSS already proved by the delegation checks above.
        quotas, task_quotas = [host, chain].map { |rows| runtime_quotas(rows, v2) }
        actual = v2 ? configured.fetch('cpu.max') : "#{configured.fetch('cpu.cfs_quota_us')} #{configured.fetch('cpu.cfs_period_us')}"
        quota_value = v2 ? 'max' : '-1'
        quota_value = (quota * 1000).to_s if quota
        expected = "#{quota_value} 100000"
        raise 'CPU controller mismatch' unless actual == expected
        raise 'effective CPU ancestor mismatch' unless quota ? quotas.min == Rational(quota, 100) : quotas.empty?
        raise 'effective task CPU quota mismatch' unless quota ? task_quotas.min == Rational(quota, 100) : task_quotas.empty?
      end
      next unless v2 || controller == 'cpuset'

      if v2
        key = 'cpuset.cpus.effective'
        raise 'configured cpuset mismatch' unless configured.fetch('cpuset.cpus') == cpus && configured.fetch(key) == cpus

        governing = chain.reverse.find { |values| values.has_key?(key) && !values.fetch(key).empty? }
        raise 'missing governing cpuset controller' unless governing
        raise 'cpuset controller mismatch' unless governing.fetch(key) == cpus

        expected = runtime_cpu_list(cpus)
        masks = chain.filter_map { |values| runtime_cpu_list(values.fetch(key)) if values.has_key?(key) }
        raise 'effective cpuset ancestor mismatch' unless masks.all? { |mask| (expected - mask).empty? }
      else
        # LXC applies v1 cpuset parameters at the payload; its ancestors can
        # admit more CPUs. Every captured mask must still prove the task's cap.
        raise 'configured payload cpuset mismatch' unless host.last.fetch('cpuset.cpus') == cpus

        masks = chain.map { |values| runtime_cpu_list(values.fetch('cpuset.cpus')) }
        expected = runtime_cpu_list(cpus)
        raise 'effective task cpuset mismatch' unless masks.reduce(:&) == expected
      end
    end
    views = snapshot.fetch('views')
    expected_memory = mode == :unlimited ? Integer(snapshot.fetch('host_memory')) : bytes
    unless Integer(views.fetch('MemTotal')) == expected_memory && Integer(views.fetch('pages')) * Integer(views.fetch('page_size')) == expected_memory
      raise 'virtual memory capacity mismatch'
    end
    raise 'virtual CPU count mismatch' unless Integer(views.fetch('cpus')) == (quota ? (quota / 100.0).ceil : 4)
  end

  def runtime_memory_accounting
    raise 'missing governing memory path' unless @runtime_memory_path

    files = '@CGROUP_VERSION@'.to_i == 2 ? %w[memory.current memory.peak memory.events] : %w[memory.usage_in_bytes memory.failcnt]
    script = files.map { |name| "printf '%s\t' #{name}; tr '\\n' ';' < #{Shellwords.escape(File.join(@runtime_memory_path, name))}; printf '\\n'" }.join("\n")
    raw = machine.succeeds(Shellwords.join(['/bin/sh', '-ec', script]), timeout: 30)[1]
    values = raw.lines.to_h do |line|
      name, value = line.chomp.split("\t", 2)
      [name, value.delete_suffix(';')]
    end
    raise 'incomplete base accounting' unless values.keys.sort == files.sort

    values.except('memory.events').each_value { |value| raise 'invalid base accounting' if Integer(value) < 0 }
    count = if '@CGROUP_VERSION@'.to_i == 2
              events = values.fetch('memory.events').split(';').to_h do |line|
                key, value = line.split
                [key, Integer(value)]
              end
              raise 'invalid base memory events' if events.values.any? { |value| value < 0 }

              %w[max oom oom_kill].sum { |name| events.fetch(name) }
            else
              Integer(values.fetch('memory.failcnt'))
            end
    { 'path' => @runtime_memory_path, 'scope' => 'configured container base', 'values' => values, 'failure_count' => count }
  end

  def runtime_observe(argv, timeout:, label:, tasks: 128, memory_guard: 0)
    runtime_require_quiescence
    @runtime_sequence += 1
    key = format('%03d-%s', @runtime_sequence, CGI.escape(label))
    prefix = File.join(runtime_output_dir, key)
    command = [File.join(runtime_work_dir, 'probe'), '--supervise', '@CGROUP_VERSION@', timeout.to_s, tasks.to_s, memory_guard.to_s, prefix, runtime_work_dir, '--', *argv]
    quoted = Shellwords.join(['osctl', 'ct', 'exec', @runtime_ct, *command])
    accounting = { 'before' => runtime_memory_accounting }
    result = nil
    begin
      status, output = machine.execute(quoted, timeout: timeout + 60)
      runtime_save("#{key}.observer.log", output)
      raise "observer infrastructure failed for #{label}: status=#{status}" unless status == 0

      result = JSON.parse(output)
      raise 'malformed observer result' unless result.is_a?(Hash)
    ensure
      primary = $!
      workload_failed = result.is_a?(Hash) && (result['status'] != 0 || result.values_at('timed_out', 'runaway', 'cancelled', 'memory_exceeded', 'truncated').include?(true))
      begin
        accounting['after'] = runtime_memory_accounting
        accounting['failure_delta'] = accounting.fetch('after').fetch('failure_count') - accounting.fetch('before').fetch('failure_count')
        raise 'base memory counter reset during workload' if accounting.fetch('failure_delta') < 0
      rescue StandardError => e
        accounting['error'] = e.message
        warn "base memory evidence incomplete for #{label}: #{e.message}"
        raise unless primary || workload_failed
      ensure
        accounting_error = $!
        begin
          runtime_save("#{key}.base-memory.json", JSON.pretty_generate(accounting))
        rescue StandardError => e
          warn "base memory receipt could not be saved for #{label}: #{e.message}"
          raise unless primary || accounting_error || workload_failed
        end
        result['base_memory'] = accounting if result.is_a?(Hash)
      end
    end
    result['label'] = label
    result['argv'] = argv
    result['output_prefix'] = prefix
    result['task_limit'] = tasks
    result['observer_accounting_scope'] = 'guest cgroup namespace root; configured base accounted separately'
    result
  end

  def runtime_build(argv, timeout:, label:, heavy: false)
    if heavy && '@NATIVE_IMAGE_ONLY@' != 'true'
      raise 'heavy build requires its dedicated Native Image registration'
    end

    runtime_limits(:setup)
    memory_mib = heavy ? 8192 : 2048
    machine.succeeds("osctl ct set memory #{@runtime_ct} 8589934592 0") if heavy
    snapshot = runtime_snapshot
    runtime_save("build-#{CGI.escape(label)}-controllers.json", JSON.pretty_generate(snapshot))
    runtime_verify_limits(snapshot, :setup, memory_mib)
    result = runtime_observe(argv, timeout:, label:, tasks: 1024)
    result['setup_memory_mib'] = heavy ? 8192 : 2048
    runtime_save("build-#{CGI.escape(label)}.json", JSON.pretty_generate(result))
    unless result.fetch('status') == 0 && !result.fetch('timed_out') && !result.fetch('runaway') &&
           !result.fetch('base_memory').has_key?('error') && result.fetch('base_memory').fetch('failure_delta') == 0
      raise "setup build failed: #{label}: #{result.inspect}"
    end

    result
  end

  def runtime_run(argv, runtime:, mode:, label:, memory_mib: 1024, environment: {})
    runtime_limits(mode, memory_mib:)
    before = runtime_snapshot
    runtime_save("controllers-#{@runtime_sequence + 1}-before.json", JSON.pretty_generate(before))
    runtime_verify_limits(before, mode, memory_mib)
    # env -i removes inherited CPU, GC, heap and pool tuning from every default.
    clean = ['env', '-i', 'PATH=/usr/bin:/bin:/usr/sbin:/sbin', "HOME=#{runtime_work_dir}", 'LANG=C.UTF-8',
             *environment.map { |name, value| "#{name}=#{value}" }, *argv]
    kernel_before = machine.succeeds('dmesg')[1].lines
    result = runtime_observe(clean, timeout: 45, label:, tasks: runtime_task_limit(runtime), memory_guard: mode == :unlimited ? 2 * (1024**3) : 0)
    result['runtime'] = runtime
    result['environment'] = environment
    result['mode'] = mode.to_s
    result['memory_mib'] = memory_mib
    result['controllers_before'] = before
    result['controllers_after'] = runtime_snapshot
    result['kernel_delta'] = (machine.succeeds('dmesg')[1].lines - kernel_before).join
    result['json'] = begin
      JSON.parse(result.fetch('stdout').lines.reject { |line| line.strip.empty? }.last || '')
    rescue JSON::ParserError
      nil
    end
    runtime_save("result-#{@runtime_sequence}.json", JSON.pretty_generate(result))
    puts JSON.generate(result)
    result
  end

  def runtime_expect_success(result)
    expect(result.fetch('status')).to eq(0), result.inspect
    expect(result.values_at('timed_out', 'runaway', 'memory_exceeded', 'truncated', 'cancelled')).to eq([false] * 5)
    task_limit = runtime_task_limit(result.fetch('runtime'))
    expect(result.fetch('task_limit')).to eql(task_limit)
    expect(result.fetch('task_peak')).to be <= task_limit
    expect(result.fetch('failure_count_before')).to be >= 0
    expect(result.fetch('failure_count_after')).to eq(result.fetch('failure_count_before'))
    expect(result.fetch('base_memory')).not_to have_key('error')
    expect(result.fetch('base_memory').fetch('failure_delta')).to eq(0)
    expect(result.fetch('kernel_delta')).not_to match(/BUG:|Oops:|WARNING:|Out of memory|oom-kill:/i)
    expect(result.fetch('stdout') + result.fetch('stderr')).not_to match(/fatal error|out of memory|segmentation fault/i)
    data = result.fetch('json')
    expect(data).to be_a(Hash)
    expect(data.fetch('completed')).to eq(true)
    expect(data.fetch('checksum')).to be_a(Numeric)
    expect(data.fetch('allocated_bytes')).to be_between(1, 256 * (1024**2))
    data
  end

  def runtime_host_interfaces
    data = JSON.parse(machine.succeeds('@HOST_PROBE@')[1])
    puts "host interface receipt: #{JSON.generate(data)}"
    runtime_save('host-interfaces.json', JSON.pretty_generate(data))
    data
  end

  def runtime_interfaces(mode:, memory_mib: 1024, set_affinity: nil)
    runtime_limits(mode, memory_mib:)
    snapshot = runtime_snapshot
    runtime_save("interfaces-#{mode}-#{memory_mib}-controllers.json", JSON.pretty_generate(snapshot))
    runtime_verify_limits(snapshot, mode, memory_mib)
    command = [File.join(runtime_work_dir, 'probe')]
    command += ['--set-affinity', set_affinity] if set_affinity
    data = JSON.parse(runtime_exec(command))
    data['controllers'] = snapshot
    runtime_save("interfaces-#{mode}-#{memory_mib}-#{set_affinity || 'get'}.json", JSON.pretty_generate(data))
    puts "interface receipt: #{JSON.generate(data)}"
    data
  end

  def runtime_cleanup
    return unless @runtime_ct && @runtime_create_attempted

    unless machine.running? && machine.can_execute?
      reason = "#{@runtime_ct}: guest command channel unavailable; native cleanup unverified".freeze
      machine.instance_variable_set(:@runtime_virtualization_cleanup_failure, reason)
      raise reason
    end

    begin
      root = machine.osctl_json("ct show #{@runtime_ct}").fetch('rootfs')
      archive = "/tmp/#{@runtime_ct}-evidence.tar"
      # Keep receipts and logs, never copy installed SDKs or downloaded archives.
      directory = "#{root}/opt/runtime-test"
      script = "cd #{Shellwords.escape(directory)} && find output install -type f " \
               "\\( -path 'output/*' -o -name '*.json' -o -name '*.txt' -o -name '*.asc' -o -name '*.sha256' \\) " \
               "-size -2M -print0 | tar --null -T - -cf #{Shellwords.escape(archive)}"
      machine.succeeds("bash -o pipefail -c #{Shellwords.escape(script)}", timeout: 60)
      downloaded = machine.pull_file(archive)
      raise 'could not extract owned container evidence' unless system('tar', '-xf', downloaded, '-C', @runtime_host_output)

      machine.succeeds(Shellwords.join(['rm', '-f', archive]))
    rescue StandardError => e
      warn "evidence collection incomplete for #{@runtime_ct}: #{e.message}"
    ensure
      begin
        machine.succeeds("osctl ct del -f --prune #{@runtime_ct}", timeout: 120)
      rescue StandardError => e
        machine.instance_variable_set(:@runtime_virtualization_cleanup_failure, "#{@runtime_ct}: #{e.message}".freeze)
        raise
      end
      @runtime_ct = nil
    end
  end

  private

  def runtime_task_limit(runtime)
    # BEAM may create 2*256 scheduler-category threads despite only four online
    # CPUs. Allow 128 other threads, not an adaptive allowance from observed peaks.
    # The observer samples child-pgrp Threads; this is not a kernel task cap.
    runtime.fetch('id') == 'beam' ? 640 : 128
  end

  protected

  def run_examples(&)
    super
  ensure
    original_error = $!
    begin
      runtime_cleanup
    rescue StandardError => e
      warn "owned runtime cleanup incomplete for #{@runtime_ct}: #{e.full_message}"
      raise unless original_error
    end
  end
end)
