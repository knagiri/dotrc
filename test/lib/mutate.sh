# shellcheck shell=bash
#
# mutate.sh -- write a mutant of a file with sed, refusing a mutant that is not one.
#
#   mutate_file <src> <dst> <sed args...>
#
# Runs `sed <sed args...> <src> >dst` and returns 0 only when the mutant is a real
# change: sed exited 0, <dst> is not empty and <dst> differs from <src>. Otherwise
# it returns 1 and leaves the cause in $mutate_err (one line, for the caller's
# FAIL message). On success $mutate_err is empty.
#
# Why each check: a sed that matched nothing writes a copy of <src>, which makes
# the check run against the mutant a no-op. A sed that fails (a bad expression)
# or deletes every line writes an empty <dst>; that differs from <src> and an
# empty file passes `bash -n`, so without the first two checks it would count as
# a mutant, and the check run against it fails for a reason other than the
# mutation ("caught").

# shellcheck disable=SC2034  # read by the caller
mutate_err=""

mutate_file() {
  local src="$1" dst="$2" rc=0
  shift 2
  mutate_err=""
  sed "$@" "$src" >"$dst" || rc=$?
  if [ "$rc" -ne 0 ]; then
    mutate_err="sed failed (rc=$rc); the mutant was not written"
  elif [ ! -s "$dst" ]; then
    mutate_err="the mutant is empty; it would be caught for the wrong reason"
  elif cmp -s "$src" "$dst"; then
    mutate_err="the mutant is identical; the check is a no-op"
  else
    return 0
  fi
  return 1
}
