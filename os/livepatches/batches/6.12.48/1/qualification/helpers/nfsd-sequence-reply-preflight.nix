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
  localCheckTimeout = 15;
  checkpointTimeout = 30;
  transitionTimeout = 240;
  freshTimeout = 90;
  stopTimeout = 60;
  memberCount = builtins.length qualification.planSet.members;
  # Reserve both checkpoint calls and the wait loop's last retry/sleep.
  checkpointBudget = 2 * checkpointTimeout + 2;
  # Each transition checks five server and three client predicates, plus
  # at most seven server commands per member (all active is the worst case).
  cycleBudget =
    transitionTimeout + freshTimeout + checkpointBudget + localCheckTimeout * (8 + 7 * memberCount);
  # Start, initial and pre-reverse checkpoints, stop/integrity and slack.
  workerBudget =
    2 * memberCount * cycleBudget + localCheckTimeout + 2 * checkpointBudget + stopTimeout + 120;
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

    before_deadline() {
      test "$(monotonic_seconds)" -lt "$1" || fail "workload deadline exceeded"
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
        trap 'if test "$?" -ne 0; then status failed "$operations" - || :; fi' EXIT
        started=$(monotonic_seconds)
        deadline=$((started + ${toString workerBudget}))
        printf '%s\n' "$deadline" > "$state/deadline"
        while test ! -e "$state/stop"; do
          before_deadline "$deadline"
          mounted
          printf 'ordinary-nfs-operation-%08d\n' "$operations" > "$state/payload"
          dd if="$state/payload" of="$mount_main/operation.tmp" conv=fsync status=none
          mv -T "$mount_main/operation.tmp" "$mount_main/operation"
          cmp "$state/payload" "$mount_main/operation"
          integrity
          before_deadline "$deadline"
          operations=$((operations + 1))
          status running "$operations" "$actual"
          sleep 0.05
        done
        integrity
        before_deadline "$deadline"
        status stopped "$operations" "$actual"
        ;;
      checkpoint)
        mounted
        pid=$(cat "$state/pid")
        kill -0 "$pid" || fail "worker stopped"
        grep -Fx 'status=running' "$state/status" >/dev/null
        deadline=$(cat "$state/deadline")
        before_deadline "$deadline"
        integrity
        # Admit one status snapshot taken after the integrity read.
        record=$(cat "$state/status")
        [[ "$record" == status=running$'\n'* ]] || fail "worker is not running"
        kill -0 "$pid" || fail "worker stopped"
        before_deadline "$deadline"
        printf '%s\n' "$record"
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
    expect(plan_set.fetch('targetRequirements').fetch('kernelBuildRevision')).to eq(1)
    native_release = plan_set.fetch('kernelVersion')
    planned_members = plan_set.fetch('members')
    captured_members = captured_set.fetch('members')
    expect(captured_members.map { |member| member.fetch('release') }).to eq(planned_members.map { |member| member.fetch('release') })
    raise 'empty qualification prefix' if planned_members.empty?
    expect(plan_set.fetch('tipRelease')).to eq(planned_members.last.fetch('release'))
    expect(planned_members.first.fetch('payloadRevision')).to eq(2)
    expect(ROW.fetch('scope')).to eq('fix')
    expect(ROW.fetch('role')).to eq('operation-safety')
    expect(ROW.fetch('oracleIds')).to eq(['nfsd-sequence-operation-safety'])
    expect(ROW.fetch('platformId')).to eq('amd')
    expect(ROW.fetch('runnerClass')).to eq('amd-livepatch')
    expect(ROW.fetch('supported')).to eq(true)

    members = planned_members.each_with_index.map do |planned, index|
      ordinal = index + 1
      release = "#{native_release}.#{ordinal}"
      expect(planned.values_at('kernelVersion', 'releaseOrdinal', 'release', 'predecessorRelease')).to eq(
        [native_release, ordinal, release, index.zero? ? nil : planned_members[index - 1].fetch('release')]
      )
      revision = planned.fetch('payloadRevision')
      raise 'invalid payload revision' unless revision.is_a?(Integer) && revision.positive?
      identity = captured_members.fetch(index).fetch('identity')
      expect(identity.keys.sort).to eq(%w[
        closureSha256 flakeLockSha256 inputDigest inspectionSha256 manifestSha256
        module moduleName moduleSha256 producer sourceRevision targetId vermagic
      ].sort)
      { 'ordinal' => ordinal, 'release' => release, 'payloadRevision' => revision, 'identity' => identity }
    end
    names = members.map { |member| member.fetch('identity').fetch('moduleName') }
    raise 'invalid or repeated captured module name' unless names.uniq == names && names.all? { |name| /\A[a-zA-Z0-9_]+\z/.match?(name) }

    vendor = machine.succeeds("awk -F: '/vendor_id/{gsub(/ /, \"\", $2); print $2; exit}' /proc/cpuinfo")[1].strip
    expect(vendor).to eq('AuthenticAMD')
    members.each do |member|
      identity = member.fetch('identity')
      evidence = "#{Shellwords.escape(identity.fetch('producer'))}/share/vpsadminos-livepatch"
      batch = JSON.generate({ release: member.fetch('release'), releaseOrdinal: member.fetch('ordinal'), payloadRevision: member.fetch('payloadRevision') })
      module_name, target_id, input_digest = identity.values_at('moduleName', 'targetId', 'inputDigest').map { |value| Shellwords.escape(value) }
      machine.all_succeed(
        "test \"$(sha256sum #{Shellwords.escape(identity.fetch('module'))} | cut -d' ' -f1)\" = #{Shellwords.escape(identity.fetch('moduleSha256'))}",
        "test \"$(sha256sum #{evidence}/manifest.json | cut -d' ' -f1)\" = #{Shellwords.escape(identity.fetch('manifestSha256'))}",
        "test \"$(sha256sum #{evidence}/inspection.json | cut -d' ' -f1)\" = #{Shellwords.escape(identity.fetch('inspectionSha256'))}",
        "test \"$(sha256sum #{evidence}/closure.json | cut -d' ' -f1)\" = #{Shellwords.escape(identity.fetch('closureSha256'))}",
        "jq -e --argjson batch #{Shellwords.escape(batch)} --arg name #{module_name} --arg target #{target_id} --arg digest #{input_digest} '.batch == $batch and .moduleName == $name and .kernelTarget.id == $target and .inputDigest == $digest and .mode == \"additive\"' #{evidence}/manifest.json",
        "jq -e '.matches == true and .mismatches == {}' #{evidence}/closure.json",
        "jq -e --arg name #{module_name} '.module.name == $name and .buildInvocation.nonReplaceRequested == true' #{evidence}/inspection.json",
      )
    end
    machine.all_succeed(
      'test "$(uname -r)" = 6.12.48',
      'sv check nfsd',
    )

    def nfsd_release(members, depth, native_release)
      depth.zero? ? native_release : members.fetch(depth - 1).fetch('release')
    end

    def nfsd_inventory(machine, members, depth, native_release)
      current_release = nfsd_release(members, depth, native_release)
      data = JSON.parse(machine.succeeds('live-patches status --json', timeout: ${toString localCheckTimeout})[1])
      expected_keys = %w[
        complete currentRelease errors expectedRelease kind modules schemaVersion
      ]
      raise 'unexpected manager status schema' unless data.keys.sort == expected_keys.sort
      raise 'manager status is incomplete' unless data.values_at('schemaVersion', 'kind', 'complete') == [1, 'status', true]
      raise 'manager status reported errors' unless data.fetch('errors') == []
      raise 'manager release mismatch' unless data.values_at('currentRelease', 'expectedRelease') == [current_release, current_release]

      expected = members.map do |member|
        ordinal, release = member.values_at('ordinal', 'release')
        module_name = member.fetch('identity').fetch('moduleName')
        active = ordinal <= depth
        {
          'ordinal' => ordinal,
          'release' => release,
          'module' => module_name,
          'configured' => true,
          'present' => active,
          'enabled' => active ? 1 : 'missing',
          'transition' => active ? 0 : 'missing',
          'replace' => active ? 0 : 'missing',
          'state' => active ? 'active' : 'configured-not-loaded',
          'canonicalModule' => module_name,
          'acceptedVariant' => 'canonical',
        }
      end
      raise 'manager inventory does not equal the captured module state' unless data.fetch('modules') == expected
    end

    def nfsd_local_checks(machine, *commands)
      commands.each { |command| machine.succeeds(command, timeout: ${toString localCheckTimeout}) }
    end

    def nfsd_prefix(machine, members, depth, native_release, boot_tree)
      nfsd_inventory(machine, members, depth, native_release)
      release = nfsd_release(members, depth, native_release)
      nfsd_local_checks(
        machine,
        "test \"$(uname -r)\" = #{Shellwords.escape(release)}",
        'sv check nfsd',
      )
      expect(nfsd_boot_tree(machine)).to eq(boot_tree)
      members.each do |member|
        name = Shellwords.escape(member.fetch('identity').fetch('moduleName'))
        patch = "/sys/kernel/livepatch/#{name}"
        link = "/lib/modules/#{Shellwords.escape(member.fetch('release'))}"
        if member.fetch('ordinal') <= depth
          nfsd_local_checks(
            machine,
            "test -d /sys/module/#{name}",
            "test \"$(cat #{patch}/enabled)\" = 1",
            "test \"$(cat #{patch}/transition)\" = 0",
            "test \"$(cat #{patch}/replace)\" = 0",
            "test -L #{link}",
          )
          expect(machine.succeeds("readlink #{link}", timeout: ${toString localCheckTimeout})[1].strip).to eq(boot_tree.fetch(1))
          expect(machine.succeeds("readlink -e #{link}", timeout: ${toString localCheckTimeout})[1].strip).to eq(boot_tree.fetch(1))
        else
          nfsd_local_checks(
            machine,
            "test ! -e #{patch} && test ! -e /sys/module/#{name}",
            "test ! -e #{link} && test ! -L #{link}",
          )
        end
      end
    end

    def nfsd_progress(client, checksum, previous = 0)
      client.wait_until_succeeds(
        "nfsd-sequence-operation checkpoint | awk -F= '/^operations=/{if ($2 > #{previous}) ok=1} END {exit !ok}'",
        timeout: ${toString checkpointTimeout},
      )
      checkpoint = client.succeeds('nfsd-sequence-operation checkpoint', timeout: ${toString checkpointTimeout})[1]
      expect(checkpoint.match(/^checksum=([0-9a-f]{64})$/).captures.fetch(0)).to eq(checksum)
      operations = Integer(checkpoint.match(/^operations=([0-9]+)$/).captures.fetch(0), 10)
      raise 'operations did not advance' unless operations > previous
      operations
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
      nfsd_local_checks(
        client,
        'test "$(uname -r)" = ${stableKernelVersion}',
        "grep -F '\"kernelSourceRevision\":\"${stableKernel.rev}\"' /etc/vpsadminos/security-evidence.json",
        'test ! -d /sys/kernel/livepatch || test -z "$(ls -A /sys/kernel/livepatch)"',
      )
    end

    def nfsd_boot_tree(server)
      booted = server.succeeds('readlink -e /run/booted-system', timeout: ${toString localCheckTimeout})[1].strip
      native = server.succeeds('readlink -e /run/booted-system/kernel-modules/lib/modules/6.12.48', timeout: ${toString localCheckTimeout})[1].strip
      raise 'booted generation is not immutable' unless booted.match?(%r{\A/nix/store/[^/]+\z})
      raise 'native module tree is not immutable' unless native.match?(%r{\A/nix/store/[^/]+/lib/modules/6\.12\.48\z})
      [booted, native]
    end

    boot_tree = nfsd_boot_tree(machine)
    nfsd_prefix(machine, members, 0, native_release, boot_tree)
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
    nfs_client.succeeds('nfsd-sequence-operation start', timeout: ${toString localCheckTimeout})
    native_progress = nfsd_progress(nfs_client, checksum)
    progress = native_progress
    steps = []
    before_reverse = nil
    [["load", members], ["unload", members.reverse]].each do |direction, order|
      order.each do |member|
        ordinal = member.fetch('ordinal')
        depth = direction == 'load' ? ordinal : ordinal - 1
        machine.succeeds("live-patches #{direction} #{ordinal}", timeout: ${toString transitionTimeout})
        nfsd_prefix(machine, members, depth, native_release, boot_tree)
        nfsd_client_native(nfs_client)
        progress = nfsd_progress(nfs_client, checksum, progress)
        nfs_client.succeeds('nfsd-sequence-operation fresh', timeout: ${toString freshTimeout})
        steps << {
          direction: direction, ordinal: ordinal, release: nfsd_release(members, depth, native_release),
          activeReleases: members.take(depth).map { |entry| entry.fetch('release') }, operations: progress,
          integritySha256: checksum,
        }
        if direction == 'load' && depth == members.length
          # Preserve the singleton oracle's extra progress check before the first removal.
          progress = nfsd_progress(nfs_client, checksum, progress)
          before_reverse = progress
        end
      end
    end
    stopped = nfs_client.succeeds('nfsd-sequence-operation stop', timeout: ${toString stopTimeout})[1]
    expect(stopped.match(/^checksum=([0-9a-f]{64})$/).captures.fetch(0)).to eq(checksum)
    final_progress = Integer(stopped.match(/^operations=([0-9]+)$/).captures.fetch(0), 10)
    expect(final_progress).to be >= progress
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
      schemaVersion: 2,
      oracleId: 'nfsd-sequence-operation-safety',
      platformId: ROW.fetch('platformId'), runnerClass: ROW.fetch('runnerClass'),
      rowId: ROW.fetch('rowId'), setId: ROW.fetch('setId'),
      release: plan_set.fetch('tipRelease'), nativeRelease: native_release,
      bindings: @qualification.fetch('bindings'), members: members, steps: steps,
      workload: {
        protocol: '4.1', transport: 'tcp', mounts: 1, freshMounts: steps.length,
        continuous: true, integritySha256: checksum,
        progress: { native: native_progress, beforeReverse: before_reverse, final: final_progress },
      },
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
