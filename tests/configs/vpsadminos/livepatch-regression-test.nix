{
  pkgs,
  root,
  system,
  mkLivepatchContext,
}:

let
  lib = pkgs.lib;
  prefixContext = mkLivepatchContext system;
  prefixPlan = n: prefixContext.qualificationTestPrefixes."r6_12_113_${toString n}";
  prefixHash = lib.concatStrings (lib.replicate 64 "a");
  prefixLock = builtins.hashFile "sha256" (root + "/flake.lock");
  prefixCapture = p: {
    schemaVersion = 1;
    rawBuildLogIdentity = "per-realization-only";
    inherit (p) sourceRevision selectedSets;
    flakeLockSha256 = prefixLock;
    counts = {
      plannedMembers = p.counts.plannedMembers;
      capturedMembers = p.counts.plannedMembers;
    };
    sets = map (set: {
      inherit (set) id;
      members = map (
        member:
        let
          module =
            prefixContext.packages."livepatch-release-${lib.replaceStrings [ "." ] [ "_" ] member.release}";
        in
        {
          inherit (member) release;
          identity = {
            producer = toString module;
            module = "${module}/${module.batch.installPath}";
            inherit (module.batch) moduleName inputDigest;
            targetId = module.kernelTarget.id;
            inherit (p) sourceRevision;
            flakeLockSha256 = prefixLock;
            # Only unavailable realized audit fields are inert evaluation fixtures.
            moduleSha256 = prefixHash;
            manifestSha256 = prefixHash;
            inspectionSha256 = prefixHash;
            closureSha256 = prefixHash;
            vermagic = "evaluation-only";
          };
          audit = {
            deriver = module.drvPath;
            requisites = [ (toString module) ];
            buildLogIdentity = "per-realization-only";
            buildLogSha256 = prefixHash;
          };
        }
      ) set.members;
    }) p.sets;
  };
  prefixArgs =
    n:
    let
      p = prefixPlan n;
    in
    {
      tip = "6.12.113.${toString n}";
      setId = "6.12.113.${toString n}";
      planJson = builtins.toJSON p;
      captureJson = builtins.unsafeDiscardStringContext (builtins.toJSON (prefixCapture p));
      inherit (p) sourceRevision;
      sourceDirty = false;
      flakeLockSha256 = prefixLock;
    };
  bindPrefix = import (root + "/tests/configs/vpsadminos/livepatch-prefix.nix");
  prefixFails = args: !(builtins.tryEval (builtins.deepSeq (bindPrefix args) true)).success;
  mutatePrefixPlan = f: (prefixArgs 6) // { planJson = builtins.toJSON (f (prefixPlan 6)); };
  mutatePrefixCapture =
    f:
    (prefixArgs 6)
    // {
      captureJson = builtins.unsafeDiscardStringContext (
        builtins.toJSON (f (prefixCapture (prefixPlan 6)))
      );
    };
  mutatePrefixMembers =
    f: mutatePrefixCapture (c: c // { sets = map (s: s // { members = f s.members; }) c.sets; });
  mutatePrefixIdentity =
    name: value:
    mutatePrefixMembers (
      members:
      let
        m = builtins.head members;
      in
      [
        (
          m
          // {
            identity = m.identity // {
              ${name} = value;
            };
          }
        )
      ]
      ++ builtins.tail members
    );
  # The current full plan/capture is valid, but its .18 tip is not a test prefix.
  fullPrefixArgs = (prefixArgs 15) // {
    tip = "6.12.113.18";
    setId = "6.12.113.18";
    planJson = builtins.toJSON prefixContext.qualification;
    captureJson = builtins.unsafeDiscardStringContext (
      builtins.toJSON (prefixCapture prefixContext.qualification)
    );
  };
  prefixNegatives = [
    fullPrefixArgs
    ((prefixArgs 6) // { tip = "6.12.113.7"; })
    ((prefixArgs 7) // { tip = "6.12.113.6"; })
    ((prefixArgs 6) // { tip = "6.12.113.15"; })
    ((prefixArgs 6) // { tip = "6.12.113.16"; })
    ((prefixArgs 6) // { tip = "6.12.113.17"; })
    ((prefixArgs 6) // { tip = "6.12.113.18"; })
    ((prefixArgs 6) // { tip = "6.12.120.3"; })
    ((prefixArgs 6) // { tip = "6.12.120.5"; })
    ((prefixArgs 6) // { tip = "6.12.113.015"; })
    ((prefixArgs 6) // { tip = ""; })
    ((prefixArgs 6) // { setId = null; })
    ((prefixArgs 6) // { setId = "6.12.113.7"; })
    ((prefixArgs 6) // { rowId = (builtins.head (prefixPlan 6).rows).rowId; })
    (
      (prefixArgs 6)
      // {
        setId = null;
        rowId = "not-a-row";
      }
    )
    ((prefixArgs 6) // { sourceDirty = true; })
    ((prefixArgs 6) // { sourceRevision = "wrong-source"; })
    ((prefixArgs 6) // { flakeLockSha256 = lib.concatStrings (lib.replicate 64 "b"); })
    (mutatePrefixPlan (p: p // { system = "aarch64-linux"; }))
    (mutatePrefixPlan (
      p:
      p
      // {
        sets = map (
          s:
          s
          // {
            targetRequirements = s.targetRequirements // {
              kernelBuildRevision = 2;
            };
          }
        ) p.sets;
      }
    ))
    (mutatePrefixPlan (
      p: p // { sets = map (s: s // { members = lib.reverseList s.members; }) p.sets; }
    ))
    (mutatePrefixMembers builtins.tail)
    (mutatePrefixMembers lib.reverseList)
    (mutatePrefixMembers (members: members ++ [ (builtins.head members) ]))
    (mutatePrefixIdentity "targetId" "foreign-target")
    (mutatePrefixIdentity "sourceRevision" "wrong-source")
    (mutatePrefixCapture (c: c // { selectedSets = 0; }))
  ];
  runtimeRoot = "/tmp/vpsadminos-livepatch-regression-check";
  kernelVersion = "6.12.113";
  setId = "6.12.113.2";
  sourceRevision = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
  sentinel = import (root + "/tests/lib/livepatch-regression-sentinel.nix");
  nativeKernel = "/nix/store/00000000000000000000000000000000-native-kernel";
  sentinelMachine = kernel: etc: {
    config = {
      boot = {
        inherit kernelVersion;
        kernelPackage = kernel;
      };
      environment = { inherit etc; };
      system.build.livePatchModules = throw "sentinel forced livePatchModules";
    };
    options.boot.kernelPackage.default = nativeKernel;
  };
  sentinelFor =
    machine:
    sentinel {
      enabled = true;
      vpsadminos = machine;
    };
  poisonousEtc = throw "sentinel forced environment.etc";
  customKernelSentinel = sentinelFor (
    sentinelMachine "/nix/store/11111111111111111111111111111111-custom-kernel" poisonousEtc
  );
  payloadSha256 = "e80b71cd14d3cbd65f4173abcbfcf01a545dbca32a72d575108b553a648cc96f";
  targetObjects = {
    "1" = [
      "vmlinux"
      "nf_conntrack"
      "bridge"
      "nf_conntrack"
    ];
    "2" = [
      "vmlinux"
      "bridge"
      "sctp"
    ];
    "3" = [ "unselected_object" ];
  };
  mkModule =
    ordinal:
    let
      release = "${kernelVersion}.${toString ordinal}";
      moduleName = "livepatch_regression_${toString ordinal}";
      installPath = "lib/modules/${kernelVersion}/extra/${moduleName}.ko";
    in
    pkgs.runCommand "livepatch-regression-module-${toString ordinal}"
      {
        passthru = {
          batch = {
            inherit installPath moduleName release;
            releaseOrdinal = ordinal;
            build = {
              targets = [ "build-only-dependency.ko" ];
              expected.functions = map (object: { inherit object; }) targetObjects.${toString ordinal};
            };
          };
          kernelTarget.id = "target-${kernelVersion}";
        };
      }
      ''
        mkdir -p "$out/${builtins.dirOf installPath}"
        printf 'fixture\n' > "$out/${installPath}"
      '';
  modules = map mkModule [
    1
    2
  ];
  members =
    map
      (
        ordinal:
        let
          module = builtins.elemAt modules (ordinal - 1);
          release = module.batch.release;
        in
        {
          planned = {
            inherit release;
            kernelVersion = kernelVersion;
            releaseOrdinal = ordinal;
            predecessorRelease = if ordinal == 1 then null else "${kernelVersion}.${toString (ordinal - 1)}";
            producerAttr = "synthetic-${toString ordinal}";
          };
          captured = {
            inherit release;
            identity = {
              producer = toString module;
              module = "${module}/${module.batch.installPath}";
              moduleName = module.batch.moduleName;
              moduleSha256 = payloadSha256;
              targetId = module.kernelTarget.id;
              inherit sourceRevision;
            };
          };
        }
      )
      [
        1
        2
      ];
  plan = {
    schemaVersion = 1;
    inherit sourceRevision system;
    sets = [
      {
        id = setId;
        kernelVersion = kernelVersion;
        tipRelease = setId;
        members = map (member: member.planned) members;
      }
    ];
  };
  capture = {
    schemaVersion = 1;
    inherit sourceRevision;
    sets = [
      {
        id = setId;
        members = map (member: member.captured) members;
      }
    ];
  };
  inventory = {
    schemaVersion = 1;
    kind = "status";
    complete = true;
    currentRelease = setId;
    expectedRelease = setId;
    errors = [ ];
    modules =
      map
        (ordinal: {
          inherit ordinal;
          release = "6.12.113.${toString ordinal}";
          module = "livepatch_regression_${toString ordinal}";
          canonicalModule = "livepatch_regression_${toString ordinal}";
          acceptedVariant = "canonical";
          configured = true;
          present = true;
          enabled = 1;
          transition = 0;
          replace = 0;
          state = "active";
        })
        [
          1
          2
        ];
  };
  inventoryFile = pkgs.writeText "regression-fixture-inventory.json" (builtins.toJSON inventory);
  manager = pkgs.writeShellScript "livepatch-regression-manager" ''
    test "$#" -eq 2
    test "$1" = status
    test "$2" = --json
    printf 'gate\n' >> ${runtimeRoot}/events
    cat ${runtimeRoot}/inventory
  '';
  uname = pkgs.writeShellScript "livepatch-regression-uname" ''
    test "$#" -eq 1
    test "$1" = -r
    cat ${runtimeRoot}/uname
  '';
  modprobe = pkgs.writeShellScript "livepatch-regression-modprobe" ''
    test "$#" -eq 1
    printf 'modprobe %s\n' "$1" >> ${runtimeRoot}/events
    if test "$1" = "''${LIVEPATCH_REGRESSION_FAIL_OBJECT:-}"; then
      echo "synthetic modprobe failure for $1" >&2
      exit 1
    fi
  '';
  reboot = pkgs.writeShellScript "livepatch-regression-reboot" ''
    test "$#" -eq 1
    test "$1" = -f
    printf 'reboot %s\n' "$1" >> ${runtimeRoot}/events
  '';
  config = {
    boot.kernelVersion = kernelVersion;
    system.build.livePatchModules = builtins.listToAttrs (
      map (module: {
        name = module.batch.release;
        value = module;
      }) modules
    );
  };
  evaluateWith =
    selectedConfig: candidateCapture: selectedSetId:
    import (root + "/tests/configs/vpsadminos/livepatch-regression.nix") {
      config = selectedConfig;
      inherit lib pkgs;
      livepatchRegressionTest = {
        inherit plan;
        capture = candidateCapture;
        setId = selectedSetId;
        inherit
          runtimeRoot
          manager
          uname
          modprobe
          reboot
          ;
      };
    };
  evaluate = evaluateWith config;
  evaluated = evaluate capture setId;
  matched = (builtins.elemAt evaluated.contents 1).content;
  gate = matched.environment.etc."livepatch-regression/gate".source;
  postBootDefinition = matched.boot.postBootCommands;
  preloadDefinition = builtins.elemAt postBootDefinition.contents 0;
  gateDefinition = builtins.elemAt postBootDefinition.contents 1;
  automaticLoader = ''
    printf 'automatic-loader\n' >> ${runtimeRoot}/events
  '';
  mergeTarget =
    value:
    let
      selected = builtins.elemAt value.contents 1;
    in
    (lib.evalModules {
      modules = [
        {
          options.boot.postBootCommands = lib.mkOption {
            default = "";
            type = lib.types.lines;
          };
          options.environment.etc = lib.mkOption {
            default = { };
            type = lib.types.attrsOf lib.types.anything;
          };
        }
        { config.boot.postBootCommands = automaticLoader; }
        {
          config = lib.mkIf selected.condition {
            boot.postBootCommands = selected.content.boot.postBootCommands;
            environment.etc = selected.content.environment.etc;
          };
        }
      ];
    }).config;
  mergePostBoot = value: (mergeTarget value).boot.postBootCommands;
  mergedPostBoot = mergePostBoot evaluated;
  withoutModules = config // {
    system.build = { };
  };
  missingModules = evaluateWith withoutModules capture setId;
  missingModulesMerged = mergeTarget missingModules;
  foreignWithoutModules = evaluateWith (
    withoutModules // { boot.kernelVersion = "6.12.114"; }
  ) capture setId;
  withoutFunctionMetadata = config // {
    system.build.livePatchModules = builtins.mapAttrs (
      _: module:
      module
      // {
        batch = module.batch // {
          build = builtins.removeAttrs module.batch.build [ "expected" ];
        };
      }
    ) config.system.build.livePatchModules;
  };
  ineligible = evaluateWith (
    withoutFunctionMetadata // { boot.kernelVersion = "6.12.114"; }
  ) capture setId;
  unselectedConfigured = evaluateWith (
    config
    // {
      system.build.livePatchModules = config.system.build.livePatchModules // {
        "${kernelVersion}.3" = mkModule 3;
      };
    }
  ) capture setId;
  allVmlinuxModules = builtins.mapAttrs (
    _: module:
    module
    // {
      batch = module.batch // {
        build = module.batch.build // {
          expected.functions = [ { object = "vmlinux"; } ];
        };
      };
    }
  ) config.system.build.livePatchModules;
  allVmlinux = evaluateWith (
    config // { system.build.livePatchModules = allVmlinuxModules; }
  ) capture setId;
  missingPredecessor = capture // {
    sets = [
      {
        id = setId;
        members = [ (builtins.elemAt members 1).captured ];
      }
    ];
  };
  wrongProducer = capture // {
    sets = [
      {
        id = setId;
        members = [
          (
            (builtins.elemAt members 0).captured
            // {
              identity = (builtins.elemAt members 0).captured.identity // {
                producer = "/nix/store/00000000000000000000000000000000-wrong-producer";
              };
            }
          )
          (builtins.elemAt members 1).captured
        ];
      }
    ];
  };
  wrongHash = capture // {
    sets = [
      {
        id = setId;
        members = [
          (
            (builtins.elemAt members 0).captured
            // {
              identity = (builtins.elemAt members 0).captured.identity // {
                moduleSha256 = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
              };
            }
          )
          (builtins.elemAt members 1).captured
        ];
      }
    ];
  };
  wrongHashEvaluated = evaluate wrongHash setId;
  wrongHashGate =
    ((builtins.elemAt wrongHashEvaluated.contents 1).content)
    .environment.etc."livepatch-regression/gate".source;
  tryEvaluation = value: builtins.tryEval (builtins.length value.contents);
  postBootFile = pkgs.writeText "livepatch-regression-post-boot" ''
    ${mergedPostBoot}
    printf 'continuation\n' >> ${runtimeRoot}/events
  '';
  allVmlinuxPostBootFile = pkgs.writeText "livepatch-regression-vmlinux-post-boot" ''
    ${mergePostBoot allVmlinux}
    printf 'continuation\n' >> ${runtimeRoot}/events
  '';

  readinessManager = pkgs.writeShellScript "livepatch-autoload-readiness-manager" ''
    test "$#" -eq 2
    test "$1" = status
    test "$2" = --json
    cat ${runtimeRoot}/readiness-inventory
  '';
  evaluateReadiness =
    readinessConfig:
    import (root + "/tests/configs/vpsadminos/livepatch-autoload-readiness.nix") {
      config =
        config
        // {
          services.live-patches = {
            enable = true;
            loadOnBoot = true;
          };
          system.build = config.system.build // {
            livePatchManager = readinessManager;
          };
        }
        // readinessConfig;
      inherit lib pkgs;
      livepatchAutoloadReadinessTest = {
        inherit runtimeRoot uname;
        manager = readinessManager;
      };
    };
  readinessEvaluation = evaluateReadiness { };
  readinessDormant = evaluateReadiness {
    system.build.livePatchModules = { };
  };
  readinessLoadDisabled = evaluateReadiness {
    services.live-patches = {
      enable = true;
      loadOnBoot = false;
    };
  };
  readinessPostBoot = readinessEvaluation.content.boot.postBootCommands.content;
  readinessPostBootFile = pkgs.writeText "livepatch-autoload-readiness-post-boot" readinessPostBoot;
  readinessGate =
    readinessEvaluation.content.environment.etc."livepatch-autoload-readiness/gate".source;
in
assert builtins.all (n: bindPrefix (prefixArgs n) == "6.12.113.${toString n}") (lib.range 6 15);
assert builtins.all (
  n:
  let
    args = prefixArgs n;
  in
  bindPrefix (
    args
    // {
      setId = null;
      rowId = (builtins.head (prefixPlan n).rows).rowId;
    }
  ) == args.tip
) (lib.range 6 15);
assert builtins.all prefixFails prefixNegatives;
assert
  !(builtins.tryEval (
    builtins.deepSeq (import (root + "/tests/configs/vpsadminos/livepatch-regression.nix") {
      inherit config lib pkgs;
      livepatchPrefixTestVM = "6.12.113.6";
      livepatchRegressionTest = {
        inherit
          plan
          capture
          setId
          runtimeRoot
          manager
          uname
          modprobe
          reboot
          ;
      };
    }) true
  )).success;
assert
  !(sentinel {
    enabled = false;
    vpsadminos = throw "disabled sentinel forced machine";
  });
assert !customKernelSentinel;
assert sentinelFor (sentinelMachine nativeKernel { "livepatch-regression/sentinel" = { }; });
assert !(sentinelFor (sentinelMachine nativeKernel { }));
assert !(builtins.tryEval (sentinelFor (sentinelMachine nativeKernel poisonousEtc))).success;
assert (tryEvaluation evaluated).success;
assert postBootDefinition._type == "merge";
assert preloadDefinition._type == "order" && preloadDefinition.priority == 500;
assert gateDefinition._type == "order" && gateDefinition.priority == 1500;
assert
  mergedPostBoot == lib.concatStringsSep "\n" [
    preloadDefinition.content
    automaticLoader
    gateDefinition.content
  ];
assert mergePostBoot ineligible == automaticLoader;
assert (tryEvaluation missingModules).success;
assert !(builtins.elemAt missingModules.contents 1).condition;
assert missingModulesMerged.environment.etc == { };
assert missingModulesMerged.boot.postBootCommands == automaticLoader;
assert
  !(builtins.elemAt missingModules.contents 2).content.services.live-patches.loadOnBoot.content;
assert (tryEvaluation foreignWithoutModules).success;
assert !(builtins.elemAt foreignWithoutModules.contents 1).condition;
assert mergePostBoot foreignWithoutModules == automaticLoader;
assert !(tryEvaluation unselectedConfigured).success;
assert !(tryEvaluation (evaluate capture "6.12.113.9")).success;
assert !(tryEvaluation (evaluate missingPredecessor setId)).success;
assert !(tryEvaluation (evaluate wrongProducer setId)).success;
assert !readinessDormant.condition;
assert !readinessLoadDisabled.condition;
pkgs.runCommand "livepatch-regression-interface-check"
  {
    nativeBuildInputs = [
      pkgs.bash
      pkgs.coreutils
      pkgs.gnugrep
    ];
  }
  ''
    set -euo pipefail
    root=${runtimeRoot}
    mkdir "$out"

    prepare_runtime() {
      rm -rf "$root"
      mkdir -p \
        "$root/run/booted-system/kernel-modules/lib/modules/${kernelVersion}" \
        "$root/sys/module/livepatch_regression_1" \
        "$root/sys/module/livepatch_regression_2" \
        "$root/sys/kernel/livepatch/livepatch_regression_1" \
        "$root/sys/kernel/livepatch/livepatch_regression_2"
      : > "$root/events"
      cp ${inventoryFile} "$root/inventory"
      chmod u+w "$root/inventory"
      printf '%s\n' ${setId} > "$root/uname"
      for ordinal in 1 2; do
        state="$root/sys/kernel/livepatch/livepatch_regression_$ordinal"
        printf '1\n' > "$state/enabled"
        printf '0\n' > "$state/transition"
        printf '0\n' > "$state/replace"
      done
    }

    expect_refusal() {
      label=$1
      candidate=$2
      if "$candidate" > "$root/$label.out" 2> "$root/$label.err"; then
        echo "regression gate unexpectedly accepted $label" >&2
        exit 1
      fi
      test ! -e "$root/run/livepatch-regression/verified"
      grep -F 'livepatch regression gate:' "$root/$label.err" >/dev/null
    }

    prepare_runtime
    bash ${postBootFile}
    printf '%s\n' \
      'modprobe nf_conntrack' \
      'modprobe bridge' \
      'modprobe sctp' \
      'automatic-loader' \
      'gate' \
      'continuation' > "$root/events.expected"
    cmp "$root/events.expected" "$root/events"
    test -f "$root/run/livepatch-regression/verified"

    prepare_runtime
    bash ${allVmlinuxPostBootFile}
    printf '%s\n' automatic-loader gate continuation > "$root/events.expected"
    cmp "$root/events.expected" "$root/events"
    test -f "$root/run/livepatch-regression/verified"

    prepare_runtime
    mkdir -p "$root/run/livepatch-regression"
    touch "$root/run/livepatch-regression/verified"
    status=0
    LIVEPATCH_REGRESSION_FAIL_OBJECT=bridge \
      timeout --kill-after=1 2 bash ${postBootFile} \
        > "$root/preload-failed.out" 2> "$root/preload-failed.err" || status=$?
    test "$status" -eq 124
    test ! -e "$root/run/livepatch-regression/verified"
    grep -F 'livepatch regression preload: target bridge failed' \
      "$root/run/livepatch-regression/refusal" >/dev/null
    grep -F 'synthetic modprobe failure for bridge' \
      "$root/run/livepatch-regression/refusal" >/dev/null
    printf '%s\n' 'modprobe nf_conntrack' 'modprobe bridge' 'reboot -f' \
      > "$root/events.expected"
    cmp "$root/events.expected" "$root/events"
    cp "$root/run/livepatch-regression/refusal" "$out/preload-refusal.log"

    prepare_runtime
    ${gate}
    test -f "$root/run/livepatch-regression/verified"
    test "$(stat -c %a "$root/run/livepatch-regression/verified")" = 400

    rm -rf "$root/run"
    mkdir -p "$root/run/booted-system/kernel-modules/lib/modules/${kernelVersion}"
    test ! -e "$root/run/livepatch-regression/verified"
    ${gate}
    test -f "$root/run/livepatch-regression/verified"

    prepare_runtime
    rm -rf "$root/sys/module/livepatch_regression_1"
    expect_refusal missing-predecessor ${gate}

    prepare_runtime
    printf '1\n' > "$root/sys/kernel/livepatch/livepatch_regression_2/transition"
    expect_refusal transition ${gate}

    prepare_runtime
    printf '%s\n' 6.12.114.1 > "$root/uname"
    expect_refusal wrong-kernel ${gate}

    prepare_runtime
    expect_refusal wrong-hash ${wrongHashGate}
    cp "$root/wrong-hash.err" "$out/wrong-hash.log"

    prepare_readiness() {
      rm -rf "$root"
      mkdir -p "$root"
      printf '%s\n' ${setId} > "$root/uname"
      cp ${inventoryFile} "$root/readiness-inventory"
      chmod u+w "$root/readiness-inventory"
    }

    prepare_readiness
    ${readinessGate}
    test -f "$root/run/livepatch-autoload-readiness/verified"
    rm -rf "$root/run"
    ${readinessGate}
    test -f "$root/run/livepatch-autoload-readiness/verified"

    prepare_readiness
    printf '%s\n' 6.12.114.1 > "$root/uname"
    if ${readinessGate} 2> "$root/readiness-wrong-tip.err"; then
      echo 'readiness gate accepted a wrong tip' >&2
      exit 1
    fi
    test ! -e "$root/run/livepatch-autoload-readiness/verified"

    prepare_readiness
    sed -i 's/"transition":0/"transition":1/g' "$root/readiness-inventory"
    if ${readinessGate} 2> "$root/readiness-transition.err"; then
      echo 'readiness gate accepted a transitioning member' >&2
      exit 1
    fi

    prepare_readiness
    ${pkgs.jq}/bin/jq '.modules += [.modules[0]]' "$root/readiness-inventory" > "$root/modified"
    mv "$root/modified" "$root/readiness-inventory"
    if ${readinessGate} 2> "$root/readiness-unexpected.err"; then
      echo 'readiness gate accepted an unexpected row' >&2
      exit 1
    fi

    # Both boot gates consume the exact same versioned object, fail closed,
    # and remove stale success markers for every malformed/partial inventory.
    for gate_kind in regression readiness; do
      for mutation in old malformed incomplete schema missing extra type alias variant order; do
        if [ "$gate_kind" = regression ]; then
          prepare_runtime
          candidate="$root/inventory"
          gate=${gate}
          marker="$root/run/livepatch-regression/verified"
        else
          prepare_readiness
          candidate="$root/readiness-inventory"
          gate=${readinessGate}
          marker="$root/run/livepatch-autoload-readiness/verified"
        fi
        case "$mutation" in
          old) printf '%s\n' 'ordinal=1 state=active' > "$candidate" ;;
          malformed) printf '{' > "$candidate" ;;
          *)
            case "$mutation" in
              incomplete) filter='.complete = false' ;;
              schema) filter='.schemaVersion = 2' ;;
              missing) filter='.modules |= .[1:]' ;;
              extra) filter='.modules += [.modules[0]]' ;;
              type) filter='.modules[0].enabled = "1"' ;;
              alias) filter='.modules[0].canonicalModule = "wrong"' ;;
              variant) filter='.modules[0].acceptedVariant = "accepted"' ;;
              order) filter='.modules |= reverse' ;;
            esac
            ${pkgs.jq}/bin/jq "$filter" "$candidate" > "$root/modified"
            mv "$root/modified" "$candidate"
            ;;
        esac
        mkdir -p "$(dirname "$marker")"
        touch "$marker"
        if "$gate" > "$root/$gate_kind-$mutation.out" 2> "$root/$gate_kind-$mutation.err"; then
          echo "$gate_kind gate accepted $mutation inventory" >&2
          exit 1
        fi
        test ! -e "$marker"
      done
    done

    grep -F 'livepatch regression gate refused the boot; forcing guest reboot' ${postBootFile} >/dev/null
    grep -F '${reboot} -f' ${postBootFile} >/dev/null
    grep -F 'while :; do' ${postBootFile} >/dev/null
    grep -F 'livepatch automatic-load readiness refused the boot; forcing guest reboot' \
      ${readinessPostBootFile} >/dev/null
    grep -F 'reboot -f' ${readinessPostBootFile} >/dev/null
    grep -F 'while :; do' ${readinessPostBootFile} >/dev/null

    cp ${postBootFile} "$out/post-boot.sh"
    ${import ./livepatch-eligibility-test.nix { inherit pkgs; }}
    printf '%s\n' 'livepatch regression interface checks passed' > "$out/result.txt"
  ''
