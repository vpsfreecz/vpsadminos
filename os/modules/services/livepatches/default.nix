{
  config,
  lib,
  pkgs,
  specialArgs,
  utils,
  ...
}:
with lib;

let
  # Keep the private fixture out of the module's formal arguments: the module
  # resolver treats every declared argument as required in production.
  livepatchTest = specialArgs.livepatchTest or null;
  cfg = config.services.live-patches;
  zfsBuiltinPkg = if config.boot.zfsBuiltin then config.boot.zfsBuiltinPkg else null;
  patchesDir = ../../../livepatches;
  availablePatches = import (patchesDir + /available-patches.nix) {
    inherit lib;
    version = config.boot.kernelVersion;
  };
  availablePatchesList = availablePatches.patchList;
  availablePatchTargets = availablePatches.patchTargets;
  patchVersion = availablePatches.patchVersion;

  buildEnable = (patchVersion > 0) && cfg.enable;

  kernel = config.boot.kernelPackage;
  kernelPkgs = config.boot.kernelBuild.pkgs;
  bindNativeTools = config.boot.kernelBuild.bindNativeTools or true;
  preserveTargetSymvers = config.boot.kernelBuild.preserveTargetSymvers or false;
  kpatch-build = kernelPkgs.callPackage (import ../../../packages/kpatch-build/default.nix) {
    inherit bindNativeTools preserveTargetSymvers;
  };

  livepatchLib = import ../../../livepatches/lib.nix { inherit lib; };
  registeredCatalog =
    if livepatchTest == null then
      import (patchesDir + /batches) { inherit lib; }
    else
      livepatchTest.catalog;
  configuredCatalog = filter (
    unit:
    unit.batch.kernelVersion == config.boot.kernelVersion
    && unit.batch.kernelVersion == kernel.modDirVersion
  ) registeredCatalog;
  selectedCatalog = configuredCatalog;
  genericKpatchBuild = if livepatchTest == null then kpatch-build else livepatchTest.kpatchBuild;
  genericBuilder =
    if livepatchTest == null then
      {
        kpatchBuild = toString genericKpatchBuild;
        kpatchRevision = kpatch-build.src.rev or "bea635fbbeb11c5f0f5c0d4ffce34c2e9d2e8a6a";
      }
    else
      livepatchTest.builder;
  configuredTarget =
    if selectedCatalog == [ ] then
      null
    else
      livepatchLib.mkConfiguredTarget {
        inherit kernel zfsBuiltinPkg;
        kernelVersion = config.boot.kernelVersion;
        toolchain = kernel.stdenv.cc;
      };
  normalizedGenericCatalog =
    if configuredTarget == null then
      [ ]
    else
      livepatchLib.normalizeCatalog {
        builder = genericBuilder;
        catalog = selectedCatalog;
        target = configuredTarget.kernelTarget;
      };
  qualificationTestTip = config._module.args.livepatchQualificationTestTip or null;
  deploymentCatalog =
    if qualificationTestTip == null then
      normalizedGenericCatalog
    else
      let
        matches = filter (entry: entry.batch.release == qualificationTestTip) normalizedGenericCatalog;
        count = (builtins.head matches).batch.releaseOrdinal;
        prefix = take count normalizedGenericCatalog;
        ordinals = range 1 count;
      in
      assert livepatchTest == null;
      assert (specialArgs.livepatchPrefixTestVM or null) == qualificationTestTip;
      assert config.osctl.test-shell.enable;
      assert config.boot.kernelVersion == "6.12.113";
      assert configuredTarget.kernelTarget.id == "configured-6-12-113-94a59bbed3e8";
      assert builtins.length matches == 1;
      assert builtins.elem qualificationTestTip (map (n: "6.12.113.${toString n}") (range 6 15));
      # Normalize and validate the whole catalog before taking the test prefix.
      assert builtins.deepSeq normalizedGenericCatalog true;
      assert map (entry: entry.batch.release) prefix == map (n: "6.12.113.${toString n}") ordinals;
      assert map (entry: entry.batch.releaseOrdinal) prefix == ordinals;
      prefix;
  livepatchModule =
    if livepatchTest == null then
      kernelPkgs.callPackage ../../../packages/livepatch-module/default.nix { inherit bindNativeTools; }
    else
      livepatchTest.livepatchModule;
  genericDeployments = imap0 (
    index: catalogEntry:
    let
      batch = catalogEntry.batch;
      module = livepatchModule {
        inherit batch;
        kpatchBuild = genericKpatchBuild;
        targetBuild = configuredTarget.targetBuild;
      };
      expectedOrdinal = index + 1;
    in
    assert batch.unameLevel.releaseOrdinal == expectedOrdinal;
    assert batch.unameLevel.protocol == "vpsadminos-additive-uname-v1";
    assert batch.unameLevel.predecessorOrdinal == (if index == 0 then null else index);
    assert
      batch.unameLevel.rollbackRelease == (
        if index == 0 then
          batch.kernelTarget.kernelVersion
        else
          "${batch.kernelTarget.kernelVersion}.${toString index}"
      );
    assert batch.mode == "additive";
    assert batch.lineage.depth == index;
    assert (batch.lineage.predecessorBatch == null) == (index == 0);
    assert module.batch == batch;
    assert module.manifest == batch.manifest;
    assert module.kernelTarget == configuredTarget.kernelTarget;
    assert module.targetIdentity == configuredTarget.targetBuild.identity;
    assert module.batch.kernelTarget == configuredTarget.kernelTarget;
    assert module.batch.kernelTarget.identity == configuredTarget.targetBuild.identity;
    {
      inherit batch catalogEntry module;
      compatibility = map (
        compatibility:
        let
          retainedModule =
            if livepatchTest != null && livepatchTest ? retainedModule then
              livepatchTest.retainedModule
            else
              pkgs.callPackage ../../../packages/livepatch-module/retained.nix { };
        in
        {
          inherit compatibility;
          module = retainedModule { artifact = compatibility.artifact; };
          expectedManifest = pkgs.writeText "${compatibility.artifact.moduleName}-runtime-manifest.json" (
            builtins.toJSON compatibility.manifest
          );
        }
      ) catalogEntry.compatibility;
      expectedManifest = pkgs.writeText "${batch.moduleName}-runtime-manifest.json" (
        builtins.toJSON batch.manifest
      );
    }
  ) deploymentCatalog;
  genericBatches = map (deployment: deployment.batch) genericDeployments;
  genericModulePackages =
    map (deployment: deployment.module) genericDeployments
    ++ concatMap (
      deployment: map (variant: variant.module) deployment.compatibility
    ) genericDeployments;
  genericBuildEnable = genericDeployments != [ ] && cfg.enable;

  patchName = "${toString patchVersion}";
  patchModuleName = "livepatch_${toString patchVersion}";
  installModDir = "lib/modules/${kernel.modDirVersion}/extra";
  installModPath = "${installModDir}/${patchModuleName}.ko";

  # The running boot kernel exposes this section, including its build ID.
  # Uname alone does not identify a same-version kernel rebuild.
  kernelNotes =
    pkgs.runCommand "livepatch-kernel-notes-${kernel.modDirVersion}"
      {
        nativeBuildInputs = [ pkgs.buildPackages.binutils ];
      }
      ''
        objcopy -O binary --only-section=.notes ${kernel.dev}/vmlinux "$out"
        test -s "$out"
      '';

  genericRuntime =
    if livepatchTest != null then
      livepatchTest.runtime
    else
      {
        appliedDir = "/run/vpsadminos/livepatches";
        date = "${pkgs.coreutils}/bin/date";
        disable = pkgs.writeShellScript "livepatch-disable" ''
          printf '0\n' > "$1"
        '';
        insmod = "${pkgs.kmod}/bin/insmod";
        livepatchRoot = "/sys/kernel/livepatch";
        lockFile = "/run/lock/vpsadminos-livepatch";
        modulesRoot = "/lib/modules";
        bootedModulesTree = "/run/booted-system/kernel-modules";
        storeRoot = "/nix/store";
        pollAttempts = 60;
        pollInterval = "1";
        rmmod = "${pkgs.kmod}/bin/rmmod";
        sysModuleRoot = "/sys/module";
        uname = "${pkgs.coreutils}/bin/uname";
      };
  genericKernelImage =
    if livepatchTest == null then "${kernel}/bzImage" else livepatchTest.kernelImage;
  genericKernelNotes = if livepatchTest == null then kernelNotes else livepatchTest.kernelNotes;

  buildLivePatch =
    {
      availablePatchesList,
      availablePatchSources,
      availablePatchTargets,
      stdenv,
    }:
    stdenv.mkDerivation rec {
      name = "${patchModuleName}-${kernel.modDirVersion}";
      version = toString patchVersion;
      dontUnpack = true;

      hardeningDisable = [
        "bindnow"
        "format"
        "fortify"
        "stackprotector"
        "pic"
      ];
      # ELF tools do not recognize SHF_RELA_LIVEPATCH relocation sections.
      # Stripping can therefore renumber .symtab without updating the symbol
      # indices stored in those sections, corrupting the module at load time.
      dontStrip = true;
      depsBuildBuild = [ kernelPkgs.buildPackages.stdenv.cc ];

      buildPhase = ''
        # Retain kpatch's object-pair temp tree and build.log until installPhase
        # copies the existing evidence set.  DEBUG=0 deletes both on success.
        export DEBUG=1

        export CC=${kernelPkgs.stdenv.cc}/bin/${kernelPkgs.stdenv.cc.targetPrefix}cc
        export HOSTCC=${kernelPkgs.buildPackages.stdenv.cc}/bin/${kernelPkgs.buildPackages.stdenv.cc.targetPrefix}cc
        export LD=${kernelPkgs.stdenv.cc.bintools}/bin/${kernelPkgs.stdenv.cc.bintools.targetPrefix}ld

        # prepare kpatch-build and its environment
        export CCACHE_UMASK=007
        export CCACHE_DIR=/nix/var/cache/ccache
        export CACHEDIR=$(pwd)/tmp/cache
        # kpatch-build internally sets TEMPDIR="$CACHEDIR/tmp"; use the
        # same path when retaining objects in the existing installPhase.
        export TEMPDIR=$CACHEDIR/tmp
        echo copying kpatch-build locally
        cp -r ${kpatch-build} kpatch-build
        kpb=$(pwd)/kpatch-build
        mkdir -p $TEMPDIR
        mkdir -p $CACHEDIR

        # unpack kernel and detect unpacked folder into $sourceRoot
        local dirsBefore=""
        for i in *; do
            if [ -d "$i" ]; then
                dirsBefore="$dirsBefore $i "
            fi
        done
        echo unpacking ${kernel.src}
        tar xf ${kernel.src}
        sourceRoot=
        for i in *; do
            if [ -d "$i" ]; then
                case $dirsBefore in
                    *\ $i\ *)
                        ;;
                    *)
                        if [ -n "$sourceRoot" ]; then
                            echo "unpacker produced multiple directories"
                            exit 1
                        fi
                        sourceRoot="$i"
                        ;;
                esac
            fi
        done

        # prepare kernel source at src/
        # with ./vmlinux (from kernel.dev) and .config
        mv $sourceRoot src
        export KERNEL_SRCDIR=$(pwd)/src
        # Store-backed source archives may preserve read-only permissions.
        chmod -R u+w src
        cp -r ${kernel.dev}/. ./src/
        chmod -R u+w src
        ln -snf ${kernel.configfile.outPath} ./src/.config

        echo patchShebangs src/scripts
        patchShebangs src/scripts > /dev/null

        # kpatch-build needs the whole env to be writeable, even the stuff
        # we just unpacked and copied
        chmod u+w . -R
      ''
      + optionalString (zfsBuiltinPkg != null) ''
        echo "Copying ZFS builtin package..."
        cp -r ${zfsBuiltinPkg} ./zfsBuiltin
        chmod -R u+w ./zfsBuiltin
        pushd ./zfsBuiltin
        ./copy-builtin ../src
        popd
      ''
      + ''
                cat > src/include/linux/vpsadminos-livepatch-build.h <<LIVEPATCH_HEADER_END
        #ifndef VPSADMINOS_LIVEPATCH_BUILD_H
        #define VPSADMINOS_LIVEPATCH_BUILD_H
        #define LIVEPATCH_ORIG_KERNEL_VERSION        "${kernel.modDirVersion}"
        #define LIVEPATCH_NAME                       "${patchName}"
        #endif
        LIVEPATCH_HEADER_END

                # command preview:
                echo kpatch-build -n ${patchModuleName} ''
      + concatMapStrings (target: "-t ${escapeShellArg target} ") availablePatchTargets
      + concatMapStringsSep " " (name: "${name}.patch") availablePatchesList
      + ''
        ; # we dont get a newline between this and the next line; wtf
                # actual command
                #export ARCH_KCFLAGS="-gz=none"
                if ! $kpb/kpatch-build/kpatch-build -v ${kernel.dev}/vmlinux -s src -n ${patchModuleName} ''
      + concatMapStrings (target: "-t ${escapeShellArg target} ") availablePatchTargets
      + concatMapStringsSep " " (path: escapeShellArg "${path}") availablePatchSources
      + ''
        ; then
          cat $CACHEDIR/build.log || echo log not found at $CACHEDIR/build.log
          exit 1
        fi
      '';

      nativeBuildInputs = kernel.nativeBuildInputs;

      installPhase = ''
        mkdir -p $out/${installModDir};
        cp ${patchModuleName}.ko $out/${installModPath} || (ls -lah && exit 1)

        # The Nix sandbox is removed after a successful build; retain the
        # decisive kpatch object-level evidence in the output.
        mkdir -p $out/livepatch-evidence/diff-objects
        cp $CACHEDIR/build.log $out/livepatch-evidence/build.log 2>/dev/null || echo 'build.log not found' > $out/livepatch-evidence/build.log
        ( cd $CACHEDIR && find . -maxdepth 4 -print | sort ) > $out/livepatch-evidence/cachedir-tree.txt 2>&1 || true
        ( cd $TEMPDIR && find . -maxdepth 4 -print | sort ) > $out/livepatch-evidence/tempdir-tree.txt 2>&1 || true
        ( cd $TEMPDIR && find . -maxdepth 6 \( -name '*.log' -o -name '*.txt' -o -name 'diff-object*' \) -print | sort | head -400 ) > $out/livepatch-evidence/diff-object-files.txt 2>&1 || true
        ( cd $TEMPDIR && find . -maxdepth 6 \( -name '*.log' -o -name '*.txt' -o -name 'diff-object*' \) -print | sort | head -200 | while read -r f; do cp --parents "$f" $out/livepatch-evidence/diff-objects/ 2>/dev/null; done ) || true
      '';
    };

  patches = kernelPkgs.callPackage buildLivePatch {
    inherit availablePatchesList availablePatchTargets;
    availablePatchSources = availablePatches.patchSources;
  };

  moduleLoadGen =
    { moduleName, installModPath }:
    let
      modDetectDir = "/sys/kernel/livepatch/${moduleName}";
    in
    ''
      if [ ! -d ${modDetectDir} ]; then
        echo live-patches: loading and applying ${moduleName}...
        if ! insmod ${installModPath}; then
          echo live-patches: loading and applying ${moduleName} FAILED >&2
          exit 1
        fi
      fi
      if [ -f ${modDetectDir}/enabled ] && [ "$(cat ${modDetectDir}/enabled 2>/dev/null)" = "1" ]; then
        mkdir -p /run/vpsadminos/livepatches
        if [ ! -e /run/vpsadminos/livepatches/${moduleName}.applied-at ]; then
          date --utc +%Y-%m-%dT%H:%M:%SZ \
            > /run/vpsadminos/livepatches/${moduleName}.applied-at
        fi
      else
        echo live-patches: ${moduleName} is not enabled >&2
        exit 1
      fi
    '';

  moduleUnloadGen =
    { moduleName }:
    let
      modDetectDir = "/sys/kernel/livepatch/${moduleName}";
    in
    ''
      if [ -d ${modDetectDir} ] && [ -f ${modDetectDir}/enabled ]; then
        echo -en live-patches: disabling ${moduleName}..
        enabled_state=$(cat ${modDetectDir}/enabled 2>/dev/null) || {
          echo -e "\nlive-patches: reading ${moduleName} state FAILED" >&2
          exit 1
        }
        case "$enabled_state" in
          1)
            if ! echo 0 > ${modDetectDir}/enabled 2>/dev/null; then
              echo -e "\nlive-patches: disabling ${moduleName} FAILED" >&2
              exit 1
            fi
            ;;
          0) ;; # Already disabled: a repeated write is rejected by livepatch.
          *)
            echo -e "\nlive-patches: invalid ${moduleName} state" >&2
            exit 1
            ;;
        esac
        retries=91
        while [ -d ${modDetectDir} ] && [ $retries -gt 0 ]; do
          if [ "$(( $retries % 5 ))" -eq 0 ]; then
            echo -en " $retries "
          fi
          transition=$(cat ${modDetectDir}/transition 2>/dev/null)
          if [ "$transition" -eq 1 ] 2>/dev/null; then
            echo -en .
          else
            echo -en ?
          fi
          retries=$(( $retries - 1 ))
          sleep 1
        done
        echo
      fi
      retries=13
      if [ -d /sys/module/${moduleName} ]; then
        echo -en live-patches: unloading ${moduleName}..
        while [ -d /sys/module/${moduleName} ] && [ $retries -gt 0 ]; do
          if [ "$(( $retries % 3 ))" -eq 0 ]; then
            echo -en " $retries "
          fi
          echo -en .
          retries=$(( $retries - 1 ))
          if ! rmmod ${moduleName} 2>/dev/null; then
            sleep 0.2
          fi
        done
        echo
      fi
      if [ -d /sys/module/${moduleName} ] || [ -d ${modDetectDir} ]; then
        echo live-patches: unloading ${moduleName} FAILED >&2
        exit 1
      fi
      rm -f /run/vpsadminos/livepatches/${moduleName}.applied-at
    '';

  moduleListGen =
    { moduleName }:
    let
      modDetectDir = "/sys/kernel/livepatch/${moduleName}";
    in
    ''
      s="["
      if [ -d /sys/module/${moduleName} ]; then
        s="$s loaded";
        if [ -f ${modDetectDir}/enabled ] && \
           [ "$(cat ${modDetectDir}/enabled 2>/dev/null)" == "1" ]; then
          s="$s enabled"
        fi
        if [ "$(cat ${modDetectDir}/transition 2>/dev/null)" == "1" ]; then
          s="$s transition"
        fi
      else
        s="$s unloaded"
      fi
      printf "%-27s%s\n" "$s" " ] ${moduleName}"
    '';

  moduleStatusGen =
    { moduleName }:
    moduleListGen { inherit moduleName; }
    + foldl (x: y: "${x}\n${y}") "\n" (
      map (
        patch:
        let
          pVer = availablePatches.getPatchVersion patch;
        in
        "printf '%29s %s\n' 'contains:' '${patch.name}"
        + optionalString (pVer > 1) "(v${toString pVer})"
        + "'"
      ) availablePatches.filteredPatches
    );

  moduleLoadContent = ''
    livepatch=$(cat /etc/livepatch-store-path)
    mkdir -p /lib/modules
    ln -snf /run/current-system/kernel-modules/lib/modules/${kernel.modDirVersion} /lib/modules/${kernel.modDirVersion}.${patchName}
  ''
  + moduleLoadGen {
    installModPath = "$livepatch/${installModPath}";
    moduleName = patchModuleName;
  }
  + "";

  moduleUnloadContent = ''
    livepatch=$(cat /etc/livepatch-store-path)
    # Patches built with build-kpatch
  ''
  + moduleUnloadGen { moduleName = patchModuleName; }
  + "\n";

  moduleListContent = ''
    livepatch=$(cat /etc/livepatch-store-path)
  ''
  + moduleListGen { moduleName = patchModuleName; }
  + "\n";

  moduleStatusContent = ''
    livepatch=$(cat /etc/livepatch-store-path)
  ''
  + moduleStatusGen { moduleName = patchModuleName; }
  + "\n";

  # Internal immutable manager interface; distinct from exporter metadata.
  genericManagerConfig = pkgs.writeText "livepatch-manager.json" (
    builtins.toJSON {
      schemaVersion = 1;
      nativeModDir = kernel.modDirVersion;
      runtime =
        (builtins.removeAttrs genericRuntime [
          "date"
          "disable"
          "insmod"
          "rmmod"
          "uname"
          "enable"
        ])
        // {
          procRoot = genericRuntime.procRoot or "/proc";
          receiptUid = if livepatchTest == null then 0 else -1;
        };
      commands = {
        cat = [ "${pkgs.coreutils}/bin/cat" ];
        hash = [ "${pkgs.coreutils}/bin/sha256sum" ];
        enable = [
          (toString (
            genericRuntime.enable or (pkgs.writeShellScript "livepatch-enable" ''
              printf '1\n' > "$1"
            '')
          ))
        ];
      }
      // builtins.listToAttrs (
        map
          (name: {
            inherit name;
            value = [ (toString genericRuntime.${name}) ];
          })
          [
            "date"
            "uname"
            "insmod"
            "rmmod"
            "disable"
          ]
      );
      batches = map (deployment: {
        ordinal = deployment.batch.releaseOrdinal;
        release = deployment.batch.release;
        published = deployment.batch.unameLevel.publishedRelease;
        rollback = deployment.batch.unameLevel.rollbackRelease;
        functions = map (function: {
          inherit (function) object symbol sympos;
        }) deployment.batch.build.expected.functions;
        variants = [
          {
            name = deployment.batch.moduleName;
            file = "${deployment.module}/${deployment.batch.installPath}";
            evidence = "${deployment.module}/share/vpsadminos-livepatch";
            manifest = toString deployment.expectedManifest;
            moduleSha =
              if deployment.compatibility == [ ] then
                ""
              else
                (builtins.head deployment.compatibility).compatibility.canonical.moduleSha256;
            inspectionSha = "";
            closureSha = "";
            buildId = "";
          }
        ]
        ++ map (variant: {
          name = variant.compatibility.artifact.moduleName;
          file = "${variant.module}/${variant.compatibility.artifact.installPath}";
          evidence = "${variant.module}/share/vpsadminos-livepatch";
          manifest = toString variant.expectedManifest;
          moduleSha = variant.compatibility.artifact.moduleSha256;
          inspectionSha = variant.compatibility.artifact.inspectionSha256;
          closureSha = variant.compatibility.artifact.closureSha256;
          buildId = "${variant.module}/share/vpsadminos-livepatch/build-id.note";
        }) deployment.compatibility;
      }) genericDeployments;
    }
  );

  genericLivePatchesContent = optionalString genericBuildEnable ''
    #!${pkgs.runtimeShell}
    exec ${pkgs.python3}/bin/python3 -I ${./live_patches.py} ${genericManagerConfig} "$@"
  '';

  genericManagerCommand = pkgs.writeScriptBin "live-patches" genericLivePatchesContent;
  live-patches-util =
    if genericBuildEnable then
      pkgs.runCommand "live-patches" { } ''
        mkdir -p $out/bin $out/share/man/man8
        ln -s ${genericManagerCommand}/bin/live-patches $out/bin/live-patches
        ${pkgs.asciidoctor}/bin/asciidoctor -b manpage -D $out/share/man/man8 ${./live-patches.8.adoc}
      ''
    else
      scalarLivePatchesUtil;

  scalarLivePatchesUtil = pkgs.writeScriptBin "live-patches" (
    optionalString (!genericBuildEnable && !buildEnable) ''
      echo Live Patching not enabled in machine config or no patches available
      exit 0
    ''
    + optionalString (!genericBuildEnable && buildEnable) ''
      case "$1" in
      load)
        ${moduleLoadContent}
        ;;
      unload)
        ${moduleUnloadContent}
        ;;
      list)
        ${moduleListContent}
        ;;
      status)
        ${moduleStatusContent}
        ;;
      *)
        echo "usage: $0 load|unload|list|status"
        ;;
      esac
    ''
  );
  activationManager =
    if livepatchTest != null && livepatchTest ? manager then
      livepatchTest.manager
    else
      "${live-patches-util}/bin/live-patches";
  automaticLoad = phase: ''
    if ! ${escapeShellArg activationManager} load${optionalString cfg.autoApproveTaskPause " --yes"}; then
      echo "live-patches: automatic ${phase} activation failed; inspect live-patches status" >&2
    fi
  '';
in
{
  options = {
    services.live-patches.enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Add the live-patches utility and all configured livepatch modules to
        the system.
      '';
    };

    services.live-patches.autoApproveTaskPause = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Approve pausing and resuming refreshed persistent blocker processes for
        this automatic load invocation. Assistance continues until convergence
        or interruption and can include processes that arrive later. Each pause
        is bounded, but pauses can affect container workloads, deadlines and
        application signal handlers.
      '';
    };

    services.live-patches.loadOnBoot = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Attempt once to load all configured livepatch batches in order, after
        the booted system generation has been recorded. A failed attempt is
        logged and does not prevent the host from booting.
      '';
    };

    services.live-patches.loadOnSwitch = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Attempt once to load all configured livepatch batches in order when a
        running host activates this generation with switch-to-configuration
        test or switch. Disabling this option never unloads active modules.
      '';
    };
  };
  config = mkMerge [
    {
      environment.etc."livepatch-store-path".text =
        if buildEnable then
          toString patches
        else if genericBuildEnable then
          concatStringsSep "\n" (map toString genericModulePackages)
        else
          "";
      environment.systemPackages = [ live-patches-util ];
      runit.services.live-patches = {
        run = "sleep inf";
        finish = "";
        log.enable = true;
        log.sendTo = "127.0.0.1";
        runlevels = [ "default" ];
        onChange = "ignore";
      };
    }

    (mkIf (cfg.enable && cfg.loadOnBoot) {
      boot.postBootCommands = automaticLoad "boot";
    })

    (mkIf (cfg.enable && cfg.loadOnSwitch) {
      system.activationScripts.livePatches = stringAfter [ "etc" ] ''
        if test -e /run/booted-system; then
          ${automaticLoad "live-switch"}
        fi
      '';
    })

    (mkIf buildEnable {
      system.build.livePatches = patches;
      environment.etc."vpsadminos/livepatch-monitor.json".text = builtins.toJSON {
        kernelVersion = config.boot.kernelVersion;
        module = patchModuleName;
        inherit patchVersion;
        kernelNotes = toString kernelNotes;
        kernelImage = "${kernel}/bzImage";
        patches = map (patch: {
          inherit (patch) name;
          version = availablePatches.getPatchVersion patch;
        }) availablePatches.filteredPatches;
      };
    })

    (mkIf genericBuildEnable {
      system.build.livePatchManager = live-patches-util;
      system.build.livePatchManagerConfig = genericManagerConfig;
      system.build.livePatchModules = listToAttrs (
        map (deployment: {
          name = deployment.batch.release;
          value = deployment.module;
        }) genericDeployments
      );
      environment.etc."vpsadminos/livepatch-monitor.json".text = builtins.toJSON (
        let
          hasCompatibility = any (deployment: deployment.compatibility != [ ]) genericDeployments;
          acceptedBoots = lib.unique (
            lib.concatMap (
              deployment:
              lib.concatMap (
                variant:
                map (boot: {
                  inherit (boot) kernelImage kernelImageSha256 kernelNotesSha256;
                  requiredModule = variant.compatibility.artifact.moduleName;
                }) variant.compatibility.acceptedBoots
              ) deployment.compatibility
            ) genericDeployments
          );
          root = builtins.head genericDeployments;
          rootVariants = map (variant: variant.compatibility.artifact.moduleName) root.compatibility;
        in
        assert lib.assertMsg (builtins.all (
          boot: boot.requiredModule != root.batch.moduleName && builtins.elem boot.requiredModule rootVariants
        ) acceptedBoots) "livepatch monitor accepted boot requires an exact noncanonical root variant";
        assert lib.assertMsg (
          builtins.length (lib.unique (map (boot: boot.kernelImage) acceptedBoots))
          == builtins.length acceptedBoots
        ) "livepatch monitor has conflicting accepted boot authority";
        {
          schemaVersion = if hasCompatibility then 3 else 2;
          kernelVersion = config.boot.kernelVersion;
          modules = map (
            deployment:
            {
              module = deployment.batch.moduleName;
              patchVersion = deployment.batch.unameLevel.releaseOrdinal;
              kernelNotes = toString genericKernelNotes;
              kernelImage = genericKernelImage;
              patches = map (fix: {
                name = fix.id;
                version = deployment.batch.payloadRevision;
              }) deployment.batch.fixes;
            }
            // optionalAttrs (deployment.compatibility != [ ]) {
              acceptedVariants = [
                {
                  module = deployment.batch.moduleName;
                  buildIdHex = (builtins.head deployment.compatibility).compatibility.canonical.buildIdHex;
                }
              ]
              ++ map (variant: {
                module = variant.compatibility.artifact.moduleName;
                buildIdHex = variant.compatibility.artifact.buildIdHex;
              }) deployment.compatibility;
            }
          ) genericDeployments;
        }
        // optionalAttrs hasCompatibility {
          kernelNotes = toString genericKernelNotes;
          kernelImage = genericKernelImage;
          appliedMarkerDirectory = genericRuntime.appliedDir;
        }
        // optionalAttrs (acceptedBoots != [ ]) { inherit acceptedBoots; }
      );
    })
  ];
}
