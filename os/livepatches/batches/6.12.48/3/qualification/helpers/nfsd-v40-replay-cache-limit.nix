{
  oracle,
  pkgs,
  qualification,
}:

let
  network = [
    { type = "user"; }
    { type = "socket"; }
  ];
  serverAddress = "192.168.10.12";
  clientAddress = "192.168.10.11";
  availableKernels = import ../../../../../../../os/packages/linux/available-kernels.nix {
    inherit (pkgs) lib;
  };
  inherit (availableKernels) stableKernelVersion;
  stableKernel = availableKernels.kernels.${stableKernelVersion}.builds."1";
  rubyJson = import ../../../../../../../tests/suite/kernel/livepatch-ruby-json.nix {
    inherit (pkgs) lib;
  };
  memberCount = builtins.length qualification.planSet.members;
  localCheckTimeout = 15;
  checkpointTimeout = 30;
  transitionTimeout = 240;
  freshTimeout = 90;
  stopTimeout = 60;
  # Eight local checks on load and ten on unload. One checkpoint pair on native
  # and after each transition (poll, retry margin, and authoritative read).
  workerBudget =
    localCheckTimeout
    + memberCount * (18 * localCheckTimeout + 2 * (transitionTimeout + freshTimeout))
    + (2 * memberCount + 1) * (2 * checkpointTimeout + 2)
    + stopTimeout
    + 120;
  lockStep = pkgs.writeText "nfsd-v40-posix-lock.py" ''
    import fcntl
    import os
    import pathlib
    import sys

    root = pathlib.Path(sys.argv[1])
    payload = ("ordinary-posix-lock-%s\n" % sys.argv[2]).encode()
    path = root / "posix-lock"
    with path.open("a+b") as stream:
        fcntl.lockf(stream, fcntl.LOCK_EX)
        stream.seek(0)
        stream.truncate()
        stream.write(payload)
        stream.flush()
        os.fsync(stream.fileno())
        stream.seek(0)
        assert stream.read() == payload
        fcntl.lockf(stream, fcntl.LOCK_UN)
    assert path.read_bytes() == payload
  '';
  operationTool = pkgs.writeShellScriptBin "nfsd-v40-lock-operation" ''
    set -euo pipefail
    state=/run/nfsd-v40-lock-operation
    mount_main=/mnt/nfsd-v40-lock-main
    mount_fresh=/mnt/nfsd-v40-lock-fresh
    seed=nfsd-v40-lock-operation-integrity-v1

    fail() {
      echo "nfsd-v40-lock-operation: $*" >&2
      exit 1
    }

    mounted() {
      mountpoint -q "$mount_main" || fail "persistent mount is missing"
      test "$(findmnt -rn -o ID --mountpoint "$mount_main")" = "$(cat "$state/mount-id")" \
        || fail "persistent mount was replaced"
      findmnt -rn -o OPTIONS --mountpoint "$mount_main" | tr ',' '\n' | grep -Fx 'vers=4.0' >/dev/null
      findmnt -rn -o OPTIONS --mountpoint "$mount_main" | tr ',' '\n' | grep -Fx 'proto=tcp' >/dev/null
      findmnt -rn -o OPTIONS --mountpoint "$mount_main" | tr ',' '\n' | grep -Fx 'local_lock=none' >/dev/null
      test "$(findmnt -rn -o FSTYPE --mountpoint "$mount_main")" = nfs4
      test "$(findmnt -rn -o SOURCE --mountpoint "$mount_main")" = ${serverAddress}:/
    }

    integrity() {
      expected=$(printf '%s\n' "$seed" | sha256sum | cut -d' ' -f1)
      actual=$(sha256sum "$mount_main/seed" | cut -d' ' -f1)
      test "$actual" = "$expected" || fail "persistent file checksum mismatch"
    }

    status() {
      printf 'status=%s\noperations=%s\nchecksum=%s\n' "$1" "$2" "$3" > "$state/status.$$"
      mv -T "$state/status.$$" "$state/status"
    }

    monotonic_seconds() {
      awk '{ print int($1) }' /proc/uptime
    }

    before_deadline() {
      test "$(monotonic_seconds)" -lt "$deadline" || fail "workload deadline exceeded"
    }

    read_deadline() {
      deadline=$(cat "$state/deadline")
      before_deadline
    }

    worker_exit() {
      trap - EXIT
      if test "$1" -ne 0; then
        set +e
        status failed "$operations" -
      fi
      exit "$1"
    }

    progress_record() {
      record=$(cat "$state/status")
      grep -Fx "status=$1" <<< "$record" >/dev/null
      grep -Fx "checksum=$actual" <<< "$record" >/dev/null
    }

    readiness_snapshot() {
      readiness_phase=$1
      readiness_now=$(monotonic_seconds)
      readiness_elapsed=$((readiness_now - readiness_started))
      printf 'phase=%s\nelapsed=%s\n' "$readiness_phase" "$readiness_elapsed" \
        > "$state/readiness.$$"
      mv -T "$state/readiness.$$" "$state/readiness"
    }

    readiness_emit() {
      readiness_snapshot "$1"
      printf 'readiness phase=%s elapsed=%ss\n' "$readiness_phase" "$readiness_elapsed"
    }

    readiness_failure() {
      readiness_status=$1
      set +e
      readiness_snapshot "$readiness_phase"
      printf 'nfsd-v40-lock-operation: readiness failed phase=%s status=%s elapsed=%ss\n' \
        "$readiness_phase" "$readiness_status" "$readiness_elapsed" >&2
      printf 'findmnt=' >&2
      timeout --kill-after=1 5 findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS \
        --mountpoint "$mount_main" >&2 || printf 'unavailable\n' >&2
      printf 'dmesg-tail:\n' >&2
      timeout --kill-after=1 5 dmesg 2>&1 | tail -n 20 >&2
      exit "$readiness_status"
    }

    case "''${1-}" in
      prepare)
        test ! -e "$state" || fail "state already exists"
        install -d -m 0700 "$state"
        install -d -m 0755 "$mount_main" "$mount_fresh"
        ! mountpoint -q "$mount_main" || fail "persistent mount already exists"
        ! mountpoint -q "$mount_fresh" || fail "fresh mount already exists"
        timeout 30 mount -t nfs -o vers=4.0,proto=tcp,local_lock=none ${serverAddress}:/ "$mount_main"
        findmnt -rn -o ID --mountpoint "$mount_main" > "$state/mount-id"
        mounted
        printf '%s\n' "$seed" > "$state/seed"
        expected=$(printf '%s\n' "$seed" | sha256sum | cut -d' ' -f1)
        readiness_started=$(monotonic_seconds)
        readiness_emit seed-readiness
        set +e
        timeout --kill-after=5 150 ${pkgs.bash}/bin/bash -c '
          set -euo pipefail
          state=$1
          mount_main=$2
          expected=$3
          dd if="$state/seed" of="$mount_main/seed.tmp" conv=fsync status=none
          mv "$mount_main/seed.tmp" "$mount_main/seed"
          actual=$(sha256sum "$mount_main/seed" | cut -d" " -f1)
          test "$actual" = "$expected"
        ' seed-readiness "$state" "$mount_main" "$expected"
        readiness_status=$?
        set -e
        test "$readiness_status" -eq 0 || readiness_failure "$readiness_status"
        integrity
        readiness_emit ready
        printf 'checksum=%s\n' "$expected"
        ;;
      start)
        mounted
        test ! -e "$state/pid" || fail "worker already exists"
        nohup "$0" worker > "$state/workload.log" 2>&1 < /dev/null &
        printf '%s\n' "$!" > "$state/pid"
        ;;
      worker)
        operations=0
        trap 'worker_exit "$?"' EXIT
        started=$(monotonic_seconds)
        deadline=$((started + ${toString workerBudget}))
        printf '%s\n' "$deadline" > "$state/deadline.$$"
        mv -T "$state/deadline.$$" "$state/deadline"
        while :; do
          before_deadline
          test ! -e "$state/stop" || break
          mounted
          printf 'ordinary-nfs-operation-%08d\n' "$operations" > "$state/payload"
          dd if="$state/payload" of="$mount_main/operation.tmp" conv=fsync status=none
          mv -T "$mount_main/operation.tmp" "$mount_main/operation"
          cmp "$state/payload" "$mount_main/operation"
          ${pkgs.python3}/bin/python3 ${lockStep} "$mount_main" "$operations"
          integrity
          before_deadline
          operations=$((operations + 1))
          status running "$operations" "$actual"
          sleep 0.05
        done
        integrity
        before_deadline
        status stopped "$operations" "$actual"
        ;;
      checkpoint)
        read_deadline
        mounted
        pid=$(cat "$state/pid")
        kill -0 "$pid" || fail "worker stopped"
        integrity
        progress_record running
        kill -0 "$pid" || fail "worker stopped"
        before_deadline
        printf '%s\n' "$record"
        ;;
      fresh)
        mounted
        ! mountpoint -q "$mount_fresh" || fail "fresh mount already exists"
        timeout 30 mount -t nfs -o vers=4.0,proto=tcp,local_lock=none,nosharecache ${serverAddress}:/ "$mount_fresh"
        cmp "$state/seed" "$mount_fresh/seed"
        printf 'fresh-ordinary-operation\n' > "$state/fresh"
        dd if="$state/fresh" of="$mount_fresh/fresh.tmp" conv=fsync status=none
        mv -T "$mount_fresh/fresh.tmp" "$mount_fresh/fresh"
        cmp "$state/fresh" "$mount_fresh/fresh"
        timeout 30 umount "$mount_fresh"
        ;;
      stop)
        read_deadline
        mounted
        pid=$(cat "$state/pid")
        kill -0 "$pid" || fail "worker stopped before cleanup"
        before_deadline
        : > "$state/stop"
        timeout ${toString checkpointTimeout} tail --pid="$pid" -f /dev/null
        ! kill -0 "$pid" 2>/dev/null || fail "worker did not stop"
        before_deadline
        integrity
        progress_record stopped
        ! kill -0 "$pid" 2>/dev/null || fail "worker did not stop"
        before_deadline
        printf '%s\n' "$record"
        ;;
      cleanup)
        ! kill -0 "$(cat "$state/pid")" 2>/dev/null || fail "worker still running"
        ! mountpoint -q "$mount_fresh" || fail "fresh mount still active"
        timeout 30 umount "$mount_main"
        ! mountpoint -q "$mount_main" || fail "persistent mount still active"
        ;;
      *) fail "unsupported command" ;;
    esac
  '';

  oracleScript = ''
    require 'json'
    require 'shellwords'

    expected_qualification = ${rubyJson qualification}
    raise 'qualification context does not match helper' unless @qualification == expected_qualification
    raise 'qualification row does not match helper' unless ROW == @qualification.fetch('row')
    plan_set = @qualification.fetch('planSet')
    captured_set = @qualification.fetch('capturedSet')
    planned = plan_set.fetch('members')
    members = captured_set.fetch('members')
    expect(plan_set.fetch('kernelVersion')).to eq('6.12.48')
    expect(plan_set.fetch('targetRequirements').fetch('kernelBuildRevision')).to eq(1)
    expect(planned.length).to be >= 3
    expect(planned.length).to eq(${toString memberCount})
    expect(members.length).to eq(planned.length)
    expect(planned.first(3).map { |member| member.values_at('release', 'payloadRevision', 'predecessorRelease') }).to eq(
      [['6.12.48.1', 2, nil], ['6.12.48.2', 1, '6.12.48.1'], ['6.12.48.3', 1, '6.12.48.2']],
    )
    planned.each_with_index do |member, index|
      expect(member.fetch('releaseOrdinal')).to eq(index + 1)
      predecessor = index.zero? ? nil : planned.fetch(index - 1).fetch('release')
      expect(member.fetch('predecessorRelease')).to eq(predecessor)
    end
    expect(ROW.values_at('scope', 'role', 'platformId', 'runnerClass', 'supported')).to eq(
      ['fix', 'operation-safety', 'amd', 'amd-livepatch', true],
    )
    expect(ROW.fetch('oracleIds')).to eq(['nfsd-v40-lock-operation-safety'])
    expect(members.map { |member| member.fetch('release') }).to eq(planned.map { |member| member.fetch('release') })
    expect(plan_set.fetch('tipRelease')).to eq(members.last.fetch('release'))
    vendor = machine.succeeds("awk -F: '/vendor_id/{gsub(/ /, \"\", $2); print $2; exit}' /proc/cpuinfo")[1].strip
    expect(vendor).to eq('AuthenticAMD')

    members.each_with_index do |member, index|
      expect(member.fetch('release')).to eq("6.12.48.#{index + 1}")
      identity = member.fetch('identity')
      expect(identity.keys.sort).to eq(%w[
        closureSha256 flakeLockSha256 inputDigest inspectionSha256 manifestSha256
        module moduleName moduleSha256 producer sourceRevision targetId vermagic
      ].sort)
      evidence = "#{Shellwords.escape(identity.fetch('producer'))}/share/vpsadminos-livepatch"
      machine.all_succeed(
        "test \"$(sha256sum #{Shellwords.escape(identity.fetch('module'))} | cut -d' ' -f1)\" = #{identity.fetch('moduleSha256')}",
        "test \"$(sha256sum #{evidence}/manifest.json | cut -d' ' -f1)\" = #{identity.fetch('manifestSha256')}",
        "test \"$(sha256sum #{evidence}/inspection.json | cut -d' ' -f1)\" = #{identity.fetch('inspectionSha256')}",
        "test \"$(sha256sum #{evidence}/closure.json | cut -d' ' -f1)\" = #{identity.fetch('closureSha256')}",
        "jq -e '.matches == true and .mismatches == {}' #{evidence}/closure.json",
        "jq -e --arg name #{Shellwords.escape(identity.fetch('moduleName'))} '.module.name == $name and .buildInvocation.nonReplaceRequested == true' #{evidence}/inspection.json",
      )
    end

    def nfsd_inventory(server, members, active)
      data = JSON.parse(server.succeeds('live-patches status --json', timeout: ${toString localCheckTimeout})[1])
      raise 'unexpected manager schema' unless data.keys.sort == %w[
        complete currentRelease errors expectedRelease kind modules schemaVersion
      ].sort
      release = active.zero? ? '6.12.48' : members.fetch(active - 1).fetch('release')
      raise 'incomplete manager status' unless data.values_at('schemaVersion', 'kind', 'complete') == [1, 'status', true]
      raise 'manager status errors' unless data.fetch('errors') == []
      raise 'manager release mismatch' unless data.values_at('currentRelease', 'expectedRelease') == [release, release]
      rows = data.fetch('modules')
      raise 'manager inventory count mismatch' unless rows.length == members.length
      members.each_with_index do |member, index|
        enabled = index < active
        expected = {
          'ordinal' => index + 1, 'release' => member.fetch('release'),
          'module' => member.fetch('identity').fetch('moduleName'),
          'configured' => true, 'present' => enabled,
          'enabled' => enabled ? 1 : 'missing', 'transition' => enabled ? 0 : 'missing',
          'replace' => enabled ? 0 : 'missing',
          'state' => enabled ? 'active' : 'configured-not-loaded',
          'canonicalModule' => member.fetch('identity').fetch('moduleName'),
          'acceptedVariant' => 'canonical',
        }
        raise 'manager member state mismatch' unless rows.fetch(index) == expected
      end
    end

    def nfsd_local(machine, *commands)
      commands.each { |command| machine.succeeds(command, timeout: ${toString localCheckTimeout}) }
    end

    def nfsd_progress(client, checksum, previous)
      client.wait_until_succeeds(
        "nfsd-v40-lock-operation checkpoint | awk -F= '/^operations=/{if ($2 > #{previous}) ok=1} END {exit !ok}'",
        timeout: ${toString checkpointTimeout},
      )
      text = client.succeeds('nfsd-v40-lock-operation checkpoint', timeout: ${toString checkpointTimeout})[1]
      raise 'checkpoint is not running' unless text.lines(chomp: true).include?('status=running')
      expect(text[/^checksum=([0-9a-f]{64})$/, 1]).to eq(checksum)
      operations = Integer(text.match(/^operations=([0-9]+)$/).captures.fetch(0), 10)
      raise 'operations did not advance' unless operations > previous
      operations
    end

    def nfsd_boot_tree(server)
      booted = server.succeeds('readlink -e /run/booted-system', timeout: ${toString localCheckTimeout})[1].strip
      native = server.succeeds('readlink -e /run/booted-system/kernel-modules/lib/modules/6.12.48', timeout: ${toString localCheckTimeout})[1].strip
      raise 'booted generation is not immutable' unless booted.match?(%r{\A/nix/store/[^/]+\z})
      raise 'native module tree is not immutable' unless native.match?(%r{\A/nix/store/[^/]+/lib/modules/6\.12\.48\z})
      [booted, native]
    end

    def nfsd_client_native(client)
      nfsd_local(
        client,
        'test "$(uname -r)" = ${stableKernelVersion}',
        "grep -F '\"kernelSourceRevision\":\"${stableKernel.rev}\"' /etc/vpsadminos/security-evidence.json",
        'test ! -d /sys/kernel/livepatch || test -z "$(ls -A /sys/kernel/livepatch)"',
      )
    end

    machine.all_succeed('test "$(uname -r)" = 6.12.48', 'sv check nfsd')
    boot_tree = nfsd_boot_tree(machine)
    nfsd_inventory(machine, members, 0)
    server_log_start = machine.succeeds('dmesg | wc -l')[1].to_i
    nfs_client.start
    nfs_client.wait_until_online
    nfsd_client_native(nfs_client)
    client_log_start = nfs_client.succeeds('dmesg | wc -l')[1].to_i
    prepared = nfs_client.succeeds('nfsd-v40-lock-operation prepare', timeout: 210)[1]
    checksum = prepared.match(/^checksum=([0-9a-f]{64})$/).captures.fetch(0)
    nfs_client.succeeds('nfsd-v40-lock-operation start', timeout: ${toString localCheckTimeout})
    progress = nfsd_progress(nfs_client, checksum, 0)
    native_progress = progress

    forward = members.each_with_index.map do |member, index|
      machine.succeeds("live-patches load #{index + 1}", timeout: ${toString transitionTimeout})
      nfsd_inventory(machine, members, index + 1)
      expect(nfsd_boot_tree(machine)).to eq(boot_tree)
      nfsd_local(
        machine,
        'sv check nfsd',
        "test \"$(readlink -e /lib/modules/#{member.fetch('release')})\" = #{Shellwords.escape(boot_tree.fetch(1))}",
      )
      nfsd_client_native(nfs_client)
      progress = nfsd_progress(nfs_client, checksum, progress)
      nfs_client.succeeds('nfsd-v40-lock-operation fresh', timeout: ${toString freshTimeout})
      {release: member.fetch('release'), enabled: 1, transition: 0, replace: 0, progress: progress}
    end

    reverse = members.each_index.reverse_each.map do |index|
      member = members.fetch(index)
      machine.succeeds("live-patches unload #{index + 1}", timeout: ${toString transitionTimeout})
      nfsd_inventory(machine, members, index)
      expect(nfsd_boot_tree(machine)).to eq(boot_tree)
      nfsd_local(
        machine,
        'sv check nfsd',
        "test ! -e /lib/modules/#{member.fetch('release')} && test ! -L /lib/modules/#{member.fetch('release')}",
        "test ! -d /sys/kernel/livepatch/#{member.fetch('identity').fetch('moduleName')}",
        "test ! -d /sys/module/#{member.fetch('identity').fetch('moduleName')}",
      )
      nfsd_client_native(nfs_client)
      progress = nfsd_progress(nfs_client, checksum, progress)
      nfs_client.succeeds('nfsd-v40-lock-operation fresh', timeout: ${toString freshTimeout})
      predecessor = index.zero? ? '6.12.48' : members.fetch(index - 1).fetch('release')
      {removedRelease: member.fetch('release'), release: predecessor, moduleRemoved: true, progress: progress}
    end

    stopped = nfs_client.succeeds('nfsd-v40-lock-operation stop', timeout: ${toString stopTimeout})[1]
    expect(stopped.match(/^checksum=([0-9a-f]{64})$/).captures.fetch(0)).to eq(checksum)
    final_progress = Integer(stopped.match(/^operations=([0-9]+)$/).captures.fetch(0), 10)
    expect(final_progress).to be >= progress
    nfs_client.succeeds('nfsd-v40-lock-operation cleanup', timeout: 120)
    machine.all_succeed('timeout 30 exportfs -ua', 'timeout 30 rpc.nfsd 0', 'timeout 30 sv stop nfsd', 'test "$(cat /proc/fs/nfsd/threads)" = 0')
    nfsd_client_native(nfs_client)
    noise = /BUG:|kernel BUG at|WARNING:|Oops:|general protection fault|[Kk]ernel panic|blocked for more than|soft lockup|hard LOCKUP|(?:rcu|RCU).*stall|livepatch.*(?:error|failed)|NFS:.*(?:fatal|error)|RPC:.*(?:fatal|error)/
    expect(machine.succeeds("dmesg | tail -n +#{server_log_start + 1}")[1]).not_to match(noise)
    expect(nfs_client.succeeds("dmesg | tail -n +#{client_log_start + 1}")[1]).not_to match(noise)
    marker = {
      schemaVersion: 1, oracleId: 'nfsd-v40-lock-operation-safety',
      platformId: ROW.fetch('platformId'), runnerClass: ROW.fetch('runnerClass'),
      rowId: ROW.fetch('rowId'), setId: ROW.fetch('setId'),
      release: plan_set.fetch('tipRelease'), nativeRelease: plan_set.fetch('kernelVersion'),
      bindings: @qualification.fetch('bindings'),
      members: members.map { |member| member.slice('release', 'identity') },
      workload: {
        protocol: '4.0', transport: 'tcp', locking: 'posix', localLock: 'none',
        mounts: 1, freshMounts: members.length * 2, continuous: true,
        integritySha256: checksum, nativeProgress: native_progress, finalProgress: final_progress,
      },
      forward: forward, reverse: reverse,
      cleanup: {workerStopped: true, mountsRemoved: true, serverStopped: true},
      kernelHealth: 'clean',
    }
    puts "VPSADMINOS_LIVEPATCH_ORACLE_RESULT #{JSON.generate(marker)}"
  '';
in
{
  modules = [
    (
      { pkgs, ... }:
      {
        networking.custom = ''
          ip addr add ${serverAddress}/24 dev eth1
          ip link set eth1 up
        '';
        networking.firewall.allowedTCPPorts = [ 2049 ];
        system.activationScripts.nfsdSequenceQualification = ''
          ${pkgs.coreutils}/bin/install -d -m 0755 /srv/nfsd-v40-lock
        '';
        services.nfs.server = {
          enable = true;
          nfsd.allowedVersions = [ "4.0" ];
          exports = ''
            /srv/nfsd-v40-lock ${clientAddress}(rw,sync,no_subtree_check,no_root_squash,insecure,fsid=0)
          '';
        };
        environment.systemPackages = [ pkgs.jq ];
      }
    )
  ];
  targetNetworks = network;
  extraMachines.nfs_client =
    (import ../../../../../../../tests/machines/vpsadminos/with-empty.nix {
      inherit pkgs;
      config = { lib, pkgs, ... }: {
        boot.kernelVersion = lib.mkForce stableKernelVersion;
        boot.kernelBuildRevision = lib.mkForce 1;
        boot.qemu = {
          cpus = 2;
          cpu = {
            cores = 2;
            threads = 1;
            sockets = 1;
          };
          memory = 2048;
        };
        networking.custom = ''
          ip addr add ${clientAddress}/24 dev eth1
          ip link set eth1 up
        '';
        services.live-patches = {
          enable = false;
          loadOnBoot = false;
          loadOnSwitch = false;
        };
        environment.systemPackages = [
          operationTool
          pkgs.coreutils
          pkgs.diffutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.nfs-utils
          pkgs.util-linux
        ];
      };
    })
    // {
      networks = network;
    };
  oracleScripts.operation-safety = oracleScript;
}
