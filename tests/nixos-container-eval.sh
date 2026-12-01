#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

. image-scripts/include/nixos.sh
for route in 26.11:26_11 unstable:unstable; do
  if [[ "$(nixos-template-channel "nixos-${route%:*}")" != "${route#*:}" ]]; then
    echo "Wrong template channel for nixos-${route%:*}" >&2
    exit 1
  fi
done
for channel in nixos-25.11 nixos-26.05 nixos-99.99; do
  if nixos-template-channel "$channel"; then
    echo "Unsupported NixOS image channel $channel unexpectedly succeeded" >&2
    exit 1
  fi
done

nix eval "$@" --impure --json --file tests/nixos-container-modules-eval.nix
nix eval "$@" --impure --json --file tests/nixos-container-templates-eval.nix
nix eval "$@" --impure --json --file tests/nixos-container-standalone-eval.nix
nix eval "$@" --impure --raw --file tests/nixos-container-image-repository-eval.nix

error_log=$(mktemp)
trap 'rm -f "$error_log"' EXIT
for release in 21.11 99.99 26_05 26_11 unstable ''; do
  if nix eval "$@" --impure --json --file tests/nixos-container-unsupported-eval.nix \
    --apply "select: select \"$release\"" 2>"$error_log"; then
    echo "Unsupported release $release unexpectedly succeeded" >&2
    exit 1
  fi
  error_text=$(cat "$error_log")
  for expected in \
    "unsupported stable NixOS release '$release'" \
    'Known stable releases: 22.11, 23.05, 23.11, 24.05, 24.11, 25.05, 25.11, 26.05, 26.11' \
    'Update the vpsadminos input' \
    'nixosModules.containerUnstable'; do
    if [[ "$error_text" != *"$expected"* ]]; then
      cat "$error_log" >&2
      echo "Missing unsupported-release guidance: $expected" >&2
      exit 1
    fi
  done
done
