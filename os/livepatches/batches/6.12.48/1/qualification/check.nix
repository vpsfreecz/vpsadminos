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
    selectedPlan: selectedCapture: rowId:
    import (repo + /tests/lib/livepatch-context.nix) {
      planJson = builtins.toJSON selectedPlan;
      captureJson = builtins.toJSON selectedCapture;
      inherit rowId;
    };
  qualification = contextFor plan capture row.rowId;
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
    targetRequirements = set.targetRequirements // {
      inherit (foreignMember) kernelVersion;
    };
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
  # These descriptors and identities exercise the context/validator, not producer goldens.
  stackFixture =
    depth:
    let
      id = "6.12.48.${toString depth}";
      members = builtins.genList (
        index:
        if index == 0 then
          builtins.head set.members
        else
          {
            release = "6.12.48.${toString (index + 1)}";
            kernelVersion = set.kernelVersion;
            releaseOrdinal = index + 1;
            payloadRevision = 1;
            predecessorRelease = "6.12.48.${toString index}";
            producerAttr = "synthetic-${toString (index + 1)}";
            fixIds = [ ];
            oracleIds = [ ];
          }
      ) depth;
      retarget =
        candidate:
        candidate
        // {
          setId = id;
          rowId = "${id}--${pkgs.lib.removePrefix "${set.id}--" candidate.rowId}";
        };
      stackRows = map retarget plan.rows;
    in
    {
      row = retarget row;
      plan = plan // {
        sets = [
          (
            set
            // {
              inherit id members;
              tipRelease = id;
            }
          )
        ];
        releases = map (member: {
          inherit (member)
            release
            kernelVersion
            payloadRevision
            releaseOrdinal
            ;
        }) members;
        rows = stackRows;
        coverage = map retarget plan.coverage;
        matrix.include = map (candidate: {
          inherit (candidate)
            expectedOutcome
            profileId
            rowId
            runnerClass
            setId
            timeoutClass
            ;
        }) stackRows;
        counts = plan.counts // {
          catalogReleases = depth;
          normalizedReleases = depth;
          plannedMembers = depth;
        };
      };
      capture = capture // {
        counts = {
          plannedMembers = depth;
          capturedMembers = depth;
        };
        sets = [
          {
            inherit id;
            members = map (
              member:
              let
                captured = builtins.head (builtins.head capture.sets).members;
                ordinal = toString member.releaseOrdinal;
                producer = "${identity.producer}-${ordinal}";
              in
              if member.releaseOrdinal == 1 then
                captured
              else
                captured
                // {
                  inherit (member) release;
                  identity = identity // {
                    inherit producer;
                    module = "${producer}/test.ko";
                    moduleName = "synthetic_livepatch_${ordinal}";
                    inputDigest = builtins.hashString "sha256" "synthetic-${ordinal}";
                  };
                  audit = captured.audit // {
                    deriver = "${producer}.drv";
                    requisites = [ producer ];
                  };
                }
            ) members;
          }
        ];
      };
    };
  rubyJson = import (repo + /tests/suite/kernel/livepatch-ruby-json.nix) { inherit (pkgs) lib; };
  helperFixtures =
    map
      (
        inputs:
        let
          context = contextFor inputs.plan inputs.capture inputs.row.rowId;
        in
        {
          inherit (inputs.row) rowId;
          markerName = "${toString inputs.plan.selectedSets}-${inputs.row.rowId}-marker.json";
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
        { inherit plan capture row; }
        {
          inherit row;
          plan = multiPlan;
          capture = multiCapture;
        }
        (stackFixture 2)
        (stackFixture 3)
      ];
  operation =
    builtins.head
      ((builtins.head helper.extraMachines.nfs_client.config.imports) {
        inherit pkgs;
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
    # Execute the rendered worker and checkpoint with local files and a fake
    # guest clock. No mount, signal delivery, network or real wait is needed.
    operation=${operation}/bin/nfsd-sequence-operation
    sed -e 's|^state=/run/nfsd-sequence-operation$|state="$fixture/state"|' \
      -e 's|^mount_main=/mnt/nfsd-sequence-main$|mount_main="$fixture/mount"|' \
      -e 's|^mount_fresh=/mnt/nfsd-sequence-fresh$|mount_fresh="$fixture/fresh"|' \
      -e 's| /proc/uptime$| "$fixture/uptime"|' \
      "$operation" > deadline-operation.sh
    grep -Fxq 'state="$fixture/state"' deadline-operation.sh
    grep -Fxq 'mount_main="$fixture/mount"' deadline-operation.sh
    ! grep -Fq '/proc/uptime' deadline-operation.sh
    cat > deadline-stubs.sh <<'BASH'
    mountpoint() { test "$*" = "-q $fixture/mount"; }
    findmnt() {
      test "$4" = --mountpoint && test "$5" = "$fixture/mount" || return 1
      case "$3" in
        ID) echo 17 ;;
        OPTIONS) echo vers=4.1,proto=tcp ;;
        FSTYPE) echo nfs4 ;;
        SOURCE) echo 192.168.10.12:/ ;;
        *) return 1 ;;
      esac
    }
    sleep() {
      cp "$fixture/state/status" "$fixture/live"
      case "$scenario" in
        on-time) : > "$fixture/state/stop" ;;
        *) : > "$fixture/first" ;;
      esac
    }
    cmp() {
      if test "$scenario" = worker-error && test -e "$fixture/first"; then return 42; fi
      command cmp "$@"
    }
    sha256sum() {
      if test "$*" = "$fixture/mount/seed"; then
        case "$scenario" in
          worker-late)
            if test -e "$fixture/first"; then echo '1554.00 0.00' > "$fixture/uptime"; fi ;;
          checkpoint-late) echo '1554.00 0.00' > "$fixture/uptime" ;;
          checkpoint-failed)
            printf 'status=failed\noperations=1\nchecksum=-\n' > "$fixture/failed"
            mv -T "$fixture/failed" "$fixture/state/status" ;;
        esac
      fi
      command sha256sum "$@"
    }
    BASH
    deadline_case() {
      local scenario=$1 action=$2 expected_status=$3 rc=0 fixture="$TMPDIR/deadline-$1"
      mkdir -p "$fixture/state" "$fixture/mount"
      printf '1.00 0.00\n' > "$fixture/uptime"
      printf '17\n' > "$fixture/state/mount-id"
      printf 'nfsd-sequence-operation-integrity-v1\n' > "$fixture/mount/seed"
      if test "$action" = checkpoint; then
        printf '%s\n' "$$" > "$fixture/state/pid"
        printf '1554\n' > "$fixture/state/deadline"
        cp "$TMPDIR/deadline-on-time/live" "$fixture/state/status"
      fi
      BASH_ENV="$PWD/deadline-stubs.sh" fixture="$fixture" scenario="$scenario" \
        timeout --kill-after=1 5 ${pkgs.bash}/bin/bash deadline-operation.sh "$action" \
        > "$fixture/stdout" 2> "$fixture/stderr" || rc=$?
      test "$rc" -eq "$expected_status"
      if test "$action" = worker; then
        grep -Fxq 1554 "$fixture/state/deadline"
        grep -Fxq 'status=running' "$fixture/live"
        grep -Fxq 'operations=1' "$fixture/live"
      fi
      case "$action:$expected_status" in
        worker:0)
          grep -Fxq 'status=stopped' "$fixture/state/status"
          grep -Fxq 'operations=1' "$fixture/state/status" ;;
        worker:*)
          grep -Fxq 'status=failed' "$fixture/state/status"
          grep -Fxq 'operations=1' "$fixture/state/status"
          grep -Fxq 'checksum=-' "$fixture/state/status" ;;
        checkpoint:0) cmp "$fixture/state/status" "$fixture/stdout" ;;
        checkpoint:*) test ! -s "$fixture/stdout" ;;
      esac
      case "$scenario" in
        *-late) grep -Fq 'workload deadline exceeded' "$fixture/stderr" ;;
        checkpoint-failed) grep -Fq 'worker is not running' "$fixture/stderr" ;;
      esac
    }
    deadline_case on-time worker 0
    deadline_case worker-late worker 1
    deadline_case worker-error worker 42
    deadline_case checkpoint-on-time checkpoint 0
    deadline_case checkpoint-late checkpoint 1
    deadline_case checkpoint-failed checkpoint 1
    cat > inventory-contract.rb <<'RUBY'
    require 'json'

    oracle = File.read(ARGV.fetch(0))
    source = oracle[/^def nfsd_release\b.*?(?=^def nfsd_prefix\b)/m]
    raise 'rendered inventory helper is missing' if source.nil?
    harness = Class.new
    harness.class_eval(source, ARGV.fetch(0), 1)

    machine_class = Class.new do
      attr_reader :commands

      def initialize(payload)
        @payload = payload
        @commands = []
      end

      def succeeds(command, timeout:)
        raise "unexpected manager command: #{command}" unless command == 'live-patches status --json'
        raise 'manager status bound changed' unless timeout == 15
        @commands << command
        [0, @payload]
      end
    end

    status = lambda do |members, depth|
      release = depth.zero? ? '6.12.48' : "6.12.48.#{depth}"
      {
        'schemaVersion' => 1, 'kind' => 'status', 'complete' => true,
        'currentRelease' => release, 'expectedRelease' => release, 'errors' => [],
        'modules' => members.map do |member|
          ordinal, release = member.values_at('ordinal', 'release')
          name = member.fetch('identity').fetch('moduleName')
          active = ordinal <= depth
          {
            'ordinal' => ordinal, 'release' => release, 'module' => name, 'configured' => true,
            'present' => active, 'enabled' => active ? 1 : 'missing',
            'transition' => active ? 0 : 'missing', 'replace' => active ? 0 : 'missing',
            'state' => active ? 'active' : 'configured-not-loaded',
            'canonicalModule' => name, 'acceptedVariant' => 'canonical',
          }
        end,
      }
    end
    invoke = lambda do |data, members, depth|
      machine = machine_class.new(data.is_a?(String) ? data : JSON.generate(data))
      harness.new.nfsd_inventory(machine, members, depth, '6.12.48')
      raise 'manager status command count mismatch' unless machine.commands == ['live-patches status --json']
    end
    clone = ->(data) { JSON.parse(JSON.generate(data)) }
    refuse = lambda do |label, data, members, depth|
      begin
        invoke.call(data, members, depth)
      rescue JSON::ParserError, KeyError, RuntimeError => error
        raise if error.message == 'manager status command count mismatch'
        next
      end
      raise "accepted invalid manager status: #{label}"
    end

    members = (1..3).map do |ordinal|
      { 'ordinal' => ordinal, 'release' => "6.12.48.#{ordinal}", 'identity' => { 'moduleName' => "synthetic_#{ordinal}" } }
    end
    (1..3).each do |width|
      configured = members.take(width)
      (0..width).each { |depth| invoke.call(status.call(configured, depth), configured, depth) }
    end
    intermediate = status.call(members, 2)
    mutations = {
      'incomplete' => ->(data) { data['complete'] = false },
      'reported-error' => ->(data) { data['errors'] = ['failure'] },
      'extra-row' => ->(data) { data['modules'] << clone.call(data['modules'].fetch(0)) },
      'missing-row' => ->(data) { data['modules'].delete_at(0) },
      'reordered-rows' => ->(data) { data['modules'].reverse! },
      'string-boolean' => ->(data) { data['modules'].fetch(0)['configured'] = 'true' },
      'missing-kernel-state' => ->(data) { data['modules'].fetch(0)['enabled'] = nil },
      'wrong-release' => ->(data) { data['expectedRelease'] = '6.12.48.3' },
      'wrong-module' => ->(data) { data['modules'].fetch(1)['module'] = 'other' },
      'not-converged' => ->(data) { data['modules'].fetch(1)['transition'] = 1 },
      'accepted-variant' => ->(data) { data['modules'].fetch(0)['acceptedVariant'] = 'accepted' },
      'extra-key' => ->(data) { data['unexpected'] = true },
    }
    mutations.each do |label, mutation|
      candidate = clone.call(intermediate)
      mutation.call(candidate)
      refuse.call(label, candidate, members, 2)
    end
    refuse.call('malformed-json', '{invalid', members, 2)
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
            raise 'worker start bound changed' unless timeout == 15
            raise 'mount absent' unless @world[:mounted]
            @world[:worker] = @world[:worker_started] = true
          when 'checkpoint'
            raise 'worker stopped' unless @world[:worker]
            raise 'checkpoint read bound changed' unless timeout == 30
            if @world[:scenario] == :changed_checksum && @world[:depth].positive?
              return [0, "status=running\noperations=#{@world[:progress]}\nchecksum=#{'b' * 64}\n"]
            end
          when 'fresh'
            raise 'fresh bound changed' unless timeout == 90 && @world[:worker]
            raise 'fresh check before prefix verification' unless @world[:inventories] == @world[:fresh] + 2
            @world[:fresh] += 1
          when 'stop'
            raise 'stop before native return' unless timeout == 60 && @world[:native_inventory] == 2 && @world[:fresh] == 2 * @world[:members].length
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
        tree = '/nix/store/synthetic-original-kernel/lib/modules/6.12.48'
        if command == 'readlink -e /run/booted-system'
          return [0, '/nix/store/synthetic-other-generation'] if @world[:depth].positive? && @world[:scenario] == :booted_changed
          return [0, '/nix/store/synthetic-booted-generation']
        end
        if command == 'readlink -e /run/booted-system/kernel-modules/lib/modules/6.12.48'
          return [0, '/run/mutable/lib/modules/6.12.48'] if @world[:scenario] == :mutable_tree
          return [0, '/nix/store/synthetic-other-kernel/lib/modules/6.12.48'] if @world[:depth].positive? && @world[:scenario] == :native_tree_changed
          return [0, tree]
        end
        if (link = command.match(%r{^readlink( -e)? /lib/modules/6\.12\.48\.([0-9]+)$}))
          ordinal = Integer(link[2], 10)
          raise 'release link read while absent' if ordinal > @world[:depth]
          @world[:links_checked] += 1
          return [0, '/nix/store/synthetic-other-kernel/lib/modules/6.12.48'] if @world[:scenario] == :wrong_release_tree
          return [0, tree]
        end
        if (link = command.match(%r{^test ! -e /lib/modules/6\.12\.48\.([0-9]+) && test ! -L }))
          raise 'release link retained after unload' if @world[:unloaded] && @world[:scenario] == :stale_release_link
          raise 'release link checked absent while active' if Integer(link[1], 10) <= @world[:depth]
          @world[:absent_links_checked] += 1
          return [0, ""]
        end
        if (state = command.match(%r{^test "\$\(cat /sys/kernel/livepatch/(\w+)/(enabled|transition|replace)\)" = ([01])$}))
          active_names = @world[:members].take(@world[:depth]).map { |member| member.fetch('identity').fetch('moduleName') }
          expected = state[2] == 'enabled' ? '1' : '0'
          raise 'invalid active sysfs predicate' unless active_names.include?(state[1]) && state[3] == expected
          @world[:sysfs_checked] += 1
          return [0, ""]
        end
        if (state = command.match(%r{^test ! -e /sys/kernel/livepatch/(\w+) && test ! -e /sys/module/\1$}))
          absent_names = @world[:members].drop(@world[:depth]).map { |member| member.fetch('identity').fetch('moduleName') }
          raise 'active module checked absent' unless absent_names.include?(state[1])
          @world[:absent_sysfs_checked] += 1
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
          depth = @world[:depth]
          @world[:inventories] += 1
          @world[:native_inventory] += 1 if depth.zero?
          release = depth.zero? ? '6.12.48' : "6.12.48.#{depth}"
          rows = @world[:members].each_with_index.map do |member, index|
            name = member.fetch('identity').fetch('moduleName')
            active = index < depth
            {
              ordinal: index + 1, release: member.fetch('release'), module: name,
              configured: true, present: active, enabled: active ? 1 : 'missing',
              transition: active ? 0 : 'missing', replace: active ? 0 : 'missing',
              state: active ? 'active' : 'configured-not-loaded', canonicalModule: name, acceptedVariant: 'canonical',
            }
          end
          rows.reverse! if depth.positive? && @world[:scenario] == :wrong_order
          return [0, JSON.generate(schemaVersion: 1, kind: 'status', complete: true,
            currentRelease: release, expectedRelease: release, modules: rows, errors: [])]
        end
        if (operation = command.match(/^live-patches (load|unload) ([0-9]+)$/))
          raise 'transition without continuous workload' unless timeout == 240 && @world[:worker] && @world[:progress].positive?
          ordinal = Integer(operation[2], 10)
          if operation[1] == 'load'
            raise 'load out of order' unless ordinal == @world[:depth] + 1 && !@world[:unloaded]
            @world[:depth] += 1
          else
            raise 'unload out of order' unless ordinal == @world[:depth] && (@world[:unloaded] || ordinal == @world[:members].length)
            @world[:depth] -= 1
            @world[:unloaded] = true
          end
        elsif command.start_with?('timeout 30 exportfs', 'timeout 30 rpc.nfsd', 'timeout 30 sv stop nfsd')
          raise 'server shutdown before client unmount/native return' unless @world[:client_clean] && @world[:native_inventory] == 2 && !@world[:worker] && !@world[:mounted]
          raise 'server cleanup failed' if @world[:scenario] == :server_cleanup
          @world[:server_stopped] = true if command == 'timeout 30 sv stop nfsd'
        elsif command == 'test "$(cat /proc/fs/nfsd/threads)" = 0'
          raise 'server still running' unless @world[:server_stopped]
        elsif command.start_with?('dmesg | tail -n +')
          @world[:server_health] = true
        elsif command.include?('uname -r')
          expected = @world[:depth].zero? ? '6.12.48' : "6.12.48.#{@world[:depth]}"
          raise 'wrong server release predicate' unless command.end_with?("= #{expected}")
        elsif command.start_with?('jq -e --argjson batch')
          @world[:manifests_checked] += 1
          raise 'planned payload revision does not match artifact' if @world[:scenario] == :wrong_revision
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
          depth: 0, inventories: 0, manifests_checked: 0, links_checked: 0, absent_links_checked: 0,
          sysfs_checked: 0, absent_sysfs_checked: 0,
          members: context.fetch('capturedSet').fetch('members'),
          checksum: context.fetch('bindings').fetch('flakeLockSha256') }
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
        depth = @world[:members].length
        raise 'missing booted/release module-tree checks' unless @world[:links_checked] == 2 * depth**2 && @world[:absent_links_checked] == depth * (depth + 1)
        raise 'missing prefix sysfs checks' unless @world[:sysfs_checked] == 3 * depth**2 && @world[:absent_sysfs_checked] == depth * (depth + 1)
        raise 'missing artifact checks' unless @world[:manifests_checked] == depth
        @markers << value
      end
      def warn(_message); end
    end

    scenarios = { success: nil, client_failure: 'client prepare failed', stalled: 'stalled progress',
      server_cleanup: 'server cleanup failed', client_health: 'expectation failed',
      mutable_tree: 'native module tree is not immutable', booted_changed: 'expectation failed',
      native_tree_changed: 'expectation failed', wrong_release_tree: 'expectation failed',
      stale_release_link: 'release link retained after unload',
      changed_checksum: 'expectation failed', wrong_revision: 'planned payload revision does not match artifact' }
    scenarios[:wrong_order] = 'manager inventory does not equal the captured module state' if qualification.fetch('capturedSet').fetch('members').length > 1
    scenarios.each do |scenario, failure|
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
      File.write(ARGV.fetch(2), harness.markers.fetch(0).delete_prefix('VPSADMINOS_LIVEPATCH_ORACLE_RESULT ') + "\n")
    end
    puts 'rendered two-guest role, progress, failure and cleanup checks passed'
    RUBY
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
    validate() {
      local label=$1
      local marker=$2
      local selected_plan=''${3-${planFile}}
      local selected_capture=''${4-${captureFile}}
      local selected_row=''${5-${row.rowId}}
      local state="$TMPDIR/$label"
      mkdir -p "$state/os-test-nfsd"
      printf '0\n' > "$state/runner.status"
      printf '1 tests successful\n' > "$state/test.log"
      { printf 'VPSADMINOS_LIVEPATCH_ORACLE_RESULT '; cat "$marker"; } \
        > "$state/os-test-nfsd/test-runner.log"
      ${pkgs.bash}/bin/bash ${repo}/os/livepatches/batches/6.12.48/1/qualification/validators/nfsd-sequence-reply-preflight.sh \
        --plan "$selected_plan" --capture "$selected_capture" --row-id "$selected_row" \
        --state-dir "$state" --runner-log "$state/test.log" \
        --semantic-log "$state/os-test-nfsd/test-runner.log" --runner-status 0 \
        --output "$state/result.json"
    }
    ${pkgs.lib.concatMapStringsSep "\n" (fixture: ''
      ${pkgs.ruby}/bin/ruby role-routing.rb ${fixture.script} ${fixture.prelude} '${fixture.markerName}'
      validate 'fixture-${fixture.markerName}' '${fixture.markerName}' ${fixture.plan} ${fixture.capture} '${fixture.rowId}'
    '') helperFixtures}
    cp '${(builtins.head helperFixtures).markerName}' marker.json
    validate valid marker.json
    jq -e '.accepted == true and .validator.status == "accepted"' "$TMPDIR/valid/result.json"
    case_number=0
    for mutation in \
      '.steps[0].operations = .workload.progress.native' \
      '.steps[-1].operations = .workload.progress.beforeReverse' \
      '.workload.continuous = false' \
      '.workload.integritySha256 = "bad"' \
      '.members[0].identity.moduleSha256 = "bad"' \
      '.members[0].payloadRevision = 1' \
      '.steps[-1].activeReleases = [.release]' \
      '.cleanup.serverStopped = false' \
      '.platformId = "intel"' \
      '.rowId = "other"'; do
      jq -c "$mutation" marker.json > bad-marker.json
      case_number=$((case_number + 1))
      label="refuse-$case_number"
      if validate "$label" bad-marker.json; then
        echo "accepted invalid marker: $mutation" >&2
        exit 1
      fi
      test ! -e "$TMPDIR/$label/result.json"
    done
    stack_plan=${(builtins.elemAt helperFixtures 3).plan}
    stack_capture=${(builtins.elemAt helperFixtures 3).capture}
    stack_row='${(builtins.elemAt helperFixtures 3).rowId}'
    stack_marker='${(builtins.elemAt helperFixtures 3).markerName}'
    for mutation in \
      '.members |= .[:-1]' \
      '.members += [.members[0]]' \
      '.members |= reverse' \
      '.members[1].identity.moduleSha256 = ("b" * 64)' \
      '.members[2].payloadRevision += 1' \
      '.release = .members[0].release' \
      '.steps |= .[1:]' \
      '.steps[1].integritySha256 = ("b" * 64)' \
      '.bindings.planSha256 = ("b" * 64)' \
      '.bindings.captureSha256 = ("b" * 64)' \
      '.schemaVersion = 1'; do
      jq -c "$mutation" "$stack_marker" > bad-marker.json
      case_number=$((case_number + 1))
      label="refuse-stack-$case_number"
      if validate "$label" bad-marker.json "$stack_plan" "$stack_capture" "$stack_row"; then
        echo "accepted invalid stacked marker: $mutation" >&2
        exit 1
      fi
      test ! -e "$TMPDIR/$label/result.json"
    done
    { cat "$stack_plan"; printf '\n'; } > reserialized-plan.json
    if validate stale-plan "$stack_marker" reserialized-plan.json "$stack_capture" "$stack_row"; then exit 1; fi
    jq -c '.sets[0].members[0].identity.moduleSha256 = ("b" * 64)' "$stack_capture" > drifted-capture.json
    if validate stale-capture "$stack_marker" "$stack_plan" drifted-capture.json "$stack_row"; then exit 1; fi
    for mutation in \
      '.sets[0].members |= .[:-1]' \
      '.sets[0].members += [.sets[0].members[0]]' \
      '.sets[0].members |= reverse'; do
      jq -c "$mutation" "$stack_capture" > bad-stack-capture.json
      case_number=$((case_number + 1))
      if validate "refuse-capture-$case_number" "$stack_marker" "$stack_plan" bad-stack-capture.json "$stack_row"; then exit 1; fi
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
