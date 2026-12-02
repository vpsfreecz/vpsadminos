{
  netlinkrb,
  ruby-lxc,
}:
self: super:
let
  lib = super.lib;
  rubyGemConfig = super.callPackage ../packages/ruby-source-gem-config.nix { };
  vpsadminosVersion = "${lib.removeSuffix "\n" (builtins.readFile ../../.version)}.0";
  # Bundler copies Gemfile/lockfile paths into its generated environment. Give
  # those inputs their own stable root too, rather than leaking the OS source.
  callLocalPackage =
    name:
    let
      directory = "os/packages/${name}";
      files = lib.optional (name == "osctl-exporter") "osctl-exporter/config.ru";
      source = lib.cleanSourceWith {
        name = "ruby-${name}-package";
        src = toString ../../.;
        filter =
          path: type:
          let
            relative = lib.removePrefix "${toString ../../.}/" (toString path);
          in
          relative == directory
          || lib.hasPrefix "${directory}/" relative
          || lib.any (
            selected: relative == selected || (type == "directory" && lib.hasPrefix "${relative}/" selected)
          ) ([ directory ] ++ files);
      };
    in
    super.callPackage (source + "/${directory}");
  sourceGemConfig =
    (rubyGemConfig.mkGemConfig {
      repoPath = ../../.;
      # Gems read this from their original repository-relative directories.
      sharedFiles = [ ".ruby-version" ];
      gems = {
        libosctl.version = vpsadminosVersion;
        osctl.version = vpsadminosVersion;
        osctl-exporter.version = vpsadminosVersion;
        osctl-exportfs.version = vpsadminosVersion;
        osctl-image.version = vpsadminosVersion;
        osctl-oomd.version = vpsadminosVersion;
        osctl-repo.version = vpsadminosVersion;
        osctld = {
          version = vpsadminosVersion;
          extraConfig = attrs: {
            buildInputs = (attrs.buildInputs or [ ]) ++ [ super.apparmor-parser ];

            # osctld is built through this source-gem config, not the later
            # ruby overlay's defaultGemConfig. Match the host-side freeze
            # helpers in the packaged gem without changing its pinned version.
            postPatch = (attrs.postPatch or "") + ''
              for command in freeze unfreeze; do
                file="lib/osctld/container_control/commands/$command.rb"
                if grep -Fq 'ret = exec_runner' "$file"; then
                  substituteInPlace "$file" \
                    --replace-fail 'ret = exec_runner' 'ret = fork_runner'
                else
                  grep -Fq 'ret = fork_runner' "$file"
                fi
              done
            '';
          };
        };
        osup.version = vpsadminosVersion;
        osvm.version = vpsadminosVersion;
        svctl.version = vpsadminosVersion;
        test-runner = {
          version = vpsadminosVersion;
          gemDir = "test-runner";
        };
        osctl-env-exec = {
          version = vpsadminosVersion;
          gemDir = "tools/osctl-env-exec";
        };
      };
    })
    // (rubyGemConfig.mkGemConfig {
      repoPath = netlinkrb;
      gems.netlinkrb = {
        version = "0.18.vpsadminos.0";
        gemDir = ".";
      };
    })
    // (rubyGemConfig.mkGemConfig {
      repoPath = ruby-lxc;
      gems.ruby-lxc = {
        version = "1.2.4.vpsadminos.6";
        gemDir = ".";
        extraConfig = attrs: {
          buildInputs = (attrs.buildInputs or [ ]) ++ [ super.lxc ];
          patches = (attrs.patches or [ ]) ++ [ ../packages/ruby-lxc/initial-cwd-owned-storage.patch ];
        };
      };
    });
  vpsadminosRubyGemConfig = rubyGemConfig.mergeGemConfig super.defaultGemConfig sourceGemConfig;
in
{
  inherit vpsadminosRubyGemConfig;

  ctstartmenu = super.callPackage ../packages/ctstartmenu { };
  osctl = callLocalPackage "osctl" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osctld = callLocalPackage "osctld" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osup = callLocalPackage "osup" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osctl-exporter = callLocalPackage "osctl-exporter" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osctl-exportfs = callLocalPackage "osctl-exportfs" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osctl-image = callLocalPackage "osctl-image" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osctl-oomd = callLocalPackage "osctl-oomd" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osctl-repo = callLocalPackage "osctl-repo" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osctl-env-exec = callLocalPackage "osctl-env-exec" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  osvm = callLocalPackage "osvm" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  svctl = callLocalPackage "svctl" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
  test-runner = callLocalPackage "test-runner" {
    ruby = self.ruby_vpsadminos;
    gemConfig = vpsadminosRubyGemConfig;
  };
}
