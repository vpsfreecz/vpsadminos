{
  pkgs,
  plan,
  ciTools,
}:
let
  repo = ../../../../../..;
  set = builtins.head (builtins.filter (set: set.id == "6.12.48.1") plan.sets);
  row = builtins.head (
    builtins.filter (row: builtins.elem "nfsd-sequence-operation-safety" row.oracleIds) plan.rows
  );
  oracle = builtins.head (import ./oracles/nfsd-sequence-reply-preflight.nix).oracles;
  sha = builtins.concatStringsSep "" (builtins.genList (_: "a") 64);
  identity = {
    producer = "/nix/store/00000000000000000000000000000000-synthetic-producer";
    module = "/nix/store/00000000000000000000000000000000-synthetic-producer/test.ko";
    moduleName = "synthetic_livepatch";
    moduleSha256 = sha;
    targetId = "synthetic-target";
    inputDigest = sha;
    manifestSha256 = sha;
    inspectionSha256 = sha;
    closureSha256 = sha;
    vermagic = "6.12.48 synthetic";
    sourceRevision = plan.sourceRevision;
    flakeLockSha256 = sha;
  };
  capture = {
    schemaVersion = 1;
    sourceRevision = plan.sourceRevision;
    flakeLockSha256 = sha;
    rawBuildLogIdentity = "per-realization-only";
    selectedSets = 1;
    counts = {
      plannedMembers = 1;
      capturedMembers = 1;
    };
    sets = [
      {
        id = set.id;
        members = [
          {
            release = (builtins.head set.members).release;
            inherit identity;
            audit = {
              deriver = "${identity.producer}.drv";
              requisites = [ identity.producer ];
              buildLogIdentity = "per-realization-only";
              buildLogSha256 = sha;
            };
          }
        ];
      }
    ];
  };
  contextFor =
    selectedPlan: selectedCapture:
    import (repo + /tests/lib/livepatch-context.nix) {
      planJson = builtins.toJSON selectedPlan;
      captureJson = builtins.toJSON selectedCapture;
      rowId = row.rowId;
    };
  qualification = contextFor plan capture;
  helper = import ./helpers/nfsd-sequence-reply-preflight.nix {
    inherit oracle pkgs qualification;
  };
  foreignMember = (builtins.head set.members) // {
    release = "6.12.0.1";
    kernelVersion = "6.12.0";
  };
  foreignSet = set // {
    id = foreignMember.release;
    tipRelease = foreignMember.release;
    kernelVersion = foreignMember.kernelVersion;
    members = [ foreignMember ];
    oracleIds = [ ];
    oracles = [ ];
  };
  foreignRows =
    map
      (
        candidate:
        candidate
        // {
          setId = foreignSet.id;
          rowId = "${foreignSet.id}--${pkgs.lib.replaceStrings [ "/" ] [ "-" ] candidate.profileId}--amd";
        }
      )
      (builtins.filter (candidate: candidate.scope == "set" && candidate.platform.id == "amd") plan.rows);
  multiPlan = plan // {
    selectedSets = 2;
    sets = [ foreignSet ] ++ plan.sets;
    releases = [
      {
        inherit (foreignMember)
          release
          kernelVersion
          payloadRevision
          releaseOrdinal
          ;
      }
    ]
    ++ plan.releases;
    rows = foreignRows ++ plan.rows;
    matrix.include = map (candidate: {
      inherit (candidate)
        expectedOutcome
        profileId
        rowId
        runnerClass
        setId
        timeoutClass
        ;
    }) (foreignRows ++ plan.rows);
    counts = plan.counts // {
      catalogReleases = plan.counts.catalogReleases + 1;
      normalizedReleases = plan.counts.normalizedReleases + 1;
      plannedMembers = 2;
      requiredProfilePlatformTuples =
        plan.counts.requiredProfilePlatformTuples + builtins.length foreignRows;
      plannedRows = plan.counts.plannedRows + builtins.length foreignRows;
      matrixRows = plan.counts.matrixRows + builtins.length foreignRows;
    };
  };
  multiCapture = capture // {
    selectedSets = 2;
    counts = {
      plannedMembers = 2;
      capturedMembers = 2;
    };
    sets = [
      (
        (builtins.head capture.sets)
        // {
          id = foreignSet.id;
          members = [
            ((builtins.head (builtins.head capture.sets).members) // { release = foreignMember.release; })
          ];
        }
      )
    ]
    ++ capture.sets;
  };
  rubyJson = import (repo + /tests/suite/kernel/livepatch-ruby-json.nix) { inherit (pkgs) lib; };
  helperFixtures =
    map
      (
        inputs:
        let
          context = contextFor inputs.plan inputs.capture;
        in
        {
          plan = pkgs.writeText "nfsd-helper-plan.json" (builtins.toJSON inputs.plan);
          capture = pkgs.writeText "nfsd-helper-capture.json" (builtins.toJSON inputs.capture);
          prelude = pkgs.writeText "nfsd-helper-context.rb" (
            import (repo + /tests/lib/livepatch-context-ruby.nix) {
              qualification = context;
              inherit rubyJson;
            }
          );
          script =
            pkgs.writeText "nfsd-helper-oracle.rb"
              (import ./helpers/nfsd-sequence-reply-preflight.nix {
                qualification = context;
                inherit pkgs oracle;
              }).oracleScripts.operation-safety;
        }
      )
      [
        { inherit plan capture; }
        {
          plan = multiPlan;
          capture = multiCapture;
        }
      ];
  operation =
    builtins.head
      ((builtins.head helper.extraMachines.nfs_client.config.imports) {
        inherit (pkgs) lib;
      }).environment.systemPackages;
  planFile = pkgs.writeText "nfsd-plan.json" (builtins.toJSON plan);
  captureFile = pkgs.writeText "nfsd-capture.json" (builtins.toJSON capture);
  oracleFile = pkgs.writeText "nfsd-oracle.rb" helper.oracleScripts.operation-safety;
in
pkgs.runCommand "livepatch-qualification-6.12.48.1-check"
  {
    nativeBuildInputs = [ ciTools ];
    passthru.fixtureHelpers = helperFixtures;
  }
  ''
    ${pkgs.bash}/bin/bash -n ${operation}/bin/nfsd-sequence-operation
    ${pkgs.bash}/bin/bash -n ${repo}/os/livepatches/batches/6.12.48/1/qualification/validators/nfsd-sequence-reply-preflight.sh
    ${pkgs.ruby}/bin/ruby -c ${oracleFile}
    grep -F -- 'timeout --kill-after=5 150' ${operation}/bin/nfsd-sequence-operation
    grep -F -- 'readiness phase=%s elapsed=%ss' \
      ${operation}/bin/nfsd-sequence-operation
    grep -F -- 'mv -T "$state/readiness.$$" "$state/readiness"' \
      ${operation}/bin/nfsd-sequence-operation
    grep -F -- 'readiness_emit seed-readiness' ${operation}/bin/nfsd-sequence-operation
    grep -F -- 'readiness_emit ready' ${operation}/bin/nfsd-sequence-operation
    grep -F -- 'readiness failed phase=%s status=%s elapsed=%ss' \
      ${operation}/bin/nfsd-sequence-operation
    ! grep -F -- '/proc/fs/nfsd/' ${operation}/bin/nfsd-sequence-operation
    grep -F -- 'threads nfsv4gracetime nfsv4leasetime' ${oracleFile}
    grep -F -- 'findmnt -rn -o TARGET,SOURCE,FSTYPE,OPTIONS' \
      ${operation}/bin/nfsd-sequence-operation
    grep -F -- 'dmesg-tail:' ${operation}/bin/nfsd-sequence-operation
    grep -F -- "nfs_client.succeeds('nfsd-sequence-operation prepare', timeout: 210)" \
      ${oracleFile}
    cat > inventory-contract.rb <<'RUBY'
    require 'json'

    oracle = File.read(ARGV.fetch(0))
    source = oracle[/^def nfsd_inventory\b.*?(?=^def nfsd_progress\b)/m]
    raise 'rendered inventory helper is missing' if source.nil?
    harness = Class.new
    harness.class_eval(source, ARGV.fetch(0), 1)

    machine_class = Class.new do
      attr_reader :commands

      def initialize(payload)
        @payload = payload
        @commands = []
      end

      def succeeds(command)
        raise "unexpected manager command: #{command}" unless command == 'live-patches status --json'
        @commands << command
        [0, @payload]
      end
    end

    module_name = 'synthetic_livepatch'
    status = lambda do |active|
      state = active ? 'active' : 'configured-not-loaded'
      release = active ? '6.12.48.1' : '6.12.48'
      {
        'schemaVersion' => 1,
        'kind' => 'status',
        'complete' => true,
        'currentRelease' => release,
        'expectedRelease' => release,
        'modules' => [
          {
            'ordinal' => 1,
            'release' => '6.12.48.1',
            'module' => module_name,
            'configured' => true,
            'present' => active,
            'enabled' => active ? 1 : 'missing',
            'transition' => active ? 0 : 'missing',
            'replace' => active ? 0 : 'missing',
            'state' => state,
            'canonicalModule' => module_name,
            'acceptedVariant' => 'canonical',
          },
        ],
        'errors' => [],
      }
    end
    invoke = lambda do |data, active|
      machine = machine_class.new(data.is_a?(String) ? data : JSON.generate(data))
      state = active ? 'active' : 'configured-not-loaded'
      release = active ? '6.12.48.1' : '6.12.48'
      harness.new.nfsd_inventory(machine, module_name, state, release)
      raise 'manager status command count mismatch' unless machine.commands == ['live-patches status --json']
    end
    clone = ->(data) { JSON.parse(JSON.generate(data)) }
    refuse = lambda do |label, data, active|
      begin
        invoke.call(data, active)
      rescue JSON::ParserError, KeyError, RuntimeError
        next
      end
      raise "accepted invalid manager status: #{label}"
    end

    native = status.call(false)
    active = status.call(true)
    invoke.call(native, false)
    invoke.call(active, true)
    mutations = {
      'incomplete' => ->(data) { data['complete'] = false },
      'reported-error' => ->(data) { data['errors'] = ['failure'] },
      'extra-row' => ->(data) { data['modules'] << clone.call(data['modules'].fetch(0)) },
      'string-boolean' => ->(data) { data['modules'].fetch(0)['configured'] = 'true' },
      'missing-kernel-state' => ->(data) { data['modules'].fetch(0)['enabled'] = nil },
      'wrong-release' => ->(data) { data['expectedRelease'] = '6.12.48.1' },
      'accepted-variant' => ->(data) { data['modules'].fetch(0)['acceptedVariant'] = 'accepted' },
      'extra-key' => ->(data) { data['unexpected'] = true },
    }
    mutations.each do |label, mutation|
      candidate = clone.call(native)
      mutation.call(candidate)
      refuse.call(label, candidate, false)
    end
    refuse.call('malformed-json', '{invalid', false)
    puts 'rendered NFS manager JSON contract checks passed'
    RUBY
    ${pkgs.ruby}/bin/ruby inventory-contract.rb ${oracleFile}
    cat > role-routing.rb <<'RUBY'
    require 'json'

    source = File.read(ARGV.fetch(0))
    context = Class.new
    context.class_eval(File.read(ARGV.fetch(1)))
    qualification = context.const_get(:EXPECTED_QUALIFICATION)
    Object.const_set(:ROW, qualification.fetch('row'))

    class NfsRoleMachine
      def initialize(role, world)
        @role, @world = role, world
      end

      def start
        raise 'only client starts inside oracle' unless @role == :client
        @world[:client_started] = true
      end

      def wait_until_online
        raise 'client was not started' unless @role == :client && @world[:client_started]
      end

      def all_succeed(*commands)
        commands.each { |command| succeeds(command) }
      end

      def wait_until_succeeds(command, timeout:)
        raise 'checkpoint routed to server' unless @role == :client
        raise 'invalid checkpoint wait' unless command.start_with?('nfsd-sequence-operation checkpoint |') && timeout == 30
        raise 'worker not continuous' unless @world[:worker]
        raise 'stalled progress' if @world[:scenario] == :stalled
        previous = Integer(command.match(/\$2 > ([0-9]+)/).captures.fetch(0))
        raise 'nonmonotonic progress request' unless previous == @world[:progress]
        @world[:progress] += 1
      end

      def succeeds(command, timeout: nil)
        return server_command(command, timeout) if @role == :server
        client_command(command, timeout)
      end

      def client_command(command, timeout)
        raise 'server command routed to client' if command.match?(/live-patches |\/proc\/fs\/nfsd|sv .*nfsd|rpc\.nfsd|exportfs/)
        if command.start_with?('nfsd-sequence-operation ')
          action = command.split.last
          case action
          when 'prepare'
            raise 'prepare bound changed' unless timeout == 210
            raise 'client prepare failed' if @world[:scenario] == :client_failure
            @world[:mounted] = true
          when 'start'
            raise 'worker restart' if @world[:worker_started]
            raise 'mount absent' unless @world[:mounted]
            @world[:worker] = @world[:worker_started] = true
          when 'checkpoint'
            raise 'worker stopped' unless @world[:worker]
          when 'fresh'
            raise 'fresh bound changed' unless timeout == 90 && @world[:worker]
            @world[:fresh] += 1
          when 'stop'
            raise 'stop before native return' unless timeout == 60 && @world[:native_inventory] == 2 && @world[:fresh] == 2
            @world[:worker] = false
          when 'cleanup'
            raise 'cleanup before stopped worker/native return' unless timeout == 120 && !@world[:worker] && @world[:native_inventory] == 2
            @world[:mounted] = false
            @world[:client_clean] = true
          else
            raise "unexpected client action #{action}"
          end
          return [0, "status=running\noperations=#{@world[:progress]}\nchecksum=#{@world[:checksum]}\n"]
        end
        return [0, '0'] if command == 'dmesg | wc -l'
        if command.start_with?('dmesg | tail -n +')
          @world[:client_health] = true
          return [0, @world[:scenario] == :client_health ? 'BUG: client failure' : ""]
        end
        return [0, ""] if command.start_with?('test "$(uname -r)" = ', "grep -F '\"kernelSourceRevision\":", 'test ! -d /sys/kernel/livepatch')
        raise "unexpected client command #{command}"
      end

      def server_command(command, timeout)
        raise 'workload routed to server' if command.include?('nfsd-sequence-operation')
        if command == 'readlink -e /run/booted-system'
          return [0, '/nix/store/synthetic-other-generation'] if @world[:active] && @world[:scenario] == :booted_changed
          return [0, '/nix/store/synthetic-booted-generation']
        end
        if command == 'readlink -e /run/booted-system/kernel-modules/lib/modules/6.12.48'
          return [0, '/run/mutable/lib/modules/6.12.48'] if @world[:scenario] == :mutable_tree
          return [0, '/nix/store/synthetic-other-kernel/lib/modules/6.12.48'] if @world[:active] && @world[:scenario] == :native_tree_changed
          return [0, '/nix/store/synthetic-original-kernel/lib/modules/6.12.48']
        end
        if command == 'readlink -e /lib/modules/6.12.48.1'
          raise 'release link read while native' unless @world[:active]
          @world[:active_tree_checked] = true
          return [0, '/nix/store/synthetic-other-kernel/lib/modules/6.12.48'] if @world[:scenario] == :wrong_release_tree
          return [0, '/nix/store/synthetic-original-kernel/lib/modules/6.12.48']
        end
        if command == 'test ! -e /lib/modules/6.12.48.1 && test ! -L /lib/modules/6.12.48.1'
          raise 'release link retained after unload' if @world[:unloaded] && @world[:scenario] == :stale_release_link
          raise 'release link checked absent while active' if @world[:active]
          @world[:native_link_checks] = (@world[:native_link_checks] || 0) + 1
          return [0, ""]
        end
        return [0, 'AuthenticAMD'] if command.start_with?("awk -F: '/vendor_id/")
        return [0, '0'] if command == 'dmesg | wc -l'
        if command.start_with?('for field in threads ')
          raise 'snapshot bound changed' unless timeout == 20
          raise 'diagnostic failure' if @world[:scenario] == :client_failure
          return [0, 'bounded server snapshot']
        end
        if command == 'live-patches status --json'
          active = @world[:active]
          @world[:native_inventory] += 1 unless active
          release = active ? '6.12.48.1' : '6.12.48'
          row = {
            ordinal: 1, release: '6.12.48.1', module: 'synthetic_livepatch',
            configured: true, present: active, enabled: active ? 1 : 'missing',
            transition: active ? 0 : 'missing', replace: active ? 0 : 'missing',
            state: active ? 'active' : 'configured-not-loaded',
            canonicalModule: 'synthetic_livepatch', acceptedVariant: 'canonical',
          }
          return [0, JSON.generate(schemaVersion: 1, kind: 'status', complete: true,
            currentRelease: release, expectedRelease: release, modules: [row], errors: [])]
        end
        if command == 'live-patches load 1'
          raise 'load without continuous native workload' unless timeout == 240 && @world[:worker] && @world[:progress] == 1
          @world[:active] = true
        elsif command == 'live-patches unload 1'
          raise 'unload without continuous forward workload' unless timeout == 240 && @world[:worker] && @world[:progress] == 3 && @world[:fresh] == 1
          @world[:active] = false
          @world[:unloaded] = true
        elsif command.start_with?('timeout 30 exportfs', 'timeout 30 rpc.nfsd', 'timeout 30 sv stop nfsd')
          raise 'server shutdown before client unmount/native return' unless @world[:client_clean] && @world[:native_inventory] == 2 && !@world[:worker] && !@world[:mounted]
          raise 'server cleanup failed' if @world[:scenario] == :server_cleanup
          @world[:server_stopped] = true if command == 'timeout 30 sv stop nfsd'
        elsif command == 'test "$(cat /proc/fs/nfsd/threads)" = 0'
          raise 'server still running' unless @world[:server_stopped]
        elsif command.start_with?('dmesg | tail -n +')
          @world[:server_health] = true
        elsif command.include?('uname -r')
          expected = @world[:active] ? '6.12.48.1' : '6.12.48'
          raise 'wrong server release predicate' unless command.end_with?("= #{expected}")
        elsif command.start_with?('test ', 'jq -e ', 'sv check nfsd')
          # These are the rendered exact producer/sysfs predicates, never workload calls.
        else
          raise "unexpected server command #{command}"
        end
        [0, ""]
      end
    end

    class NfsRoleHarness
      attr_reader :machine, :nfs_client, :markers
      def initialize(context, scenario)
        @qualification = context
        @world = { scenario: scenario, progress: 0, fresh: 0, native_inventory: 0,
          active: false, checksum: context.fetch('bindings').fetch('flakeLockSha256') }
        @machine = NfsRoleMachine.new(:server, @world)
        @nfs_client = NfsRoleMachine.new(:client, @world)
        @markers = []
      end
      def expect(actual)
        Object.new.tap do |check|
          check.define_singleton_method(:to) { |predicate| raise 'expectation failed' unless predicate.call(actual) }
          check.define_singleton_method(:not_to) { |predicate| raise 'expectation failed' if predicate.call(actual) }
        end
      end
      def eq(expected); ->(actual) { actual == expected }; end
      def match(pattern); ->(actual) { pattern.match?(actual) }; end
      def be
        Object.new.tap { |check| check.define_singleton_method(:>=) { |expected| ->(actual) { actual >= expected } } }
      end
      def puts(value)
        return unless value.start_with?('VPSADMINOS_LIVEPATCH_ORACLE_RESULT ')
        raise 'marker before complete two-guest cleanup/health' unless @world.values_at(:client_clean, :server_stopped, :client_health, :server_health).all?
        raise 'missing booted/release module-tree checks' unless @world[:active_tree_checked] && @world[:native_link_checks] == 2
        @markers << value
      end
      def warn(_message); end
    end

    { success: nil, client_failure: 'client prepare failed', stalled: 'stalled progress',
      server_cleanup: 'server cleanup failed', client_health: 'expectation failed',
      mutable_tree: 'native module tree is not immutable', booted_changed: 'expectation failed',
      native_tree_changed: 'expectation failed', wrong_release_tree: 'expectation failed',
      stale_release_link: 'release link retained after unload' }.each do |scenario, failure|
      harness = NfsRoleHarness.new(qualification, scenario)
      begin
        harness.instance_eval(source, ARGV.fetch(0))
      rescue RuntimeError => error
        raise unless failure && error.message == failure
        raise 'failure emitted success marker' unless harness.markers.empty?
        next
      end
      raise "#{scenario} did not fail" unless failure.nil?
      raise 'missing/duplicate success marker' unless harness.markers.length == 1
    end
    puts 'rendered two-guest role, progress, failure and cleanup checks passed'
    RUBY
    ${pkgs.ruby}/bin/ruby role-routing.rb ${oracleFile} ${(builtins.head helperFixtures).prelude}
    readiness_timeout=150
    prepare_timeout=210
    mount_timeout=30
    diagnostic_overhead=30
    test "$prepare_timeout" -eq \
      "$((mount_timeout + readiness_timeout + diagnostic_overhead))"
    mkdir "$out"
    source ${repo}/tools/livepatch/tests/reverse-fixture.sh
    ruby=${pkgs.ruby}/bin/ruby
    ${pkgs.lib.concatMapStringsSep "\n" (fixture: ''
      check_rendered_helper_context ${fixture.script} ${fixture.prelude} ${fixture.plan} ${fixture.capture}
    '') helperFixtures}
    cp ${planFile} "$out/plan.json"
    cp ${captureFile} "$out/capture.json"
    cp ${oracleFile} "$out/oracle.rb"
    jq -cn --argjson row '${builtins.toJSON row}' --slurpfile capture ${captureFile} '{
      schemaVersion: 1, oracleId: "nfsd-sequence-operation-safety",
      rowId: $row.rowId, setId: $row.setId,
      platformId: $row.platformId, runnerClass: $row.runnerClass,
      release: "6.12.48.1", nativeRelease: "6.12.48",
      identity: $capture[0].sets[0].members[0].identity,
      workload: {
        protocol: "4.1", transport: "tcp", mounts: 1, freshMounts: 2,
        continuous: true, integritySha256: $capture[0].flakeLockSha256,
        progress: {native: 1, forward: 2, beforeReverse: 3, reverse: 4, final: 5}
      },
      forward: {enabled: 1, transition: 0, replace: 0, release: "6.12.48.1"},
      reverse: {moduleRemoved: true, release: "6.12.48"},
      cleanup: {workerStopped: true, mountsRemoved: true, serverStopped: true},
      kernelHealth: "clean"
    }' > marker.json

    validate() {
      local label=$1
      local marker=$2
      local selected_plan=''${3-${planFile}}
      local selected_capture=''${4-${captureFile}}
      local state="$TMPDIR/$label"
      mkdir -p "$state/os-test-nfsd"
      printf '0\n' > "$state/runner.status"
      printf '1 tests successful\n' > "$state/test.log"
      { printf 'VPSADMINOS_LIVEPATCH_ORACLE_RESULT '; cat "$marker"; } \
        > "$state/os-test-nfsd/test-runner.log"
      ${pkgs.bash}/bin/bash ${repo}/os/livepatches/batches/6.12.48/1/qualification/validators/nfsd-sequence-reply-preflight.sh \
        --plan "$selected_plan" --capture "$selected_capture" --row-id '${row.rowId}' \
        --state-dir "$state" --runner-log "$state/test.log" \
        --semantic-log "$state/os-test-nfsd/test-runner.log" --runner-status 0 \
        --output "$state/result.json"
    }
    validate valid marker.json
    jq -e '.accepted == true and .validator.status == "accepted"' "$TMPDIR/valid/result.json"
    for mutation in \
      '.workload.progress.forward = .workload.progress.native' \
      '.workload.progress.reverse = .workload.progress.beforeReverse' \
      '.workload.continuous = false' \
      '.workload.integritySha256 = "bad"' \
      '.identity.moduleSha256 = "bad"' \
      '.forward.transition = 1' \
      '.reverse.moduleRemoved = false' \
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
    jq '(.sets[] | select(.id == "6.12.48.1") | .members[0].kernelVersion) = "other"' \
      ${planFile} > bad-plan.json
    if validate wrong-target marker.json bad-plan.json; then exit 1; fi
    jq '.sets[0].members[0].release = "other"' ${captureFile} > bad-capture.json
    if validate wrong-capture marker.json ${planFile} bad-capture.json; then exit 1; fi
    printf '%s {}\n' "$(cat marker.json)" > multiple-values.json
    if validate multiple-values multiple-values.json; then exit 1; fi
    { cat marker.json; printf 'VPSADMINOS_LIVEPATCH_ORACLE_RESULT '; cat marker.json; } > duplicate-marker.json
    if validate duplicate-marker duplicate-marker.json; then exit 1; fi
    printf '{invalid-json\n' > malformed-marker.json
    if validate malformed-marker malformed-marker.json; then exit 1; fi
    printf 'NFSv4.1 operation-safety validator acceptance/refusal checks passed\n' > "$out/result"
  ''
