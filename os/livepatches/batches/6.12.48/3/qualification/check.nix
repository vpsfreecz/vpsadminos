{
  pkgs,
  plan,
  ciTools,
}:
let
  repo = ../../../../../..;
  set = builtins.head (builtins.filter (set: set.id == "6.12.48.3") plan.sets);
  row = builtins.head (
    builtins.filter (row: row.oracleIds == [ "nfsd-v40-lock-operation-safety" ]) plan.rows
  );
  oracle = builtins.head (import ./oracles/nfsd-v40-replay-cache-limit.nix).oracles;
  sha = builtins.concatStringsSep "" (builtins.genList (_: "a") 64);
  capture = {
    schemaVersion = 1;
    sourceRevision = plan.sourceRevision;
    flakeLockSha256 = sha;
    rawBuildLogIdentity = "per-realization-only";
    selectedSets = plan.selectedSets;
    counts = {
      plannedMembers = plan.counts.plannedMembers;
      capturedMembers = plan.counts.plannedMembers;
    };
    sets = map (set: {
      inherit (set) id;
      members = map (
        member:
        let
          name = "synthetic_${pkgs.lib.replaceStrings [ "." ] [ "_" ] member.release}";
          producer = "/nix/store/00000000000000000000000000000000-${name}";
        in
        {
          inherit (member) release;
          identity = {
            inherit producer;
            module = "${producer}/${name}.ko";
            moduleName = name;
            moduleSha256 = sha;
            targetId = "synthetic-target";
            inputDigest = sha;
            manifestSha256 = sha;
            inspectionSha256 = sha;
            closureSha256 = sha;
            vermagic = "${set.kernelVersion} synthetic";
            sourceRevision = plan.sourceRevision;
            flakeLockSha256 = sha;
          };
          audit = {
            deriver = "${producer}.drv";
            requisites = [ producer ];
            buildLogIdentity = "per-realization-only";
            buildLogSha256 = sha;
          };
        }
      ) set.members;
    }) plan.sets;
  };
  qualification = import (repo + /tests/lib/livepatch-context.nix) {
    planJson = builtins.toJSON plan;
    captureJson = builtins.toJSON capture;
    rowId = row.rowId;
  };
  helper = import ./helpers/nfsd-v40-replay-cache-limit.nix {
    inherit pkgs oracle qualification;
  };
  operation =
    builtins.head
      ((builtins.head helper.extraMachines.nfs_client.config.imports) {
        inherit pkgs;
        inherit (pkgs) lib;
      }).environment.systemPackages;
  planFile = pkgs.writeText "nfsd-v40-plan.json" (builtins.toJSON plan);
  captureFile = pkgs.writeText "nfsd-v40-capture.json" (builtins.toJSON capture);
  oracleFile = pkgs.writeText "nfsd-v40-oracle.rb" helper.oracleScripts.operation-safety;
in
assert
  map (member: [
    member.release
    member.payloadRevision
    member.predecessorRelease
  ]) set.members == [
    [
      "6.12.48.1"
      2
      null
    ]
    [
      "6.12.48.2"
      1
      "6.12.48.1"
    ]
    [
      "6.12.48.3"
      1
      "6.12.48.2"
    ]
  ];
assert row.setId == set.id && row.platformId == "amd";
pkgs.runCommand "livepatch-qualification-6.12.48.3-check"
  {
    nativeBuildInputs = [ ciTools ];
  }
  ''
    mkdir -p "$out"
    ${pkgs.bash}/bin/bash -n ${operation}/bin/nfsd-v40-lock-operation
    ${pkgs.bash}/bin/bash -n ${repo}/os/livepatches/batches/6.12.48/3/qualification/validators/nfsd-v40-replay-cache-limit.sh
    ${pkgs.ruby}/bin/ruby -c ${oracleFile}
    grep -F 'vers=4.0,proto=tcp,local_lock=none' ${operation}/bin/nfsd-v40-lock-operation
    lock_program=$(sed -n 's|.*bin/python3 \([^ ]*\) "\$mount_main" "\$operations"|\1|p' ${operation}/bin/nfsd-v40-lock-operation)
    test -f "$lock_program"
    ${pkgs.python3}/bin/python3 -c 'import pathlib, sys; compile(pathlib.Path(sys.argv[1]).read_text(), sys.argv[1], "exec")' "$lock_program"
    mkdir -p "$TMPDIR/ordinary-lock"
    ${pkgs.python3}/bin/python3 "$lock_program" "$TMPDIR/ordinary-lock" 1
    grep -Fx 'ordinary-posix-lock-1' "$TMPDIR/ordinary-lock/posix-lock"
    ${pkgs.python3}/bin/python3 - ${pkgs.bash}/bin/bash ${operation}/bin/nfsd-v40-lock-operation <<'PY'
    import hashlib
    import pathlib
    import re
    import subprocess
    import sys
    import tempfile

    bash, rendered = sys.argv[1:]
    rendered = pathlib.Path(rendered).read_text()
    budget = int(re.search(r'^    deadline=\$\(\(started \+ (\d+)\)\)$', rendered, re.M)[1])
    assert budget == 3419
    # Project only the three local state-machine arms. No real mount, lock
    # program, process probe or wait is admitted to this fake-clock fixture.
    prefix = rendered[rendered.index('fail() {'):rendered.index('readiness_snapshot() {')]
    prefix, count = re.subn(r'^mounted\(\) \{\n.*?^\}\n', "", prefix, flags=re.M | re.S)
    assert count == 1
    worker = rendered[rendered.index('  worker)'):rendered.index('  fresh)')]
    worker, count = re.subn(r'^      /nix/store/[^\n]+/bin/python3 /nix/store/[^\n]+ "\$mount_main" "\$operations"$',
        '      local_lock_step "$operations"', worker, flags=re.M)
    assert count == 1
    stop = rendered[rendered.index('  stop)'):rendered.index('  cleanup)')]
    seed = re.search(r'^seed=([a-z0-9-]+)$', rendered, re.M)[1]
    checksum = hashlib.sha256((seed + '\n').encode()).hexdigest()
    stubs = """
    state=$2
    mount_main=$state/data
    seed=$3
    mode=$4
    mounted() { test -f "$mount_main/seed"; }
    monotonic_seconds() { cat "$state/clock"; }
    expire() { cat "$state/deadline" > "$state/clock"; }
    local_lock_step() {
      case "$mode:$1" in
        late-io:1) expire; touch "$state/stop" ;;
        failed-io:1) return 7 ;;
      esac
    }
    sleep() {
      case "$mode" in
        late-sleep) expire; touch "$state/stop" ;;
        on-time|late-final) touch "$state/stop" ;;
      esac
    }
    sha256sum() {
      if test "$#" -eq 1; then
        test "$1" = "$mount_main/seed"
        case "$mode" in
          late-final) if test -e "$state/stop"; then expire; fi ;;
          late-checkpoint|late-stop) expire ;;
          failed-record) printf 'status=failed\\noperations=1\\nchecksum=-\\n' > "$state/status" ;;
        esac
      fi
      command sha256sum "$@"
    }
    kill() { test "$1" = -0 && test "$2" = 12345 && test -e "$state/alive"; }
    timeout() {
      test "$*" = '30 tail --pid=12345 -f /dev/null'
      rm "$state/alive"
      if test "$mode" = late-wait; then expire; fi
    }
    """
    with tempfile.TemporaryDirectory() as tmp:
        tmp = pathlib.Path(tmp)
        tool = tmp / 'local-deadline-fixture'
        tool.write_text('set -euo pipefail\n' + prefix + stubs + '\ncase "$1" in\n' + worker + stop + '\n*) exit 95 ;;\nesac\n')
        def exercise(command, mode, rc=0, status='stopped', count=1):
            state = tmp / mode
            (state / 'data').mkdir(parents=True)
            (state / 'data' / 'seed').write_text(seed + '\n')
            (state / 'clock').write_text('100\n')
            (state / 'pid').write_text('12345\n')
            (state / 'alive').touch()
            deadline = 100 + budget
            def record(kind, ops, digest=checksum):
                return f'status={kind}\noperations={ops}\nchecksum={digest}\n'
            if command != 'worker':
                (state / 'deadline').write_text(f'{deadline}\n')
                (state / 'status').write_text(record(status, count))
            if mode == 'expired-entry':
                (state / 'clock').write_text(f'{deadline}\n')
            result = subprocess.run([bash, str(tool), command, str(state), seed, mode],
                capture_output=True, text=True, timeout=5)
            assert result.returncode == rc, (mode, result)
            assert (state / 'deadline').read_text() == f'{deadline}\n'
            expected = record(status, count, '-' if status == 'failed' else checksum)
            if command == 'worker' or mode == 'failed-record':
                assert (state / 'status').read_text() == expected, mode
            assert result.stdout == (expected if rc == 0 and command != 'worker' else ""), (mode, result)
            if mode.startswith('late-') or mode == 'expired-entry':
                assert 'workload deadline exceeded' in result.stderr, (mode, result)
            if mode == 'expired-entry':
                assert not (state / 'stop').exists()
            print('local deadline fixture:', mode, 'passed')
        exercise('worker', 'on-time')
        exercise('worker', 'late-io', 1, 'failed')
        exercise('worker', 'failed-io', 7, 'failed')
        exercise('worker', 'late-sleep', 1, 'failed')
        exercise('worker', 'late-final', 1, 'failed')
        exercise('checkpoint', 'checkpoint-ok', status='running')
        exercise('checkpoint', 'late-checkpoint', 1, 'running')
        exercise('checkpoint', 'failed-record', 1, 'failed')
        exercise('stop', 'stop-ok')
        exercise('stop', 'expired-entry', 1)
        exercise('stop', 'late-wait', 1)
        exercise('stop', 'late-stop', 1)
    PY
    ${pkgs.ruby}/bin/ruby - ${oracleFile} <<'RUBY'
    # Interpret only the rendered deadline-accounted Ruby span against a fake
    # driver: strings are never sent to a machine or a shell.
    oracle = File.read(ARGV.fetch(0))
    helpers = oracle[/^def nfsd_inventory\b.*?(?=^machine.all_succeed)/m] or raise 'missing helpers'
    span = oracle[/^nfs_client\.succeeds\('nfsd-v40-lock-operation start'.*?^expect\(final_progress\)\.to be >= progress$/m] or raise 'missing worker span'
    eval(helpers)
    def expect(value) = FakeExpectation.new(value)
    def eq(value) = value
    def be = FakeOrdering.new
    class FakeOrdering
      def >=(other) = ->(value) { value >= other }
    end
    FakeExpectation = Struct.new(:value) do
      def to(expected)
        pass = expected.respond_to?(:call) ? expected.call(value) : value == expected
        raise "unexpected #{value.inspect}" unless pass
      end
    end
    class FakeDriver
      def initialize(members, checksum, trace)
        @members, @checksum, @trace = members, checksum, trace
        @active = @progress = 0
      end
      attr_accessor :bad_record
      def wait_until_succeeds(command, timeout:)
        raise command unless command.start_with?('nfsd-v40-lock-operation checkpoint |')
        @trace << [:poll, timeout]
      end
      def succeeds(command, timeout:)
        case command
        when /\Alive-patches (load|unload) (\d+)\z/
          @trace << [$1.to_sym, timeout]
          @active = Integer($2) - ($1 == 'unload' ? 1 : 0)
        when 'live-patches status --json'
          @trace << [:local, timeout]
          release = @active.zero? ? '6.12.48' : @members.fetch(@active - 1).fetch('release')
          rows = @members.map.with_index do |member, i|
            enabled = i < @active
            mod = member.fetch('identity').fetch('moduleName')
            { 'ordinal' => i + 1, 'release' => member.fetch('release'), 'module' => mod,
              'configured' => true, 'present' => enabled, 'enabled' => enabled ? 1 : 'missing',
              'transition' => enabled ? 0 : 'missing', 'replace' => enabled ? 0 : 'missing',
              'state' => enabled ? 'active' : 'configured-not-loaded',
              'canonicalModule' => mod, 'acceptedVariant' => 'canonical' }
          end
          return [0, JSON.generate(schemaVersion: 1, kind: 'status', complete: true, errors: [],
            currentRelease: release, expectedRelease: release, modules: rows)]
        when 'nfsd-v40-lock-operation checkpoint'
          @trace << [:read, timeout]
          @progress += 1
          record = case bad_record
                   when :stale then "status=running\noperations=0\nchecksum=#{@checksum}\n"
                   when :failed then "status=failed\noperations=#{@progress}\nchecksum=-\n"
                   else "status=running\noperations=#{@progress}\nchecksum=#{@checksum}\n"
                   end
          return [0, record]
        when 'nfsd-v40-lock-operation stop'
          @trace << [:stop, timeout]
          return [0, "status=stopped\noperations=#{@progress}\nchecksum=#{@checksum}\n"]
        when 'nfsd-v40-lock-operation fresh' then @trace << [:fresh, timeout]
        when 'nfsd-v40-lock-operation start' then @trace << [:start, timeout]
        when /\A(?:sv check |test |grep -F |readlink)/
          @trace << [:local, timeout]
          return [0, command.include?('kernel-modules') ? '/nix/store/fixture/lib/modules/6.12.48' : '/nix/store/fixture']
        else raise "unexpected driver command #{command.inspect}"
        end
        [0, ""]
      end
    end
    require 'json'
    require 'shellwords'
    members = (1..3).map do |i|
      { 'release' => "6.12.48.#{i}", 'identity' => { 'moduleName' => "fixture_#{i}" } }
    end
    trace = []
    checksum = 'a' * 64
    machine = FakeDriver.new(members, checksum, trace)
    nfs_client = FakeDriver.new(members, checksum, trace)
    boot_tree = ['/nix/store/fixture', '/nix/store/fixture/lib/modules/6.12.48']
    eval(span, binding)
    pair = [[:poll, 30], [:read, 30]]
    load_step = [[:load, 240]] + [[:local, 15]] * 8 + pair + [[:fresh, 90]]
    unload_step = [[:unload, 240]] + [[:local, 15]] * 10 + pair + [[:fresh, 90]]
    raise trace.inspect unless trace == [[:start, 15]] + pair + load_step * 3 + unload_step * 3 + [[:stop, 60]]
    raise 'deadline arithmetic' unless trace.sum(&:last) + 2 * trace.count([:poll, 30]) + 120 == 3419
    { stale: 'operations did not advance', failed: 'checkpoint is not running' }.each do |bad, error|
      nfs_client.bad_record = bad
      begin
        nfsd_progress(nfs_client, checksum, 0)
      rescue RuntimeError, NoMethodError => e
        raise unless e.message.include?(error)
      else
        raise "accepted #{bad} checkpoint after poll succeeded"
      end
    end
    puts 'Ruby deadline fixture: all actual calls and authoritative reads passed'
    RUBY
    cp ${planFile} "$out/plan.json"
    cp ${captureFile} "$out/capture.json"
    cp ${oracleFile} "$out/oracle.rb"
    jq -cn --argjson row '${builtins.toJSON row}' --argjson bindings '${builtins.toJSON qualification.bindings}' --slurpfile capture ${captureFile} '
      ($capture[0].sets[] | select(.id == $row.setId)) as $set |
      ($set.members | length) as $n |
      {
        schemaVersion: 1, oracleId: "nfsd-v40-lock-operation-safety",
        rowId: $row.rowId, setId: $row.setId,
        platformId: $row.platformId, runnerClass: $row.runnerClass,
        release: $set.id, nativeRelease: "6.12.48",
        bindings: $bindings,
        members: [$set.members[] | {release, identity}],
        workload: {
          protocol: "4.0", transport: "tcp", locking: "posix", localLock: "none",
          mounts: 1, freshMounts: (2 * $n), continuous: true,
          integritySha256: $capture[0].flakeLockSha256,
          nativeProgress: 1, finalProgress: (2 * $n + 2)
        },
        forward: [range(0; $n) | . as $i | {
          release: $set.members[$i].release, enabled: 1, transition: 0, replace: 0,
          progress: ($i + 2)
        }],
        reverse: [range(0; $n) | . as $i | {
          removedRelease: $set.members[$n - 1 - $i].release,
          release: (if $i == ($n - 1) then "6.12.48" else $set.members[$n - 2 - $i].release end),
          moduleRemoved: true, progress: ($n + $i + 2)
        }],
        cleanup: {workerStopped: true, mountsRemoved: true, serverStopped: true},
        kernelHealth: "clean"
      }
    ' > marker.json
    validate() {
      local label=$1 marker=$2
      local state="$TMPDIR/$label"
      mkdir -p "$state/os-test-nfsd"
      printf '0\n' > "$state/runner.status"
      printf '1 tests successful\n' > "$state/test.log"
      { printf 'VPSADMINOS_LIVEPATCH_ORACLE_RESULT '; cat "$marker"; } \
        > "$state/os-test-nfsd/test-runner.log"
      ${pkgs.bash}/bin/bash ${repo}/os/livepatches/batches/6.12.48/3/qualification/validators/nfsd-v40-replay-cache-limit.sh \
        --plan ${planFile} --capture ${captureFile} --row-id '${row.rowId}' \
        --state-dir "$state" --runner-log "$state/test.log" \
        --semantic-log "$state/os-test-nfsd/test-runner.log" --runner-status 0 \
        --output "$state/result.json"
    }
    validate valid marker.json
    jq -e '.accepted == true and .validator.status == "accepted"' "$TMPDIR/valid/result.json"
    for mutation in \
      '.forward[0].progress = .workload.nativeProgress' \
      '.reverse[0].progress = .forward[-1].progress' \
      '.forward |= reverse' \
      '.reverse |= reverse' \
      '.members[0].identity.moduleSha256 = "bad"' \
      '.members |= reverse' \
      '.members |= .[1:]' \
      '.members += [.members[-1]]' \
      '.release = "6.12.48.2"' \
      '.bindings.planSha256 = "stale"' \
      '.bindings.captureSha256 = "stale"' \
      '.workload.locking = "none"' \
      '.workload.localLock = "all"' \
      '.workload.protocol = "4.1"' \
      '.workload.continuous = false' \
      '.workload.integritySha256 = "bad"' \
      '.forward[-1].transition = 1' \
      '.reverse[-1].moduleRemoved = false' \
      '.cleanup.serverStopped = false' \
      '.platformId = "intel"' \
      '.rowId = "other"'; do
      jq -c "$mutation" marker.json > bad-marker.json
      label="refuse-$RANDOM"
      if validate "$label" bad-marker.json; then
        echo "accepted invalid marker: $mutation" >&2
        exit 1
      fi
      test ! -e "$TMPDIR/$label/result.json"
    done
    cp marker.json "$out/marker.json"
    printf 'NFSv4.0 full-stack operation-safety metadata checks passed\n' > "$out/result"
  ''
