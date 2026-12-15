#!/usr/bin/env bash
# Functional tests for githooks/pre-push and githooks/run-pre-commit (and their
# shared githooks/lib/run-configured.sh). Each case builds a throwaway repo with
# a bare remote, registers the hook under test as a config-defined hook
# (hook.<name>.event / .command), and runs a real `git push` / `git commit`.
#
# Needs a git that runs config-defined hooks (`git hook list` exists); the suite
# fails up front otherwise rather than passing vacuously.
#
# The scenarios take the githooks dir under test as an argument, so the same
# scenario runs against mutants of run-configured.sh (one guard removed each):
# the discrimination check (evidence-over-guesswork §4).
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
hooks="$here/../githooks"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t \
       GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
# githooks/pre-commit is not registered here, but keep the agent markers off so
# nothing else keyed on them changes behaviour.
unset CLAUDECODE ANTIGRAVITY_AGENT

check() {  # check <description> <0-or-1>
  if [ "$2" = 0 ]; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi
}

# `git hook list <event>` exits 1 when no hook is registered and 129 (usage)
# on a git without the subcommand.
hl_rc=0; git -C "$tmp" hook list pre-push >/dev/null 2>&1 || hl_rc=$?
if [ "$hl_rc" -eq 129 ]; then
  echo "FAIL: this git ($(git --version)) has no 'git hook list'; config-defined hooks cannot be tested"
  exit 1
fi

# new_repo <hooks-dir>: prints the path of a fresh repo (one commit on main)
# whose origin is a bare remote, with dotrc-pre-push and dotrc-pre-commit
# registered from <hooks-dir>.
new_repo() {
  local d
  d="$(mktemp -d "$tmp/r.XXXXXX")"
  git init -q --bare -b main "$d/remote.git"
  git init -q -b main "$d/work"
  git -C "$d/work" commit -q --allow-empty -m init
  git -C "$d/work" remote add origin "$d/remote.git"
  git -C "$d/work" config hook.dotrc-pre-push.event pre-push
  git -C "$d/work" config hook.dotrc-pre-push.command "$1/pre-push"
  git -C "$d/work" config hook.dotrc-pre-commit.event pre-commit
  git -C "$d/work" config hook.dotrc-pre-commit.command "$1/run-pre-commit"
  echo "$d"
}

# push_ok <work> [branch]: commit once more and push; 0 when the push landed
# (the remote ref equals the local one).
push_ok() {
  local w="$1" b="${2:-main}"
  git -C "$w" commit -q --allow-empty --no-verify -m more
  git -C "$w" push -q origin "HEAD:refs/heads/$b" >/dev/null 2>&1 || return 1
  [ "$(git -C "$w" rev-parse HEAD)" = "$(git -C "$w" rev-parse "refs/remotes/origin/$b" 2>/dev/null)" ]
}

# --- scenarios (each takes the githooks dir under test, returns 0 on pass) ----

s_runs_configured_command() {
  local d; d="$(new_repo "$1")"
  git -C "$d/work" config dotrc.prePush 'touch ran'
  mkdir -p "$d/work/sub"
  (cd "$d/work/sub" && push_ok "$d/work") && [ -f "$d/work/ran" ] && [ ! -e "$d/work/sub/ran" ]
}

# Git already starts hooks at the worktree root, so the case above passes even
# without the runner's own cd. Run directly from a subdir (as a tool that calls
# the script outside git would), the runner must still move to the root.
s_direct_run_from_subdir() {
  local d; d="$(new_repo "$1")"
  git -C "$d/work" config dotrc.prePush 'touch ran'
  mkdir -p "$d/work/sub"
  (cd "$d/work/sub" && "$1/pre-push" origin url </dev/null) && [ -f "$d/work/ran" ] && [ ! -e "$d/work/sub/ran" ]
}

s_failure_blocks_push() {
  local d before; d="$(new_repo "$1")"
  git -C "$d/work" push -q origin HEAD:refs/heads/main >/dev/null 2>&1 || return 1
  before="$(git -C "$d/remote.git" rev-parse refs/heads/main)"
  git -C "$d/work" config dotrc.prePush false
  git -C "$d/work" commit -q --allow-empty -m blocked
  git -C "$d/work" push -q origin HEAD:refs/heads/main >/dev/null 2>&1 && return 1
  [ "$(git -C "$d/remote.git" rev-parse refs/heads/main)" = "$before" ]
}

s_unset_passes() {
  local d; d="$(new_repo "$1")"
  push_ok "$d/work"
}

s_linked_worktree_uses_worktree_root() {
  local d; d="$(new_repo "$1")"
  git -C "$d/work" config dotrc.prePush 'touch ran'
  git -C "$d/work" worktree add -q "$d/lw" -b side
  push_ok "$d/lw" side && [ -f "$d/lw/ran" ] && [ ! -e "$d/work/ran" ]
}

# Git exports GIT_DIR to a hook fired in a linked worktree. Unless the runner
# unsets it, `git -C <other repo>` inside the command still reports the hook's
# repo. Pushed from the linked worktree, the command must see <other>'s git dir.
s_local_env_vars_unset() {
  local d want; d="$(new_repo "$1")"
  git init -q -b main "$d/other"
  want="$(git -C "$d/other" rev-parse --absolute-git-dir)"
  git -C "$d/work" config dotrc.prePush "git -C '$d/other' rev-parse --absolute-git-dir >'$d/seen'"
  git -C "$d/work" worktree add -q "$d/lw" -b side
  push_ok "$d/lw" side && [ "$(cat "$d/seen" 2>/dev/null)" = "$want" ]
}

# A global dotrc.prePush (HOME is the sandbox's) must not be read: only the
# repo's own config decides its check.
s_global_value_ignored() {
  local d rc=0; d="$(new_repo "$1")"
  git config --global dotrc.prePush false
  push_ok "$d/work" || rc=1
  git config --global --unset dotrc.prePush
  return "$rc"
}

s_precommit_runs_and_blocks() {
  local d before; d="$(new_repo "$1")"
  git -C "$d/work" config dotrc.preCommit 'touch pc-ran'
  git -C "$d/work" commit -q --allow-empty -m ok >/dev/null 2>&1 || return 1
  [ -f "$d/work/pc-ran" ] || return 1
  before="$(git -C "$d/work" rev-parse HEAD)"
  git -C "$d/work" config dotrc.preCommit false
  git -C "$d/work" commit -q --allow-empty -m blocked >/dev/null 2>&1 && return 1
  [ "$(git -C "$d/work" rev-parse HEAD)" = "$before" ]
}

# The command gets neither git's arguments nor the refs on stdin.
s_args_and_stdin_discarded() {
  local d; d="$(new_repo "$1")"
  git -C "$d/work" config dotrc.prePush "printf '%s|' \"\$#\" >'$d/argc'; cat >'$d/stdin'"
  push_ok "$d/work" && [ "$(cat "$d/argc")" = "0|" ] && [ ! -s "$d/stdin" ]
}

run() {  # run <description> <scenario> <hooks-dir>
  if "$2" "$3"; then check "$1" 0; else check "$1" 1; fi
}

run "test_prepush_runs_configured_command (at the worktree root, from a subdir)" s_runs_configured_command "$hooks"
run "test_direct_run_from_subdir_uses_worktree_root" s_direct_run_from_subdir "$hooks"
run "test_prepush_failure_blocks_push" s_failure_blocks_push "$hooks"
run "test_prepush_unset_passes" s_unset_passes "$hooks"
run "test_prepush_in_linked_worktree_uses_worktree_root" s_linked_worktree_uses_worktree_root "$hooks"
run "test_local_env_vars_unset" s_local_env_vars_unset "$hooks"
run "test_global_value_ignored" s_global_value_ignored "$hooks"
run "test_precommit_runs_and_blocks" s_precommit_runs_and_blocks "$hooks"
run "test_args_and_stdin_discarded" s_args_and_stdin_discarded "$hooks"

# --- discrimination: each mutant must be caught by its scenario ---------------

# mutant <name> <sed args...>: a copy of githooks/ with run-configured.sh mutated.
mutant() {
  local name="$1" dir="$tmp/mut-$1"; shift
  cp -a "$hooks" "$dir"
  if mutate_file "$hooks/lib/run-configured.sh" "$dir/lib/run-configured.sh" "$@"; then
    echo "$dir"
  else
    # shellcheck disable=SC2154  # set by mutate_file
    echo "FAIL: mutant '$name' not built: $mutate_err" >&2
    return 1
  fi
}

caught() {  # caught <description> <scenario> <mutant-dir>
  if [ -z "$3" ]; then check "$1" 1; return; fi
  if "$2" "$3"; then check "$1" 1; else check "$1" 0; fi
}

m="$(mutant nounset '/# unset-local-env@dotrc$/d')"
caught "mutant without the unset is caught by test_local_env_vars_unset" s_local_env_vars_unset "$m"
m="$(mutant nolocal 's/git config --local --get/git config --get/')"
caught "mutant without --local is caught by test_global_value_ignored" s_global_value_ignored "$m"
m="$(mutant nocd '/^  cd "\$top" || return 1$/d')"
caught "mutant without the cd is caught by test_direct_run_from_subdir_uses_worktree_root" s_direct_run_from_subdir "$m"
m="$(mutant norc 's/^  return "\$rc"$/  return 0/')"
caught "mutant that drops the exit status is caught by test_prepush_failure_blocks_push" s_failure_blocks_push "$m"

exit "$fail"
