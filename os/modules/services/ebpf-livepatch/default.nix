args@{
  config,
  lib,
  pkgs,
  ...
}:
with lib;

let
  cfg = config.services.ebpf-livepatch;
  kernel = config.boot.kernelPackage;
  kernelVersion = config.boot.kernelVersion;
  ebpfLivepatchPrograms = args.ebpfLivepatchPrograms or null;

  ebpfDir = ../../../livepatches/ebpf;
  available = import (ebpfDir + /available.nix) (
    {
      inherit lib kernelVersion;
    }
    // optionalAttrs (ebpfLivepatchPrograms != null) {
      programs = ebpfLivepatchPrograms;
    }
  );

  programsEnabled = available.programs';

  requestedProgramNames = attrNames cfg.programs;
  knownRequestedProgramNames = filter (
    name: hasAttr name available.programsByName
  ) requestedProgramNames;
  unknownProgramNames = filter (name: !(hasAttr name available.programsByName)) requestedProgramNames;
  unavailableProgramNames = filter (
    name:
    hasAttr name available.programsByName
    && available.programHasValidKernelRanges available.programsByName.${name}
    && !(available.programAvailableForKernel kernelVersion name)
  ) requestedProgramNames;
  invalidProgramBpfNames = filter (
    name:
    hasAttr name available.programsByName
    && !(available.programHasValidBpfPrograms available.programsByName.${name})
  ) requestedProgramNames;
  invalidProgramLinkFields = filter (
    name:
    hasAttr name available.programsByName
    && !(available.programHasValidLinkFields available.programsByName.${name})
  ) requestedProgramNames;
  invalidRegistryKernelRanges = map (program: program.name) (
    filter (program: !(available.programHasValidKernelRanges program)) available.allPrograms
  );

  programKernelRange =
    range:
    "kernel >= ${range.sinceKernel} (inclusive)"
    + optionalString (range ? untilKernel) " and < ${range.untilKernel} (exclusive)";

  programKernelRanges =
    program: concatStringsSep " or " (map programKernelRange program.kernelRanges);

  unavailableProgramDescription =
    name: "${name} (${programKernelRanges available.programsByName.${name}})";

  selectedPrograms = builtins.listToAttrs (
    map (name: {
      inherit name;
      value = {
        linkFields = available.programLinkFields available.programsByName.${name};
      };
    }) knownRequestedProgramNames
  );

  ebpfPkg = pkgs.callPackage ../../../packages/ebpf-livepatch {
    inherit kernel;
    kernelBuildPkgs = config.boot.kernelBuild.pkgs;
    inherit (pkgs) libbpf elfutils zlib;
    programs = selectedPrograms;
  };

  serviceName = "ebpf-livepatch";
  stateDir = "/run/${serviceName}";
  pinRoot = "/sys/fs/bpf/vpsadminos/${serviceName}";
  generationsDir = "${pinRoot}/generations";
  preservePinsMarker = "${stateDir}/preserve-pins-on-finish";

  activatePinnedGeneration = pkgs.writeShellScript "ebpf-livepatch-activate-generation" ''
    set -eu

    state_dir=${stateDir}
    generations_dir=${generationsDir}
    loader=${ebpfPkg.loader}/bin/ebpf-loader

    ${pkgs.coreutils}/bin/mkdir -p "$state_dir" "$generations_dir"

    (
      ${pkgs.util-linux}/bin/flock -x 9

      generation="$(${pkgs.coreutils}/bin/date +%s%N)-$$"
      new_dir="$generations_dir/$generation"
      ${pkgs.coreutils}/bin/mkdir "$new_dir"

      if "$loader" pin all "$new_dir"; then
        ${pkgs.coreutils}/bin/date --utc --iso-8601=seconds \
          > "$state_dir/$generation.attached-at"
        echo "$generation" > "$state_dir/current-generation"
      else
        status=$?
        ${pkgs.coreutils}/bin/rm -rf "$new_dir"
        exit "$status"
      fi

      for dir in "$generations_dir"/*; do
        [ -d "$dir" ] || continue
        [ "$dir" = "$new_dir" ] && continue

        for old_pin in "$dir"/*; do
          [ -e "$old_pin" ] || continue
          if ! ${pkgs.coreutils}/bin/rm -f "$old_pin"; then
            echo "ebpf-livepatch: unable to remove stale pin $old_pin" >&2
          fi
        done

        if ${pkgs.coreutils}/bin/rmdir "$dir" 2>/dev/null; then
          old_generation="$(${pkgs.coreutils}/bin/basename "$dir")"
          ${pkgs.coreutils}/bin/rm -f "$state_dir/$old_generation.attached-at"
        else
          echo "ebpf-livepatch: unable to remove stale generation $dir" >&2
        fi
      done
    ) 9>"$state_dir/lock"
  '';

  removePinnedGenerations = pkgs.writeShellScript "ebpf-livepatch-remove-generations" ''
    set -eu

    state_dir=${stateDir}
    generations_dir=${generationsDir}

    ${pkgs.coreutils}/bin/mkdir -p "$state_dir"

    (
      ${pkgs.util-linux}/bin/flock -x 9
      ${pkgs.coreutils}/bin/rm -rf "$generations_dir"
      ${pkgs.coreutils}/bin/rm -f "$state_dir/current-generation" "$state_dir"/*.attached-at
    ) 9>"$state_dir/lock"
  '';

  reloadPinnedGeneration = pkgs.writeShellScript "ebpf-livepatch-reload" ''
    set -eu

    state_dir=${stateDir}
    marker=${preservePinsMarker}

    if ! ${activatePinnedGeneration}; then
      echo "ebpf-livepatch: unable to activate pinned generation; keeping current programs" >&2
      exit 0
    fi

    pid_file="/service/${serviceName}/supervise/pid"
    [ -r "$pid_file" ] || exit 0

    pid="$(${pkgs.coreutils}/bin/cat "$pid_file" 2>/dev/null || true)"
    case "$pid" in
      "" | *[!0-9]*)
        exit 0
        ;;
    esac

    [ -r "/proc/$pid/cmdline" ] || exit 0

    cmdline="$(${pkgs.coreutils}/bin/tr '\000' ' ' < "/proc/$pid/cmdline")"
    case "$cmdline" in
      *"ebpf-loader run "*)
        ${pkgs.coreutils}/bin/touch "$marker"
        if kill -TERM "$pid" 2>/dev/null; then
          echo "ebpf-livepatch: stopped legacy run-mode loader after pinning"
        else
          ${pkgs.coreutils}/bin/rm -f "$marker"
        fi
        ;;
    esac
  '';

  programMetadata = map (
    name:
    let
      program = available.programsByName.${name};
      range = available.programKernelRangeForVersion kernelVersion program;
    in
    {
      inherit name;
      description = program.description;
      sinceKernel = range.sinceKernel;
      untilKernel = range.untilKernel or null;
      bpfPrograms = program.bpfPrograms;
      linkFields = available.programLinkFields program;
      revision = config.system.vpsadminos.revision;
      digest = builtins.hashFile "sha256" (import (ebpfDir + /source.nix) name);
    }
  ) (filter (name: available.programAvailableForKernel kernelVersion name) requestedProgramNames);
in
{
  options = {
    services.ebpf-livepatch = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Enable eBPF-based live patching of kernel behavior at runtime.

          Loads BPF programs that can override syscalls, block operations
          via LSM hooks, or otherwise modify kernel behavior without rebooting.

          Only programs listed in os/livepatches/ebpf/available.nix are
          compiled and loaded. This is a proof-of-concept for vpsAdminOS.
        '';
      };

      programs = mkOption {
        type = types.attrsOf (
          types.submodule {
            options = { };
          }
        );
        default = programsEnabled;
        description = ''
          eBPF programs to load, keyed by program name.

          Defaults to the complete list from available.nix filtered
          by kernel version requirements. A registry entry can define one or
          more kernelRanges. In each range, sinceKernel is an inclusive lower
          bound and untilKernel is an exclusive upper bound when set. A program
          can be selected when the current boot.kernelVersion matches one of
          its ranges.
        '';
      };

      autoLoad = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Automatically load eBPF programs via runit service at boot.
          When disabled, the ebpf-livepatch-loader binary is still
          available in the system path for manual use.
        '';
      };
    };
  };

  config = mkIf cfg.enable (mkMerge [
    {
      assertions = [
        {
          assertion = invalidRegistryKernelRanges == [ ];
          message =
            "eBPF livepatch registry contains program(s) with invalid kernel ranges: "
            + concatStringsSep ", " invalidRegistryKernelRanges
            + ". kernelRanges must be a non-empty, ordered list of non-overlapping ranges. "
            + "Each range accepts only sinceKernel and untilKernel, requires a numeric "
            + "sinceKernel, and can set a later numeric untilKernel.";
        }
        {
          assertion = unknownProgramNames == [ ];
          message =
            "services.ebpf-livepatch.programs contains unknown eBPF livepatch program(s): "
            + concatStringsSep ", " unknownProgramNames
            + ". Known programs: "
            + concatStringsSep ", " available.allProgramNames;
        }
        {
          assertion = unavailableProgramNames == [ ];
          message =
            "services.ebpf-livepatch.programs contains eBPF livepatch program(s) "
            + "not available for kernel ${kernelVersion}: "
            + concatStringsSep ", " (map unavailableProgramDescription unavailableProgramNames);
        }
        {
          assertion = invalidProgramBpfNames == [ ];
          message =
            "services.ebpf-livepatch.programs contains eBPF livepatch program(s) "
            + "with invalid BPF program names: "
            + concatStringsSep ", " invalidProgramBpfNames
            + ". BPF program names must be non-empty, at most 15 characters, "
            + "and contain only ASCII letters, digits, '_', or '.'.";
        }
        {
          assertion = invalidProgramLinkFields == [ ];
          message =
            "services.ebpf-livepatch.programs contains eBPF livepatch program(s) "
            + "with invalid BPF skeleton link field names: "
            + concatStringsSep ", " invalidProgramLinkFields
            + ". Link field names must be valid C identifiers.";
        }
      ];

      environment.etc."vpsadminos/ebpf-livepatch-monitor.json".text = builtins.toJSON {
        bpftool = "${pkgs.bpftools}/bin/bpftool";
        inherit kernelVersion;
        programs = programMetadata;
      };

      environment.systemPackages = [ ebpfPkg.loader ];
    }

    (mkIf cfg.autoLoad {
      runit.services.ebpf-livepatch = {
        path = [
          pkgs.coreutils
          pkgs.util-linux
        ];
        run = ''
          echo "ebpf-livepatch: activating pinned generation..."
          ${activatePinnedGeneration}
          exec ${pkgs.coreutils}/bin/sleep inf
        '';
        control.usr1 = ''
          exec ${reloadPinnedGeneration}
        '';
        finish = ''
          if [ -e ${preservePinsMarker} ]; then
            rm -f ${preservePinsMarker}
            echo "ebpf-livepatch: preserving pinned programs for handoff"
          else
            ${removePinnedGenerations}
            echo "ebpf-livepatch: programs detached"
          fi
        '';
        log.enable = true;
        log.sendTo = "127.0.0.1";
        runlevels = [ "default" ];
        onChange = "reload";
        reloadMethod = "1";
      };
    })
  ]);
}
