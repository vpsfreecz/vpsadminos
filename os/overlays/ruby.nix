self: super:
let
  ruby_vpsadminos = super.ruby_3_4.overrideAttrs (oldAttrs: rec {
    # Keep libosctl's timer controls for restricted namespace operations.
    # Create and enter PID namespaces inside Ruby's fork lifecycle.
    # Restore the parent before restarting threads or releasing the child.
    # See ../packages/ruby/README.md.
    patches = oldAttrs.patches ++ [ ../packages/ruby/namespace-support.patch ];

    # Workaround for these warning messages:
    #
    #   Ignoring debug-1.9.2 because its extensions are not built. Try: gem pristine debug --version 1.9.2
    #   Ignoring racc-1.7.3 because its extensions are not built. Try: gem pristine racc --version 1.7.3
    #   Ignoring rbs-3.4.0 because its extensions are not built. Try: gem pristine rbs --version 3.4.0
    postFixup = ''
      rm $out/lib/ruby/gems/*/specifications/{debug*,rbs*,racc*}.gemspec
    '';
  });
in
{
  inherit ruby_vpsadminos;

  defaultGemConfig = super.callPackage (
    { lib, apparmor-parser }:

    lib.mergeAttrs super.defaultGemConfig {
      osctld = attrs: {
        buildInputs = [ apparmor-parser ];
      };
    }
  ) { };

  bundix = super.bundix.overrideAttrs (oldAttrs: rec {
    name = "bundix-${version}";
    version = "master-1b7df693";
    src = super.fetchFromGitHub {
      owner = "nix-community";
      repo = "bundix";
      rev = "1b7df693f9660b4c27b16770b096094954c4aa9b";
      sha256 = "sha256-zJQKsC9sId+ui2wZ0nUaDRP1SmzrNTWoDJxUdLoATqI=";
    };
  });

  osBundlerApp = super.callPackage ../packages/os-bundler-app { };
}
