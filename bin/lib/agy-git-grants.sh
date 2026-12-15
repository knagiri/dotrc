# shellcheck shell=bash
#
# agy-git-grants.sh -- lets an `agy` session started in a linked git worktree
# run git inside agy's command sandbox.
#
# Why: agy's auto mode / `--sandbox` runs commands in a sandbox that sees the
# workspace (the worktree) but not the shared git dir that the worktree's `.git`
# file points into (`<common>/worktrees/<name>`, `<common>` = the main
# checkout's `.git/`). Every git command there fails with
# "fatal: gitfile does not point to a valid repository" (exit 128). agy turns
# `permissions.allow` entries `read_file(<path>)` / `write_file(<path>)` into
# sandbox file grants (glob targets are ignored), so the fix is to grant the
# shared git dir per launch via `--settings`.
#
# Write grants are limited to what commit / fetch / push from a worktree write
# (measured with agy 1.5.31): `<common>/objects`, `<common>/refs`,
# `<common>/logs`, and the worktree's own admin dir. `<common>/config` and
# `<common>/hooks` stay read-only: both are executed or interpreted later outside
# the sandbox (hooks, core.hooksPath, core.fsmonitor, ...). Consequences of that
# choice: `git push -u` pushes but cannot record the upstream, and deleting a
# packed ref (`git fetch --prune`, `git branch -d`) cannot rewrite
# `<common>/packed-refs`.
#
# `--settings`' `permissions.allow` REPLACES the allow list from the user's
# settings.json rather than merging with it (deny is kept when only allow is
# given), so the user's allow list is read and prepended.
#
# Requires jq and git.

# agy_user_allow_json -- prints the `permissions.allow` array from the user's
# agy settings.json (`${ANTIGRAVITY_APP_DATA_DIR:-~/.gemini/antigravity-cli}`)
# as compact JSON; `[]` when the file is absent or has no allow list. Returns 1
# (with a message on stderr) when the file exists but cannot be read as JSON or
# its allow list is not an array: launching with grants would then silently
# drop the user's allow list.
agy_user_allow_json() {
  local file
  file="${ANTIGRAVITY_APP_DATA_DIR:-$HOME/.gemini/antigravity-cli}/settings.json"
  if [ ! -e "$file" ]; then
    echo '[]'
    return 0
  fi
  local out err
  if ! out="$(jq -ce '(.permissions.allow // []) | if type == "array" then . else error("not an array") end' "$file" 2>&1)"; then
    err="${out//$'\n'/ }"
    echo "agy-git-grants: cannot read permissions.allow (array) from $file: $err" >&2
    return 1
  fi
  printf '%s\n' "$out"
}

# agy_git_grants_json <dir> <rw|ro> -- prints a compact JSON array of
# `permissions.allow` entries giving agy's sandbox access to the shared git dir
# of the linked worktree at <dir>: always `read_file(<common>)`, plus for `rw`
# the write grants described above. Prints `[]` when <dir> is not inside a
# linked worktree (a main working tree's `.git/` is already inside the
# workspace, and a non-repo needs nothing).
#
# The paths come from the worktree's `.git` file and its admin dir, which an
# earlier sandboxed session could have rewritten. Grants are emitted only for
# the layout `git worktree add` creates: the admin dir is
# `<common>/worktrees/<name>` and its `gitdir` file points back at this
# worktree's `.git` (a regular file, not a symlink). Anything else yields `[]`;
# for a linked worktree that warns on stderr. Returns 1 for a mode other than
# rw / ro.
#
# The admin dir is granted whole: git replaces its files through `<file>.lock`
# + rename, so per-file grants fail with "Unable to create .../index.lock"
# (measured). That lets the sandbox rewrite `commondir` / `config.worktree`
# there, but it adds no new reach: the worktree's own `.git` file is inside the
# writable workspace, so the sandbox can already point git anywhere.
agy_git_grants_json() {
  local dir="$1" mode="$2" top common gitdir back g="env -u GIT_DIR -u GIT_COMMON_DIR -u GIT_WORK_TREE"
  case "$mode" in
    rw | ro) ;;
    *)
      echo "agy-git-grants: mode must be rw or ro (got: $mode)" >&2
      return 1
      ;;
  esac
  # Non-repo, or main working tree (common == gitdir): nothing to grant, silently.
  top="$($g git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" \
    && common="$($g git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && gitdir="$($g git -C "$dir" rev-parse --path-format=absolute --git-dir 2>/dev/null)" \
    && [ "$common" != "$gitdir" ] \
    || { echo '[]'; return 0; }
  # A linked worktree: from here on an unrecognized layout is reported. The
  # worktree's `.git` must be a regular file (not a symlink, which would let the
  # back-pointer comparison resolve into another repo).
  if [ ! -L "$top/.git" ] && [ -f "$top/.git" ] \
    && [ "$(dirname "$gitdir")" = "$common/worktrees" ] \
    && back="$(cat "$gitdir/gitdir" 2>/dev/null)" && [ -n "$back" ] \
    && { [ "${back#/}" != "$back" ] || back="$gitdir/$back"; } \
    && back="$(realpath -e "$back" 2>/dev/null)" \
    && [ "$back" = "$(realpath -e "$top" 2>/dev/null)/.git" ]; then
    :
  else
    echo "agy-git-grants: $dir is a linked worktree but its admin layout was not recognized; no git grants" >&2
    echo '[]'
    return 0
  fi
  jq -cn --arg c "$common" --arg g "$gitdir" --arg m "$mode" '
    ["read_file(\($c))"]
    + (if $m == "rw" then
         ["write_file(\($c)/objects)", "write_file(\($c)/refs)",
          "write_file(\($c)/logs)", "write_file(\($g))"]
       else [] end)'
}

# agy_settings_add_git_grants <settings-json> <dir> <rw|ro> -- prints
# <settings-json> with the git grants for <dir> appended to `permissions.allow`.
# When grants are added, the user's allow list (agy_user_allow_json) is read and
# prepended so it survives the replacement; an unreadable settings.json then
# returns 1. When <dir> needs no grants, settings.json is not read and
# <settings-json> is printed unchanged (re-serialized compactly by jq).
agy_settings_add_git_grants() {
  local settings="$1" dir="$2" mode="$3" grants user_allow='[]'
  grants="$(agy_git_grants_json "$dir" "$mode")" || return 1
  if [ "$grants" != '[]' ]; then
    user_allow="$(agy_user_allow_json)" || return 1
  fi
  jq -c --argjson u "$user_allow" --argjson g "$grants" '
    if $g == [] then .
    else .permissions.allow = ($u + (.permissions.allow // []) + $g) end' <<<"$settings"
}
