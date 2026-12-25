#!/usr/bin/env bash
# Tests for test/run.sh, run on small generated test files.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

mk() { printf '%s\n' "$2" >"$tmp/$1.test.sh"; }
mk good 'echo "good out"; echo "good err" >&2'
mk bad 'echo "bad out"; exit 7'
mk killer 'kill -9 "$PPID"'
mk jobs 'echo "inner=$TEST_MUTANT_JOBS"'
# meet1 and meet2 each wait for the other to have started: they pass only when
# both run at once. alone fails when another one is running.
for i in 1 2; do
  mk "meet$i" "touch '$tmp/met$i'; for _ in \$(seq 100); do [ -e '$tmp/met$((3 - i))' ] && exit 0; sleep 0.05; done; exit 1"
  mk "alone$i" "mkdir '$tmp/busy' || exit 1; sleep 0.2; rmdir '$tmp/busy'"
done
# lines of two outputs must not interleave
mk many1 'for i in $(seq 200); do echo a; done'
mk many2 'for i in $(seq 200); do echo b; done'

# Each case takes the runner to test and returns 0 when it behaves as specified.
r() { rc=0; out="$("$runner" "$@" 2>&1)" || rc=$?; }
c_all_ok() { r -j 2 "$tmp/good.test.sh"; [ "$rc" -eq 0 ] && grep -qx 'good out' <<<"$out" && grep -qx 'good err' <<<"$out"; }
# a failure in the middle: the others still run, its name, code and output are shown
c_failure() {
  r -j 1 "$tmp/bad.test.sh" "$tmp/good.test.sh"
  [ "$rc" -eq 1 ] && grep -q '^=== bad.test.sh .* FAILED rc=7$' <<<"$out" && grep -qx 'bad out' <<<"$out" \
    && grep -qx 'good out' <<<"$out" && grep -qxF 'FAILED: bad.test.sh (rc=7)' <<<"$out" \
    && ! grep -q '^FAILED: good' <<<"$out"
}
c_no_result() { r -j 1 "$tmp/killer.test.sh"; [ "$rc" -eq 1 ] && grep -qF 'FAILED: killer.test.sh (rc=none)' <<<"$out"; }
c_parallel() { rm -f "$tmp"/met?; r -j 2 "$tmp/meet1.test.sh" "$tmp/meet2.test.sh"; [ "$rc" -eq 0 ]; }
c_cap() { r -j 1 "$tmp/alone1.test.sh" "$tmp/alone2.test.sh"; [ "$rc" -eq 0 ]; }
c_whole_blocks() {
  r -j 4 "$tmp/many1.test.sh" "$tmp/many2.test.sh"
  [ "$(grep -xE 'a|b' <<<"$out" | uniq | wc -l)" -eq 2 ] && [ "$(grep -cxE 'a|b' <<<"$out")" -eq 400 ]
}
c_inner_jobs() { r -j 4 "$tmp/jobs.test.sh"; grep -qx 'inner=2' <<<"$out" || return 1; r -j 1 "$tmp/jobs.test.sh"; grep -qx 'inner=1' <<<"$out"; }
c_usage() {
  local a
  for a in "-j" "-j 0" "-j x" "--what" "$tmp/none.test.sh"; do
    # shellcheck disable=SC2086  # the words of $a are the arguments
    r $a; [ "$rc" -eq 2 ] || return 1
  done
}

runner="$here/run.sh"
for c in c_all_ok c_failure c_no_result c_parallel c_cap c_whole_blocks c_inner_jobs c_usage; do
  if "$c"; then echo "ok: $c"; else echo "FAIL: $c rc=$rc out=$out"; fail=1; fi
done

# Discrimination: each mutant must break the case that covers it.
mutant() { # mutant <name> <sed expression> <case>
  runner="$tmp/run-$1.sh"
  # shellcheck disable=SC2154  # mutate_err is set by mutate_file
  if ! mutate_file "$here/run.sh" "$runner" "$2"; then echo "FAIL: mutant $1: $mutate_err"; fail=1; return; fi
  chmod +x "$runner"
  if "$3"; then echo "FAIL: mutant $1 still passes $3"; fail=1; else echo "ok: mutant $1 breaks $3"; fi
}
mutant rcignored '/ || rc=\$?$/s/ || rc=\$?$/ || true/' c_failure
mutant exitzero 's/; exit 1; }$/; exit 0; }/' c_failure
mutant noresultok 's/\[ "\$rc" = 0 \] ||/[ "${rc:-0}" = 0 ] ||/' c_no_result
mutant serial 's/-ge "\$workers" \]/-ge 1 ]/' c_parallel
mutant nocap 's/-ge "\$workers" \]/-ge 99 ]/' c_cap

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
