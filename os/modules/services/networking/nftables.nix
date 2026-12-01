{
  config,
  lib,
  oslib,
  pkgs,
  ...
}:
with lib;
let
  cfg = config.networking.nftables;
  systemdService = config.systemd.services.nftables;
  # Oneshot units can have multiple commands; preserve their order and stop
  # before publishing deletion state if loading the rules fails.
  cmd =
    opt:
    concatMapStringsSep " && " (command: oslib.systemd.extractExecCommand (toString command)) (
      toList opt
    );
in
{
  # Based on nixpkgs/nixos/modules/services/networking/nftables.nix

  config = mkIf cfg.enable {
    # Keep the control value independent of the checked rules derivation.
    # Runit tests control values while collecting /etc entries, and nft's
    # checker redirects /etc/{hosts,protocols,services} from that same set.
    environment.etc."runit/services/nftables/reload".source = pkgs.writeShellScript "nftables-reload" ''
      ${cmd systemdService.serviceConfig.ExecReload}
    '';

    runit.services.nftables = {
      path = systemdService.path or [ ];

      run = ''
        ensureServiceStarted eudev-trigger
        install -d -m 0755 /run/nftables
        ${cmd systemdService.serviceConfig.ExecStart} || exit 1
        ${cmd systemdService.serviceConfig.ExecStartPost} || exit 1
        exec sleep inf
      '';

      control.usr1 = ''
        exec /etc/runit/services/nftables/reload
      '';

      control.down = ''
        ${cmd systemdService.serviceConfig.ExecStop}
        exit 1 # always fail so that runsv kills the infinite sleep run above
      '';

      onChange = "reload";
      reloadMethod = "1";
    };
  };
}
