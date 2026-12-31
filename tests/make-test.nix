testFn:
args@{
  configuration ?
    let
      cfg = builtins.getEnv "VPSADMINOS_CONFIG";
    in
    if cfg == "" then null else import cfg,
  pkgs ? <nixpkgs>,
  # extra modules to include
  modules ? [ ],
  # extra arguments to be passed to modules
  extraArgs ? { },
  # arguments passed to the test function
  testArgs ? null,
  testArgsInJson ? null,
  testConfig ? { },
  testFramework ? null,
  # target system
  system ? builtins.currentSystem,
  ...
}:
let
  osInputNames = {
    netlinkrb = null;
    ruby-lxc = null;
  };
  effectiveTestFramework =
    if testFramework != null then
      testFramework
    else if extraArgs ? vpsadminos && extraArgs.vpsadminos ? lib.testFramework then
      extraArgs.vpsadminos.lib.testFramework
    else
      null;
  osInputArgs =
    if effectiveTestFramework != null && effectiveTestFramework ? sourceInputs then
      builtins.intersectAttrs osInputNames effectiveTestFramework.sourceInputs
    else
      { };
  nixpkgs = import pkgs {
    inherit system;
    config = { };
    overlays = [
      (import ../os/overlays/packages.nix)
      (_final: _prev: {
        vpsadminosTestFrameworkInputs = osInputArgs;
      })
    ];
  };

  lib = nixpkgs.lib;
  nixosSystemFn = import (nixpkgs.path + "/nixos/lib/eval-config.nix");
  qemuPackage = nixpkgs.pkgs.qemu_kvm.override {
    hostCpuOnly = true;
    nixosTestRunner = true;
  };
  virtiofsdPackage = nixpkgs.pkgs.virtiofsd;
  defaultNetworks = [ { type = "user"; } ];

  effectiveTestArgs =
    if !(isNull testArgs) then
      testArgs
    else if !(isNull testArgsInJson) then
      builtins.fromJSON testArgsInJson
    else
      { };

  forwardedArgs = builtins.removeAttrs args [
    "configuration"
    "pkgs"
    "modules"
    "extraArgs"
    "testArgs"
    "testArgsInJson"
    "system"
    "testConfig"
    "testFramework"
  ];

  testAttrs = testFn ({ pkgs = nixpkgs; } // forwardedArgs // effectiveTestArgs);
  schedulingCost =
    let
      cost = testAttrs.schedulingCost or 10;
    in
    if builtins.isInt cost && cost > 0 then
      cost
    else
      throw "Test '${testAttrs.name}' schedulingCost must be a positive integer";
  livepatchRegressionEnabled = testConfig.livepatchRegression.enable or false;
  livepatchRegressionFixture = (testAttrs.labels or { }).livepatchRegressionFixture or null;
  livepatchAutoloadReadinessEnabled = testConfig.livepatchAutoloadReadiness.enable or false;
  prefixRequest = builtins.getEnv "VPSADMINOS_LIVEPATCH_QUALIFICATION_PREFIX";
  prefixRequested = prefixRequest != "" && livepatchRegressionFixture == null;
  genericPrefix =
    builtins.getEnv "VPSADMINOS_ENABLE_GENERIC_LIVEPATCH_QUALIFICATION" == "1"
    && builtins.getEnv "VPSADMINOS_ONLY_GENERIC_LIVEPATCH_QUALIFICATION" == "1";
  prefixRowId = builtins.getEnv "VPSADMINOS_LIVEPATCH_ROW_ID";
  prefixSetId = builtins.getEnv "VPSADMINOS_LIVEPATCH_SET_ID";
  prefixInvocation =
    assert builtins.elem prefixRequest (map (n: "6.12.113.${toString n}") (lib.range 6 15));
    assert !(extraArgs ? livepatchPrefixTestVM);
    assert !(extraArgs ? livepatchQualificationTestTip);
    assert !(extraArgs ? livepatchTest) && !(extraArgs ? livepatchRegressionTest);
    if genericPrefix then
      assert !livepatchRegressionEnabled && prefixSetId == "" && prefixRowId != "";
      assert ((testAttrs.labels or { }).livepatch-set or null) == prefixRequest;
      assert builtins.elem testAttrs.name [
        "kernel-livepatch-set-${prefixRowId}"
        "kernel-livepatch-fix-${prefixRowId}"
      ];
      true
    else
      assert builtins.getEnv "VPSADMINOS_ENABLE_GENERIC_LIVEPATCH_QUALIFICATION" == "";
      assert builtins.getEnv "VPSADMINOS_ONLY_GENERIC_LIVEPATCH_QUALIFICATION" == "";
      assert livepatchRegressionEnabled && prefixRowId == "" && prefixSetId != "";
      assert
        builtins.getEnv "VPSADMINOS_CONFIG" == toString ./configs/vpsadminos/livepatch-regression.nix;
      assert configuration != null;
      true;
  effectiveConfiguration =
    if livepatchRegressionEnabled && livepatchRegressionFixture != null then
      null
    else if prefixRequested && !genericPrefix then
      # The supplied function is opaque. Use the actual overlay once in its
      # existing configuration slot, never compose it with an arbitrary caller.
      import ./configs/vpsadminos/livepatch-regression.nix
    else
      configuration;

  testScriptJobs = testAttrs.testScriptJobs or 1;
  machineShellNames = machine: machine.shells or [ ];
  machineTestShells = machine: testScriptJobs + builtins.length (machineShellNames machine);
  machineTestShellTransport =
    machine:
    machine.testShellTransport
      or (if machineBootMode machine == "firmware" then "virtconsole" else "virtserialport");

  vpsadminosSystem =
    name: cfg:
    let
      testShells = machineTestShells cfg;
      exactNixpkgsRevision =
        if
          effectiveTestFramework != null
          && effectiveTestFramework ? nixpkgsPath
          && effectiveTestFramework ? nixpkgsRevision
          && toString nixpkgs.path == toString effectiveTestFramework.nixpkgsPath
        then
          effectiveTestFramework.nixpkgsRevision
        else
          null;
    in
    import ../os (
      {
        inherit
          pkgs
          system
          ;
        configuration = effectiveConfiguration;
        extraArgs =
          extraArgs
          // lib.optionalAttrs (prefixRequested && (!genericPrefix || name == "machine")) {
            livepatchPrefixTestVM = prefixRequest;
          };
        modules =
          modules
          ++ (cfg.modules or [ ])
          ++ [ ./configs/vpsadminos/base.nix ]
          ++ [ { system.vpsadminos.nixpkgsRevision = exactNixpkgsRevision; } ]
          ++ lib.optional (
            effectiveTestFramework != null && effectiveTestFramework ? sourceVersionModule
          ) effectiveTestFramework.sourceVersionModule
          ++ lib.optional (
            livepatchAutoloadReadinessEnabled && livepatchRegressionFixture == null
          ) ./configs/vpsadminos/livepatch-autoload-readiness.nix
          ++ [ cfg.config or { } ]
          ++ [
            {
              osctl.test-shell = {
                shells = testShells;
                transport = machineTestShellTransport cfg;
              };
            }
          ];
      }
      // osInputArgs
    );

  nixosSystem =
    name: machine:
    let
      testShells = machineTestShells machine;
    in
    nixosSystemFn {
      inherit system;
      specialArgs = extraArgs;
      modules =
        modules
        ++ [ (nixpkgs.path + "/nixos/modules/virtualisation/qemu-vm.nix") ]
        ++ [ ./configs/nixos/test-vm.nix ]
        ++ (machine.modules or [ ])
        ++ [ ./configs/nixos/base.nix ]
        ++ [ machine.config or { } ]
        ++ [
          {
            osvm.testShells = testShells;
            osvm.testShellTransport = machineTestShellTransport machine;
          }
        ];
    };

  machineAttrs =
    if lib.hasAttr "machine" testAttrs then
      { machine = testAttrs.machine; }
    else if lib.hasAttr "machines" testAttrs then
      testAttrs.machines
    else
      { machine = { }; };

  machineBootMode =
    machine:
    if machine ? bootMode then
      machine.bootMode
    else if builtins.hasAttr "config" machine && machine.config == null then
      "firmware"
    else
      "direct";

  bareMachineTestConfig =
    machine:
    let
      spin = machine.spin or "vpsadminos";
      cpuCfg =
        machine.cpu or {
          cores = machine.cores or 2;
          threads = machine.threads or 1;
          sockets = machine.sockets or 1;
        };
      cpus = if machine ? cpus then machine.cpus else cpuCfg.cores * cpuCfg.threads * cpuCfg.sockets;
    in
    {
      _livepatchRegression = {
        directVpsadminos = false;
        vpsadminos = spin == "vpsadminos";
        sentinel = false;
      };
      inherit spin;
      qemu = toString qemuPackage;
      virtiofsd = toString virtiofsdPackage;
      memory = machine.memory or 2048;
      cpus = cpus;
      cpu = cpuCfg;
      disks = machine.disks or [ ];
      networks = machine.networks or defaultNetworks;
      sharedFileSystems = machine.sharedFileSystems or { };
      tags = machine.tags or [ ];
      labels = machine.labels or { };
      bootMode = "firmware";
      bootOrder = machine.bootOrder or "n";
      testShells = machineTestShells machine;
      testShellTransport = machineTestShellTransport machine;
      shells = machineShellNames machine;
      kernelParams = machine.kernelParams or [ ];
      extraQemuOptions = machine.extraQemuOptions or [ ];
    }
    // lib.optionalAttrs (machine ? iso) {
      iso = machine.iso;
    };

  machineTestConfig =
    name: machine:
    let
      spin = machine.spin or "vpsadminos";
      bootMode = machineBootMode machine;
    in
    if bootMode == "firmware" then
      bareMachineTestConfig machine
    else if spin == "nixos" then
      nixosMachineTestConfig name machine (nixosSystem name machine)
    else if spin == "vpsadminos" then
      vpsadminosMachineTestConfig machine (vpsadminosSystem name machine)
    else
      builtins.throw "Unsupported machine spin '${spin}', expected 'nixos' or 'vpsadminos'";

  vpsadminosMachineTestConfig =
    machine: vpsadminos:
    let
      qemuCfg = vpsadminos.config.boot.qemu;
    in
    {
      _kernelVersion = vpsadminos.config.boot.kernelVersion;
      _livepatchRegression = {
        directVpsadminos = true;
        vpsadminos = true;
        sentinel = (import ./lib/livepatch-regression-sentinel.nix) {
          enabled = livepatchRegressionEnabled;
          inherit vpsadminos;
        };
      };
      spin = "vpsadminos";
      qemu = toString qemuPackage;
      virtiofsd = toString virtiofsdPackage;
      memory = qemuCfg.memory;
      cpus = qemuCfg.cpus;
      cpu = qemuCfg.cpu;
      disks = machine.disks or [ ];
      testShells = machineTestShells machine;
      testShellTransport = machineTestShellTransport machine;
      shells = machineShellNames machine;
      networks = machine.networks or defaultNetworks;
      sharedFileSystems = machine.sharedFileSystems or { };
      tags = machine.tags or [ ];
      labels = machine.labels or { };
      squashfs = vpsadminos.config.system.build.squashfs;
      kernel = "${vpsadminos.config.system.build.kernel}/bzImage";
      initrd = "${vpsadminos.config.system.build.initialRamdisk}/initrd";
      toplevel = vpsadminos.config.system.build.toplevel;
      kernelParams =
        vpsadminos.config.boot.kernelParams
        ++ [
          "quiet"
          "panic=-1"
        ]
        ++ (machine.kernelParams or [ ]);
      extraQemuOptions = machine.extraQemuOptions or qemuCfg.extraQemuOptions or [ ];
    }
    // lib.optionalAttrs (machine ? iso) {
      iso = machine.iso;
    };

  nixosMachineTestConfig =
    name: machine: nixos:
    let
      fsType = machine.fsType or "ext4";
      diskLabel = machine.diskLabel or "nixos";
      cpuCfg =
        machine.cpu or {
          cores = machine.cores or nixos.config.virtualisation.cores;
          threads = machine.threads or 1;
          sockets = machine.sockets or 1;
        };
      cpus = if machine ? cpus then machine.cpus else cpuCfg.cores * cpuCfg.threads * cpuCfg.sockets;
      diskImageBase = "nixos-test";
      diskImage = import "${nixpkgs.path}/nixos/lib/make-disk-image.nix" {
        pkgs = nixpkgs;
        lib = nixpkgs.lib;
        config = nixos.config;
        format = "raw";
        partitionTableType = "none";
        installBootLoader = false;
        baseName = diskImageBase;
        name = "nixos-test-disk-image";
        label = diskLabel;
        fsType = fsType;
        diskSize = machine.diskSize or "auto";
        additionalSpace = machine.additionalSpace or "512M";
        memSize = nixos.config.virtualisation.memorySize;
        copyChannel = false;
      };
      diskImagePath = "${diskImage}/${diskImageBase}.img";
    in
    {
      _livepatchRegression = {
        directVpsadminos = false;
        vpsadminos = false;
        sentinel = false;
      };
      spin = "nixos";
      qemu = toString qemuPackage;
      virtiofsd = toString virtiofsdPackage;
      memory = machine.memory or nixos.config.virtualisation.memorySize;
      cpus = cpus;
      cpu = cpuCfg;
      rootDisk = {
        device = "{machine}-root.img";
        type = "file";
        create = true;
        preserve = true;
        image = diskImagePath;
      }
      // (machine.rootDisk or { });
      disks = machine.disks or [ ];
      testShells = machineTestShells machine;
      testShellTransport = machineTestShellTransport machine;
      shells = machineShellNames machine;
      networks = machine.networks or defaultNetworks;
      sharedFileSystems = machine.sharedFileSystems or { };
      tags = machine.tags or [ ];
      labels = machine.labels or { };
      kernel = "${nixos.config.system.build.kernel}/bzImage";
      initrd = "${nixos.config.system.build.initialRamdisk}/initrd";
      toplevel = nixos.config.system.build.toplevel;
      kernelParams = nixos.config.boot.kernelParams ++ [ "panic=-1" ] ++ (machine.kernelParams or [ ]);
      extraQemuOptions = machine.extraQemuOptions or [ ];
    }
    // lib.optionalAttrs (machine ? iso) {
      iso = machine.iso;
    };

  validateMachineTopology =
    name: machine:
    let
      topologyCpus = machine.cpu.cores * machine.cpu.threads * machine.cpu.sockets;
    in
    if machine.cpus == topologyCpus then
      machine
    else
      builtins.throw (
        "Test '${testAttrs.name}' machine '${name}' has inconsistent CPU topology: "
        + "cpus=${toString machine.cpus}, cores=${toString machine.cpu.cores}, "
        + "threads=${toString machine.cpu.threads}, sockets=${toString machine.cpu.sockets}, "
        + "product=${toString topologyCpus}"
      );

  machineTestConfigsWithMetadata = lib.mapAttrs (
    name: machine: validateMachineTopology name (machineTestConfig name machine)
  ) machineAttrs;
  machineTestConfigs = lib.mapAttrs (
    _name: machine:
    builtins.removeAttrs machine [
      "_kernelVersion"
      "_livepatchRegression"
    ]
  ) machineTestConfigsWithMetadata;

  # Only direct vpsAdminOS guests have a base kernel version from this evaluation.
  kernelVersions = lib.mapAttrs (_name: machine: machine._kernelVersion) (
    lib.filterAttrs (_name: machine: machine ? _kernelVersion) machineTestConfigsWithMetadata
  );

  livepatchRegressionDecision =
    let
      metadata = map (machine: machine._livepatchRegression) (
        lib.attrValues machineTestConfigsWithMetadata
      );
      vpsadminosMachines = builtins.filter (machine: machine.vpsadminos) metadata;
      directVpsadminosMachines = builtins.filter (machine: machine.directVpsadminos) metadata;
      allVpsadminosDirect = lib.all (machine: machine.directVpsadminos) vpsadminosMachines;
      allDirectSentinels = lib.all (machine: machine.sentinel) directVpsadminosMachines;
    in
    if livepatchRegressionFixture != null then
      {
        status = "excluded";
        reason = "fixture:${livepatchRegressionFixture}";
      }
    else if vpsadminosMachines == [ ] then
      {
        status = "excluded";
        reason = "no-vpsadminos";
      }
    else if !allVpsadminosDirect then
      {
        status = "excluded";
        reason = "firmware-boot";
      }
    else if directVpsadminosMachines == [ ] || !allDirectSentinels then
      {
        status = "excluded";
        reason = "configuration-bypassed";
      }
    else
      {
        status = "eligible";
        reason = "eligible";
      };

  machineResources =
    let
      values = lib.attrValues machineTestConfigs;
      memories = map (machine: machine.memory or 0) values;
      cpus = map (machine: machine.cpus or 0) values;
      sum = list: lib.foldl' (acc: v: acc + v) 0 list;
      max = list: lib.foldl' (acc: v: if v > acc then v else acc) 0 list;
      memoryMiB = sum memories;
    in
    {
      machines = builtins.length values;
      inherit memoryMiB;
      shmMiB = memoryMiB;
      maxMachineMemoryMiB = max memories;
      cpus = sum cpus;
    };

  declaredTestScripts =
    testAttrs.testScripts or {
      default = {
        script = testAttrs.testScript;
        tags = [ ];
        labels = { };
      };
    };

  scriptAvailable =
    name: script:
    if !(script ? whenKernel) then
      true
    else
      let
        context = "Test '${testAttrs.name}' script '${name}' whenKernel";
        available = script.whenKernel kernelVersions;
      in
      if !builtins.isFunction script.whenKernel then
        throw "${context} must be a function"
      else if !builtins.isBool available then
        throw "${context} must return a boolean"
      else
        available;

  testScripts = lib.mapAttrs (_name: script: builtins.removeAttrs script [ "whenKernel" ]) (
    lib.filterAttrs scriptAvailable declaredTestScripts
  );

  renderedTestConfig = {
    inherit (testAttrs) name description;
    expectFailure = testAttrs.expectFailure or false;
    attempts = testAttrs.attempts or 1;
    inherit testScriptJobs schedulingCost;
    machines = machineTestConfigs;
    tags = testAttrs.tags or [ ];
    labels =
      (testAttrs.labels or { })
      // lib.optionalAttrs (livepatchRegressionEnabled && testScripts != { }) {
        livepatch-regression = livepatchRegressionDecision.status;
        livepatch-regression-reason = livepatchRegressionDecision.reason;
      };
    resources = machineResources;
    inherit testScripts;
    framework = {
      inherit testConfig;
    };
  };

  jsonConfig = nixpkgs.pkgs.writeText "os-test-${testAttrs.name}.json" (
    builtins.toJSON renderedTestConfig
  );
in
assert !prefixRequested || prefixInvocation;
{
  config = renderedTestConfig;
  json = jsonConfig;
}
