# Scripted-initrd fragments from NixOS/nixpkgs
# 9aa1957a97793db1ac0df0b9f6a9d1da286a24f9, system/boot/initrd-ssh.nix.
# The upstream module still owns public options, authorization assertions,
# host-key secrets and sshd configuration. Only scripted stage 1 runs here.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.boot.initrd.network.ssh;
  shell = if cfg.shell == null then "/bin/ash" else cfg.shell;
  package = config.programs.ssh.package;
  sshdConfig = config.boot.initrd.systemd.contents."/etc/ssh/sshd_config".text;
  initrdKeyPath =
    path:
    if builtins.isString path then
      path
    else
      let
        name = baseNameOf path;
      in
      builtins.unsafeDiscardStringContext (
        "/etc/ssh/" + builtins.substring 1 (builtins.stringLength name) name
      );
in
{
  config =
    lib.mkIf
      (lib.versionAtLeast lib.trivial.release "26.11" && config.boot.initrd.network.enable && cfg.enable)
      {
        boot.initrd.network.ssh.extraConfig = lib.mkBefore ''
          SshdAuthPath /bin/sshd-auth
          SshdSessionPath /bin/sshd-session
        '';

        boot.initrd.extraUtilsCommands = ''
          copy_bin_and_libs ${package}/bin/sshd
          copy_bin_and_libs ${package}/libexec/sshd-auth
          copy_bin_and_libs ${package}/libexec/sshd-session
          # New glibc integrates the files NSS backend into libc. Retain the
          # separate compatibility DSO when the selected glibc still ships it.
          for lib in ${pkgs.glibc.out}/lib/libnss_files.so.*; do
            if [ -e "$lib" ]; then cp -pv "$lib" $out/lib; fi
          done
        '';

        boot.initrd.extraUtilsCommandsTest = ''
          tmpkey="$(mktemp initrd-ssh-testkey.XXXXXXXXXX)"
          cp "${pkgs.path}/nixos/tests/initrd-network-ssh/ssh_host_ed25519_key" "$tmpkey"
          chmod 600 "$tmpkey"
          echo -n ${lib.escapeShellArg sshdConfig} |
            $out/bin/sshd -t -f /dev/stdin -h "$tmpkey"
          rm "$tmpkey"
        '';

        boot.initrd.network.postCommands = ''
          echo ${lib.escapeShellArg shell} > /etc/shells
          echo ${lib.escapeShellArg "root:x:0:0:root:/root:${shell}"} > /etc/passwd
          echo 'sshd:x:1:1:sshd:/var/empty:/bin/nologin' >> /etc/passwd
          echo 'passwd: files' > /etc/nsswitch.conf
          mkdir -p /var/log /var/empty
          touch /var/log/lastlog
          mkdir -p /etc/ssh
          echo -n ${lib.escapeShellArg sshdConfig} > /etc/ssh/sshd_config
          echo "export PATH=$PATH" >> /etc/profile
          echo "export LD_LIBRARY_PATH=$LD_LIBRARY_PATH" >> /etc/profile
          mkdir -p /root/.ssh
          ${lib.concatMapStrings (key: ''
            echo ${lib.escapeShellArg key} >> /root/.ssh/authorized_keys
          '') cfg.authorizedKeys}
          ${lib.concatMapStrings (keyFile: ''
            cat ${lib.escapeShellArg (toString keyFile)} >> /root/.ssh/authorized_keys
          '') cfg.authorizedKeyFiles}
          ${lib.concatMapStrings (path: ''
            chmod 0600 ${lib.escapeShellArg (initrdKeyPath path)}
          '') cfg.hostKeys}
          /bin/sshd -e
        '';

        boot.initrd.postMountCommands = ''
          # Keep the existing opt-in escape hatch for post-mount recovery.
          if ! [ -e /.keep_sshd ]; then
            pkill -x sshd
          fi
        '';
      };
}
