#!/usr/bin/env bash
# Unit tests for bin/lib/wt-stash-lock.sh: the library is sourced and its
# functions are called directly. The scripts that use it (git-wt-stash,
# git-reap-gone) have their own suites.
#
# $WT_STASH_LOCK_LIB overrides the library under test, which is how the
# discrimination check is run (point it at a mutated copy).
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
lib="${WT_STASH_LOCK_LIB:-$here/../bin/lib/wt-stash-lock.sh}"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

ok() { echo "ok: $1"; }
ng() { echo "FAIL: $1"; fail=1; }
check() { # <name> <command...>
  local name="$1"; shift
  if "$@"; then ok "$name"; else ng "$name"; fi
}

# shellcheck source=bin/lib/wt-stash-lock.sh
. "$lib"

sleep 60 & live=$!
sh -c 'exit 0' & dead=$!; wait "$dead"
export LC_ALL=C

# Each case below that waits out the 5 s limit runs in the background, in its
# own subshell, and writes "<rc>" to $tmp/<name>.rc, stderr to $tmp/<name>.err and
# the elapsed whole seconds to $tmp/<name>.secs.
bg() { # <name> <function> <args...>
  local name="$1"; shift
  ( start=$SECONDS; "$@" 2>"$tmp/$name.err"; echo $? >"$tmp/$name.rc"; echo $((SECONDS - start)) >"$tmp/$name.secs" ) &
  bgpids+=($!)
}
bgpids=()
acquire_in_subshell() { ( wt_stash_lock_acquire "$1" ); }

# --- a pid file that is not a number is not a holder to take over ---------------
n=0
for content in 'abc' '' '12x' '1 2'; do
  n=$((n + 1))
  mkdir -p "$tmp/bad$n"
  printf '%s' "$content" >"$tmp/bad$n/pid"
  bg "bad$n" acquire_in_subshell "$tmp/bad$n"
done
mkdir -p "$tmp/nopid" # no pid file at all
bg nopid acquire_in_subshell "$tmp/nopid"

# --- a failed rename of a stale lock must not spin ------------------------------
# The parent dir is not writable, so the stale lock dir cannot be renamed. The
# acquire has to give up after its 5 s, not loop without waiting.
if [ "$(id -u)" -eq 0 ]; then
  echo "skip: no-rename: running as root, chmod does not block the rename"
else
  mkdir -p "$tmp/ro/lock"; echo "$dead" >"$tmp/ro/lock/pid"; chmod a-w "$tmp/ro"
  bg ro timeout 20 bash -c '. "$1"; wt_stash_lock_acquire "$2"' _ "$lib" "$tmp/ro/lock"
fi

# --- a mkdir that fails for another reason than contention says why --------------
bg nodir acquire_in_subshell "$tmp/no/such/parent/lock"

# --- release: only a lock whose pid is ours -------------------------------------
d="$tmp/rel"
wt_stash_lock_acquire "$d"; rc=$?
check "acquire takes a free lock" test "$rc" -eq 0 -a "$(cat "$d/pid")" = "$$"
echo "$live" >"$d/pid"
wt_stash_lock_release; rc=$?
check "release returns 0 when the pid is not ours" test "$rc" -eq 0
check "release does not remove a lock whose pid is not ours" test -d "$d" -a "$(cat "$d/pid")" = "$live"
wt_stash_lock_release; rc=$?
check "release a second time is a no-op returning 0" test "$rc" -eq 0
rm -rf "$d"

wt_stash_lock_acquire "$d"
wt_stash_lock_release
check "release removes the lock it took" test ! -e "$d"
wt_stash_lock_release; rc=$?
check "release again, with nothing held, returns 0" test "$rc" -eq 0

# A dir that cannot be removed is a warning, and the return is still 0.
wt_stash_lock_acquire "$d"
touch "$d/extra"
wt_stash_lock_release 2>"$tmp/rel.err"; rc=$?
err="$(cat "$tmp/rel.err")"
check "release of a dir that cannot be removed returns 0" test "$rc" -eq 0
check "release of a dir that cannot be removed warns and names the dir" bash -c "[[ \$1 == *'could not remove the lock $d'* ]]" _ "$err"
check "release of a dir that cannot be removed resets the held flag" test "$wt_stash_lock_held" -eq 0
rm -rf "$d"

# --- reclaim: a lock that a live holder took in between is put back ---------------
# The pid file names a live process by the time reclaim looks at the moved dir.
d="$tmp/back"; mkdir -p "$d"; echo "$live" >"$d/pid"
wt_stash_lock_reclaim "$d" "$dead" 2>/dev/null; rc=$?
check "reclaim returns 1 for a lock whose pid is alive" test "$rc" -eq 1
check "reclaim puts that lock back" test -d "$d" -a "$(cat "$d/pid" 2>/dev/null)" = "$live"
check "reclaim leaves nothing aside after the put-back" test -z "$(ls -d "$d".stale.* 2>/dev/null)"

# A lock of the dead pid itself is removed (return 0).
d="$tmp/gone"; mkdir -p "$d"; echo "$dead" >"$d/pid"
wt_stash_lock_reclaim "$d" "$dead"; rc=$?
check "reclaim removes the stale lock and returns 0" test "$rc" -eq 0 -a ! -e "$d" -a -z "$(ls -d "$d".stale.* 2>/dev/null)"

# A third shell makes $d between the test and the put-back mv: mv would move
# ours into it. It has to be moved back out, and the warning printed.
d="$tmp/race"; mkdir -p "$d"; echo "$live" >"$d/pid"
# The first mv (dir -> aside) runs in a command substitution; only the put-back
# (aside -> dir) is told apart by its arguments.
mv() {
  case "$1:$2" in "$d".stale.*":$d") mkdir "$d" ;; esac
  command mv "$@"
}
wt_stash_lock_reclaim "$d" "$dead" 2>"$tmp/race.err"; rc=$?
unset -f mv
aside="$(ls -d "$d".stale.* 2>/dev/null)"
check "reclaim with a dir made before the put-back returns 1" test "$rc" -eq 1
check "reclaim with a dir made before the put-back: nothing was moved into it" test -z "$(ls -A "$d")"
check "reclaim with a dir made before the put-back: the lock stays aside" test -n "$aside" -a "$(cat "$aside/pid" 2>/dev/null)" = "$live"
check "reclaim with a dir made before the put-back warns" bash -c "[[ \$(cat '$tmp/race.err') == *'could not put it back'* ]]"

# --- wait for the background cases ----------------------------------------------
wait "${bgpids[@]}"
for i in 1 2 3 4; do
  check "pid file #$i that is not a number is not taken over (acquire gives up, exit 1)" test "$(cat "$tmp/bad$i.rc")" = 1
  check "pid file #$i that is not a number: the dir and its pid file are left" test -d "$tmp/bad$i" -a -f "$tmp/bad$i/pid"
done
check "an empty pid file is left as it was" test ! -s "$tmp/bad2/pid"
check "a missing pid file: acquire gives up with exit 1" test "$(cat "$tmp/nopid.rc")" = 1
check "a missing pid file: the dir is left" test -d "$tmp/nopid"
secs="$(cat "$tmp/nopid.secs")"
check "a missing pid file: acquire waits about 5 s before giving up (took ${secs}s)" test "$secs" -ge 4 -a "$secs" -lt 8
check "no number was read as a holder: the message says there is no readable pid" bash -c "[[ \$(cat '$tmp/bad1.err') == *'no readable holder pid'* ]]"

if [ -f "$tmp/ro.rc" ]; then
  check "a stale lock that cannot be renamed: gives up with exit 1 within the limit (not 124, a hang)" test "$(cat "$tmp/ro.rc")" = 1
  check "a stale lock that cannot be renamed: the message carries mv's error" bash -c "[[ \$(cat '$tmp/ro.err') == *'could not be moved aside'* && \$(cat '$tmp/ro.err') == *'denied'* ]]"
  check "a stale lock that cannot be renamed: the lock dir is left" test -d "$tmp/ro/lock"
  chmod u+w "$tmp/ro"
fi

check "a mkdir that fails for another reason: gives up with exit 1" test "$(cat "$tmp/nodir.rc")" = 1
check "a mkdir that fails for another reason: the message carries mkdir's error" bash -c "[[ \$(cat '$tmp/nodir.err') == *'No such file'* ]]"

kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
[ "$fail" -eq 0 ] && echo "all ok" || echo "some FAILED"
exit "$fail"
