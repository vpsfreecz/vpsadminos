# frozen_string_literal: true

require 'shellwords'

# Included in the ordinary cancellation fixture, never a healthy-livepatch hook.
def assert_nfs_retry_mode(record, version, mode)
  options = record[3].split(',')
  expected = mode == 'default' ? 'hard' : mode
  expect(options & %w[hard soft softerr]).to eq([expected])
  expect(options).to include("vers=#{version}", 'timeo=10', 'retrans=2', 'nosharecache')
end

# Keep disruptive rules local. On partial setup failure, deletion still tries
# both directions and tolerates only an absent rule.
def nfs_retry_isolate(operation, rules)
  error = nil
  rules.each do |rule|
    command = if operation == 'I'
                "iptables -w 5 -I #{rule}"
              else
                "if iptables -w 5 -C #{rule}; then iptables -w 5 -D #{rule}; " \
                  'else status=$?; case "$status" in 1) :;; *) exit "$status";; esac; fi'
              end
    begin
      machine.succeeds(command, timeout: 15)
    rescue StandardError => e
      error ||= e
    end
  end
  raise error if error
end

def nfs_retry_control_is_clear(ct)
  pid = Integer(machine.succeeds("osctl ct show -H -o init_pid #{ct}")[1].strip)
  machine.succeeds(
    "#{nfs_namespace_control(pid)} " \
    "'mount --make-rslave /; mount -t sysfs sysfs /sys; " \
    'test "$(cat /sys/fs/nfs/net/nfs_client/shutdown)" = 0; ' \
    "test \"$(cat /sys/fs/nfs/net/nfs_client/shutdown_tree)\" = 0'"
  )
end

def nfs_retry_mounts(version, mounts)
  %w[default hard soft softerr].each do |mode|
    options = "vers=#{version},proto=tcp,timeo=10,retrans=2,nosharecache"
    options += ",#{mode}" unless mode == 'default'
    # Separate superblocks are essential: sharecache would silently reuse the
    # first mount's retry policy for subsequent mounts of the same export.
    [
      ['osctl ct exec nfs1 ', "/mnt/nfs-retry-#{mode}", '/srv/nfs-cancellation'],
      ['', "/run/nfs-retry-host-#{mode}", '/srv/nfs-retry-host']
    ].each do |prefix, path, export|
      machine.succeeds("#{prefix}mkdir -p #{path}")
      machine.succeeds("#{prefix}mount -t nfs -o #{options} 10.0.0.10:#{export} #{path}")
      mounts << [prefix, path]
      record = nfs_cycle_mount_record(
        machine.succeeds("#{prefix}cat /proc/mounts")[1], version, path,
        "NFS #{version} #{prefix.empty? ? 'host' : 'tenant'} #{mode}", export: export
      )
      assert_nfs_retry_mode(record, version, mode)
    end
  end
end

def nfs_retry_supervisor_command(probe)
  base = Shellwords.escape(probe.fetch(:base))
  worker = "set +e; #{Shellwords.join(probe.fetch(:argv))} & " \
           "pid=$!; printf '%s\\n' \"$pid\" > #{base}.pid; " \
           "wait \"$pid\"; status=$?; printf '%s\\n' \"$status\" > #{base}.exit"
  body = "nohup sh -c #{Shellwords.escape(worker)} > #{base}.log 2>&1 < /dev/null &"
  "osctl ct exec nfs1 sh -c #{Shellwords.escape(body)}"
end

# Only local files and proc are read, never the FIFO or an NFS path. Keep these
# observations inside the failed poll so completed shell attempts retain them
# before restore. The final driver timeout is not the worker's exit status.
def nfs_retry_observation(probes, phase, sampled: false)
  probes.map do |mode, probe|
    base = Shellwords.escape(probe.fetch(:base))
    label = "NFS_RETRY protocol=#{probe.fetch(:version)} mode=#{mode} phase=#{phase}"
    sample = if sampled
               ':' # The hard predicate and its evidence must use the SAME read.
             else
               'syscall=unavailable; syscall_status=1; ' \
                 'if test "$valid_pid" = yes && test -d /proc/"$pid"; then ' \
                 'if syscall=$(head -c 512 /proc/"$pid"/syscall 2>&1); then syscall_status=0; ' \
                 'else syscall_status=$?; fi; fi'
             end
    <<~SH
      printf '%s\n' #{Shellwords.escape(label)}; date '+%FT%T%z';
      record_pid=$(cat #{base}.pid 2>/dev/null) || record_pid=missing;
      pid=#{probe[:pid] || '"$record_pid"'};
      printf 'record_pid=%s observed_pid=%s\n' "$record_pid" "$pid";
      printf 'exit=';
      if test -f #{base}.exit; then
        if test -s #{base}.exit; then head -c 64 #{base}.exit; else echo empty; fi;
      else echo missing; fi;
      echo log_begin; if test -f #{base}.log; then tail -c 2048 #{base}.log; else echo missing; fi; echo log_end;
      valid_pid=no; case "$pid" in ''|*[!0-9]*) :;; *) if test "$pid" -gt 1; then valid_pid=yes; fi;; esac;
      if test "$valid_pid" = yes && test -d /proc/"$pid"; then
        echo proc=present; grep '^State:' /proc/"$pid"/status;
        printf 'wchan='; head -c 128 /proc/"$pid"/wchan; echo;
      else echo proc=unavailable; fi;
      #{sample};
      printf 'syscall_pid=%s status=%s first=%s sample=%s\n' "$pid" "$syscall_status" "${syscall%% *}" "$syscall";
    SH
  end.join("\n")
end

def nfs_retry_ready_command(mode, probe)
  base = Shellwords.escape(probe.fetch(:base))
  body = <<~SH
    pid=$(cat #{base}.pid 2>/dev/null) || pid=missing;
    ready=$(sed -n 's/^ready pid=\\([0-9][0-9]*\\)$/\\1/p' #{base}.log 2>/dev/null);
    valid_pid=no; case "$pid" in ''|*[!0-9]*) :;; *) if test "$pid" -gt 1; then valid_pid=yes; fi;; esac;
    if test "$valid_pid" = yes && test "$ready" = "$pid" && test ! -e #{base}.exit && kill -0 "$pid"; then
      printf '%s\n' "$pid";
    else
      printf 'ready_pid=%s\n' "$ready";
      #{nfs_retry_observation({ mode => probe }, 'ready')}
      exit 1;
    fi
  SH
  "osctl ct exec nfs1 sh -c #{Shellwords.escape(body)}"
end

def nfs_retry_start_probes(version, probes)
  %w[default hard soft softerr].each do |mode|
    base = "/root/nfs-retry-#{version}-#{mode}"
    file = "retry-#{version}-#{mode}"
    machine.succeeds("osctl ct exec nfs1 sh -c 'rm -f #{base}.* && mkfifo #{base}.go'")
    # Track before dispatch: the helper can block opening its NFS target before
    # printing ready, or the launch command can fail after detaching it.
    probe = probes[mode] = {
      base: base, file: file, version: version,
      argv: ['/root/nfs-retry-write', "/mnt/nfs-retry-#{mode}/#{file}", '/root/nfs-retry-payload', "#{base}.go"]
    }
    machine.succeeds(nfs_retry_supervisor_command(probe))
    _, ready = machine.wait_until_succeeds(nfs_retry_ready_command(mode, probe), timeout: 30)
    probe[:pid] = Integer(ready.strip, 10)
  end
end

def nfs_retry_assert_soft_failures(probes)
  soft_done = %w[soft softerr].map { |mode| "test -s #{Shellwords.escape(probes.fetch(mode)[:base])}.exit" }.join(' && ')
  body = "if #{soft_done}; then :; else " \
         "#{nfs_retry_observation(probes.slice('soft', 'softerr'), 'soft-exit')} exit 1; fi"
  machine.wait_until_succeeds("osctl ct exec nfs1 sh -c #{Shellwords.escape(body)}", timeout: 90)
  { 'soft' => 5, 'softerr' => 110 }.each do |mode, error|
    base = probes.fetch(mode)[:base]
    expect(machine.succeeds("osctl ct exec nfs1 cat #{base}.exit")[1].strip).to eq('1')
    # Assert a real uncached pwrite errno, not timeout(1)'s status or a shell
    # wrapper result. Unexpected errors, short writes and flush errors all fail.
    expect(machine.succeeds("osctl ct exec nfs1 cat #{base}.log")[1]).to eq(
      "ready pid=#{probes.fetch(mode).fetch(:pid)}\nwriting\nresult operation=pwrite errno=#{error}\n"
    )
  end
end

def nfs_retry_assert_hard_pending(probes, syscall)
  %w[default hard].each do |mode|
    probe = probes.fetch(mode)
    machine.succeeds(
      "osctl ct exec nfs1 sh -c 'test ! -e #{probe[:base]}.exit && " \
      "kill -0 #{probe.fetch(:pid)} && grep -Fx writing #{probe[:base]}.log && " \
      "! grep -q result #{probe[:base]}.log'"
    )
    # Match the helper's actual syscall number, not an architecture constant.
    # A worker still sleeping on its local FIFO cannot satisfy this check.
    body = <<~SH
      if syscall=$(head -c 512 /proc/#{probe.fetch(:pid)}/syscall 2>&1); then syscall_status=0;
      else syscall_status=$?; fi;
      if test "$syscall_status" = 0 && test "${syscall%% *}" = #{syscall}; then :;
      else
        echo expected_pwrite_syscall=#{syscall};
        #{nfs_retry_observation({ mode => probe }, 'hard-syscall', sampled: true)}
        exit 1;
      fi
    SH
    machine.wait_until_succeeds("osctl ct exec nfs1 sh -c #{Shellwords.escape(body)}", timeout: 10)
  end
end

def nfs_retry_assert_recovered(probes)
  %w[default hard].each do |mode|
    probe = probes.fetch(mode)
    machine.wait_until_succeeds("osctl ct exec nfs1 test -s #{probe[:base]}.exit", timeout: 90)
    expect(machine.succeeds("osctl ct exec nfs1 cat #{probe[:base]}.exit")[1].strip).to eq('0')
    expect(machine.succeeds("osctl ct exec nfs1 cat #{probe[:base]}.log")[1]).to eq(
      "ready pid=#{probe.fetch(:pid)}\nwriting\nresult operation=fsync errno=0 bytes=65536\n"
    )
    # Read the backing export on the server, not another client-side cache.
    machine.succeeds("cmp /run/nfs-retry-expected /srv/nfs-cancellation/#{probe[:file]}")
  end
end

def nfs_retry_stop_command(probe)
  base = Shellwords.escape(probe.fetch(:base))
  pid = probe.fetch(:pid)
  expected = Shellwords.escape(probe.fetch(:argv).join("\n"))
  body = "if test ! -e #{base}.exit; then " \
         "if test \"$(cat #{base}.pid)\" = #{pid} && kill -0 #{pid} && " \
         "actual=$(tr '\\0' '\\n' < /proc/#{pid}/cmdline) && test \"$actual\" = #{expected} && " \
         "test ! -e #{base}.exit; then kill -TERM #{pid}; " \
         "else echo 'NFS retry cleanup refuses uncertain PID #{pid}' >&2; exit 1; fi; fi"
  "osctl ct exec nfs1 sh -c #{Shellwords.escape(body)}"
end

def nfs_retry_cleanup(isolated, probes, mounts, rules:, completed:)
  cleanup_error = nil
  cleanups = []
  cleanups << ['restore network', -> { nfs_retry_isolate('D', rules) }] if isolated
  probes.each_value do |probe|
    base = probe[:base]
    cleanups << ["stop #{base}", lambda do
      value = machine.succeeds("osctl ct exec nfs1 cat #{Shellwords.escape(base)}.pid")[1].strip
      raise "Invalid NFS retry PID #{value.inspect}" unless value.match?(/\A[0-9]+\z/) && Integer(value, 10) > 1

      pid = Integer(value, 10)
      raise "NFS retry PID changed from #{probe[:pid]} to #{pid}" if probe[:pid] && probe[:pid] != pid

      probe[:pid] = pid
      machine.succeeds(nfs_retry_stop_command(probe))
    end]
    # Even identity uncertainty must not skip the remaining bounded cleanup.
    cleanups << ["reap #{base}", lambda do
      machine.wait_until_succeeds("osctl ct exec nfs1 test -s #{Shellwords.escape(base)}.exit", timeout: 60)
    end]
    cleanups << ["disappearance #{base}", lambda do
      if probe[:pid]
        machine.wait_until_succeeds("osctl ct exec nfs1 sh -c '! kill -0 #{probe[:pid]}'", timeout: 10)
      end
    end]
  end
  mounts.reverse_each do |prefix, path|
    cleanups << ["unmount #{path}", lambda do
      machine.succeeds("#{prefix}sh -c 'if mountpoint -q #{path}; then umount #{path}; fi'", timeout: 30)
    end]
  end
  cleanups.each do |operation, cleanup|
    cleanup.call
  rescue StandardError, RSpec::Expectations::ExpectationNotMetError => e
    cleanup_error ||= e
    warn "NFS retry #{operation} cleanup failed: #{e.class}: #{e.message}"
  end
  raise cleanup_error if completed && cleanup_error
end

def check_nfs_retry_recovery(version, retry_program)
  completed = false
  isolated = false
  mounts = []
  probes = {}
  rules = case version
          when '3'
            ['FORWARD -s 192.168.1.21 -d 10.0.0.10 -j DROP', 'FORWARD -s 10.0.0.10 -d 192.168.1.21 -j DROP']
          when '4.0', '4.1', '4.2'
            [
              'FORWARD -s 192.168.1.21 -d 10.0.0.10 -p tcp --dport 2049 -j REJECT --reject-with tcp-reset',
              'FORWARD -s 10.0.0.10 -d 192.168.1.21 -p tcp --sport 2049 -j REJECT --reject-with tcp-reset'
            ]
          else
            raise "Unsupported NFS retry version #{version.inspect}"
          end
  rootfs = machine.succeeds('osctl ct show -H -o rootfs nfs1')[1].strip
  machine.push_file(retry_program, File.join(rootfs, 'root/nfs-retry-write'), preserve: true)
  machine.succeeds('osctl ct exec nfs1 dd if=/dev/urandom of=/root/nfs-retry-payload bs=4096 count=16')
  machine.succeeds('osctl ct exec nfs1 cat /root/nfs-retry-payload > /run/nfs-retry-expected')
  dmesg_before = machine.succeeds('dmesg')[1]
  nfs_retry_mounts(version, mounts)
  syscall = Integer(machine.succeeds('osctl ct exec nfs1 /root/nfs-retry-write --pwrite-syscall')[1].strip)
  nfs_retry_start_probes(version, probes)
  # A connected v4 RPC can outlive timeo/retrans under silent loss. Break only
  # this client's NFS transport and refuse reconnects; v3 retains silent DROP.
  # Measure real soft exits, not an assumed wall-clock soft deadline.
  isolated = true
  nfs_retry_isolate('I', rules)
  started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  release = probes.values.map { |probe| "printf g > #{probe[:base]}.go" }.join(' && ')
  machine.succeeds("osctl ct exec nfs1 sh -c '#{release}'")
  nfs_retry_assert_soft_failures(probes)
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  sleep([15 - elapsed, 1].max)
  nfs_retry_assert_hard_pending(probes, syscall)
  puts "NFS retry outage protocol=#{version} soft_failures_observed=true " \
       "hard_pending_seconds=#{Process.clock_gettime(Process::CLOCK_MONOTONIC) - started}"
  # An ordinary outage must not poison namespace cancellation controls or
  # interrupt another client's independent, server-visible write.
  %w[nfs1 nfs2].each { |ct| nfs_retry_control_is_clear(ct) }
  machine.succeeds(
    "osctl ct exec nfs2 sh -c 'printf sibling-#{version} > /mnt/nfs/retry-sibling && " \
    "sync -f /mnt/nfs/retry-sibling'"
  )
  expect(machine.succeeds('cat /srv/nfs-cancellation/retry-sibling')[1]).to eq("sibling-#{version}")
  nfs_retry_isolate('D', rules)
  isolated = false
  nfs_retry_assert_recovered(probes)
  %w[nfs1 nfs2].each { |ct| nfs_retry_control_is_clear(ct) }
  dmesg_after = machine.succeeds('dmesg')[1]
  expect(dmesg_after).to start_with(dmesg_before)
  expect(dmesg_after.delete_prefix(dmesg_before)).not_to match(
    /BUG:|Oops:|KASAN|WARNING:|refcount_t:|list_del corruption|hung task|blocked for more than/i
  )
  completed = true
ensure
  # Restore even after an assertion/setup failure, then reap probes before
  # unmounting. Cleanup cannot replace the original body failure.
  nfs_retry_cleanup(isolated, probes, mounts, rules: rules, completed: completed)
end
