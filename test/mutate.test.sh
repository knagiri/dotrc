#!/usr/bin/env bash
# Tests for test/lib/mutate.sh (mutate_file): a real mutant is accepted; a sed
# that fails, one that empties the file and one that matches nothing are each
# refused with their own reason. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
lib="$here/lib/mutate.sh"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT
src="$tmp/src.sh"
printf 'echo one\necho two\n' >"$src"

# check_lib <mutate.sh to test>: 0 when it behaves as its header says. Each case
# runs in a child bash so a mutant that exits cannot end this script.
try() {  # try <lib> <sed args...> -> "<rc> <mutate_err>"
  local l="$1"; shift
  bash -c '. "$1"; shift; rc=0; mutate_file "$@" || rc=$?; printf "%s %s\n" "$rc" "$mutate_err"' \
    _ "$l" "$src" "$tmp/dst" "$@" 2>/dev/null
}
check_lib() {
  local l="$1" r
  r="$(try "$l" 's/one/ONE/')"
  [ "$r" = "0 " ] && grep -qx 'echo ONE' "$tmp/dst" || { echo "  (real mutant: $r)"; return 1; }
  r="$(try "$l" 's/[/x/')"
  [[ "$r" == "1 sed failed"* ]] || { echo "  (failed sed: $r)"; return 1; }
  r="$(try "$l" 'd')"
  [[ "$r" == "1 the mutant is empty"* ]] || { echo "  (empty: $r)"; return 1; }
  r="$(try "$l" 's/nothing/x/')"
  [[ "$r" == "1 the mutant is identical"* ]] || { echo "  (no-op: $r)"; return 1; }
  # several sed arguments are passed through
  r="$(try "$l" -e 's/one/ONE/' -e 's/two/TWO/')"
  [ "$r" = "0 " ] && grep -qx 'echo TWO' "$tmp/dst" || { echo "  (two -e: $r)"; return 1; }
}

if check_lib "$lib"; then echo "ok: mutate_file accepts a real mutant and refuses failed, empty and no-op ones"
else echo "FAIL: mutate_file"; fail=1; fi

# Discrimination (evidence-over-guesswork §4): each check of mutate_file is
# removed in turn and check_lib must fail. The mutants are written with the
# real mutate_file, so a mutant that is no mutant is reported too.
# shellcheck source=test/lib/mutate.sh
. "$lib"
mutant() {  # mutant <name> <sed expression>
  local m="$tmp/mutant-$1.sh"
  if ! mutate_file "$lib" "$m" "$2"; then echo "FAIL: mutant '$1': $mutate_err"; fail=1
  elif ! check_lib "$m" >/dev/null; then echo "ok: mutant '$1' is caught"
  else echo "FAIL: mutant '$1' still passes"; fail=1; fi
}
mutant nosedrc 's/^  if \[ "\$rc" -ne 0 \]; then$/  if false; then/'
mutant noempty 's/^  elif \[ ! -s "\$dst" \]; then$/  elif false; then/'
mutant nocmp 's/^  elif cmp -s "\$src" "\$dst"; then$/  elif false; then/'
mutant noargs 's/^  sed "\$@" "\$src"/  sed "$1" "$src"/'

exit "$fail"
