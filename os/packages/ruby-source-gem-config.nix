{ lib }:

let
  mkSourceRoot = subdir: if subdir == "." then "source" else "source/${subdir}";

  mkGemConfig =
    {
      repoPath,
      gems,
      sharedFiles ? [ ],
    }:
    lib.mapAttrs (
      name:
      {
        version,
        gemDir ? name,
        extraFiles ? [ ],
        extraConfig ? (_: { }),
      }:
      attrs:
      let
        sourceRoot = mkSourceRoot gemDir;
        relativePath = path: lib.removePrefix "${toString repoPath}/" (toString path);
        validRelativePath =
          path:
          builtins.isString path
          && path != ""
          && lib.all (part: part != "" && part != "." && part != "..") (lib.splitString "/" path);
        requiredFiles = sharedFiles ++ extraFiles;
        validFile =
          path:
          validRelativePath path
          && builtins.pathExists (repoPath + "/${path}")
          && builtins.readFileType (repoPath + "/${path}") == "regular";
        filteredSource =
          assert lib.assertMsg (
            gemDir == "."
            || (
              validRelativePath gemDir
              && builtins.pathExists (repoPath + "/${gemDir}")
              && builtins.readFileType (repoPath + "/${gemDir}") == "directory"
            )
          ) "ruby source gem ${name}: gemDir must name an existing relative directory";
          assert lib.assertMsg (lib.all validFile requiredFiles)
            "ruby source gem ${name}: sharedFiles/extraFiles must name existing relative files";
          lib.cleanSourceWith {
            # A whole-repository hash in this name would undo the isolation.
            name = "ruby-${name}-source";
            # Resolve a caller's source filter before using repository-relative
            # paths; cleanSourceWith otherwise composes against its original root.
            src = toString repoPath;
            filter =
              path: type:
              let
                relative = relativePath path;
              in
              gemDir == "."
              || toString path == toString repoPath
              || relative == gemDir
              || lib.hasPrefix "${gemDir}/" relative
              || lib.any (
                selected: relative == selected || (type == "directory" && lib.hasPrefix "${relative}/" selected)
              ) ([ gemDir ] ++ requiredFiles);
          };
      in
      attrs
      // {
        inherit version;

        source = {
          type = "gem";
        };

        src = filteredSource;
        dontBuild = false;

        unpackPhase = ''
          runHook preUnpack

          mkdir source
          cp -a "$src/." source/
          chmod -R u+w source
          sourceRoot=${sourceRoot}

          runHook postUnpack
        '';
      }
      // extraConfig attrs
    ) gems;

  mergeGemConfig =
    base: overrides:
    base
    // lib.mapAttrs (
      name: override: attrs:
      let
        baseAttrs = if base ? ${name} then attrs // base.${name} attrs else attrs;
      in
      baseAttrs // override baseAttrs
    ) overrides;
in
{
  inherit mkGemConfig mergeGemConfig;
}
