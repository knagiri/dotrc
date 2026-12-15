# shellcheck shell=bash
# run-configured.sh -- run the command a repo keeps in `git config --local dotrc.<key>`.
#
#   run_configured <key> <label> [<kept-variable>]
#
# Reads `git config --local --get-all dotrc.<key>` and runs the value with `sh -c` at
# the root of the working tree the hook fired in, stdin from /dev/null. Returns
# the command's exit status; returns 0 when the key is unset. A git failure other
# than "unset" (rc 1), a key with more than one value, an empty or blank value,
# and a working tree that cannot be found, return 1 with a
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
#     Exception: the optional <kept-variable> is not unset (made absolute first if
#     git passed it relative). run-pre-commit keeps GIT_INDEX_FILE: the content
#     being committed lives in the index it points at (for `git commit -a` or
#     `git commit <paths>`, a temporary one), and unsetting it makes the check
#     read the old index and pass without seeing it. pre-push has no such index,
#     so it keeps nothing.
#   - The export, cd and unset happen in a subshell; the caller's shell is unchanged.
#
# <label> prefixes the messages on stderr (e.g. "pre-push").

run_configured() {
  local key="$1" label="$2" cmd rc top vars keep="${3-}"
  rc=0
  cmd="$(git config --local --get-all "dotrc.$key")" || rc=$?
  case "$rc" in
    0) ;;
    1) return 0 ;;
    *) echo "$label: git config --local --get-all dotrc.$key failed (rc=$rc); not running the check" >&2
       return 1 ;;
  esac
  case "$cmd" in
    *$'\n'*)
      echo "$label: dotrc.$key has more than one value; only one is allowed. Join the checks with && or use git config --local --replace-all dotrc.$key <command>" >&2
      return 1 ;;
  esac
  case "$cmd" in
    *[![:space:]]*) ;;
    *) echo "$label: dotrc.$key is empty; set a command or run git config --local --unset dotrc.$key" >&2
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
  # A subshell, so the export, cd and unset do not leak into the caller.
  (
    # A kept variable that git passed as a relative path is made absolute before the cd.
    if [ -n "$keep" ] && [ -n "${!keep-}" ]; then
      case "${!keep}" in /*) ;; *) export "$keep=$PWD/${!keep}" ;; esac
    fi
    cd "$top" || { echo "$label: cannot cd to $top; dotrc.$key was not run" >&2; exit 1; }
    for v in $vars; do [ "$v" = "$keep" ] || unset "$v"; done # unset-local-env@dotrc
    sh -c "$cmd" </dev/null
  ) || rc=$?
  [ "$rc" -eq 0 ] || echo "$label: dotrc.$key failed (exit $rc): $cmd" >&2
  return "$rc"
}
