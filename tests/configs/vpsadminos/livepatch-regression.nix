args@{
  config,
  lib,
  pkgs,
  ...
}:

let
  livepatchRegressionTest = args.livepatchRegressionTest or null;
  prefixRequest = args.livepatchPrefixTestVM or null;
  requestedMachine =
    prefixRequest != null
    && config.boot.kernelVersion == "6.12.113"
    && config.services.live-patches.enable;
  checkedPrefix = import ./livepatch-prefix.nix {
    tip = prefixRequest;
    planJson = builtins.readFile planPath;
    captureJson = builtins.readFile capturePath;
    inherit setId;
    sourceRevision = config.system.vpsadminos.revision;
    sourceDirty = config.system.vpsadminos.revisionDirty;
    flakeLockSha256 = builtins.hashFile "sha256" ../../../flake.lock;
  };
  planPath =
    if livepatchRegressionTest == null then builtins.getEnv "VPSADMINOS_LIVEPATCH_PLAN" else null;
  capturePath =
    if livepatchRegressionTest == null then builtins.getEnv "VPSADMINOS_LIVEPATCH_CAPTURE" else null;
  setId =
    if livepatchRegressionTest == null then
      builtins.getEnv "VPSADMINOS_LIVEPATCH_SET_ID"
    else
      livepatchRegressionTest.setId;
  plan =
    if livepatchRegressionTest == null then
      builtins.fromJSON (builtins.readFile planPath)
    else
      livepatchRegressionTest.plan;
  capture =
    if livepatchRegressionTest == null then
      builtins.fromJSON (builtins.readFile capturePath)
    else
      livepatchRegressionTest.capture;
  runtimeRoot = if livepatchRegressionTest == null then "" else livepatchRegressionTest.runtimeRoot;
  runtimePath = path: "${runtimeRoot}${path}";
  uname =
    if livepatchRegressionTest == null then
      "${pkgs.coreutils}/bin/uname"
    else
      livepatchRegressionTest.uname;
  manager =
    if livepatchRegressionTest == null then
      "${config.system.build.livePatchManager}/bin/live-patches"
    else
      livepatchRegressionTest.manager;
  modprobe =
    if livepatchRegressionTest == null then
      "${pkgs.kmod}/bin/modprobe"
    else
      livepatchRegressionTest.modprobe;
  reboot = if livepatchRegressionTest == null then "reboot" else livepatchRegressionTest.reboot;
  matchingSets = builtins.filter (candidate: candidate.id == setId) plan.sets;
  matchingCapturedSets = builtins.filter (candidate: candidate.id == setId) capture.sets;
  qualificationSet = builtins.head matchingSets;
  capturedSet = builtins.head matchingCapturedSets;
  plannedMembers = qualificationSet.members;
  capturedMembers = capturedSet.members;
  plannedReleases = map (member: member.release) plannedMembers;
  capturedReleases = map (member: member.release) capturedMembers;
  kernelMatches = config.boot.kernelVersion == qualificationSet.kernelVersion;
  # Native test machines may disable livepatching and expose no module set.
  configuredModulesAvailable = config.system.build ? livePatchModules;
  configuredModules =
    if configuredModulesAvailable then config.system.build.livePatchModules else { };
  targetCandidate = kernelMatches && (requestedMachine || configuredModulesAvailable);
  configuredReleases = builtins.attrNames configuredModules;
  sameSortedStrings =
    left: right: lib.sort builtins.lessThan left == lib.sort builtins.lessThan right;
  isNonEmptyString = value: builtins.isString value && value != "";
  allSameNonEmptyString =
    values:
    values != [ ]
    && lib.all isNonEmptyString values
    && lib.all (value: value == builtins.head values) values;
  capturedTargetIds = map (member: member.identity.targetId or null) capturedMembers;
  capturedTargetValidation =
    assert livepatchRegressionTest != null || allSameNonEmptyString capturedTargetIds;
    true;
  capturedTargetId =
    if livepatchRegressionTest != null then null else builtins.head capturedTargetIds;
  configuredTargetIds = map (
    release: configuredModules.${release}.kernelTarget.id or null
  ) plannedReleases;
  releaseValidation =
    assert !targetCandidate || sameSortedStrings configuredReleases plannedReleases;
    true;
  configuredTargetValidation =
    assert
      livepatchRegressionTest != null || !targetCandidate || allSameNonEmptyString configuredTargetIds;
    true;
  targetMatches =
    !targetCandidate
    || livepatchRegressionTest != null
    || builtins.head configuredTargetIds == capturedTargetId;
  targetEligible =
    targetCandidate && releaseValidation && configuredTargetValidation && targetMatches;
  moduleMatchesCapture =
    index:
    let
      planned = builtins.elemAt plannedMembers index;
      captured = builtins.elemAt capturedMembers index;
      configured = configuredModules.${planned.release};
    in
    captured.release == planned.release
    && captured.identity.sourceRevision == plan.sourceRevision
    && captured.identity.producer == toString configured
    && captured.identity.module == "${configured}/${configured.batch.installPath}"
    && captured.identity.moduleName == configured.batch.moduleName;
  membersMatch = lib.all moduleMatchesCapture (lib.range 0 (builtins.length plannedMembers - 1));
  memberValidation =
    assert !targetEligible || membersMatch;
    true;
  requestedValidation =
    assert !requestedMachine || configuredModulesAvailable;
    assert !requestedMachine || targetMatches;
    assert !requestedMachine || config.boot.kernelBuildRevision == 1;
    assert !requestedMachine || config.boot.zfsBuiltin;
    true;
  configValidation =
    requestedValidation && releaseValidation && configuredTargetValidation && memberValidation;
  validatedTargetEligible = targetEligible && memberValidation;
  eligibility = import ./livepatch-eligibility.nix { inherit lib; };
  requiresEligibility = qualificationSet.kernelVersion == eligibility.version;
  planJson =
    if livepatchRegressionTest == null then builtins.readFile planPath else builtins.toJSON plan;
  captureJson =
    if livepatchRegressionTest == null then builtins.readFile capturePath else builtins.toJSON capture;
  guard = eligibility.make {
    inherit pkgs;
    # Native crashdump defaults only; never derive admission from guest input.
    ordinaryCrashDump =
      assert !config.boot.crashDump.enable || config.boot.crashDump.reservedMemory == "2048M";
      config.boot.crashDump.enable;
    input = {
      planSet = qualificationSet;
      inherit capturedSet;
      bindings = {
        inherit (plan) sourceRevision;
        inherit (capture) flakeLockSha256;
        planSha256 = builtins.hashString "sha256" planJson;
        captureSha256 = builtins.hashString "sha256" captureJson;
      };
    };
    sourceRevision = config.system.vpsadminos.revision;
    kernelBuild = config.boot.kernelBuildRevision;
    kernelImage = "${config.system.build.kernel}/bzImage";
    planFile = pkgs.writeText "livepatch-regression-plan.json" planJson;
    captureFile = pkgs.writeText "livepatch-regression-capture.json" captureJson;
    test =
      if livepatchRegressionTest == null then null else livepatchRegressionTest.eligibility or null;
  };
  expectedInventory = pkgs.writeText "livepatch-regression-inventory-${setId}.json" (
    builtins.toJSON {
      schemaVersion = 1;
      kind = "status";
      complete = true;
      currentRelease = qualificationSet.tipRelease;
      expectedRelease = qualificationSet.tipRelease;
      errors = [ ];
      modules = lib.imap0 (index: planned: {
        ordinal = planned.releaseOrdinal;
        release = planned.release;
        module = (builtins.elemAt capturedMembers index).identity.moduleName;
        canonicalModule = configuredModules.${planned.release}.batch.moduleName;
        acceptedVariant = "canonical";
        configured = true;
        present = true;
        enabled = 1;
        transition = 0;
        replace = 0;
        state = "active";
      }) plannedMembers;
    }
  );
  admission = {
    schemaVersion = 1;
    inherit setId;
    sourceRevision = plan.sourceRevision;
    system = plan.system;
    kernelVersion = qualificationSet.kernelVersion;
    tipRelease = qualificationSet.tipRelease;
    plan = {
      id = qualificationSet.id;
      members = plannedMembers;
    };
    captured = {
      id = capturedSet.id;
      members = capturedMembers;
    };
  };
  gate = pkgs.writeShellScript "livepatch-regression-gate-${setId}" ''
    set -euo pipefail

    marker=${lib.escapeShellArg (runtimePath "/run/livepatch-regression/verified")}
    ${pkgs.coreutils}/bin/rm -f -- "$marker"
    ${pkgs.coreutils}/bin/mkdir -p -- ${lib.escapeShellArg (runtimePath "/run/livepatch-regression")}

    fail() {
      printf 'livepatch regression gate: %s\n' "$*" >&2
      exit 1
    }

    observed_release=$(${uname} -r) || fail 'cannot read uname release'
    [[ "$observed_release" == ${lib.escapeShellArg qualificationSet.tipRelease} ]] ||
      fail "uname release $observed_release does not match ${qualificationSet.tipRelease}"
    [[ -d ${lib.escapeShellArg (runtimePath "/run/booted-system/kernel-modules/lib/modules/${qualificationSet.kernelVersion}")} ]] ||
      fail 'booted native kernel module tree is missing'

    ${lib.concatMapStringsSep "\n" (
      captured:
      let
        identity = captured.identity;
      in
      ''
        [[ "$(${pkgs.findutils}/bin/find ${lib.escapeShellArg (runtimePath "/sys/module")} -mindepth 1 -maxdepth 1 -type d -name ${lib.escapeShellArg identity.moduleName} -printf . | ${pkgs.coreutils}/bin/wc -c)" == 1 ]] ||
          fail ${lib.escapeShellArg "kernel module ${identity.moduleName} is not present exactly once"}
        [[ "$(${pkgs.findutils}/bin/find ${lib.escapeShellArg (runtimePath "/sys/kernel/livepatch")} -mindepth 1 -maxdepth 1 -type d -name ${lib.escapeShellArg identity.moduleName} -printf . | ${pkgs.coreutils}/bin/wc -c)" == 1 ]] ||
          fail ${lib.escapeShellArg "livepatch ${identity.moduleName} is not present exactly once"}
        [[ "$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg (runtimePath "/sys/kernel/livepatch/${identity.moduleName}/enabled")})" == 1 ]] ||
          fail ${lib.escapeShellArg "livepatch ${identity.moduleName} is not enabled"}
        [[ "$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg (runtimePath "/sys/kernel/livepatch/${identity.moduleName}/transition")})" == 0 ]] ||
          fail ${lib.escapeShellArg "livepatch ${identity.moduleName} is still transitioning"}
        [[ "$(${pkgs.coreutils}/bin/cat ${lib.escapeShellArg (runtimePath "/sys/kernel/livepatch/${identity.moduleName}/replace")})" == 0 ]] ||
          fail ${lib.escapeShellArg "livepatch ${identity.moduleName} unexpectedly requests replace"}
        [[ "$(${pkgs.coreutils}/bin/sha256sum ${lib.escapeShellArg identity.module} | ${pkgs.coreutils}/bin/cut -d' ' -f1)" == ${lib.escapeShellArg identity.moduleSha256} ]] ||
          fail ${lib.escapeShellArg "captured module bytes changed for ${identity.moduleName}"}
      ''
    ) capturedMembers}

    inventory=$(${manager} status --json) ||
      fail 'production manager inventory failed'
    printf '%s\n' "$inventory" > ${lib.escapeShellArg (runtimePath "/run/livepatch-regression/inventory.actual")}
    ${pkgs.jq}/bin/jq -e -s --slurpfile expected ${expectedInventory} 'length == 1 and .[0] == $expected[0]' ${lib.escapeShellArg (runtimePath "/run/livepatch-regression/inventory.actual")} >/dev/null ||
      fail 'production manager inventory does not equal the captured stack'

    ${pkgs.coreutils}/bin/install ${
      lib.optionalString (livepatchRegressionTest == null) "-o 0 -g 0 "
    }-m 0400 /dev/null "$marker"
  '';
in
assert livepatchRegressionTest != null || planPath != "";
assert prefixRequest == null || livepatchRegressionTest == null;
assert livepatchRegressionTest != null || capturePath != "";
assert setId != "";
assert plan.schemaVersion == 1;
assert capture.schemaVersion == 1;
assert capture.sourceRevision == plan.sourceRevision;
assert builtins.length matchingSets == 1;
assert builtins.length matchingCapturedSets == 1;
assert plannedMembers != [ ];
assert builtins.length plannedMembers == builtins.length capturedMembers;
assert plannedReleases == capturedReleases;
assert capturedTargetValidation;
assert livepatchRegressionTest == null || configValidation;
lib.mkMerge [

  {
    # A deliberate test-level mkForce still wins and makes the evaluated
    # sentinel false, so the metadata partition can report that script as a
    # configuration bypass instead of silently changing its purpose.
    boot.kernelVersion = lib.mkOverride 60 qualificationSet.kernelVersion;

    environment.etc."livepatch-regression/admission.json".text = builtins.toJSON admission;
  }

  (lib.mkIf validatedTargetEligible (
    let
      targetObjects = lib.unique (
        builtins.filter (object: object != "vmlinux") (
          lib.concatMap (
            release: map (function: function.object) configuredModules.${release}.batch.build.expected.functions
          ) plannedReleases
        )
      );
    in
    {
      environment.etc = {
        "livepatch-regression/sentinel".text = setId;
        "livepatch-regression/expected-inventory".source = expectedInventory;
        "livepatch-regression/gate".source = gate;
      };

      boot.postBootCommands = lib.mkMerge [
        # Runit loads boot.kernelModules after the automatic livepatch loader.
        # Load the captured stack's target objects before that loader runs.
        (lib.mkBefore ''
          marker=${lib.escapeShellArg (runtimePath "/run/livepatch-regression/verified")}
          refusal=${lib.escapeShellArg (runtimePath "/run/livepatch-regression/refusal")}
          ${pkgs.coreutils}/bin/rm -f -- "$marker" "$refusal"
          for object in ${lib.concatMapStringsSep " " lib.escapeShellArg targetObjects}; do
            if ! preload_output=$(${modprobe} "$object" 2>&1); then
              ${pkgs.coreutils}/bin/mkdir -p -- ${lib.escapeShellArg (runtimePath "/run/livepatch-regression")}
              printf 'livepatch regression preload: target %s failed\n%s\n' "$object" "$preload_output" |
                ${pkgs.coreutils}/bin/tee "$refusal" >&2
              echo 'livepatch regression preload refused the boot; forcing guest reboot' >&2
              ${reboot} -f
              while :; do
                ${pkgs.coreutils}/bin/sleep 3600
              done
            fi
          done
          ${lib.optionalString requiresEligibility guard.beforeLoad}
        '')

        # The gate follows the production loader and runs before stage 2 execs
        # runit, which is when any test shell could announce readiness.
        (lib.mkAfter ''
          refusal=${lib.escapeShellArg (runtimePath "/run/livepatch-regression/refusal")}
          ${pkgs.coreutils}/bin/rm -f -- "$refusal"
          if ! gate_output=$(${gate} 2>&1); then
            ${pkgs.coreutils}/bin/mkdir -p -- ${lib.escapeShellArg (runtimePath "/run/livepatch-regression")}
            printf '%s\n' "$gate_output" | ${pkgs.coreutils}/bin/tee "$refusal" >&2
            echo 'livepatch regression gate refused the boot; forcing guest reboot' >&2
            ${reboot} -f
            while :; do
              ${pkgs.coreutils}/bin/sleep 3600
            done
          fi
        '')
      ];
    }
  ))

  (lib.mkIf kernelMatches {
    services.live-patches = {
      enable = lib.mkOverride 60 true;
      loadOnBoot = lib.mkOverride 60 targetEligible;
      loadOnSwitch = lib.mkOverride 60 false;
    };
  })
  (lib.mkIf (prefixRequest != null) {
    # Keep config-dependent eligibility in this lazy value, not on _module.args.
    _module.args.livepatchQualificationTestTip = if requestedMachine then checkedPrefix else null;
  })
  (lib.mkIf requestedMachine {
    # Keep test-level mkForce precedence for the build and validation.
    boot.kernelBuildRevision = lib.mkOverride 60 1;
    assertions = [
      {
        assertion = configValidation;
        message = "Requested livepatch regression prefix does not match the configured target";
      }
    ];
  })
]
