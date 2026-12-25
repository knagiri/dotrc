#!/usr/bin/env bash
# run.sh -- run test files in parallel and report each one's result and time.
#
#   test/run.sh [-j <jobs>] [<test-file>...]
#
# Without files, runs every test/*.test.sh. <jobs> (default: half of the CPUs, at
# least 1) caps how many tests run at once. Half of it is offered to a test file
# that can split itself, as TEST_MUTANT_JOBS, and the number of files run at once
# is lowered to match, so the total stays within <jobs> as long as at most one
# file that splits itself runs at a time.
#
# A file's output (stdout and stderr) is printed in one piece when it ends, under
# a line `=== <name> (<seconds>s) ok|FAILED rc=<n>`, so outputs do not interleave.
# Every file is run even after one failed. At the end come the slowest files and
# the names of the failed ones.
#
# Exit codes: 0 every file exited 0; 1 at least one did not, or left no result;
# 2 bad usage (nothing was run).
set -u

here="$(cd "$(dirname "$0")" && pwd)"
usage() { echo "usage: test/run.sh [-j <jobs>] [<test-file>...]" >&2; exit 2; }

jobs_max=$(( $(nproc) / 2 )); [ "$jobs_max" -ge 1 ] || jobs_max=1
while [ $# -gt 0 ]; do
  case "$1" in
    -j) [ $# -ge 2 ] || usage; jobs_max="$2"; shift 2 ;;
    --) shift; break ;;
    -*) usage ;;
    *) break ;;
  esac
done
[[ "$jobs_max" =~ ^[1-9][0-9]*$ ]] || usage

if [ $# -gt 0 ]; then
  files=("$@")
else
  files=("$here"/*.test.sh)
  # The longest one goes first, so that it does not start last and run alone.
  long="$here/review-pr-state.test.sh"
  if [ -f "$long" ]; then
    rest=()
    for f in "${files[@]}"; do [ "$f" = "$long" ] || rest+=("$f"); done
    files=("$long" "${rest[@]}")
  fi
fi
for f in "${files[@]}"; do
  [ -f "$f" ] || { echo "run.sh: no such test file: $f" >&2; exit 2; }
done

inner=$(( jobs_max / 2 )); [ "$inner" -ge 1 ] || inner=1
workers=$(( jobs_max - inner + 1 ))
export TEST_MUTANT_JOBS="$inner"

out="$(mktemp -d)" || { echo "run.sh: mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$out"' EXIT

run_one() { # run_one <index> <file>
  local rc=0 start=$SECONDS state=ok
  bash "$2" >"$out/$1.log" 2>&1 </dev/null || rc=$?
  [ "$rc" -eq 0 ] || state=FAILED
  echo "$rc $((SECONDS - start))" >"$out/$1.res"
  # Built first and written by one cat, under a flock: two files ending together
  # must not mix their lines. The kernel drops the lock when its holder dies, and
  # once $out is gone (run.sh was stopped) the open fails instead of looping.
  { echo "=== $(basename "$2") ($((SECONDS - start))s) $state rc=$rc"; cat "$out/$1.log"; } >"$out/$1.block"
  ( flock 9 && cat "$out/$1.block" ) 9>"$out/print.lock"
}

total=$SECONDS
for i in "${!files[@]}"; do
  while [ "$(jobs -rp | wc -l)" -ge "$workers" ]; do wait -n || true; done
  run_one "$i" "${files[$i]}" &
done
wait

failed=()
: >"$out/times"
for i in "${!files[@]}"; do
  name="$(basename "${files[$i]}")" rc="" secs=""
  [ ! -f "$out/$i.res" ] || read -r rc secs <"$out/$i.res"
  [ "$rc" = 0 ] || failed+=("$name (rc=${rc:-none})")
  echo "${secs:-?}s $name" >>"$out/times"
done
echo "=== slowest"
sort -rn "$out/times" | head -n 10
echo "=== ${#files[@]} files in $((SECONDS - total))s, ${#failed[@]} failed (-j $jobs_max)"
[ "${#failed[@]}" -eq 0 ] || { printf 'FAILED: %s\n' "${failed[@]}"; exit 1; }
