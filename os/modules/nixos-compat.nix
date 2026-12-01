{ lib, ... }:

with lib;

{
  options = {
    boot.initrd.systemd = {
      enable = mkOption {
        type = types.bool;
        default = false;
        readOnly = true;
      };
      contents = mkOption { type = types.unspecified; };
      managerEnvironment = mkOption { type = types.unspecified; };
      mounts = mkOption { type = types.unspecified; };
      services = mkOption { type = types.unspecified; };
      storePaths = mkOption { type = types.unspecified; };
      network.enable = mkOption {
        type = types.bool;
        default = false;
        readOnly = true;
      };
      additionalUpstreamUnits = mkOption { type = types.unspecified; };
    };
    boot.isNspawnContainer = mkOption {
      type = types.bool;
      default = false;
    };
    programs = {
      i3lock.enable = mkOption {
        type = types.bool;
        default = false;
      };
    };
    services = {
      cgmanager = mkOption { type = types.unspecified; };
      displayManager = mkOption { type = types.unspecified; };
      firewalld.enable = mkOption {
        type = types.bool;
        default = false;
      };
      fprintd = mkOption { type = types.unspecified; };
      geoclue2 = mkOption { type = types.unspecified; };
      intune = mkOption { type = types.unspecified; };
      sssd = mkOption { type = types.unspecified; };
      homed.enable = mkOption {
        type = types.bool;
        default = false;
      };
      howdy.enable = mkOption {
        type = types.bool;
        default = false;
      };
      nscd = mkOption { type = types.unspecified; };
      avahi = mkOption { type = types.unspecified; };
      samba = mkOption { type = types.unspecified; };
      xserver = mkOption { type = types.unspecified; };
      kanidm.enablePam = mkOption {
        type = types.bool;
        default = false;
      };
      kanidm.unix.enable = mkOption {
        type = types.bool;
        default = false;
      };
      userborn.enable = mkOption {
        type = types.bool;
        default = false;
      };
      xscreensaver.enable = mkOption {
        type = types.bool;
        default = false;
      };
    };
    networking.enableIPv6 = mkOption { default = true; };
    networking.hostId = mkOption { type = types.unspecified; };
    networking.networkmanager = mkOption { type = types.unspecified; };
    security.krb5 = mkOption { type = types.unspecified; };
    security.virtualisation = mkOption { type = types.unspecified; };
    security.pam.oath.enable = mkOption { type = types.unspecified; };
    security.pam.usb.enable = mkOption { type = types.unspecified; };
    security.pam.mount.enable = mkOption { type = types.unspecified; };

    systemd = {
      generatorEnvironment = mkOption {
        type = types.attrsOf types.str;
        default = { };
      };
      generatorPath = mkOption {
        type = types.listOf types.package;
        default = [ ];
      };
      globalEnvironment = mkOption { type = types.unspecified; };
      mounts = mkOption { type = types.unspecified; };
      package = mkOption {
        type = types.unspecified;
        default = "/not-on-vpsadminos";
      };
      packages = mkOption { type = types.unspecified; };
      services = mkOption {
        type = types.attrsOf types.unspecified;
      };
      sockets = mkOption { type = types.unspecified; };
      sysusers = mkOption { type = types.unspecified; };
      targets = mkOption { type = types.unspecified; };
      tmpfiles = mkOption { type = types.unspecified; };
      user = mkOption { type = types.unspecified; };
      additionalUpstreamUnits = mkOption { type = types.unspecified; };
      additionalUpstreamSystemUnits = mkOption { type = types.unspecified; };
    };
  };
  config = {
    # These users/groups belong to the systemd initrd, which we never run.
    # Upstream now validates them even with that initrd disabled; their
    # defaults can refer to systemd-only host accounts that do not exist here.
    boot.initrd.systemd.users = mkForce { };
    boot.initrd.systemd.groups = mkForce { };
    services = {
      avahi = {
        enable = false;
        nssmdns = false;
      };
      cgmanager.enable = false;
      displayManager.enable = false;
      intune.enable = false;
      sssd.enable = false;
      nscd.enable = false;
      fprintd.enable = false;
      fprintd.enablePam = false;
      samba = {
        enable = false;
        syncPasswordsByPam = false;
        nsswins = false;
      };
      xserver.enable = false;
    };
    security.krb5.enable = false;
    security.pam.oath.enable = false;
    security.pam.usb.enable = false;
    security.pam.mount.enable = false;
    security.pam.services.su.forwardXAuth = mkForce false;
    security.pam.services.sshd.startSession = mkForce false;
    security.pam.services.login.startSession = mkForce false;
    systemd.sysusers.enable = false;
  };
}
