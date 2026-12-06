#!/usr/bin/env bash
# Run inside one script-owned distro container, before measurement limits apply.
set -euo pipefail

if [[ $# != 3 || $3 != /* || $3 == / ]]; then
  echo "usage: $0 ubuntu|arch FAMILY /private/prefix" >&2
  exit 2
fi
distro=$1
family=$2
prefix=$3
. /etc/os-release
case "$distro:$ID" in
  ubuntu:ubuntu|arch:arch) ;;
  *) echo "unexpected container distro: $ID ${VERSION_ID:-}" >&2; exit 2 ;;
esac

case "$family" in
  interfaces|dotnet|hotspot|graal-jvm|native-image|go|node|beam) ;;
  dotnet-regression)
    [[ $distro == ubuntu && ${VERSION_ID:-} == 24.04 ]] || {
      echo 'historical .NET requires Ubuntu 24.04' >&2; exit 2;
    } ;;
  *) echo "unknown runtime family: $family" >&2; exit 2 ;;
esac
[[ $(uname -m) == x86_64 ]] || { echo 'only x86_64 is covered' >&2; exit 2; }
mkdir -p "$prefix"
[[ ! -e $prefix/install.json ]] || { echo 'install prefix already prepared' >&2; exit 2; }

if [[ $distro == ubuntu ]]; then
  packages=(ca-certificates curl python3 gpgv xz-utils tar gcc libc6-dev)
  case "$family" in
    dotnet|dotnet-regression) packages+=(dotnet-sdk-10.0) ;;
    hotspot) packages+=(openjdk-21-jdk-headless openjdk-25-jdk-headless) ;;
    beam) packages+=(erlang-base) ;;
    native-image) packages+=(build-essential zlib1g-dev) ;;
    go)
      if [[ ${VERSION_ID:-} == 24.04 ]]; then
        packages+=(golang-1.26-go)
      else
        packages+=(golang-go)
      fi ;;
    node)
      if [[ ${VERSION_ID:-} != 24.04 ]]; then packages+=(nodejs); fi ;;
  esac
  export DEBIAN_FRONTEND=noninteractive
  apt-get -o Acquire::Retries=2 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 update
  apt-get -o DPkg::Lock::Timeout=60 -o Acquire::Retries=2 -o Acquire::http::Timeout=30 \
    -o Acquire::https::Timeout=30 install -y --no-install-recommends "${packages[@]}"
else
  packages=(ca-certificates curl python gnupg xz tar gcc)
  case "$family" in
    dotnet) packages+=(dotnet-sdk) ;;
    hotspot) packages+=(jdk-openjdk) ;;
    beam) packages+=(erlang-core) ;;
    native-image) packages+=(base-devel zlib) ;;
    go) packages+=(go) ;;
    node) packages+=(nodejs) ;;
  esac
  # A full upgrade is required for a coherent rolling-release package set.
  pacman -Syu --noconfirm --needed "${packages[@]}"
fi

exec python3 "$(dirname "$(readlink -f "$0")")/install/runtime_install.py" "$distro" "$family" "$prefix"
