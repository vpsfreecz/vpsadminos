{
  pkgs ? <nixpkgs>,
  system ? builtins.currentSystem,
  suiteArgs ? { },
  configuration ? null,
  testConfig ? { },
  testFramework ? null,
}:
let
  nixpkgs = import pkgs { inherit system; };
  lib = nixpkgs.lib;
  makeTestLib =
    suitePath:
    let
      args = {
        inherit
          pkgs
          system
          lib
          suiteArgs
          configuration
          testConfig
          suitePath
          ;
      };
    in
    if testFramework == null then
      import ../test-runner/nix/lib.nix args
    else
      testFramework.makeTestLib args;

  distributions = import ./distributions.nix { inherit lib; };

  kernelSpecificTests = lib.mapAttrsToList (
    kernelVersion: registration:
    let
      ownerLib = makeTestLib (./kernel-specific + "/${kernelVersion}/suite");
      namedTests = lib.flatten (map ownerLib.makeTest (registration.runnerTests or [ ]));
      tests = builtins.listToAttrs namedTests;
    in
    if builtins.length namedTests == builtins.length (builtins.attrNames tests) then
      tests
    else
      throw "Duplicate test IDs in kernel-specific registration ${kernelVersion}"
  ) (import ./kernel-specific { inherit lib; });

  imageScripts =
    let
      entriesAttrs = builtins.readDir ../image-scripts/images;

      scriptsAttrs = lib.filterAttrs (
        name: type:
        type == "symlink"
        || (type == "directory" && !(builtins.pathExists (../image-scripts/images + "/${name}/abstract")))
      ) entriesAttrs;

      scriptsList = lib.mapAttrsToList (name: type: { image-script = name; }) scriptsAttrs;
    in
    scriptsList;

  genericLivepatchEnabled =
    builtins.getEnv "VPSADMINOS_ENABLE_GENERIC_LIVEPATCH_QUALIFICATION" == "1";
  genericLivepatchOnly = builtins.getEnv "VPSADMINOS_ONLY_GENERIC_LIVEPATCH_QUALIFICATION" == "1";
  genericLivepatchPlanPath = builtins.getEnv "VPSADMINOS_LIVEPATCH_PLAN";
  genericLivepatchPlan =
    if genericLivepatchEnabled || genericLivepatchOnly then
      builtins.fromJSON (builtins.readFile genericLivepatchPlanPath)
    else
      null;
  genericLivepatchRows = if genericLivepatchPlan == null then [ ] else genericLivepatchPlan.rows;
  genericLivepatchTemplates = [
    "kernel/livepatch-batch"
    "kernel/livepatch-fix"
    "kernel/livepatch-set"
  ];
  genericLivepatchTests = map (template: {
    inherit template;
    instances = map (row: { inherit row; }) (
      lib.filter (row: row.template == template) genericLivepatchRows
    );
  }) genericLivepatchTemplates;
  schedProxyExecEnabled = builtins.getEnv "VPSADMINOS_ENABLE_SCHED_PROXY_EXEC_TEST" == "1";
  schedProxyExecOnly = builtins.getEnv "VPSADMINOS_ONLY_SCHED_PROXY_EXEC_TEST" == "1";
  schedProxyExecLockBadneighborEnabled =
    builtins.getEnv "VPSADMINOS_ENABLE_SCHED_PROXY_EXEC_LOCK_BADNEIGHBOR_TEST" == "1";
  schedProxyExecLockBadneighborOnly =
    builtins.getEnv "VPSADMINOS_ONLY_SCHED_PROXY_EXEC_LOCK_BADNEIGHBOR_TEST" == "1";

  schedProxyExecTests =
    if schedProxyExecEnabled || schedProxyExecOnly then [ "kernel/sched-proxy-exec" ] else [ ];
  schedProxyExecLockBadneighborTests =
    if schedProxyExecLockBadneighborEnabled || schedProxyExecLockBadneighborOnly then
      [ "kernel/sched-proxy-exec-lock-badneighbor" ]
    else
      [ ];
  localOnlyTests = lib.unique (schedProxyExecTests ++ schedProxyExecLockBadneighborTests);

  selectedTests =
    if genericLivepatchOnly then
      genericLivepatchTests
    else if schedProxyExecOnly || schedProxyExecLockBadneighborOnly then
      localOnlyTests
    else
      lib.unique (
        [
          {
            template = "upgrade/impermanence-from-2abbe3cc1c10";
            instances = [
              { cgroupVersion = 1; }
              { cgroupVersion = 2; }
            ];
          }
          "cgroups/devices-v1"
          "cgroups/devices-v2"
          {
            test = "cgroups/mount-v1";
            args = {
              distributions = distributions.cgroupAll ++ distributions.cgroupv1;
            };
          }
          {
            test = "cgroups/mount-v2";
            args = {
              distributions = distributions.cgroupAll ++ distributions.cgroupv2;
            };
          }
          {
            test = "cgroups/mount-v2-on-v1";
            args = {
              distributions = distributions.cgroupv2;
            };
          }
          "cgroups/system-v1"
          "cgroups/system-v2"
          "crashdump/default"
          "crashdump/inspect"
          "crashdump/nfs-inspect"
          "ctstartmenu/setup"
          "declarative-containers"
          "defaults"
          "dist-config/netif-bridge"
          "dist-config/nixos-resolvers"
          "dist-config/nixos-persistence-upgrade"
          {
            test = "dist-config/netif-routed";
            args = {
              distributions = distributions.all;
            };
          }
          {
            test = "dist-config/nonsystemd-rundir";
            args = {
              distributions = distributions.non-systemd;
            };
          }
          {
            test = "dist-config/start-stop";
            args = {
              distributions = distributions.all;
            };
          }
          {
            test = "dist-config/systemd-rundir";
            args = {
              distributions = distributions.systemd;
            };
          }
          "dist-config/systemd-rundir-limits"
          "docker/almalinux"
          "docker/alpine"
          "docker/arch"
          "docker/debian"
          "docker/fedora"
          "docker/ubuntu"
          "driver/named-shells"
          "driver/disk-preservation"
          "driver/nixos"
          "driver/parallel-test-scripts"
          "driver/rspec"
          "driver/vpsadminos"
          "ebpf-livepatch"
          "ebpf-livepatch-lifecycle"
          "firewall/conntrack"
          {
            template = "image-scripts/test";
            instances = imageScripts;
          }
          "incus/arch"
          "incus/debian"
          "incus/fedora"
          {
            template = "kernel/livepatch-set";
            instances = [
              {
                row = {
                  managerFixture = true;
                  rowId = "production-manager-private-stack";
                };
              }
            ];
          }
          "kernel/cpu-view/cgroups-v2"
          "kernel/vpsadminos"
          "kernel/module-autoload"
          "kernel/misc"
          "kernel/netns-preinit-fault"
          "kernel/sched-proxy-exec-lock-badneighbor"
          "kernel/syslogns"
          "kernel/tmpfs/cgroups-v1"
          "kernel/tmpfs/cgroups-v2"
          "kernel/uptime"
          "kernel/vpsadminos-selftests"
          "osctl/ct-cat"
          {
            test = "osctl/ct-chown-filecaps";
            args.modes = [ "native" ];
          }
          "osctl/ct-console"
          "osctl/ct-image-fetch"
          "osctl/ct-local-transfer"
          "osctl/image-repository-build-service"
          "osctl/ct-map-mode"
          "osctl/ct-mounts"
          "osctl/ct-mounts-races"
          "osctl/ct-passwd"
          "osctl/ct-runscript-v1"
          "osctl/ct-runscript-v2"
          "osctl/ct-transient-failures-v1"
          "osctl/ct-transient-failures-v2"
          "osctl/ct-send-recv"
          "osctl/ct-uid-gid"
          "osctl/nfs-cancellation"
          "osctl/pool/export-cleanup"
          "osctl-exportfs/mount"
          "rtnl-watchdog"
          "runtime-virtualization/cgroups-v1"
          "runtime-virtualization/cgroups-v2"
          {
            template = "runtime-virtualization/native-image";
            instances = [
              {
                distro = "ubuntu-24_04";
                cgroupVersion = 1;
              }
              {
                distro = "ubuntu-24_04";
                cgroupVersion = 2;
              }
              {
                distro = "ubuntu-lts";
                cgroupVersion = 2;
              }
              {
                distro = "arch";
                cgroupVersion = 2;
              }
            ];
          }
          "osctld/resilience"
          "osctld/restart"
          "osctld/switch-user-prlimits"
          "prometheus/exporters"
          "podman/almalinux"
          "podman/arch"
          "podman/debian"
          "podman/fedora"
          "podman/ubuntu"
          "secrets"
          "snap/fedora"
          "snap/ubuntu"
          "system/boot/runit"
          "system/boot/stage-2"
          "system/install"
          "system/install-zfs"
          "system/livepatch-activation"
          "system/switch-to-configuration"
          "system/sysctl"
          "systemd/credentials"
          {
            test = "systemd/device-units";
            args = {
              distributions = distributions.systemd;
            };
          }
          "zfs/full-suite"
          "zfs/boot-modes"
          "zfs/block-cloning-corruption"
          "zfs/fallocate-deadlock"
          "zfs/mmap-nosync"
          "zfs/mmap-write-truncate"
          "zfs/overlayfs-deadlock"
          "zfs/send-recv"
        ]
        ++ localOnlyTests
        ++ genericLivepatchTests
      );
  sharedTests = (makeTestLib ./suite).makeTests selectedTests;
in
if genericLivepatchOnly || schedProxyExecOnly || schedProxyExecLockBadneighborOnly then
  sharedTests
else
  lib.foldl' (
    tests: ownedTests:
    let
      duplicates = builtins.attrNames (builtins.intersectAttrs tests ownedTests);
    in
    if duplicates == [ ] then
      tests // ownedTests
    else
      throw "Duplicate kernel-specific test IDs: ${lib.concatStringsSep ", " duplicates}"
  ) sharedTests kernelSpecificTests
