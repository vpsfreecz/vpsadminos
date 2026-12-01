# Scripted-initrd console setup retained from NixOS/nixpkgs
# 9aa1957a97793db1ac0df0b9f6a9d1da286a24f9, config/console.nix.
# Upstream still owns options, XKB conversion and the shared console environment.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.console;
  isUnicode = config.i18n.defaultCharset == "UTF-8" || cfg.useXkbConfig;
  consoleShare = config.environment.etc.kbd.source;
  optimizedKeymap =
    pkgs.runCommand "keymap"
      {
        nativeBuildInputs = [ pkgs.buildPackages.kbd ];
        LOADKEYS_KEYMAP_PATH = "${consoleShare}/keymaps/**";
        preferLocalBuild = true;
      }
      ''
        loadkeys -b ${lib.optionalString isUnicode "-u"} ${lib.escapeShellArg cfg.keyMap} > $out
      '';
in
{
  config = lib.mkIf (lib.versionAtLeast lib.trivial.release "26.11" && cfg.enable) (
    lib.mkMerge [
      {
        boot.initrd.preLVMCommands = lib.mkBefore ''
          kbd_mode ${if isUnicode then "-u" else "-a"} -C /dev/console
          printf "\033%%${if isUnicode then "G" else "@"}" >> /dev/console
          loadkmap < ${optimizedKeymap}
          ${lib.optionalString (cfg.earlySetup && cfg.font != null) ''
            setfont -C /dev/console $extraUtils/share/consolefonts/font.psf
          ''}
        '';
      }
      (lib.mkIf (cfg.earlySetup && cfg.font != null) {
        boot.initrd.extraUtilsCommands = ''
          mkdir -p $out/share/consolefonts
          ${
            if lib.hasPrefix "/" cfg.font then
              "font=${lib.escapeShellArg cfg.font}"
            else
              ''font="$(echo ${consoleShare}/consolefonts/${cfg.font}.*)"''
          }
          if [[ $font == *.gz ]]; then
            gzip -cd "$font" > $out/share/consolefonts/font.psf
          else
            cp -L "$font" $out/share/consolefonts/font.psf
          fi
        '';
      })
    ]
  );
}
