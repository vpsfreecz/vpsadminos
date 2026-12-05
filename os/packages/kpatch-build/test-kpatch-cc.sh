#!/usr/bin/env bash
set -euo pipefail

# Exercise the prepared script's command boundary, without compiling objects.
kpatch_cc=$(realpath "$1")
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
tools="$fixture/selected tools"
decoys="$fixture/decoys"
mkdir -p "$tools" "$decoys"

for tool in gcc clang x86_64-linux-gnu-gcc x86_64-linux-gnu-clang \
  ld ld.lld x86_64-linux-gnu-ld x86_64-linux-gnu-ld.lld other-tool; do
  {
    printf '#!%s\n' "$BASH"
    cat <<'STUB'
printf '%s\0' "$0" "$@" > "$KPATCH_TEST_RECORD"
exit "$KPATCH_TEST_STATUS"
STUB
  } > "$tools/$tool"
  {
    printf '#!%s\n' "$BASH"
    cat <<'DECOY'
touch "$KPATCH_TEST_DECOY"
exit 99
DECOY
  } > "$decoys/$tool"
  chmod +x "$tools/$tool" "$decoys/$tool"
done

case_number=0
new_case() {
  case_number=$((case_number + 1))
  case_dir="$fixture/case-$case_number"
  export KPATCH_GCC_SRCDIR="$case_dir/src"
  export KPATCH_GCC_TEMPDIR="$case_dir/tmp"
  export KPATCH_TEST_RECORD="$case_dir/command"
  export KPATCH_TEST_DECOY="$case_dir/decoy-used"
  export KPATCH_TEST_STATUS=23
  mkdir -p "$KPATCH_GCC_SRCDIR/kernel" "$KPATCH_GCC_TEMPDIR"
}

run_tool() {
  local command=$1 expected_command=$2 status=0
  shift 2
  "$BASH" "$kpatch_cc" "$command" "$@" || status=$?
  [[ $status == "$KPATCH_TEST_STATUS" ]]
  [[ ! -e "$KPATCH_TEST_DECOY" ]]
  printf '%s\0' "$expected_command" "${expected_args[@]}" > "$case_dir/expected-command"
  cmp "$case_dir/expected-command" "$KPATCH_TEST_RECORD"
}

for tool in gcc clang x86_64-linux-gnu-gcc x86_64-linux-gnu-clang; do
  for invocation in absolute basename; do
    new_case
    obj="$KPATCH_GCC_SRCDIR/kernel/test object.o"
    printf 'original object\0contents\n' > "$obj"
    args=(-c 'source with space.c' '-DVALUE=two words' '' -o "$obj")
    expected_args=("${args[@]}")
    if [[ $invocation == absolute ]]; then
      PATH="$decoys:$tools:$PATH" run_tool "$tools/$tool" "$tools/$tool" "${args[@]}"
    else
      PATH="$tools:$decoys:$PATH" run_tool "$tool" "$tools/$tool" "${args[@]}"
    fi
    printf '%s\n' 'kernel/test object.o' > "$case_dir/expected-changed"
    cmp "$case_dir/expected-changed" "$KPATCH_GCC_TEMPDIR/changed_objs"
    cmp "$obj" "$KPATCH_GCC_TEMPDIR/orig/kernel/test object.o"
  done
done

for tool in ld ld.lld x86_64-linux-gnu-ld x86_64-linux-gnu-ld.lld; do
  for invocation in absolute basename; do
    for output in module vmlinux .tmp_vmlinux1; do
      new_case
      if [[ $output == module ]]; then
        obj="$KPATCH_GCC_SRCDIR/kernel/test module.ko"
        printf 'original module\0contents\n' > "$obj"
      else
        obj=$output
      fi
      args=('input with space.o' '' -o "$obj")
      expected_args=("${args[@]}")
      if [[ $output != module ]]; then
        expected_args+=(--warn-unresolved-symbols)
      fi
      if [[ $invocation == absolute ]]; then
        PATH="$decoys:$tools:$PATH" run_tool "$tools/$tool" "$tools/$tool" "${args[@]}"
      else
        PATH="$tools:$decoys:$PATH" run_tool "$tool" "$tools/$tool" "${args[@]}"
      fi
      [[ ! -e "$KPATCH_GCC_TEMPDIR/changed_objs" ]]
      if [[ $output == module ]]; then
        cmp "$obj" "$KPATCH_GCC_TEMPDIR/module/kernel/test module.ko"
      else
        [[ ! -e "$KPATCH_GCC_TEMPDIR/module" ]]
      fi
    done
  done
done

# Preserve both the case exclusions and the recordmcount temporary-file skip.
for excluded in lib/excluded.o kernel/.tmp_mc_test.o; do
  new_case
  obj="$KPATCH_GCC_SRCDIR/$excluded"
  mkdir -p "$(dirname "$obj")"
  printf 'excluded object\n' > "$obj"
  expected_args=(-o "$obj")
  PATH="$decoys:$tools:$PATH" run_tool "$tools/gcc" "$tools/gcc" "${expected_args[@]}"
  [[ ! -e "$KPATCH_GCC_TEMPDIR/changed_objs" && ! -e "$KPATCH_GCC_TEMPDIR/orig" ]]
done

new_case
expected_args=(-o "$KPATCH_GCC_SRCDIR/kernel/unrecognized.o")
PATH="$decoys:$tools:$PATH" run_tool "$tools/other-tool" "$tools/other-tool" "${expected_args[@]}"
[[ ! -e "$KPATCH_GCC_TEMPDIR/changed_objs" && ! -e "$KPATCH_GCC_TEMPDIR/orig" ]]

# The early exec must preserve the same command, arguments and status too.
for tool in gcc ld; do
  new_case
  unset KPATCH_GCC_TEMPDIR
  expected_args=('argument with space' '' -o vmlinux)
  PATH="$decoys:$tools:$PATH" run_tool "$tools/$tool" "$tools/$tool" "${expected_args[@]}"
  [[ ! -e "$case_dir/tmp/changed_objs" && ! -e "$case_dir/tmp/module" ]]
done

printf 'PASS kpatch-cc command recognition and exact execution (%s cases)\n' "$case_number"
