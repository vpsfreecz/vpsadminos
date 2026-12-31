# Synthetic admission controls using this release's actual through-.5 plan.
{
  pkgs,
  plan,
  ciTools,
}:
let
  repo = ../../../../../..;
  targetSet =
    assert builtins.length plan.sets == 1;
    builtins.head plan.sets;
  oracleId = "container-affinity-operation-safety";
  affinityRows = builtins.filter (
    row: row.scope == "fix" && row.id == oracleId && row.platformId == "amd"
  ) plan.rows;
  affinityRow =
    assert builtins.length affinityRows == 1;
    builtins.head affinityRows;
  affinityOracles = builtins.filter (oracle: oracle.id == oracleId) targetSet.oracles;
  affinityOracle =
    assert builtins.length affinityOracles == 1;
    builtins.head affinityOracles;
  syntheticHash = kind: member: builtins.hashString "sha256" "${kind}:${member.release}";
  capturedMembers = pkgs.lib.imap0 (
    index: member:
    let
      producerKey = "${pkgs.lib.fixedWidthNumber 16 1}${pkgs.lib.fixedWidthNumber 16 (index + 1)}";
      producer = "/nix/store/${producerKey}-synthetic-producer-${
        pkgs.lib.replaceStrings [ "." ] [ "_" ] member.release
      }";
      identity = {
        inherit producer;
        module = "${producer}/synthetic.ko";
        moduleName = "synthetic_livepatch_1_${toString (index + 1)}";
        moduleSha256 = syntheticHash "module" member;
        targetId = "synthetic-target-${targetSet.kernelVersion}";
        inputDigest = syntheticHash "input" member;
        manifestSha256 = syntheticHash "manifest" member;
        inspectionSha256 = syntheticHash "inspection" member;
        closureSha256 = syntheticHash "closure" member;
        vermagic = "${targetSet.kernelVersion} synthetic";
        inherit (plan) sourceRevision;
        flakeLockSha256 = capture.flakeLockSha256;
      };
    in
    {
      inherit (member) release;
      inherit identity;
      audit = {
        deriver = "${producer}.drv";
        requisites = [ producer ];
        buildLogIdentity = "per-realization-only";
        buildLogSha256 = syntheticHash "build-log" member;
      };
    }
  ) targetSet.members;
  capture = {
    schemaVersion = 1;
    inherit (plan) sourceRevision;
    flakeLockSha256 = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    rawBuildLogIdentity = "per-realization-only";
    selectedSets = 1;
    counts = {
      plannedMembers = builtins.length targetSet.members;
      capturedMembers = builtins.length capturedMembers;
    };
    sets = [
      {
        id = targetSet.id;
        members = capturedMembers;
      }
    ];
  };
  qualification = import (repo + /tests/lib/livepatch-context.nix) {
    planJson = builtins.toJSON plan;
    captureJson = builtins.toJSON capture;
    rowId = affinityRow.rowId;
  };
  helper = import ../../1/qualification/helpers/container-affinity-short-mask.nix {
    inherit pkgs qualification;
    oracle = affinityOracle;
  };
  oracleScript = pkgs.writeText "livepatch-6.12.120.5-affinity-oracle.rb" helper.oracleScripts.operation-safety;
  planFile = pkgs.writeText "livepatch-6.12.120.5-plan.json" (builtins.toJSON plan);
  captureFile = pkgs.writeText "livepatch-6.12.120.5-synthetic-capture.json" (
    builtins.toJSON capture
  );
in
assert targetSet.id == "6.12.120.5";
assert targetSet.tipRelease == "6.12.120.5";
assert
  map (member: member.release) targetSet.members == [
    "6.12.120.1"
    "6.12.120.2"
    "6.12.120.3"
    "6.12.120.4"
    "6.12.120.5"
  ];
assert builtins.length plan.rows == 10;
pkgs.runCommand "livepatch-qualification-6.12.120.5-check"
  {
    nativeBuildInputs = [
      ciTools
      pkgs.python3
      pkgs.ruby
    ];
  }
  ''
    work=$(mktemp -d)
    trap 'rm -rf -- "$work"' EXIT
    root="$work/repo"
    mkdir -p "$root/tools/livepatch"
    cp ${repo}/tools/livepatch/qualification-context.{sh,jq} "$root/tools/livepatch/"
    for relative in \
      os/livepatches/batches/6.12.120/1/qualification/validators/container-affinity-short-mask.sh \
      os/livepatches/batches/6.12.120/4/qualification/validators/conntrack-ipv6-fragment-reader.sh; do
      # Do not let copying or shebang patching hide a missing source executable bit.
      test -f "${repo}/$relative" && test -x "${repo}/$relative"
      mkdir -p "$root/$(dirname "$relative")"
      cp -p "${repo}/$relative" "$root/$relative"
      chmod u+w "$root/$relative"
      patchShebangs "$root/$relative"
    done
    python3 ${./check-affinity.py} \
      --repo "$root" --plan ${planFile} --capture ${captureFile} \
      --oracle-script ${oracleScript} --work-dir "$work/controls" \
      --bash ${pkgs.bash}/bin/bash --ruby ${pkgs.ruby}/bin/ruby
    mkdir -p "$out"
    cp "$work/controls/results.json" "$out/affinity-controls.json"
  ''
