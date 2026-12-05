{ lib }:
let
  directory = ./catalog;
  records = builtins.readDir directory;
  # Data validation deliberately uses no package-set imports or source fetches.
  fail = label: throw "Invalid kernel catalog: ${label}";
  fields =
    label: required: optional: value:
    if !builtins.isAttrs value then
      fail "${label} must be an attribute set"
    else if !builtins.all (name: builtins.hasAttr name value) required then
      fail "${label} is missing required fields"
    else if
      !builtins.all (name: builtins.elem name (required ++ optional)) (builtins.attrNames value)
    then
      fail "${label} has unknown fields"
    else
      value;
  matches = pattern: value: builtins.isString value && builtins.match pattern value != null;
  nonempty = value: builtins.isString value && value != "";
  recipe =
    value:
    builtins.isString value
    && (
      value == "v1"
      || (
        builtins.match "[A-Za-z0-9][A-Za-z0-9_-]*" value != null
        && (builtins.readDir ./recipes).${value} or null == "directory"
        && (builtins.readDir (./recipes + "/${value}"))."environment.nix" or null == "regular"
        && (builtins.readDir (./recipes + "/${value}"))."policy.json" or null == "regular"
      )
    );
  patches = value: builtins.isList value && builtins.all builtins.isPath value;
  booleans =
    value: builtins.isAttrs value && builtins.all builtins.isBool (builtins.attrValues value);
  pin =
    label: value:
    let
      checked = fields label [ "rev" "sha256" ] [ "patches" ] value;
    in
    if nonempty checked.rev && nonempty checked.sha256 && patches (checked.patches or [ ]) then
      checked
    else
      fail "${label} requires source pins and local patch paths";
  kernelPatch =
    label: value:
    let
      checked =
        fields label [ "name" "patch" ] [ "extraConfig" "extraStructuredConfig" "features" ]
          value;
    in
    if
      nonempty checked.name
      && builtins.isPath checked.patch
      && builtins.isString (checked.extraConfig or "")
      && builtins.isAttrs (checked.extraStructuredConfig or { })
      && booleans (checked.features or { })
    then
      checked
    else
      fail "${label} is not a native kernel patch record";
  build =
    label: value:
    let
      checked =
        fields label
          [ "nixpkgs" "recipe" "rev" "sha256" "zfs" ]
          [ "features" "structuredExtraConfig" "postConfigPatches" "kernelPatches" ]
          value;
      nixpkgs = fields "${label}.nixpkgs" [ "rev" "narHash" ] [ ] checked.nixpkgs;
      valid =
        matches "[0-9a-f]{40}" nixpkgs.rev
        && matches "sha256-[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=" nixpkgs.narHash
        && recipe checked.recipe
        && nonempty checked.rev
        && nonempty checked.sha256
        && booleans (checked.features or { })
        && builtins.isAttrs (checked.structuredExtraConfig or { })
        && patches (checked.postConfigPatches or [ ])
        && builtins.isList (checked.kernelPatches or [ ]);
    in
    if !valid then
      fail "${label} has an invalid pin, recipe or build field"
    else
      builtins.deepSeq (pin "${label}.zfs" checked.zfs) (
        builtins.deepSeq (map (kernelPatch "${label}.kernelPatches") (checked.kernelPatches or [ ])) checked
      );
  entry =
    version: value:
    let
      checked = fields version [ "dateAdded" "builds" ] [ "keepUntil" ] value;
      builds = checked.builds;
      valid =
        matches "[0-9]{4}-[0-9]{2}-[0-9]{2}" checked.dateAdded
        && (!(checked ? keepUntil) || matches "[0-9]{4}-[0-9]{2}-[0-9]{2}" checked.keepUntil)
        && builtins.isAttrs builds
        && builds ? "1"
        && builtins.all (matches "[1-9][0-9]*") (builtins.attrNames builds);
    in
    if !valid then
      fail "${version} requires dates and canonical positive builds including revision 1"
    else
      builtins.deepSeq (builtins.mapAttrs (
        revision: build "${version}.builds.${revision}"
      ) builds) checked;
  loadRecord =
    file:
    let
      match = builtins.match "((0|[1-9][0-9]*)([.](0|[1-9][0-9]*)){2})[.]nix" file;
    in
    if match == null || records.${file} != "regular" then
      throw "Invalid kernel catalog record: ${file} (expected a regular X.Y.Z.nix file)"
    else
      {
        name = builtins.head match;
        value = entry (builtins.head match) (import (directory + "/${file}") { inherit lib; });
      };
  kernels = builtins.listToAttrs (map loadRecord (builtins.attrNames records));
  pins = builtins.concatLists (
    map (record: map (build: build.nixpkgs) (builtins.attrValues record.builds)) (
      builtins.attrValues kernels
    )
  );
  hashes = builtins.foldl' (
    seen: pin:
    if seen ? ${pin.rev} && seen.${pin.rev} != pin.narHash then
      fail "conflicting nixpkgs hashes for ${pin.rev}"
    else
      seen // { ${pin.rev} = pin.narHash; }
  ) { } pins;
in
{
  stableKernelVersion = "6.12.121";
  unstableKernelVersion = "6.18.49";
  kernels = builtins.deepSeq hashes kernels;
}
