{
  pkgs,
  inputs,
  source,
  testFramework,
  # The focused driver can supply real content variants prepared before eval.
  variantSources ? { },
}:
let
  inherit (pkgs) lib;
  system = pkgs.stdenv.hostPlatform.system;
  helper = import ../os/packages/ruby-source-gem-config.nix { inherit lib; };
  packageNames = [
    "osctl"
    "osctld"
    "osctl-exporter"
    "osctl-exportfs"
    "osctl-image"
    "osctl-oomd"
    "osctl-repo"
    "osup"
    "osvm"
    "svctl"
    "test-runner"
    "osctl-env-exec"
  ];
  gemNames = [ "libosctl" ] ++ packageNames;
  gemDirectory = name: if name == "osctl-env-exec" then "tools/osctl-env-exec" else name;
  gemDeclarations = lib.genAttrs gemNames (name: {
    version = "${lib.removeSuffix "\n" (builtins.readFile (source + "/.version"))}.0";
    gemDir = gemDirectory name;
  });
  gemSources =
    root:
    lib.mapAttrs (_: config: (config { }).src) (
      helper.mkGemConfig {
        repoPath = root;
        sharedFiles = [ ".ruby-version" ];
        gems = gemDeclarations;
      }
    );
  unrelatedSource = lib.cleanSourceWith {
    name = "ruby-isolation-unrelated-source";
    src = toString source;
    filter = path: _: toString path != "${toString source}/os/configs/iso.nix";
  };
  makeSystem =
    root: dependency: modules:
    import (root + "/os") {
      inherit system;
      importedPkgs = pkgs;
      configuration = null;
      inherit (inputs) ruby-lxc;
      netlinkrb = dependency;
      modules = [
        testFramework.sourceVersionModule
        {
          system.stateVersion = "26.05";
          boot.zfs.pools = { };
          osctl.oomd.enable = true;
        }
      ]
      ++ modules;
    };
  serviceNames = [
    "osctld"
    "osctl-oomd"
  ];
  identity = package: {
    drv = builtins.unsafeDiscardStringContext package.drvPath;
    out = builtins.unsafeDiscardStringContext package.outPath;
  };
  describeSystem = system: {
    packages = lib.genAttrs packageNames (name: identity system.pkgs.${name});
    configuration = builtins.unsafeDiscardStringContext system.config.system.build.etc.drvPath;
    services = lib.genAttrs serviceNames (name: {
      run = system.config.environment.etc."runit/services/${name}/run".source;
      identity = identity system.config.environment.etc."runit/services/${name}/run".source;
      config = {
        inherit (system.config.runit.services.${name}) onChange reloadMethod;
        restartTriggers = map toString (lib.flatten system.config.runit.services.${name}.restartTriggers);
      };
    });
  };
  baselineSystem = makeSystem source inputs.netlinkrb [ ];
  baseline = describeSystem baselineSystem;
  configVariant = describeSystem (
    makeSystem source inputs.netlinkrb [
      { environment.etc.ruby-isolation-unrelated.text = "unrelated configuration\n"; }
    ]
  );
  sourceVariant = describeSystem (makeSystem (toString unrelatedSource) inputs.netlinkrb [ ]);
  positive =
    candidate:
    assert lib.assertMsg (
      candidate.packages == baseline.packages
    ) "unrelated change rebuilt a local Ruby package";
    assert lib.assertMsg (
      candidate.services == baseline.services
    ) "unrelated change changed a local-gem service";
    candidate // { restart = [ ]; };
  comparisons = {
    unrelated-config =
      assert configVariant.configuration != baseline.configuration;
      positive configVariant;
    unrelated-source = positive sourceVariant;
  }
  // lib.mapAttrs (
    _: variant:
    let
      candidate = describeSystem (makeSystem variant.source (variant.netlinkrb or inputs.netlinkrb) [ ]);
    in
    assert lib.all (name: candidate.packages.${name} != baseline.packages.${name}) variant.affected;
    assert lib.all (name: candidate.packages.${name} == baseline.packages.${name}) variant.unaffected;
    candidate // { inherit (variant) restart; }
  ) variantSources;
  baselineSources = gemSources source;
  variantGemSources = gemSources (toString unrelatedSource);
  assertions = map (
    name:
    lib.assertMsg (
      toString baselineSources.${name} == toString variantGemSources.${name}
    ) "${name}: unrelated source changed filtered gem"
  ) gemNames;
  fixture =
    directory:
    helper.mkGemConfig {
      repoPath = ./ruby-source-gem-isolation/fixtures + "/${directory}";
      sharedFiles = [ ".ruby-version" ];
      gems = {
        alpha = {
          version = "1";
          extraFiles = [ "extra.txt" ];
        };
        beta = {
          version = "1";
          gemDir = "tools/beta";
        };
      };
    };
  fixtureSource = directory: name: toString ((fixture directory).${name} { }).src;
  directAssertions = [
    (builtins.pathExists (fixtureSource "baseline" "alpha" + "/extra.txt"))
    (!(builtins.pathExists (fixtureSource "baseline" "alpha" + "/unrelated.conf")))
    (fixtureSource "baseline" "alpha" == fixtureSource "unrelated" "alpha")
    (fixtureSource "baseline" "beta" == fixtureSource "unrelated" "beta")
    (fixtureSource "baseline" "alpha" != fixtureSource "gem-change" "alpha")
    (fixtureSource "baseline" "beta" == fixtureSource "gem-change" "beta")
    (fixtureSource "baseline" "alpha" != fixtureSource "shared-change" "alpha")
    (fixtureSource "baseline" "beta" != fixtureSource "shared-change" "beta")
  ];
  rejects =
    sharedFiles:
    !(builtins.tryEval (
      toString
        (
          (helper.mkGemConfig {
            repoPath = ./ruby-source-gem-isolation/fixtures/baseline;
            inherit sharedFiles;
            gems.alpha.version = "1";
          }).alpha
            { }
        ).src
    )).success;
  refusalAssertions = map rejects [
    [ "../extra.txt" ]
    [ "/extra.txt" ]
    [ "missing" ]
    [ "alpha" ]
    [ "" ]
    [ "./extra.txt" ]
  ];
  wholeSource =
    (
      (helper.mkGemConfig {
        repoPath = ./ruby-source-gem-isolation/fixtures/baseline;
        gems.whole = {
          version = "1";
          gemDir = ".";
        };
      }).whole
        { }
    ).src;
  subtreeFiles =
    root:
    lib.concatMap (
      name:
      let
        path = root + "/${name}";
      in
      [ name ]
      ++ lib.optionals (builtins.readFileType path == "directory") (
        map (child: "${name}/${child}") (subtreeFiles path)
      )
    ) (builtins.attrNames (builtins.readDir root));
  sourcesManifest = pkgs.writeText "ruby-source-manifests.json" (
    builtins.toJSON (
      lib.mapAttrs (name: src: {
        root = toString src;
        gemDir = gemDirectory name;
        files = subtreeFiles (source + "/${gemDirectory name}");
      }) baselineSources
    )
  );
  manifest = pkgs.writeText "ruby-source-isolation.json" (
    builtins.toJSON { inherit baseline comparisons; }
  );
in
assert builtins.pathExists (source + "/os/configs/iso.nix");
assert !(builtins.pathExists (unrelatedSource + "/os/configs/iso.nix"));
assert lib.all (value: value) (directAssertions ++ refusalAssertions);
assert builtins.pathExists (wholeSource + "/unrelated.conf");
builtins.deepSeq assertions (
  pkgs.runCommand "ruby-source-gem-isolation"
    {
      nativeBuildInputs = [ pkgs.ruby ];
      passthru.evaluation = { inherit baseline comparisons; };
    }
    ''
              mkdir -p "$out"
              ruby ${./ruby-source-gem-isolation/restart.rb} \
                ${../os/modules/system/activation/switch-to-configuration.rb} ${manifest} > "$out/restarts.log"
              ruby ${./ruby-source-gem-isolation/sources.rb} ${sourcesManifest} > "$out/sources.log"
          export GEM_HOME=${baselineSystem.pkgs.osctld.basicEnv}/${baselineSystem.pkgs.ruby_vpsadminos.gemPath}
          export GEM_PATH="$GEM_HOME"
      ${baselineSystem.pkgs.ruby_vpsadminos}/bin/ruby -r libosctl/native -r osctld/native -r lxc -e 'puts "native extensions loaded"' > "$out/native.log"
          ${baselineSystem.pkgs.osctl}/bin/osctl --help > "$out/osctl-help.log"
          ${baselineSystem.pkgs.osctl-exportfs}/bin/osctl-exportfs --help > "$out/exportfs-help.log"
          cp ${manifest} "$out/identities.json"
    ''
)
