{
  lib,
  pkgs,
  nixpkgsNode,
  flakeLock,
  vpsadminosGithubRev ? null,
  includeImpermanence ? false,
}:
if vpsadminosGithubRev == null then
  null
else
  let
    sourceRoot = flakeLock.nodes.${flakeLock.root};
    nodeName = name: if name == flakeLock.root then "vpsadminos" else "vpsadminos-${name}";
    # Follows paths are relative to the source root, now embedded as vpsadminos.
    inputEdge = input: if builtins.isList input then [ "vpsadminos" ] ++ input else nodeName input;
    sourceNodes = lib.mapAttrs' (name: node: {
      name = nodeName name;
      value =
        node
        // lib.optionalAttrs (node ? inputs) {
          inputs = lib.mapAttrs (_: inputEdge) node.inputs;
        };
    }) (builtins.removeAttrs flakeLock.nodes [ flakeLock.root ]);
  in
  pkgs.writeText "flake.lock" (
    builtins.toJSON {
      version = flakeLock.version;
      root = "root";
      nodes = sourceNodes // {
        root.inputs = {
          nixpkgs = "nixpkgs";
          vpsadminos = "vpsadminos";
        }
        // lib.optionalAttrs includeImpermanence {
          impermanence = inputEdge sourceRoot.inputs.impermanence;
        };
        nixpkgs = {
          inherit (nixpkgsNode) locked original;
        };
        vpsadminos = {
          inputs = lib.mapAttrs (_: inputEdge) sourceRoot.inputs;
          locked = {
            owner = "vpsfreecz";
            repo = "vpsadminos";
            rev = vpsadminosGithubRev;
            type = "github";
          };
          original = {
            owner = "vpsfreecz";
            repo = "vpsadminos";
            type = "github";
          };
        };
      };
    }
  )
