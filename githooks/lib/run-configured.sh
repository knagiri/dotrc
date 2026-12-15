# shellcheck shell=bash
# run-configured.sh -- run the command a repo keeps in `git config --local dotrc.<key>`.
#
#   run_configured <key> <label>
#
# Reads `git config --local --get dotrc.<key>` and runs the value with `sh -c` at
# the root of the working tree the hook fired in, stdin from /dev/null. Returns
# the command's exit status; returns 0 when the key is unset. A git failure other
# than "unset" (rc 1), and a working tree that cannot be found, return 1 with a
# message on stderr rather than skipping: a configured check that silently does
# not run looks the same as one that passed.
#
# Guarantees:
#   - Only the repo's own config is read (--local): a global value or a
#     `git -c` override is ignored, so one repo's check cannot leak into another.
#     The local config is the shared one, so every worktree of the repo runs the
#     same command.
#   - The command runs at `git rev-parse --show-toplevel` of the worktree the
#     hook fired in (a linked worktree runs in itself, not in the main checkout).
#   - Every variable `git rev-parse --local-env-vars` lists (GIT_DIR,
#     GIT_INDEX_FILE, ...) is unset first. Git exports GIT_DIR to hooks fired in a
#     linked worktree; left set, a git command inside the configured command
#     acts on the hook's repo even with `git -C <other repo>`.
#
# <label> prefixes the messages on stderr (e.g. "pre-push").

run_configured() {
  local key="$1" label="$2" cmd rc top vars
  rc=0
  cmd="$(git config --local --get "dotrc.$key")" || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;;
    *) echo "$label: git config --local --get dotrc.$key failed (rc=$rc); not running the check" >&2
       return 1 ;;
  esac

  top="$(git rev-parse --show-toplevel)" || {
    echo "$label: cannot find the working tree root; dotrc.$key was not run" >&2
    return 1
  }
  vars="$(git rev-parse --local-env-vars)" || {
    echo "$label: git rev-parse --local-env-vars failed; dotrc.$key was not run" >&2
    return 1
  }
  cd "$top" || return 1
  # shellcheck disable=SC2086  # one variable name per word
  unset $vars # unset-local-env@dotrc

  rc=0
  sh -c "$cmd" </dev/null || rc=$?
  [ "$rc" -eq 0 ] || echo "$label: dotrc.$key failed (exit $rc): $cmd" >&2
  return "$rc"
}
