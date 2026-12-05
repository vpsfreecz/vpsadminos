#!/usr/bin/env bash
set -euo pipefail

# Exercise the prepared grouped build functions, never the producer entrypoint.
prepared=$(realpath "$1")
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export BUILDDIR="$fixture/build tree" TEMPDIR="$fixture/cache tree"
mkdir -p "$BUILDDIR/scripts/mod" "$TEMPDIR"
export SYMVERS_TEST_RECORD="$fixture/modpost-args"
export SYMVERS_TEST_WARN="$fixture/modpost-warn"
export SYMVERS_TEST_EXPECT="$fixture/expected-dependencies"
export SYMVERS_TEST_STATUS=0 SYMVERS_TEST_EMIT=1
export MAKEFLAGS=--no-print-directory
CPUS=2
MAKEVARS=()
OOT_MODULE=
logger() { cat; }
die() { printf 'fixture die: %s\n' "${1:-build failed}" >&2; exit 1; }
load_functions() {
  source <(sed -n '/^run_make_targets() {/,/^build_targets 0$/p' "$1" | sed '$d')
}
load_functions "$prepared"

{
  printf '#!%s\n' "$BASH"
  cat <<'MODPOST'
set -euo pipefail
printf '%s\0' "$@" > "$SYMVERS_TEST_RECORD"
printf '%s\n' "${KBUILD_MODPOST_WARN:-unset}" >> "$SYMVERS_TEST_WARN"
if [[ ${1:-} == -i ]]; then
  cmp "$2" "$SYMVERS_TEST_EXPECT"
  shift 2
fi
[[ "$*" == '-m -o Module.symvers first.o second.o' ]]
if [[ $SYMVERS_TEST_STATUS != 0 ]]; then exit "$SYMVERS_TEST_STATUS"; fi
if [[ $SYMVERS_TEST_EMIT == 1 ]]; then
  printf '0x900\tkernel_new\tvmlinux\tEXPORT_SYMBOL\n' > Module.symvers
  printf '0x901\tone_new\tfs/one\tEXPORT_SYMBOL_GPL\tNEW_NS\n' >> Module.symvers
fi
MODPOST
} > "$BUILDDIR/scripts/mod/modpost"
chmod +x "$BUILDDIR/scripts/mod/modpost"
cat > "$BUILDDIR/Makefile" <<'MAKEFILE'
.PHONY: vmlinux modules fs/one.ko fs/two.ko
MODPOST ?= scripts/mod/modpost
vmlinux:
	@printf '0x900\tkernel_new\tvmlinux\tEXPORT_SYMBOL\n' > Module.symvers
modules:
	@printf 'full modules\n' > full-dispatch
fs/one.ko fs/two.ko &:
	@$(MODPOST) -m -o Module.symvers first.o second.o
MAKEFILE
printf '0x123\tprovider\tdep/provider\tEXPORT_SYMBOL_GPL\tDEP_NS\n' > "$SYMVERS_TEST_EXPECT"
{
  printf '0x001\tkernel_old\tvmlinux\tEXPORT_SYMBOL\n'
  printf '0x002\tone_old\tfs/one\tEXPORT_SYMBOL\tOLD_NS\n'
  printf '0x003\ttwo_old\tfs/two\tEXPORT_SYMBOL\n'
  cat "$SYMVERS_TEST_EXPECT"
} > "$fixture/original"
cp "$fixture/original" "$BUILDDIR/Module.symvers"
cd "$BUILDDIR"
TARGETS=(vmlinux fs/one.ko fs/two.ko)

# The vmlinux goal overwrites the live table. Both phases must retain the full
# prepared snapshot, import only unrebuilt providers and regenerate each output.
build_targets 0
cmp "$fixture/original" "$TEMPDIR/target-Module.symvers"
cmp "$SYMVERS_TEST_EXPECT" "$TEMPDIR/dependency-Module.symvers"
printf '%s\0' -i "$TEMPDIR/dependency-Module.symvers" -m -o Module.symvers first.o second.o > "$fixture/expected-args"
cmp "$fixture/expected-args" "$SYMVERS_TEST_RECORD"
cp Module.symvers "$fixture/expected-merged"
for phase in 1 1; do
  printf 'stale output that must be regenerated\n' >> Module.symvers
  build_targets "$phase"
  cmp "$fixture/expected-merged" Module.symvers
  cmp "$fixture/original" "$TEMPDIR/target-Module.symvers"
done
printf 'unset\n1\n1\n' > "$fixture/expected-warn"
cmp "$fixture/expected-warn" "$SYMVERS_TEST_WARN"
[[ $(grep -c provider Module.symvers) == 1 ]]
! grep -Eq 'kernel_old|one_old|two_old|stale output' Module.symvers

# The delegate itself retains the real modpost's exact argv and exit status.
export SYMVERS_TEST_STATUS=37
status=0
"$TEMPDIR/target-modpost" -m -o Module.symvers first.o second.o || status=$?
[[ $status == 37 ]]
if (build_targets 1) > "$fixture/failed-modpost" 2>&1; then exit 1; fi
[[ ! -e Module.symvers ]]
export SYMVERS_TEST_STATUS=0 SYMVERS_TEST_EMIT=0
if (build_targets 1) > "$fixture/missing-generated" 2>&1; then exit 1; fi
[[ ! -e Module.symvers ]]
export SYMVERS_TEST_EMIT=1
if (build_targets 0) > "$fixture/missing-original" 2>&1; then exit 1; fi
cp "$fixture/original" Module.symvers
if (awk() { return 19; }; build_targets 0) > "$fixture/failed-filter" 2>&1; then exit 1; fi

# Full-module and out-of-tree routes need neither a prepared table nor an
# override. The default unpatched grouping can be supplied for native checks.
rm -f Module.symvers "$TEMPDIR/target-Module.symvers" "$TEMPDIR/dependency-Module.symvers"
TARGETS=(vmlinux modules)
build_targets 0
[[ -f full-dispatch ]]
OOT_MODULE=external.ko
TARGETS=(fs/one.ko fs/two.ko)
build_targets 0
printf '%s\0' -m -o Module.symvers first.o second.o > "$fixture/expected-default-args"
cmp "$fixture/expected-default-args" "$SYMVERS_TEST_RECORD"
[[ ! -e "$TEMPDIR/target-Module.symvers" && ! -e "$TEMPDIR/dependency-Module.symvers" ]]
if [[ $# == 2 ]]; then
  load_functions "$(realpath "$2")"
  OOT_MODULE=
  build_targets 0
  cmp "$fixture/expected-default-args" "$SYMVERS_TEST_RECORD"
fi
printf 'PASS prepared target symvers: phases, owners, CRC/namespace, regeneration, errors and dispatch\n'
