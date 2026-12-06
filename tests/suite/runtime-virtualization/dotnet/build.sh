#!/usr/bin/env bash
set -euo pipefail

if (( $# < 4 )); then
  echo 'usage: build.sh SDK_HOST SOURCE_DIRECTORY BUILD_DIRECTORY RUNTIME_VERSION...' >&2
  exit 2
fi

sdk_host=$1
source_directory=$2
build_directory=$3
shift 3

# Only numeric stable runtime versions belong in framework names or JSON. All
# versions share one target framework, so historical .11/.12 use the same DLL.
framework_version=${1%.*}
for version in "$@"; do
  if [[ ! $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ${version%.*} != "$framework_version" ]]; then
    echo "runtime versions must be stable patches of one framework: $version" >&2
    exit 2
  fi
done

mkdir -p "$build_directory/project" "$build_directory/output" "$build_directory/config"
cp "$source_directory/RuntimeProbe.cs" "$source_directory/RuntimeProbe.csproj" \
  "$source_directory/NuGet.Config" "$build_directory/project/"

export DOTNET_CLI_HOME="$build_directory/dotnet-home"
export DOTNET_CLI_TELEMETRY_OPTOUT=1
export DOTNET_SKIP_FIRST_TIME_EXPERIENCE=1
export DOTNET_NOLOGO=1
export NUGET_PACKAGES="$build_directory/nuget-packages"
export NUGET_HTTP_CACHE_PATH="$build_directory/nuget-http-cache"

cd "$build_directory/project"
"$sdk_host" --info
# This project has no PackageReference. Cleared sources make missing distro
# reference packs a build/setup failure instead of fetching an implicit input.
"$sdk_host" restore RuntimeProbe.csproj --configfile NuGet.Config \
  -p:TargetFramework="net$framework_version" -p:NuGetAudit=false
"$sdk_host" build RuntimeProbe.csproj --no-restore --configuration Release \
  --output "$build_directory/output" -p:TargetFramework="net$framework_version"

for version in "$@"; do
  for mode in default server workstation; do
    properties='{}'
    case "$mode" in
      server) properties='{"System.GC.Server":true}' ;;
      workstation) properties='{"System.GC.Server":false}' ;;
    esac
    printf '{"runtimeOptions":{"tfm":"net%s","framework":{"name":"Microsoft.NETCore.App","version":"%s"},"rollForward":"Disable","configProperties":%s}}\n' \
      "$framework_version" "$version" "$properties" \
      > "$build_directory/config/$version-$mode.runtimeconfig.json"
  done
done
