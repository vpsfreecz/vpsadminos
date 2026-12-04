{
  config,
  pkgs,
  lib,
}:
with lib;
let
  cfg = config.services.build-vpsadminos-container-image-repository;

  machineOs =
    repoCfg:
    import ../../../../. {
      importedPkgs = pkgs;
      modules = repoCfg.osModules;
    };

  machineConfig = repoCfg: os: {
    spin = "vpsadminos";
    qemu = toString (
      pkgs.qemu_kvm.override {
        nixosTestRunner = true;
      }
    );
    virtiofsd = toString pkgs.virtiofsd;
    memory = repoCfg.osVm.memory;
    cpus = repoCfg.osVm.cpus;
    cpu = repoCfg.osVm.cpu;
    disks = repoCfg.osVm.disks;
    sharedFileSystems = {
      "buildScripts" = repoCfg.buildScripts;
      "vpsadminos" = repoCfg.vpsadminosSource;
      "cacheDir" = repoCfg.cacheDirectory;
      "logDir" = repoCfg.logDirectory;
      "repoDir" = repoCfg.repositoryDirectory;
    };
    squashfs = os.config.system.build.squashfs;
    kernel = "${os.config.system.build.kernel}/bzImage";
    initrd = "${os.config.system.build.initialRamdisk}/initrd";
    toplevel = os.config.system.build.toplevel;
    kernelParams = os.config.boot.kernelParams ++ [
      "quiet"
      "panic=-1"
    ];
    networks = [
      {
        type = "user";
        opts = {
          inherit (repoCfg.osVm.network)
            network
            host
            dns
            hostForward
            ;
        };
      }
    ];
  };

  machineJsonConfig = repoCfg: builtins.toJSON (machineConfig repoCfg (machineOs repoCfg));

  machineConfigFile = repoCfg: pkgs.writeText "machine-config.json" (machineJsonConfig repoCfg);

  stateDir = repoName: "/var/lib/build-vpsadminos-repository/${repoName}";

  osvmScript =
    repoName: repoCfg:
    pkgs.writeText "build-vpsadminos-repository-${repoName}.rb" ''
      require 'fileutils'
      require 'json'

      cfg = OsVm::MachineConfig.load_file('${machineConfigFile repoCfg}')

      stateDir = '${stateDir repoName}'
      FileUtils.mkdir_p(stateDir)

      machine = OsVm::VpsadminosMachine.new(
        "builder-${repoName}",
        cfg,
        stateDir,
        stateDir,
      )

      begin
        machine.start
        machine.wait_for_boot

        cfg.shared_filesystems.each_key do |fs_name|
          mountpoint = "/mnt/#{fs_name}"

          machine.all_succeed(
            "mkdir -p \"#{mountpoint}\"",
            "mount -t virtiofs #{fs_name} \"#{mountpoint}\"",
          )
        end

        machine.wait_for_osctl_pool('tank')
        machine.wait_until_online

        cmd = [
          'build-image-repository-${repoName}',
        ] + ARGV.map { |v| "\"#{v}\"" }
        machine.succeeds(cmd.join(' '), timeout: 24*60*60)

        machine.stop
        machine.wait_for_shutdown
      ensure
        machine.kill
        machine.finalize
        machine.cleanup
      end
    '';

  enabledRepos = repos: filterAttrs (repoName: repoCfg: repoCfg.enable) repos;

  enabledTimers =
    repos: filterAttrs (repoName: repoCfg: repoCfg.enable && repoCfg.systemd.timer.enable) repos;

  buildScript =
    repoName: repoCfg:
    pkgs.writeScriptBin "build-vpsadminos-repository-${repoName}" ''
      #!${pkgs.bash}/bin/bash

      mkdir -p "${stateDir repoName}" || exit $?
      # Keep the lock inode stable and let children inherit the descriptor.
      exec 9>"${stateDir repoName}/build.lock" || exit $?
      if ! ${pkgs.util-linux}/bin/flock -n 9; then
        echo "Cannot lock image repository builder ${repoName}; another build may be running." >&2
        exit 1
      fi

      mkdir -p ${repoCfg.cacheDirectory} \
               ${repoCfg.logDirectory} \
               ${repoCfg.repositoryDirectory}

      ${repoCfg.osvmPackage}/bin/osvm script ${osvmScript repoName repoCfg} "$@"
      buildRc=$?

      ${repoCfg.postRunCommands}
      postRunRc=$?

      if [ "$buildRc" -ne 0 ]; then
        exit "$buildRc"
      fi
      exit "$postRunRc"
    '';

  buildService =
    repoName: repoCfg:
    nameValuePair "build-vpsadminos-container-image-repository-${repoName}" {
      description = "Build vpsAdminOS container image repository ${repoName}";
      postStop = ''
        rm -f "${stateDir repoName}/*.sock"
      '';
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${buildScript repoName repoCfg}/bin/build-vpsadminos-repository-${repoName}";
        TimeoutStartSec = "24h";
      };
    };

  buildTimer =
    repoName: repoCfg:
    nameValuePair "build-vpsadminos-container-image-repository-${repoName}" {
      description = "Build vpsAdminOS container image repository ${repoName}";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = repoCfg.systemd.timer.onCalendar;
      };
    };
in
{
  createSystemPackages = repos: flatten (mapAttrsToList buildScript (enabledRepos repos));

  createSystemdServices = repos: mapAttrs' buildService (enabledRepos repos);

  createSystemdTimers = repos: mapAttrs' buildTimer (enabledTimers repos);
}
