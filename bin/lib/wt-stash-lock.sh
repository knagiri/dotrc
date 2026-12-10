# shellcheck shell=bash
# wt-stash-lock.sh -- an exclusive lock on a directory path, made with mkdir
# (no flock, so it works with the BSD userland and bash 3.2 of macOS as well).
#
#   wt_stash_lock_acquire <lock-dir>
#     Creates <lock-dir> and writes this shell's pid ($$) to <lock-dir>/pid.
#     While another holder has it, retries every 0.1 s, for 5 s in all. Returns
#     0 holding the lock, or 1 without it after printing on stderr who holds it.
#     A holder whose pid is not running (neither `kill -0` nor `ps -p` finds it)
#     is stale: its dir is renamed to a unique name next to it -- one rename, so
#     of two shells reclaiming at once only one moves it -- and removed, and the
#     acquire starts over. If what was moved turns out to be a lock taken by a
#     live holder in between, it is renamed back. A holder that is running, or
#     whose pid file is missing or not a number (another shell may be between
#     its mkdir and writing the pid), is never taken over.
#   wt_stash_lock_release
#     Removes the lock if this shell took it and <lock-dir>/pid still names $$.
#     Does nothing otherwise; always returns 0, so it can be called from an
#     EXIT trap, more than once, and before the lock was taken.
#
# No trap is set here. To release on exit, the caller calls
# wt_stash_lock_release from its EXIT trap and turns INT and TERM into an
# `exit`, so that trap runs.

wt_stash_lock_dir=""
wt_stash_lock_held=0

# wt_stash_lock_pid_of <dir>: prints the pid recorded in <dir>/pid, or nothing
# when there is no such file or it does not hold a number.
wt_stash_lock_pid_of() {
  local p=""
  [ -f "$1/pid" ] || return 0
  IFS= read -r p <"$1/pid" 2>/dev/null || true
  case "$p" in '' | *[!0-9]*) return 0 ;; esac
  printf '%s' "$p"
}

# wt_stash_lock_alive <pid>: 0 while the process exists. `kill -0` fails with
# EPERM on another user's process, which is alive all the same, so `ps -p`
# decides then.
wt_stash_lock_alive() {
  kill -0 "$1" 2>/dev/null && return 0
  ps -p "$1" >/dev/null 2>&1
}

# wt_stash_lock_reclaim <dir> <pid>: removes <dir> when it is the stale lock of
# <pid>. Returns 0 when the caller should try mkdir again right away.
wt_stash_lock_reclaim() {
  local dir="$1" dead="$2" aside now
  aside="$dir.stale.$$.$RANDOM"
  mv "$dir" "$aside" 2>/dev/null || return 0 # someone else moved it first
  now="$(wt_stash_lock_pid_of "$aside")"
  if [ "$now" = "$dead" ] || { [ -n "$now" ] && ! wt_stash_lock_alive "$now"; }; then
    rm -rf "$aside"
    return 0
  fi
  # Between our check and the rename, the stale lock was reclaimed and taken
  # again by a holder that is running or has not written its pid yet: what we
  # moved is theirs. Put it back. A test then a rename is not atomic; when a
  # third shell has made the dir by then, mv would move ours into it, so leave
  # it aside and say so.
  if [ ! -e "$dir" ] && mv "$aside" "$dir" 2>/dev/null; then
    return 1
  fi
  echo "${0##*/}: moved the lock of another holder (pid ${now:-not yet written}) aside to $aside by mistake and could not put it back; that holder is no longer excluded." >&2
  return 1
}

wt_stash_lock_acquire() {
  local dir="$1" tries=0 holder
  while :; do
    if mkdir "$dir" 2>/dev/null; then
      wt_stash_lock_dir="$dir"
      wt_stash_lock_held=1
      if ! echo "$$" >"$dir/pid"; then
        wt_stash_lock_release_dir "$dir"
        echo "${0##*/}: could not write $dir/pid; the lock was not taken." >&2
        return 1
      fi
      return 0
    fi
    holder="$(wt_stash_lock_pid_of "$dir")"
    if [ -n "$holder" ] && ! wt_stash_lock_alive "$holder"; then
      if wt_stash_lock_reclaim "$dir" "$holder"; then continue; fi
    fi
    tries=$((tries + 1))
    if [ "$tries" -ge 50 ]; then
      if [ -n "$holder" ]; then
        echo "${0##*/}: the lock $dir is held by pid $holder, which is still running; gave up after 5 s." >&2
      elif [ -d "$dir" ]; then
        echo "${0##*/}: the lock $dir has no readable holder pid; gave up after 5 s. If no git-wt-stash or git-reap-gone is running, remove that directory." >&2
      else
        echo "${0##*/}: could not create the lock $dir; gave up after 5 s." >&2
      fi
      return 1
    fi
    sleep 0.1
  done
}

# wt_stash_lock_release_dir <dir>: removes <dir> as the lock this shell holds.
wt_stash_lock_release_dir() {
  rm -f "$1/pid"
  rmdir "$1" 2>/dev/null
  wt_stash_lock_held=0
  return 0
}

wt_stash_lock_release() {
  [ "$wt_stash_lock_held" = 1 ] || return 0
  if [ "$(wt_stash_lock_pid_of "$wt_stash_lock_dir")" = "$$" ]; then
    wt_stash_lock_release_dir "$wt_stash_lock_dir"
  fi
  wt_stash_lock_held=0
  return 0
}
