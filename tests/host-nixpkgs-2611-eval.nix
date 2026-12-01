# Evaluate the real host modules and generated runit/initrd scripts without a VM.
{
  includeSmoke ? false,
  legacyNixpkgsPath ? null,
}:
let
  source = ../.;
  flake = builtins.getFlake (toString source);
  pkgs = flake.inputs.nixpkgs.legacyPackages.x86_64-linux;
  inherit (pkgs) lib;
  makeUsing =
    inputPkgs: module:
    import ../os {
      configuration = null;
      importedPkgs = inputPkgs;
      nixpkgsPath = inputPkgs.path;
      inherit (flake.inputs) netlinkrb ruby-lxc;
      modules = [
        { system.stateVersion = "26.05"; }
        module
      ];
    };
  make = makeUsing pkgs;
  normalSystem = make { };
  normal = normalSystem.config;
  disabled =
    (make {
      nix.daemon.enable = false;
      console.enable = false;
    }).config;
  enabledDaemon = (make { nix.daemon.enable = true; }).config;
  loose = (make { networking.firewall.checkReversePath = "loose"; }).config;
  unfiltered = (make { networking.firewall.checkReversePath = false; }).config;
  noRPFilter =
    (make {
      boot.kernelPackages = lib.mkForce (
        normal.boot.kernelPackages.extend (
          _: previous: {
            kernel = previous.kernel.override {
              features = previous.kernel.features // {
                netfilterRPFilter = false;
              };
            };
          }
        )
      );
    }).config;
  nft =
    (make {
      networking.firewall.backend = "nftables";
      networking.nftables.enable = true;
    }).config;
  configuredInitrd = { pkgs, ... }: {
    networking.useDHCP = false;
    boot.initrd.network = {
      enable = true;
      useDHCP = false;
      ssh = {
        enable = true;
        port = 2222;
        shell = "/bin/ash";
        authorizedKeys = [
          (builtins.readFile (pkgs.path + "/nixos/tests/initrd-network-ssh/id_ed25519.pub"))
        ];
        hostKeys = [ (pkgs.path + "/nixos/tests/initrd-network-ssh/ssh_host_ed25519_key") ];
        extraConfig = "AllowUsers root";
      };
    };
    console.earlySetup = true;
    console.font = "LatArCyrHeb-16";
  };
  initrd = (make configuredInitrd).config;
  legacyInitrd =
    if legacyNixpkgsPath == null then
      null
    else
      (makeUsing (import legacyNixpkgsPath { system = "x86_64-linux"; }) configuredInitrd).config;
  advisory = (make { nix.channel.enable = false; }).config;
  failedCheck =
    (make {
      system.preSwitchChecks.failure = ''
        false
        echo unreachable > "$TMPDIR/failed-check-continued"
      '';
    }).config.system.preSwitchChecksScript;
  argumentCheck =
    (make {
      system.preSwitchChecks.arguments = ''
        test "$1" = "$EXPECTED_CANDIDATE"
        test "$2" = switch
      '';
    }).config.system.preSwitchChecksScript;
  check =
    name: condition:
    assert lib.assertMsg condition name;
    true;
  contains = needle: haystack: lib.hasInfix (builtins.unsafeDiscardStringContext needle) haystack;
  count = needle: text: builtins.length (lib.splitString needle text) - 1;
  precedes =
    first: second: text:
    contains first text
    && contains second text
    &&
      builtins.stringLength (builtins.head (lib.splitString first text))
      < builtins.stringLength (builtins.head (lib.splitString second text));
  scriptedOnceAndOrder =
    c:
    count "/bin/sshd -e" c.boot.initrd.network.postCommands == 1
    && count "SshdAuthPath /bin/sshd-auth" c.boot.initrd.network.postCommands == 1
    && count "loadkmap <" c.boot.initrd.preLVMCommands == 1
    && count "pkill -x sshd" c.boot.initrd.postMountCommands == 1
    # Equal-priority fragments follow the actual 26.05 module merge order.
    && precedes "ifaces=\"\"" "loadkmap <" c.boot.initrd.preLVMCommands
    && precedes "ip address flush" "pkill -x sshd" c.boot.initrd.postMountCommands;
  checks = [
    (check "effective daemon defaults and explicit overrides" (
      normal.nix.daemon.enable
      && normal.runit.services ? nix
      && enabledDaemon.nix.daemon.enable
      && enabledDaemon.runit.services ? nix
      && !disabled.nix.daemon.enable
      && !(disabled.runit.services ? nix)
    ))
    (check "fingerprint PAM compatibility remains disabled" (!normal.services.fprintd.enablePam))
    (check "kernel package truthfully omits device trees" (
      !normal.boot.kernelPackages.kernel.buildDTBs
    ))
    (check "prior reverse-path policy and explicit overrides" (
      normal.networking.firewall.checkReversePath == "strict"
      && noRPFilter.networking.firewall.checkReversePath == false
      && loose.networking.firewall.checkReversePath == "loose"
      && unfiltered.networking.firewall.checkReversePath == false
      && nft.networking.firewall.checkReversePath == "strict"
    ))
    (check "nftables directory precedes generated start command" (
      contains "install -d -m 0755 /run/nftables" nft.runit.services.nftables.run
      && builtins.all (
        command: contains (toString command) nft.runit.services.nftables.run
      ) nft.systemd.services.nftables.serviceConfig.ExecStart
      && contains "exec /etc/runit/services/nftables/reload" nft.runit.services.nftables.control.usr1
      && nft.environment.etc."runit/services/nftables/reload".source.drvPath != ""
      && !(contains "rm -r" nft.runit.services.nftables.control.down)
    ))
    (check "upstream channel warning is advisory" (
      contains "must never block" advisory.system.preSwitchChecks.no-nix-channel
      && lib.hasSuffix "true\n" advisory.system.preSwitchChecks.no-nix-channel
    ))
    (check "scripted initrd SSH retains configuration and cleanup" (
      !initrd.boot.initrd.systemd.enable
      && contains "SshdAuthPath /bin/sshd-auth" initrd.boot.initrd.network.postCommands
      && contains "Port 2222" initrd.boot.initrd.network.postCommands
      && contains "AllowUsers root" initrd.boot.initrd.network.postCommands
      && contains "authorized_keys" initrd.boot.initrd.network.postCommands
      && contains "chmod 0600" initrd.boot.initrd.network.postCommands
      && contains "pkill -x sshd" initrd.boot.initrd.postMountCommands
      && initrd.boot.initrd.secrets != { }
      && contains "/libexec/sshd-auth" initrd.boot.initrd.extraUtilsCommands
      && contains "sshd -t" initrd.boot.initrd.extraUtilsCommandsTest
      && !(contains "/libexec/sshd-auth" normal.boot.initrd.extraUtilsCommands)
    ))
    (check "scripted console setup and font remain available" (
      contains "loadkmap" normal.boot.initrd.preLVMCommands
      && contains "setfont" initrd.boot.initrd.preLVMCommands
      && contains "share/consolefonts/font.psf" initrd.boot.initrd.extraUtilsCommands
      && !(contains "loadkmap" disabled.boot.initrd.preLVMCommands)
    ))
    (check "current scripted fragments run once in predecessor order" (scriptedOnceAndOrder initrd))
  ]
  ++ lib.optionals (legacyNixpkgsPath != null) [
    (check "older supplied nixpkgs retains its own scripted fragments exactly once" (
      scriptedOnceAndOrder legacyInitrd
    ))
  ];
in
assert builtins.all (x: x) checks;
{
  result = "passed";
  nixpkgsRevision = flake.inputs.nixpkgs.rev;
  legacyScriptedInitrdChecked = legacyNixpkgsPath != null;
  filelock = {
    drvPath = normalSystem.pkgs.python3Packages.filelock.drvPath;
    outputPath = normalSystem.pkgs.python3Packages.filelock.outPath;
  };
  initrdExtraUtils = initrd.boot.initrd.extraUtilsCommands;
  initrdPostCommands = initrd.boot.initrd.network.postCommands;
  initrdCleanup = initrd.boot.initrd.postMountCommands;
  consolePreLVM = initrd.boot.initrd.preLVMCommands;
  preSwitchScript = advisory.system.preSwitchChecksScript;
  nftables = {
    inherit (nft.runit.services.nftables) run control;
    reloadScript = nft.environment.etc."runit/services/nftables/reload".source;
  };
}
// lib.optionalAttrs includeSmoke {
  # These are the actual stage-1 tools and generated fragments. No kernel,
  # module closure, boot image or production network is required here.
  smoke = pkgs.runCommand "host-scripted-initrd-smoke" { } ''
    test -x ${initrd.system.build.extraUtils}/bin/sshd
    test -x ${initrd.system.build.extraUtils}/bin/sshd-auth
    test -x ${initrd.system.build.extraUtils}/bin/sshd-session
    test -s ${initrd.system.build.extraUtils}/share/consolefonts/font.psf
    test -s ${normal.environment.etc."udev/hwdb.bin".source}
    ${pkgs.bash}/bin/bash -n ${pkgs.writeText "initrd-network-post" initrd.boot.initrd.network.postCommands}
    ${pkgs.bash}/bin/bash -n ${pkgs.writeText "initrd-cleanup" initrd.boot.initrd.postMountCommands}
    ${pkgs.bash}/bin/bash -n ${pkgs.writeText "initrd-console" initrd.boot.initrd.preLVMCommands}
    ${advisory.system.preSwitchChecksScript} "$TMPDIR/candidate" test
    EXPECTED_CANDIDATE="$TMPDIR/candidate" ${argumentCheck} "$TMPDIR/candidate" switch
    if ${failedCheck} "$TMPDIR/candidate" switch; then
      echo 'failing upstream pre-switch check succeeded' >&2
      exit 1
    fi
    test ! -e "$TMPDIR/failed-check-continued"
    touch "$out"
  '';
}
