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
# sleeper records the pid of the runner's subshell that runs it, then outlives the runner
mk sleeper "echo \$PPID >'$tmp/sleeper.ppid'; sleep 1; touch '$tmp/sleeper.done'"
# meet1 and meet2 each wait for the other to have started: they pass only when
# both run at once. alone fails when another one is running.
for i in 1 2; do
  mk "meet$i" "touch '$tmp/met$i'; for _ in \$(seq 100); do [ -e '$tmp/met$((3 - i))' ] && exit 0; sleep 0.05; done; exit 1"
  mk "alone$i" "mkdir '$tmp/busy' || exit 1; sleep 0.2; rmdir '$tmp/busy'"
done
# lines of two outputs must not interleave. Each is far larger than one write of
# cat, without which an unlocked print would not be seen to mix them.
mk many1 'yes aaaaaaaaaaaaaaaaaaaaaaaa | head -n 100000'
mk many2 'yes bbbbbbbbbbbbbbbbbbbbbbbb | head -n 100000'

# Each case takes the runner to test and returns 0 when it behaves as specified.
# The timeout is for a mutant that loops instead of rejecting its arguments.
r() { rc=0; out="$(timeout 20 "$runner" "$@" 2>&1)" || rc=$?; }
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
# The reader starts late: the first print then fills the pipe and is still under way
# when the second file ends, however far apart the two end on a loaded machine.
c_whole_blocks() {
  out="$(timeout 60 "$runner" -j 4 "$tmp/many1.test.sh" "$tmp/many2.test.sh" 2>&1 | { sleep 2; cat; })"
  [ "$(grep -xE 'a{24}|b{24}' <<<"$out" | uniq | wc -l)" -eq 2 ] && [ "$(grep -cxE 'a{24}|b{24}' <<<"$out")" -eq 200000 ]
}
c_inner_jobs() { r -j 4 "$tmp/jobs.test.sh"; grep -qx 'inner=2' <<<"$out" || return 1; r -j 1 "$tmp/jobs.test.sh"; grep -qx 'inner=1' <<<"$out"; }
# with no file given: a copy of the runner beside generated files, one of them in
# its list of long ones. The shards together run each file exactly once.
c_shards() {
  local d="$tmp/set" i seen=""
  rm -rf "$d"; mkdir -p "$d"; cp "$runner" "$d/run.sh"
  for i in a b c d issue-crawl; do echo "echo ran-$i" >"$d/$i.test.sh"; done
  for i in 1 2 3; do
    out="$(timeout 20 "$d/run.sh" -j 2 --shard "$i/3" 2>&1)" || return 1
    [ "$(grep -c '^ran-' <<<"$out")" -le 2 ] || return 1
    seen+="$(grep '^ran-' <<<"$out")"$'\n'
  done
  [ "$(sort <<<"$seen" | grep .)" = $'ran-a\nran-b\nran-c\nran-d\nran-issue-crawl' ]
}
c_usage() {
  local a
  # -j x goes before -j 0: without the check, -j 0 spins until the timeout while -j x fails at once
  for a in "-j" "-j x" "-j 0" "--what" "$tmp/none.test.sh" \
    "--shard" "--shard 0/2" "--shard 3/2" "--shard x" "--shard 2/2 $tmp/good.test.sh"; do
    # shellcheck disable=SC2086  # the words of $a are the arguments
    r $a; [ "$rc" -eq 2 ] || return 1
  done
}
# the runner is stopped while a test runs: nothing of it stays once the test ends
c_term() {
  local pid one="" _
  rm -f "$tmp"/sleeper.ppid "$tmp"/sleeper.done
  "$runner" -j 1 "$tmp/sleeper.test.sh" >/dev/null 2>&1 &
  pid=$!
  for _ in $(seq 100); do [ -s "$tmp/sleeper.ppid" ] && break; sleep 0.05; done
  [ -s "$tmp/sleeper.ppid" ] || { kill "$pid" 2>/dev/null; return 1; }
  one="$(cat "$tmp/sleeper.ppid")"
  kill -TERM "$pid"; wait "$pid" 2>/dev/null
  for _ in $(seq 100); do [ -e "$tmp/sleeper.done" ] && break; sleep 0.05; done
  [ -e "$tmp/sleeper.done" ] || return 1
  for _ in $(seq 100); do kill -0 "$one" 2>/dev/null || return 0; sleep 0.05; done
  kill "$one" 2>/dev/null
  return 1
}

runner="$here/run.sh"
for c in c_all_ok c_failure c_no_result c_parallel c_cap c_whole_blocks c_inner_jobs c_shards c_usage c_term; do
  if "$c"; then echo "ok: $c"; else echo "FAIL: $c rc=$rc out=${out:0:2000}"; fail=1; fi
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
mutant nolock 's/flock 9 && //' c_whole_blocks
mutant dirlock 's|^  ( flock 9 .*$|  until mkdir "$out/print.lock" 2>/dev/null; do sleep 0.05; done; cat "$out/$1.block"|' c_term
mutant allinner 's|^inner=.*; \[|inner=$jobs_max; [|' c_inner_jobs
mutant novalidate '/|| usage$/{/\^\[1-9\]/d;}' c_usage
mutant shardall 's/^  \[ \$((i % shard_n + 1)) .* || files/  files/' c_shards
mutant shardgap 's/i % shard_n + 1/i % (shard_n + 1) + 1/' c_shards
mutant norest 's/^    \[\[ "\$long" == .*$/    :/' c_shards
mutant emptyshard 's/^\[ "\${#files\[@\]}" -gt 0 \] || .*$/:/' c_usage

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
