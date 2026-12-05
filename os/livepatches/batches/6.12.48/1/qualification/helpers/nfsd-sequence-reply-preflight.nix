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
  operationTool = pkgs.writeShellScriptBin "nfsd-sequence-operation" ''
    set -euo pipefail
    state=/run/nfsd-sequence-operation
    mount_main=/mnt/nfsd-sequence-main
    mount_fresh=/mnt/nfsd-sequence-fresh
    seed=nfsd-sequence-operation-integrity-v1

    fail() {
      echo "nfsd-sequence-operation: $*" >&2
      exit 1
    }

    mounted() {
      mountpoint -q "$mount_main" || fail "persistent mount is missing"
      test "$(findmnt -rn -o ID --mountpoint "$mount_main")" = "$(cat "$state/mount-id")" \
        || fail "persistent mount was replaced"
      findmnt -rn -o OPTIONS --mountpoint "$mount_main" | tr ',' '\n' | grep -Fx 'vers=4.1' >/dev/null
      findmnt -rn -o OPTIONS --mountpoint "$mount_main" | tr ',' '\n' | grep -Fx 'proto=tcp' >/dev/null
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
      printf 'nfsd-sequence-operation: readiness failed phase=%s status=%s elapsed=%ss\n' \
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
        timeout 30 mount -t nfs -o vers=4.1,proto=tcp ${serverAddress}:/ "$mount_main"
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
        deadline=$((SECONDS + 600))
        trap 'status failed "$operations" -' ERR
        while test ! -e "$state/stop"; do
          test "$SECONDS" -lt "$deadline" || fail "workload deadline exceeded"
          mounted
          printf 'ordinary-nfs-operation-%08d\n' "$operations" > "$state/payload"
          dd if="$state/payload" of="$mount_main/operation.tmp" conv=fsync status=none
          mv -T "$mount_main/operation.tmp" "$mount_main/operation"
          cmp "$state/payload" "$mount_main/operation"
          integrity
          operations=$((operations + 1))
          status running "$operations" "$actual"
          sleep 0.05
        done
        integrity
        status stopped "$operations" "$actual"
        ;;
      checkpoint)
        mounted
        kill -0 "$(cat "$state/pid")" || fail "worker stopped"
        grep -Fx 'status=running' "$state/status" >/dev/null
        integrity
        cat "$state/status"
        ;;
      fresh)
        mounted
        ! mountpoint -q "$mount_fresh" || fail "fresh mount already exists"
        timeout 30 mount -t nfs -o vers=4.1,proto=tcp,nosharecache ${serverAddress}:/ "$mount_fresh"
        cmp "$state/seed" "$mount_fresh/seed"
        printf 'fresh-ordinary-operation\n' > "$state/fresh"
        dd if="$state/fresh" of="$mount_fresh/fresh.tmp" conv=fsync status=none
        mv -T "$mount_fresh/fresh.tmp" "$mount_fresh/fresh"
        cmp "$state/fresh" "$mount_fresh/fresh"
        timeout 30 umount "$mount_fresh"
        ;;
      stop)
        mounted
        pid=$(cat "$state/pid")
        kill -0 "$pid" || fail "worker stopped before cleanup"
        : > "$state/stop"
        timeout 30 tail --pid="$pid" -f /dev/null
        ! kill -0 "$pid" 2>/dev/null || fail "worker did not stop"
        grep -Fx 'status=stopped' "$state/status" >/dev/null
        integrity
        cat "$state/status"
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
    expect(plan_set.fetch('kernelVersion')).to eq('6.12.48')
    expect(plan_set.fetch('members').length).to eq(1)
    expect(captured_set.fetch('members').length).to eq(plan_set.fetch('members').length)
    expect(ROW.fetch('scope')).to eq('fix')
    expect(ROW.fetch('role')).to eq('operation-safety')
    expect(ROW.fetch('oracleIds')).to eq(['nfsd-sequence-operation-safety'])
    expect(ROW.fetch('platformId')).to eq('amd')
    expect(ROW.fetch('runnerClass')).to eq('amd-livepatch')
    expect(ROW.fetch('supported')).to eq(true)

    member = captured_set.fetch('members').fetch(0)
    planned_member = plan_set.fetch('members').fetch(0)
    expect(planned_member.fetch('kernelVersion')).to eq(plan_set.fetch('kernelVersion'))
    expect(member.fetch('release')).to eq(planned_member.fetch('release'))
    expect(member.fetch('release')).to eq('6.12.48.1')
    identity = member.fetch('identity')
    expect(identity.keys.sort).to eq(%w[
      closureSha256 flakeLockSha256 inputDigest inspectionSha256 manifestSha256
      module moduleName moduleSha256 producer sourceRevision targetId vermagic
    ].sort)
    module_name = identity.fetch('moduleName')
    module_shell = Shellwords.escape(module_name)
    patch_dir = "/sys/kernel/livepatch/#{module_name}"
    evidence = "#{Shellwords.escape(identity.fetch('producer'))}/share/vpsadminos-livepatch"
    vendor = machine.succeeds("awk -F: '/vendor_id/{gsub(/ /, \"\", $2); print $2; exit}' /proc/cpuinfo")[1].strip
    expect(vendor).to eq('AuthenticAMD')
    machine.all_succeed(
      "test \"$(sha256sum #{Shellwords.escape(identity.fetch('module'))} | cut -d' ' -f1)\" = #{Shellwords.escape(identity.fetch('moduleSha256'))}",
      "test \"$(sha256sum #{evidence}/manifest.json | cut -d' ' -f1)\" = #{Shellwords.escape(identity.fetch('manifestSha256'))}",
      "test \"$(sha256sum #{evidence}/inspection.json | cut -d' ' -f1)\" = #{Shellwords.escape(identity.fetch('inspectionSha256'))}",
      "test \"$(sha256sum #{evidence}/closure.json | cut -d' ' -f1)\" = #{Shellwords.escape(identity.fetch('closureSha256'))}",
      "jq -e '.matches == true and .mismatches == {}' #{evidence}/closure.json",
      "jq -e --arg name #{module_shell} '.module.name == $name and .buildInvocation.nonReplaceRequested == true' #{evidence}/inspection.json",
      'test "$(uname -r)" = 6.12.48',
      "test ! -e #{Shellwords.escape(patch_dir)} && test ! -e /sys/module/#{module_shell}",
      'sv check nfsd',
    )

    def nfsd_inventory(machine, module_name, state, current_release)
      data = JSON.parse(machine.succeeds('live-patches status --json')[1])
      expected_keys = %w[
        complete currentRelease errors expectedRelease kind modules schemaVersion
      ]
      raise 'unexpected manager status schema' unless data.keys.sort == expected_keys.sort
      raise 'manager status is incomplete' unless data.values_at('schemaVersion', 'kind', 'complete') == [1, 'status', true]
      raise 'manager status reported errors' unless data.fetch('errors') == []
      raise 'manager release mismatch' unless data.values_at('currentRelease', 'expectedRelease') == [current_release, current_release]

      rows = data.fetch('modules')
      raise 'unexpected manager inventory' unless rows.length == 1
      expected = {
        'ordinal' => 1,
        'release' => '6.12.48.1',
        'module' => module_name,
        'configured' => true,
        'present' => state == 'active',
        'enabled' => state == 'active' ? 1 : 'missing',
        'transition' => state == 'active' ? 0 : 'missing',
        'replace' => state == 'active' ? 0 : 'missing',
        'state' => state,
        'canonicalModule' => module_name,
        'acceptedVariant' => 'canonical',
      }
      raise 'manager inventory does not equal the captured module state' unless rows.fetch(0) == expected
      data
    end

    def nfsd_progress(client, previous = 0)
      client.wait_until_succeeds(
        "nfsd-sequence-operation checkpoint | awk -F= '/^operations=/{if ($2 > #{previous}) ok=1} END {exit !ok}'",
        timeout: 30,
      )
      checkpoint = client.succeeds('nfsd-sequence-operation checkpoint')[1]
      Integer(checkpoint.match(/^operations=([0-9]+)$/).captures.fetch(0), 10)
    end

    def nfsd_server_snapshot(server, phase)
      puts "NFSD readiness #{phase}"
      puts server.succeeds(<<~CMD, timeout: 20)[1]
        for field in threads nfsv4gracetime nfsv4leasetime; do
          printf '%s=' "$field"
          timeout --kill-after=1 3 cat "/proc/fs/nfsd/$field" || true
        done
        timeout --kill-after=1 3 sv status nfsd || true
        timeout --kill-after=1 3 dmesg | tail -n 20
      CMD
    rescue StandardError => error
      warn "NFSD readiness diagnostic failed: #{error}"
    end

    def nfsd_client_native(client)
      client.all_succeed(
        'test "$(uname -r)" = ${stableKernelVersion}',
        "grep -F '\"kernelSourceRevision\":\"${stableKernel.rev}\"' /etc/vpsadminos/security-evidence.json",
        'test ! -d /sys/kernel/livepatch || test -z "$(ls -A /sys/kernel/livepatch)"',
      )
    end

    def nfsd_boot_tree(server)
      booted = server.succeeds('readlink -e /run/booted-system')[1].strip
      native = server.succeeds('readlink -e /run/booted-system/kernel-modules/lib/modules/6.12.48')[1].strip
      raise 'booted generation is not immutable' unless booted.match?(%r{\A/nix/store/[^/]+\z})
      raise 'native module tree is not immutable' unless native.match?(%r{\A/nix/store/[^/]+/lib/modules/6\.12\.48\z})
      [booted, native]
    end

    boot_tree = nfsd_boot_tree(machine)
    machine.succeeds('test ! -e /lib/modules/6.12.48.1 && test ! -L /lib/modules/6.12.48.1')
    nfsd_inventory(machine, module_name, 'configured-not-loaded', '6.12.48')
    dmesg_start = machine.succeeds('dmesg | wc -l')[1].to_i
    nfs_client.start
    nfs_client.wait_until_online
    nfsd_client_native(nfs_client)
    client_dmesg_start = nfs_client.succeeds('dmesg | wc -l')[1].to_i
    nfsd_server_snapshot(machine, 'before-prepare')
    begin
      prepared = nfs_client.succeeds('nfsd-sequence-operation prepare', timeout: 210)[1]
    rescue StandardError
      nfsd_server_snapshot(machine, 'prepare-failed')
      raise
    end
    nfsd_server_snapshot(machine, 'after-prepare')
    checksum = prepared.match(/^checksum=([0-9a-f]{64})$/).captures.fetch(0)
    nfs_client.succeeds('nfsd-sequence-operation start')
    native_progress = nfsd_progress(nfs_client)

    machine.succeeds('live-patches load 1', timeout: 240)
    machine.all_succeed(
      "test \"$(cat #{Shellwords.escape(patch_dir)}/enabled)\" = 1",
      "test \"$(cat #{Shellwords.escape(patch_dir)}/transition)\" = 0",
      "test \"$(cat #{Shellwords.escape(patch_dir)}/replace)\" = 0",
      'test "$(uname -r)" = 6.12.48.1',
      'sv check nfsd',
    )
    expect(nfsd_boot_tree(machine)).to eq(boot_tree)
    expect(machine.succeeds('readlink -e /lib/modules/6.12.48.1')[1].strip).to eq(boot_tree.fetch(1))
    nfsd_inventory(machine, module_name, 'active', '6.12.48.1')
    nfsd_client_native(nfs_client)
    forward_progress = nfsd_progress(nfs_client, native_progress)
    nfs_client.succeeds('nfsd-sequence-operation fresh', timeout: 90)
    before_reverse = nfsd_progress(nfs_client, forward_progress)

    machine.succeeds('live-patches unload 1', timeout: 240)
    machine.all_succeed(
      "test ! -e #{Shellwords.escape(patch_dir)} && test ! -e /sys/module/#{module_shell}",
      'test "$(uname -r)" = 6.12.48',
      'sv check nfsd',
    )
    expect(nfsd_boot_tree(machine)).to eq(boot_tree)
    machine.succeeds('test ! -e /lib/modules/6.12.48.1 && test ! -L /lib/modules/6.12.48.1')
    nfsd_inventory(machine, module_name, 'configured-not-loaded', '6.12.48')
    nfsd_client_native(nfs_client)
    reverse_progress = nfsd_progress(nfs_client, before_reverse)
    nfs_client.succeeds('nfsd-sequence-operation fresh', timeout: 90)
    stopped = nfs_client.succeeds('nfsd-sequence-operation stop', timeout: 60)[1]
    expect(stopped.match(/^checksum=([0-9a-f]{64})$/).captures.fetch(0)).to eq(checksum)
    final_progress = Integer(stopped.match(/^operations=([0-9]+)$/).captures.fetch(0), 10)
    expect(final_progress).to be >= reverse_progress
    nfs_client.succeeds('nfsd-sequence-operation cleanup', timeout: 120)
    machine.all_succeed(
      'timeout 30 exportfs -ua',
      'timeout 30 rpc.nfsd 0',
      'timeout 30 sv stop nfsd',
      'test "$(cat /proc/fs/nfsd/threads)" = 0',
    )
    nfsd_client_native(nfs_client)

    noise = /BUG:|kernel BUG at|WARNING:|Oops:|general protection fault|[Kk]ernel panic|blocked for more than|soft lockup|hard LOCKUP|(?:rcu|RCU).*stall|livepatch.*(?:error|failed)|NFS:.*(?:fatal|error)|RPC:.*(?:fatal|error)/
    expect(machine.succeeds("dmesg | tail -n +#{dmesg_start + 1}")[1]).not_to match(noise)
    expect(nfs_client.succeeds("dmesg | tail -n +#{client_dmesg_start + 1}")[1]).not_to match(noise)
    marker = {
      schemaVersion: 1,
      oracleId: 'nfsd-sequence-operation-safety',
      platformId: ROW.fetch('platformId'), runnerClass: ROW.fetch('runnerClass'),
      rowId: ROW.fetch('rowId'), setId: ROW.fetch('setId'),
      release: member.fetch('release'), nativeRelease: plan_set.fetch('kernelVersion'),
      identity: identity,
      workload: {
        protocol: '4.1', transport: 'tcp', mounts: 1, freshMounts: 2,
        continuous: true, integritySha256: checksum,
        progress: {
          native: native_progress, forward: forward_progress,
          beforeReverse: before_reverse, reverse: reverse_progress, final: final_progress,
        },
      },
      forward: { enabled: 1, transition: 0, replace: 0, release: member.fetch('release') },
      reverse: { moduleRemoved: true, release: plan_set.fetch('kernelVersion') },
      cleanup: { workerStopped: true, mountsRemoved: true, serverStopped: true },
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
          ${pkgs.coreutils}/bin/install -d -m 0755 /srv/nfsd-sequence
        '';
        services.nfs.server = {
          enable = true;
          nfsd.allowedVersions = [ "4.1" ];
          exports = ''
            /srv/nfsd-sequence ${clientAddress}(rw,sync,no_subtree_check,no_root_squash,insecure,fsid=0)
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
