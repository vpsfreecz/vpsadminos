{
  oracle,
  pkgs,
  qualification,
}:

let
  rubyJson = import ../../../../../../../tests/suite/kernel/livepatch-ruby-json.nix {
    inherit (pkgs) lib;
  };
  effectiveProfile = {
    fixId = "conntrack-ipv6-fragment-reader";
    oracleId = "conntrack-ipv6-transport-operation-safety";
    toolName = "conntrack-ipv6-transport-operation";
    operationLabel = "valid IPv6 fragment reassembly with conntrack and nftables counter progress";
    kernelModules = [
      "nf_conntrack"
      "nf_conntrack_netlink"
      "nf_defrag_ipv6"
      "nf_tables"
    ];
    extraPackages = [ pkgs.conntrack-tools ];
    cleanupFixture = ''
      if test -f "$state_dir/receiver.pid"; then
        receiver_pid=$(cat "$state_dir/receiver.pid")
        if [[ "$receiver_pid" =~ ^[0-9]+$ ]] && kill -0 "$receiver_pid" 2>/dev/null; then
          kill "$receiver_pid"
          wait "$receiver_pid" 2>/dev/null || true
        fi
      fi
      ip netns del lp6-receiver >/dev/null 2>&1 || true
      ip netns del lp6-sender >/dev/null 2>&1 || true
      ip link del lp6-send >/dev/null 2>&1 || true
      rm -f "$state_dir/receiver.pid" "$state_dir/receiver.py" \
        "$state_dir/receiver.log" "$state_dir/sender.py"
    '';
    setupFixture = ''
      cleanup_fixture

      ip netns add lp6-sender
      ip netns add lp6-receiver
      ip link add lp6-send type veth peer name lp6-recv
      ip link set lp6-send netns lp6-sender
      ip link set lp6-recv netns lp6-receiver
      ip -n lp6-sender link set lo up
      ip -n lp6-receiver link set lo up
      ip -n lp6-sender link set lp6-send mtu 1280
      ip -n lp6-receiver link set lp6-recv mtu 1280
      ip -n lp6-sender addr add fd42:612:120::1/64 dev lp6-send nodad
      ip -n lp6-receiver addr add fd42:612:120::2/64 dev lp6-recv nodad
      ip -n lp6-sender link set lp6-send up
      ip -n lp6-receiver link set lp6-recv up

      ip netns exec lp6-receiver nft -f - <<'NFT'
      table inet livepatch_fragment {
        counter received_fragments { }
        counter accepted_udp { }
        chain predefrag {
          type filter hook prerouting priority -450; policy accept;
          ip6 saddr fd42:612:120::1 ip6 daddr fd42:612:120::2 ip6 nexthdr 44 counter name received_fragments
        }
        chain input {
          type filter hook input priority filter; policy accept;
          ip6 saddr fd42:612:120::1 udp dport 38006 ct state new,established counter name accepted_udp accept
        }
      }
      NFT

      cat > "$state_dir/receiver.py" <<'PY'
      import hashlib
      import socket

      payload = (b"vpsadminos-livepatch-valid-ipv6-fragment-" * 160)[:4096]
      expected = hashlib.sha256(payload).hexdigest().encode("ascii")
      sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
      sock.bind(("fd42:612:120::2", 38006))
      while True:
          data, peer = sock.recvfrom(8192)
          if data != payload:
              continue
          sock.sendto(expected, peer)
      PY

      cat > "$state_dir/sender.py" <<'PY'
      import hashlib
      import socket

      payload = (b"vpsadminos-livepatch-valid-ipv6-fragment-" * 160)[:4096]
      expected = hashlib.sha256(payload).hexdigest().encode("ascii")
      sock = socket.socket(socket.AF_INET6, socket.SOCK_DGRAM)
      sock.settimeout(5)
      sock.bind(("fd42:612:120::1", 38005))
      sock.sendto(payload, ("fd42:612:120::2", 38006))
      response, peer = sock.recvfrom(256)
      if peer[0] != "fd42:612:120::2" or peer[1] != 38006:
          raise SystemExit("unexpected reply endpoint")
      if response != expected:
          raise SystemExit("fragmented payload digest mismatch")
      PY

      ip netns exec lp6-receiver python3 "$state_dir/receiver.py" \
        > "$state_dir/receiver.log" 2>&1 &
      receiver_pid=$!
      printf '%s\n' "$receiver_pid" > "$state_dir/receiver.pid"
      kill -0 "$receiver_pid"
      for _ in $(seq 1 50); do
        if ip netns exec lp6-receiver ss -H -lun 'sport = :38006' | grep -F ':38006' >/dev/null; then
          receiver_ready=true
          break
        fi
        sleep 0.1
      done
      test "''${receiver_ready-false}" = true
    '';
    oneIteration = ''
      received_fragments_before=$(ip netns exec lp6-receiver \
        nft -j list counter inet livepatch_fragment received_fragments \
        | jq -er '[.nftables[].counter? | select(.name == "received_fragments") | .packets]
          | if length == 1 then .[0] else error("counter cardinality") end')
      packets_before=$(ip netns exec lp6-receiver \
        nft -j list counter inet livepatch_fragment accepted_udp \
        | jq -er '[.nftables[].counter? | select(.name == "accepted_udp") | .packets]
          | if length == 1 then .[0] else error("counter cardinality") end')
      [[ "$received_fragments_before" =~ ^[0-9]+$ ]]
      [[ "$packets_before" =~ ^[0-9]+$ ]]

      ip netns exec lp6-sender python3 "$state_dir/sender.py"

      received_fragments_after=$(ip netns exec lp6-receiver \
        nft -j list counter inet livepatch_fragment received_fragments \
        | jq -er '[.nftables[].counter? | select(.name == "received_fragments") | .packets]
          | if length == 1 then .[0] else error("counter cardinality") end')
      packets_after=$(ip netns exec lp6-receiver \
        nft -j list counter inet livepatch_fragment accepted_udp \
        | jq -er '[.nftables[].counter? | select(.name == "accepted_udp") | .packets]
          | if length == 1 then .[0] else error("counter cardinality") end')
      [[ "$received_fragments_after" =~ ^[0-9]+$ ]]
      [[ "$packets_after" =~ ^[0-9]+$ ]]
      fragment_delta=$((received_fragments_after - received_fragments_before))
      test "$fragment_delta" -ge 2
      test "$packets_after" -gt "$packets_before"
      ip netns exec lp6-receiver conntrack -L -f ipv6 -p udp \
        -s fd42:612:120::1 -d fd42:612:120::2 \
        --sport 38005 --dport 38006 2>/dev/null \
        | grep -F 'dport=38006' >/dev/null
    '';
  };

  inherit (effectiveProfile)
    cleanupFixture
    extraPackages
    fixId
    kernelModules
    oneIteration
    operationLabel
    oracleId
    setupFixture
    toolName
    ;

  operationTool = pkgs.writeShellScriptBin toolName ''
    set -euo pipefail

    state_dir=/run/${fixId}-operation

    fail() {
      echo "${toolName}: $*" >&2
      exit 1
    }

    write_count() {
      value=$1
      tmp="$state_dir/count.$$"
      printf '%s\n' "$value" > "$tmp"
      chmod 0600 "$tmp"
      mv -T "$tmp" "$state_dir/count"
    }

    write_status() {
      status=$1
      operations=$2
      tmp="$state_dir/status.$$"
      printf 'status=%s\noperations=%s\n' "$status" "$operations" > "$tmp"
      chmod 0600 "$tmp"
      mv -T "$tmp" "$state_dir/status"
    }

    cleanup_fixture() {
      ${cleanupFixture}
    }

    setup_fixture() {
      ${setupFixture}
    }

    one_iteration() {
      ${oneIteration}
    }

    command=''${1-}
    case "$command" in
      prepare)
        test ! -e "$state_dir/pid" || fail "workload pid already exists"
        install -d -m 0700 "$state_dir"
        rm -f "$state_dir/stop" "$state_dir/status" "$state_dir/count"
        setup_fixture
        write_count 0
        ;;

      start)
        test -f "$state_dir/count" || fail "fixture is not prepared"
        test ! -e "$state_dir/pid" || fail "workload pid already exists"
        nohup "$0" worker > "$state_dir/workload.log" 2>&1 < /dev/null &
        pid=$!
        printf '%s\n' "$pid" > "$state_dir/pid"
        kill -0 "$pid"
        ;;

      worker)
        operations=$(cat "$state_dir/count")
        while test ! -e "$state_dir/stop"; do
          one_iteration
          operations=$((operations + 1))
          write_count "$operations"
          if test "$operations" -ge 20000; then
            write_status exhausted "$operations"
            exit 1
          fi
        done
        write_status ok "$operations"
        ;;

      progress)
        previous=''${2--1}
        [[ "$previous" =~ ^-?[0-9]+$ ]] || fail "invalid previous operation count"
        for _ in $(seq 1 240); do
          current=$(cat "$state_dir/count")
          [[ "$current" =~ ^[0-9]+$ ]] || fail "invalid operation count"
          if test "$current" -gt "$previous"; then
            printf 'operations=%s\n' "$current"
            exit 0
          fi
          sleep 0.25
        done
        fail "ordinary operation did not make progress"
        ;;

      stop)
        pid=$(cat "$state_dir/pid")
        [[ "$pid" =~ ^[0-9]+$ ]] || fail "invalid workload pid"
        kill -0 "$pid" || fail "workload is not running"
        : > "$state_dir/stop"
        timeout 60 tail --pid="$pid" -f /dev/null
        ! kill -0 "$pid" 2>/dev/null || fail "workload did not stop"
        test -f "$state_dir/status" || fail "workload status is missing"
        grep -Fx 'status=ok' "$state_dir/status" >/dev/null
        cat "$state_dir/status"
        ;;

      cleanup)
        if test -f "$state_dir/pid"; then
          pid=$(cat "$state_dir/pid")
          ! kill -0 "$pid" 2>/dev/null || fail "workload is still running"
        fi
        cleanup_fixture
        rm -f "$state_dir/pid" "$state_dir/stop" "$state_dir/status" \
          "$state_dir/count" "$state_dir/workload.log"
        rmdir "$state_dir"
        ;;

      *)
        fail "unsupported command: $command"
        ;;
    esac
  '';

  oracleScript = ''
    require 'json'
    require 'shellwords'

    def validate_fragment_capture_relation(row, plan_set, captured_set)
      set_id = row.fetch('setId')
      expected_releases = {
        '6.12.120.4' => (1..4).map { |ordinal| "6.12.120.#{ordinal}" },
        '6.12.120.5' => (1..5).map { |ordinal| "6.12.120.#{ordinal}" },
      }.fetch(set_id) { raise "unsupported fragment fixture set #{set_id}" }
      planned_members = plan_set.fetch('members')
      captured_members = captured_set.fetch('members')
      raise 'planned set ID does not match selected row' unless plan_set.fetch('id') == set_id
      raise 'captured set ID does not match selected row' unless captured_set.fetch('id') == set_id
      raise 'planned releases do not match selected set' unless
        planned_members.map { |member| member.fetch('release') } == expected_releases
      raise 'captured releases do not match selected set' unless
        captured_members.map { |member| member.fetch('release') } == expected_releases
      raise 'planned tip release does not match its members' unless
        plan_set.fetch('tipRelease') == expected_releases.last
      raise 'reader must own the operation oracle exactly once' unless
        planned_members.fetch(3).fetch('fixIds') == ['conntrack-ipv6-fragment-reader'] &&
        planned_members.fetch(3).fetch('oracleIds') == ['conntrack-ipv6-transport-operation-safety'] &&
        planned_members.each_with_index.all? { |member, index|
          index == 3 || !member.fetch('oracleIds').include?('conntrack-ipv6-transport-operation-safety')
        }
      if planned_members.length == 5
        raise 'transport stage must inherit rather than redeclare the operation' unless
          planned_members.fetch(4).fetch('fixIds') == ['conntrack-ipv6-fragment-transport'] &&
          planned_members.fetch(4).fetch('oracleIds').empty?
      end

      captured_members.each_with_index do |member, index|
        planned_member = planned_members.fetch(index)
        expected_release = "6.12.120.#{index + 1}"
        expected_predecessor = index.zero? ? nil : planned_members.fetch(index - 1).fetch('release')
        raise 'planned member release is not contiguous' unless planned_member.fetch('release') == expected_release
        raise 'planned member ordinal is not contiguous' unless planned_member.fetch('releaseOrdinal') == index + 1
        raise 'planned member predecessor is inconsistent' unless
          planned_member.fetch('predecessorRelease') == expected_predecessor
        raise 'planned member target does not match set target' unless
          planned_member.fetch('kernelVersion') == plan_set.fetch('kernelVersion')
        raise 'capture member release does not match plan' unless
          member.fetch('release') == planned_member.fetch('release')
      end
    end

    expected_qualification = ${rubyJson qualification}
    raise 'qualification context does not match helper' unless @qualification == expected_qualification
    raise 'qualification row does not match helper' unless ROW == @qualification.fetch('row')
    plan_set = @qualification.fetch('planSet')
    captured_set = @qualification.fetch('capturedSet')
    validate_fragment_capture_relation(ROW, plan_set, captured_set)
    planned_members = plan_set.fetch('members')
    captured_members = captured_set.fetch('members')
    expect(captured_members.map { |member| member.fetch('release') }).to eq(
      planned_members.map { |member| member.fetch('release') },
    )
    captured_members.each_with_index do |member, index|
      expect(member.fetch('release')).to eq(planned_members.fetch(index).fetch('release'))
      expect(planned_members.fetch(index).fetch('kernelVersion')).to eq(plan_set.fetch('kernelVersion'))
    end
    expect(plan_set.fetch('kernelVersion')).to eq('6.12.120')
    expect(ROW.fetch('scope')).to eq('fix')
    expect(ROW.fetch('role')).to eq('operation-safety')
    expect(ROW.fetch('oracleIds')).to eq([${builtins.toJSON oracleId}])
    expect(ROW.fetch('supported')).to eq(true)
    expect(ROW.fetch('profileId')).to eq('fix/conntrack-ipv6-fragment-reader/conntrack-ipv6-transport-operation-safety')
    expect(ROW.fetch('oracleShard')).to eq('conntrack-ipv6-transport-operation-safety')
    expect(ROW.fetch('expectedOutcome')).to eq('success')
    expect(ROW.fetch('platformId')).to eq('amd')
    expect(ROW.fetch('runnerClass')).to eq('amd-livepatch')
    expect(ROW.fetch('testAdapter')).to eq('os/livepatches/batches/6.12.120/4/qualification/helpers/conntrack-ipv6-fragment-reader.nix')
    expect(ROW.fetch('validator')).to eq('os/livepatches/batches/6.12.120/4/qualification/validators/conntrack-ipv6-fragment-reader.sh')
    expect(ROW.fetch('platform').fetch('supported')).to eq(true)
    expected_oracle = {
      'fixId' => 'conntrack-ipv6-fragment-reader',
      'id' => 'conntrack-ipv6-transport-operation-safety',
      'scope' => 'fix',
      'role' => 'operation-safety',
      'platforms' => ['amd'],
      'timeoutClass' => 'oracle',
      'expectedOutcome' => 'success',
      'testAdapter' => 'os/livepatches/batches/6.12.120/4/qualification/helpers/conntrack-ipv6-fragment-reader.nix',
      'validator' => 'os/livepatches/batches/6.12.120/4/qualification/validators/conntrack-ipv6-fragment-reader.sh',
    }
    expect(plan_set.fetch('oracles').select { |entry|
      entry.fetch('id') == 'conntrack-ipv6-transport-operation-safety'
    }).to eq([expected_oracle])
    expect(ROW.fetch('platform').fetch('id')).to eq(ROW.fetch('platformId'))
    expect(ROW.fetch('platform').fetch('runnerClass')).to eq(ROW.fetch('runnerClass'))

    expected_vendor = {
      'amd' => 'AuthenticAMD',
      'intel' => 'GenuineIntel',
    }.fetch(ROW.fetch('platformId'))
    vendor = machine.succeeds("awk -F: '/vendor_id/{gsub(/ /, \"\", $2); print $2; exit}' /proc/cpuinfo")[1].strip
    expect(vendor).to eq(expected_vendor)

    required_identity = %w[
      closureSha256 flakeLockSha256 inputDigest inspectionSha256 manifestSha256
      module moduleName moduleSha256 producer sourceRevision targetId vermagic
    ]
    captured_members.each do |member|
      identity = member.fetch('identity')
      expect(identity.keys.sort).to eq(required_identity.sort)
      producer = Shellwords.escape(identity.fetch('producer'))
      module_path = Shellwords.escape(identity.fetch('module'))
      module_name = Shellwords.escape(identity.fetch('moduleName'))
      evidence = "#{producer}/share/vpsadminos-livepatch"
      machine.all_succeed(
        "test -f #{module_path}",
        "test \"$(sha256sum #{module_path} | cut -d' ' -f1)\" = #{identity.fetch('moduleSha256')}",
        "test \"$(sha256sum #{evidence}/manifest.json | cut -d' ' -f1)\" = #{identity.fetch('manifestSha256')}",
        "test \"$(sha256sum #{evidence}/inspection.json | cut -d' ' -f1)\" = #{identity.fetch('inspectionSha256')}",
        "test \"$(sha256sum #{evidence}/closure.json | cut -d' ' -f1)\" = #{identity.fetch('closureSha256')}",
        "jq -e '.matches == true and .mismatches == {}' #{evidence}/closure.json",
        "jq -e --arg name #{module_name} '.module.name == $name and .buildInvocation.nonReplaceRequested == true' #{evidence}/inspection.json",
      )
    end

    enable_member = lambda do |member|
      identity = member.fetch('identity')
      module_path = Shellwords.escape(identity.fetch('module'))
      module_name = identity.fetch('moduleName')
      module_name_shell = Shellwords.escape(module_name)
      patch_dir = "/sys/kernel/livepatch/#{module_name}"
      machine.succeeds("test ! -e #{Shellwords.escape(patch_dir)} && test ! -e /sys/module/#{module_name_shell}")
      machine.succeeds("insmod #{module_path}", timeout: 60)
      machine.wait_until_succeeds(
        "test -d #{Shellwords.escape(patch_dir)} && " \
          "test \"$(cat #{Shellwords.escape(patch_dir)}/enabled)\" = 1 && " \
          "test \"$(cat #{Shellwords.escape(patch_dir)}/transition)\" = 0 && " \
          "test \"$(cat #{Shellwords.escape(patch_dir)}/replace)\" = 0",
        timeout: 180,
      )
      machine.succeeds("test \"$(uname -r)\" = #{Shellwords.escape(member.fetch('release'))}")
      {
        release: member.fetch('release'),
        enabled: 1,
        transition: 0,
        replace: 0,
      }
    end

    disable_member = lambda do |member, expected_release|
      identity = member.fetch('identity')
      module_name = identity.fetch('moduleName')
      module_name_shell = Shellwords.escape(module_name)
      patch_dir = "/sys/kernel/livepatch/#{module_name}"
      machine.succeeds("sh -c 'echo 0 > #{Shellwords.escape(patch_dir)}/enabled'", timeout: 60)
      machine.wait_until_succeeds(
        "test ! -d #{Shellwords.escape(patch_dir)} && test -d /sys/module/#{module_name_shell}",
        timeout: 180,
      )
      machine.succeeds("rmmod #{module_name_shell}", timeout: 60)
      machine.wait_until_succeeds(
        "test ! -d #{Shellwords.escape(patch_dir)} && test ! -d /sys/module/#{module_name_shell}",
        timeout: 180,
      )
      machine.succeeds("test \"$(uname -r)\" = #{Shellwords.escape(expected_release)}")
      {
        removedRelease: member.fetch('release'),
        release: expected_release,
        moduleRemoved: true,
      }
    end

    progress = lambda do |previous|
      output = machine.succeeds("${toolName} progress #{previous}")[1]
      match = output.match(/^operations=([0-9]+)$/)
      expect(match).not_to be_nil
      Integer(match[1], 10)
    end

    machine.succeeds('test "$(uname -r)" = 6.12.120')
    dmesg_start = machine.succeeds('dmesg | wc -l')[1].to_i
    machine.succeeds('${toolName} prepare')
    machine.succeeds('${toolName} start')
    checkpoints = [progress.call(-1)]

    forward = captured_members.map do |member|
      boundary = enable_member.call(member)
      checkpoints << progress.call(checkpoints.last)
      boundary
    end

    reverse = captured_members.each_index.reverse_each.map do |index|
      predecessor_release = index.zero? ? '6.12.120' : captured_members.fetch(index - 1).fetch('release')
      boundary = disable_member.call(captured_members.fetch(index), predecessor_release)
      checkpoints << progress.call(checkpoints.last)
      boundary
    end

    workload = machine.succeeds('${toolName} stop')[1]
    operations_match = workload.match(/^operations=([0-9]+)$/)
    expect(operations_match).not_to be_nil
    operations = Integer(operations_match[1], 10)
    expect(operations).to be >= checkpoints.last
    machine.succeeds('${toolName} cleanup')

    kernel_output = machine.succeeds("dmesg | tail -n +#{dmesg_start + 1}")[1]
    fatal_pattern = /BUG:|kernel BUG at|WARNING:|Oops:|general protection fault|[Kk]ernel panic|blocked for more than|soft lockup|hard LOCKUP|(?:rcu|RCU).*stall|livepatch.*(?:error|failed)|KASAN:|KFENCE:/
    expect(kernel_output).not_to match(fatal_pattern)

    marker = {
      schemaVersion: 1,
      oracleId: ${builtins.toJSON oracleId},
      platformId: ROW.fetch('platformId'),
      runnerClass: ROW.fetch('runnerClass'),
      rowId: ROW.fetch('rowId'),
      setId: ROW.fetch('setId'),
      release: plan_set.fetch('tipRelease'),
      nativeRelease: '6.12.120',
      memberReleases: captured_members.map { |member| member.fetch('release') },
      identities: captured_members.map { |member| member.fetch('identity') },
      workload: {
        operations: operations,
        checkpoints: checkpoints,
        ordinaryOperation: ${builtins.toJSON operationLabel},
      },
      forward: {
        orderedReleases: captured_members.map { |member| member.fetch('release') },
        replace: 0,
        boundaries: forward,
      },
      reverse: {
        orderedReleases: reverse.map { |boundary| boundary.fetch(:release) },
        modulesRemoved: true,
        boundaries: reverse,
      },
      kernelHealth: 'clean',
    }
    puts "VPSADMINOS_LIVEPATCH_ORACLE_RESULT #{JSON.generate(marker)}"
  '';
in
{
  modules = [
    (
      { ... }:
      {
        boot.kernelModules = kernelModules;
        environment.systemPackages = [
          operationTool
          pkgs.coreutils
          pkgs.gawk
          pkgs.gnugrep
          pkgs.iproute2
          pkgs.iputils
          pkgs.jq
          pkgs.kmod
          pkgs.nftables
          pkgs.python3
          pkgs.util-linux
        ]
        ++ extraPackages;
      }
    )
  ];

  prepareScript = "";
  busyScript = "";
  heldScript = "";
  failureScript = "";
  fixedScript = "";
  recoveryScript = "";

  oracleScripts.operation-safety = oracleScript;
}
