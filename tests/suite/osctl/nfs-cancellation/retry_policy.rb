# frozen_string_literal: true

# Included in the ordinary cancellation fixture, never a healthy-livepatch hook.
def assert_nfs_retry_mode(record, version, mode)
  options = record[3].split(',')
  expected = mode == 'default' ? 'hard' : mode
  expect(options & %w[hard soft softerr]).to eq([expected])
  expect(options).to include("vers=#{version}", 'timeo=10', 'retrans=2', 'nosharecache')
end

# Keep disruptive rules local. On partial setup failure, deletion still tries
# both directions and tolerates only an absent rule.
def nfs_retry_isolate(operation)
  error = nil
  ['-s 192.168.1.21 -d 10.0.0.10', '-s 10.0.0.10 -d 192.168.1.21'].each do |direction|
    rule = "FORWARD #{direction} -j DROP"
    command = if operation == 'I'
                "iptables -w 5 -I #{rule}"
              else
                "iptables -w 5 -C #{rule}; status=$?; " \
                  "case \"$status\" in 0) iptables -w 5 -D #{rule};; 1) :;; *) exit \"$status\";; esac"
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

def nfs_retry_start_probes(version, probes)
  %w[default hard soft softerr].each do |mode|
    base = "/root/nfs-retry-#{version}-#{mode}"
    file = "retry-#{version}-#{mode}"
    machine.succeeds("osctl ct exec nfs1 sh -c 'rm -f #{base}.*; mkfifo #{base}.go'")
    machine.succeeds(
      "osctl ct exec nfs1 sh -c \"nohup sh -c '" \
      "/root/nfs-retry-write /mnt/nfs-retry-#{mode}/#{file} " \
      "/root/nfs-retry-payload #{base}.go; echo \\$? > #{base}.exit' " \
      "> #{base}.log 2>&1 < /dev/null &\""
    )
    probes[mode] = { base: base, file: file }
    machine.wait_until_succeeds("osctl ct exec nfs1 grep -E '^ready pid=[0-9]+$' #{base}.log", timeout: 30)
    ready = machine.succeeds("osctl ct exec nfs1 cat #{base}.log")[1]
    probes[mode][:pid] = Integer(ready.match(/^ready pid=([0-9]+)$/)[1])
  end
end

def nfs_retry_assert_soft_failures(probes)
  soft_done = %w[soft softerr].map { |mode| "test -s #{probes.fetch(mode)[:base]}.exit" }.join(' && ')
  machine.wait_until_succeeds("osctl ct exec nfs1 sh -c '#{soft_done}'", timeout: 90)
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
    machine.wait_until_succeeds(
      "osctl ct exec nfs1 sh -c 'test \"$(cut -d \" \" -f 1 /proc/#{probe.fetch(:pid)}/syscall)\" = #{syscall}'",
      timeout: 10
    )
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

def nfs_retry_cleanup(isolated, probes, mounts, completed:)
  cleanup_error = nil
  cleanups = []
  cleanups << ['restore network', -> { nfs_retry_isolate('D') }] if isolated
  probes.each_value do |probe|
    base = probe[:base]
    cleanups << ["reap #{base}", lambda do
      if probe[:pid]
        machine.succeeds(
          "osctl ct exec nfs1 sh -c 'if test ! -s #{base}.exit && kill -0 #{probe[:pid]}; " \
          "then kill -TERM #{probe[:pid]}; fi'"
        )
      end
      machine.wait_until_succeeds("osctl ct exec nfs1 test -s #{base}.exit", timeout: 60)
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
  rootfs = machine.succeeds('osctl ct show -H -o rootfs nfs1')[1].strip
  machine.push_file(retry_program, File.join(rootfs, 'root/nfs-retry-write'), preserve: true)
  machine.succeeds('osctl ct exec nfs1 dd if=/dev/urandom of=/root/nfs-retry-payload bs=4096 count=16')
  machine.succeeds('osctl ct exec nfs1 cat /root/nfs-retry-payload > /run/nfs-retry-expected')
  dmesg_before = machine.succeeds('dmesg')[1]
  nfs_retry_mounts(version, mounts)
  syscall = Integer(machine.succeeds('osctl ct exec nfs1 /root/nfs-retry-write --pwrite-syscall')[1].strip)
  nfs_retry_start_probes(version, probes)
  # Start all four pre-opened writes under the same blackhole and measure
  # bounded soft failures, not an assumed wall-clock soft deadline.
  isolated = true
  nfs_retry_isolate('I')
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
  nfs_retry_isolate('D')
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
  nfs_retry_cleanup(isolated, probes, mounts, completed: completed)
end
