self: super: {
  lxc = super.lxc.override { systemd = null; };
  gnupg = super.gnupg.override (
    args:
    {
      guiSupport = false;
      openldap = null;
    }
    // super.lib.optionalAttrs (args ? pinentry) {
      pinentry = null;
    }
  );
  util-linux = super.util-linux.override {
    systemdSupport = false;
  };
  dhcpcd = super.dhcpcd.override { withUdev = false; };
}
