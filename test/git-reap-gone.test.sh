#!/usr/bin/env bash
# Functional tests for git-reap-gone. Each case builds a throwaway bare "remote"
# plus a clone, drives it into the exact state under test, and runs the real
# script against it. No test framework; run with bash.
#
# Integration is judged against origin/HEAD, falling back to origin/main and then
# the local main, so the reap must not depend on HEAD or on a stale local base:
# A (stale local base), B (HEAD off the base), C (diverged local base, no
# fast-forward possible) and G (run from a linked worktree) all reap. D-F and H
# cover unintegrated commits, a dirty worktree, the protected base branch and a
# hand-removed worktree directory. I covers branches still in use by another
# worktree (checkout, rebase, bisect, rebase --update-refs), J-L2 use a git shim
# to fail the worktree listing and to race the deletion, P-Q3 an admin dir or
# state file that cannot be mapped or read (fail-closed), R the main working
# tree rebasing/bisecting, S the origin/main fallback base, T-T2 stderr surviving
# the scan, M slashed branch names, N1-N2 the local-main fallback base, N3 no
# base at all, O a same-named local ref shadowing the base. U-W cover the
# refs/worktree/stash (git-wt-stash) guard, X-Z5 the lock it shares with
# git-wt-stash.
#
# $GIT_REAP_GONE_BIN overrides the script under test, which is how the
# discrimination check is run (point it at an older or mutated script).
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src="${GIT_REAP_GONE_BIN:-$here/../bin/git-reap-gone}"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT

# Deterministic identity/branch names regardless of the host's git config.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t \
       GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

ok()  { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }

# commit_in <repo> <file> <msg>
commit_in() {
  echo "$3" >"$1/$2"
  git -C "$1" add "$2"
  git -C "$1" commit -q -m "$3"
}

# new_case <name> [<default-branch>] -> echoes "<bare> <work>"
# A bare remote whose HEAD is pinned to <default-branch> (so the clone gets a
# reliable origin/HEAD), plus a clone with one initial commit.
new_case() {
  local d="$tmp/$1" defb="${2:-main}"
  local bare="$d/remote.git" seed="$d/seed" work="$d/work"
  mkdir -p "$d"
  git init -q --bare "$bare"
  git init -q "$seed"
  git -C "$seed" symbolic-ref HEAD "refs/heads/$defb"
  commit_in "$seed" init.txt init
  git -C "$seed" push -q "$bare" "HEAD:refs/heads/$defb"
  git -C "$bare" symbolic-ref HEAD "refs/heads/$defb"
  git clone -q "$bare" "$work"
  printf '%s %s' "$bare" "$work"
}

# merged_gone <work> [<default-branch>] [<branch>] -- create <branch> (default
# "feat") on top of <default-branch> (default "main"), push it, then advance
# the remote's default branch to its commit (the merge) and delete the remote
# branch. The LOCAL default branch is deliberately left
# stale: reaping must not depend on HEAD or on the local base being current.
merged_gone() {
  local work="$1" defb="${2:-main}" br="${3:-feat}"
  git -C "$work" checkout -q -b "$br"
  commit_in "$work" feat.txt feat
  git -C "$work" push -q -u origin "$br"
  git -C "$work" checkout -q "$defb"
  git -C "$work" push -q origin "$br:$defb"
  git -C "$work" push -q origin --delete "$br"
}

# A git shim for racing the script: on PATH it forwards to the real git, except
# that `worktree list` fails while SHIM_FAIL_LIST is set and `worktree remove`
# first runs $SHIM_HOOK (a shell snippet using $REAL_GIT).
REAL_GIT="$(command -v git)"; export REAL_GIT
mkdir -p "$tmp/shim"
cat >"$tmp/shim/git" <<'SHIM'
#!/usr/bin/env bash
if [ "${1:-}" = worktree ] && [ "${2:-}" = list ] && [ -n "${SHIM_FAIL_LIST:-}" ]; then
  exit 1
fi
# SHIM_EXTRA_WT=<path>: append a worktree block git itself never emits for a
# worktree without a usable gitdir file (git omits those), so the script sees a
# listed worktree it cannot map to an admin dir.
if [ "${1:-}" = worktree ] && [ "${2:-}" = list ] && [ -n "${SHIM_EXTRA_WT:-}" ]; then
  "$REAL_GIT" "$@" || exit $?
  printf 'worktree %s\nHEAD 0000000000000000000000000000000000000000\nbranch refs/heads/zz\n\n' "$SHIM_EXTRA_WT"
  exit 0
fi
# SHIM_FAIL_LIST_FROM=N: count `worktree list` calls in $SHIM_COUNT_FILE and
# fail from the Nth call on.
if [ "${1:-}" = worktree ] && [ "${2:-}" = list ] && [ -n "${SHIM_FAIL_LIST_FROM:-}" ]; then
  n=$(( $(cat "$SHIM_COUNT_FILE" 2>/dev/null || echo 0) + 1 ))
  echo "$n" >"$SHIM_COUNT_FILE"
  [ "$n" -lt "$SHIM_FAIL_LIST_FROM" ] || exit 1
fi
# SHIM_FAIL_STASH_CHECK: fail the refs/worktree/stash existence check (exit 128,
# as for an unreadable ref store).
if [ -n "${SHIM_FAIL_STASH_CHECK:-}" ]; then
  case "$*" in *"show-ref --exists refs/worktree/stash"*) echo "fatal: shim failure" >&2; exit 128 ;; esac
fi
# SHIM_HOOK_STASH: run at the refs/worktree/stash existence check.
if [ -n "${SHIM_HOOK_STASH:-}" ]; then
  case "$*" in *"show-ref --exists refs/worktree/stash"*) eval "$SHIM_HOOK_STASH" ;; esac
fi
if [ "${1:-}" = worktree ] && [ "${2:-}" = remove ] && [ -n "${SHIM_HOOK:-}" ]; then
  eval "$SHIM_HOOK"
fi
exec "$REAL_GIT" "$@"
SHIM
chmod +x "$tmp/shim/git"

# A sleep that returns at once and appends what it was asked for to $SLEEP_LOG: the
# script's 5 s wait on a live lock is then measured as the sum of its sleeps. The
# wait in real time is covered by test/wt-stash-lock.test.sh.
mkdir -p "$tmp/nosleep"
printf '%s\n' '#!/usr/bin/env bash' 'echo "$1" >>"$SLEEP_LOG"' >"$tmp/nosleep/sleep"
chmod +x "$tmp/nosleep/sleep"
export SLEEP_LOG="$tmp/sleeps"
slept() { awk '{ s += $1 } END { printf "%d\n", s }' "$SLEEP_LOG"; } # whole seconds

# --- A: merged branch + stale local base + worktree -> reaped ------------------
# The regression this whole change exists for. Both the worktree AND the branch
# must be gone; before the fix the worktree vanished and the branch survived.
read -r bare work < <(new_case caseA)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseA/wt" feat
stale_main="$(git -C "$work" rev-parse main)"
out="$(cd "$work" && "$src" feat 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = no ] && [ ! -d "$tmp/caseA/wt" ] \
   && grep -q 'reaped (1)' <<<"$out"; then
  ok "A: merged [gone] branch is reaped even with a stale local base"
else
  bad "A: rc=$rc branch_left=$branch_left worktree=$([ -d "$tmp/caseA/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi
# ...and, HEAD being main, the best-effort fast-forward moved it to origin/main
# (the reap itself does not depend on this; see B and C).
if [ "$(git -C "$work" rev-parse main)" = "$(git -C "$work" rev-parse origin/main)" ] \
   && [ "$(git -C "$work" rev-parse main)" != "$stale_main" ]; then
  ok "A: local main was fast-forwarded to origin/main"
else
  bad "A: main not fast-forwarded (still $(git -C "$work" rev-parse --short main))"
fi

# The deletion also drops the branch's config section, as `git branch -d` did.
if [ -z "$(git -C "$work" config --get-regexp '^branch\.feat\.' || true)" ]; then
  ok "A: branch.feat.* config is removed with the branch"
else
  bad "A: branch.feat.* config left behind"
  git -C "$work" config --get-regexp '^branch\.feat\.' | sed 's/^/  cfg| /'
fi

# ...and its reflog goes with it, as with `git branch -d`.
if [ ! -e "$(git -C "$work" rev-parse --path-format=absolute --git-path logs/refs/heads/feat)" ]; then
  ok "A: the branch reflog is removed with the branch"
else
  bad "A: branch reflog left behind"
fi

# --- B: HEAD not on the integration base -> still reaped, main not moved ------
# The local base is only fast-forwarded when it is this worktree's HEAD; from
# any other HEAD it is left exactly where it was.
read -r bare work < <(new_case caseB)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseB/wt" feat
git -C "$work" fetch -q --prune
before_main="$(git -C "$work" rev-parse main)"
git -C "$work" checkout -q -b side
before_side="$(git -C "$work" rev-parse side)"
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = no ] && [ ! -d "$tmp/caseB/wt" ] \
   && [ "$(git -C "$work" rev-parse main)" = "$before_main" ] \
   && [ "$(git -C "$work" symbolic-ref --short HEAD)" = side ] \
   && [ "$(git -C "$work" rev-parse side)" = "$before_side" ] \
   && grep -q 'reaped (1)' <<<"$out"; then
  ok "B: HEAD off the base still reaps, without moving main or HEAD"
else
  bad "B: rc=$rc branch_left=$branch_left worktree=$([ -d "$tmp/caseB/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# --- C: diverged local base (ff fails) -> warned, still reaped ----------------
# A diverged local main must not make the sweep come up empty: the gate
# measures against origin/main, which does contain feat.
read -r bare work < <(new_case caseC)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseC/wt" feat
git -C "$work" fetch -q --prune
commit_in "$work" local.txt "local-only"   # diverges main from origin/main
diverged_main="$(git -C "$work" rev-parse main)"
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = no ] && [ ! -d "$tmp/caseC/wt" ] \
   && [ "$(git -C "$work" rev-parse main)" = "$diverged_main" ] \
   && grep -q 'could not fast-forward' <<<"$out" \
   && grep -q 'reaped (1)' <<<"$out"; then
  ok "C: a failed fast-forward is only warned about; the merged branch is reaped"
else
  bad "C: rc=$rc branch_left=$branch_left worktree=$([ -d "$tmp/caseC/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# --- D: [gone] branch with unintegrated commits -> skipped (non-regression) ---
read -r bare work < <(new_case caseD)
git -C "$work" checkout -q -b feat
commit_in "$work" feat.txt feat
git -C "$work" push -q -u origin feat
git -C "$work" checkout -q main
git -C "$work" push -q origin --delete feat   # deleted WITHOUT merging
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && grep -q 'unintegrated commit(s) ahead of origin/main' <<<"$out"; then
  ok "D: unintegrated commits still block the reap"
else
  bad "D: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- E: dirty worktree -> skipped, both worktree and branch kept --------------
read -r bare work < <(new_case caseE)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseE/wt" feat
echo dirty >"$tmp/caseE/wt/dirty.txt"
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseE/wt" ] \
   && grep -q 'worktree not clean' <<<"$out"; then
  ok "E: a dirty worktree is skipped with both worktree and branch intact"
else
  bad "E: rc=$rc branch_left=$branch_left worktree=$([ -d "$tmp/caseE/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# --- F: origin/master repo -> the base branch is never touched ----------------
# The never-touch guard used to be hardcoded to "main". Here the base is master,
# and master itself is driven [gone] (upstream pointed at a branch that is then
# deleted) so it would otherwise enter the loop.
read -r bare work < <(new_case caseF master)
git -C "$work" push -q origin master:refs/heads/tmpup
git -C "$work" branch -q --set-upstream-to=origin/tmpup master
git -C "$work" push -q origin --delete tmpup
git -C "$work" fetch -q --prune
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
master_left=$(git -C "$work" rev-parse --verify -q refs/heads/master >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$master_left" = yes ] \
   && grep -q 'reaped (0)' <<<"$out" && ! grep -q '^skipped' <<<"$out"; then
  ok "F: the base branch (master) is excluded before the loop, not skipped inside it"
else
  bad "F: rc=$rc master_left=$master_left"; sed 's/^/  out| /' <<<"$out"
fi

# Naming the base explicitly must say WHY, not the misleading "not a [gone] branch".
out="$(cd "$work" && "$src" --no-fetch master 2>&1)"; rc=$?
master_left=$(git -C "$work" rev-parse --verify -q refs/heads/master >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$master_left" = yes ] && grep -q 'protected branch' <<<"$out"; then
  ok "F: filtering on the base branch reports it as protected"
else
  bad "F: protected-branch message rc=$rc master_left=$master_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- G: run from a linked worktree -> reaps others, never itself -------------
# A delegating agent runs this from its own linked worktree while main is
# checked out in the main working tree. The merged feat (in its own worktree)
# is reaped; the worktree the script runs in, itself [gone] and merged, is not.
read -r bare work < <(new_case caseG)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseG/wt" feat
git -C "$work" checkout -q -b self
git -C "$work" push -q -u origin self
git -C "$work" checkout -q main
git -C "$work" push -q origin --delete self
git -C "$work" worktree add -q "$tmp/caseG/self" self
before_main="$(git -C "$work" rev-parse main)"
out="$(cd "$tmp/caseG/self" && "$src" 2>&1)"; rc=$?
feat_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
self_left=$(git -C "$work" rev-parse --verify -q refs/heads/self >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$feat_left" = no ] && [ ! -d "$tmp/caseG/wt" ] \
   && [ "$self_left" = yes ] && [ -d "$tmp/caseG/self" ] \
   && [ "$(git -C "$work" rev-parse main)" = "$before_main" ] \
   && grep -q 'checked out in the current worktree' <<<"$out" \
   && grep -q 'reaped (1)' <<<"$out"; then
  ok "G: from a linked worktree, merged branches are reaped but not the current one"
else
  bad "G: rc=$rc feat_left=$feat_left self_left=$self_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- H: worktree directory hand-removed -> skipped, not misread as clean -----
# `git worktree remove` was never run; only the directory itself was `rm -rf`'d,
# leaving the worktree registered in `git worktree list --porcelain`. Without
# the explicit `[ ! -d "$wt" ]` guard, `git -C <gone dir> status --porcelain`
# would fail and its empty stdout would be misread as "clean", leading straight
# into a `git worktree remove` that also fails on the missing directory.
read -r bare work < <(new_case caseH)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseH/wt" feat
rm -rf "$tmp/caseH/wt"
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && grep -q 'worktree directory is missing' <<<"$out" \
   && grep -q 'git worktree prune' <<<"$out" \
   && grep -q 'refs/worktree/stash' <<<"$out" \
   && grep -q 'git reflog show worktrees/<id>/refs/worktree/stash' <<<"$out"; then
  ok "H: a hand-removed worktree directory is skipped, not misread as clean"
else
  bad "H: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- I: [gone] branch in use by another worktree -> nothing deleted ----------
# `git update-ref -d` does not refuse a branch some worktree is using the way
# `git branch -d` does, so the script must check it. Two ways a branch is used
# outside "its" worktree: a forced second checkout (`worktree add -f`), and a
# detached worktree in the middle of rebasing it.
read -r bare work < <(new_case caseI1)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseI1/wt1" feat
git -C "$work" worktree add -q -f "$tmp/caseI1/wt2" feat
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && [ -d "$tmp/caseI1/wt1" ] && [ -d "$tmp/caseI1/wt2" ] \
   && grep -q 'in use by worktree' <<<"$out"; then
  ok "I: a branch checked out in two worktrees is skipped, both worktrees kept"
else
  bad "I1: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

read -r bare work < <(new_case caseI2)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" worktree add -q "$tmp/caseI2/rb" feat
(cd "$tmp/caseI2/rb" && GIT_SEQUENCE_EDITOR='sed -i 1s/^pick/edit/' \
  git rebase -q -i HEAD~1 >/dev/null 2>&1)
if [ -n "$(git -C "$tmp/caseI2/rb" symbolic-ref -q HEAD || true)" ]; then
  bad "I2: setup: rebase did not stop with a detached HEAD"
fi
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseI2/rb" ] \
   && grep -q "in use by worktree $tmp/caseI2/rb" <<<"$out"; then
  ok "I: a branch being rebased in a detached worktree is skipped"
else
  bad "I2: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# I3: a worktree bisecting from feat is detached, with BISECT_START=feat.
read -r bare work < <(new_case caseI3)
for i in 1 2 3; do commit_in "$work" "m$i.txt" "m$i"; done   # history to bisect
git -C "$work" push -q origin main
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseI3/bs" feat
(cd "$tmp/caseI3/bs" && git bisect start HEAD HEAD~3 >/dev/null 2>&1)
if [ ! -f "$(git -C "$tmp/caseI3/bs" rev-parse --path-format=absolute --git-path BISECT_START)" ] \
   || [ -n "$(git -C "$tmp/caseI3/bs" symbolic-ref -q HEAD || true)" ]; then
  bad "I3: setup: bisect did not leave a detached HEAD with BISECT_START"
fi
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseI3/bs" ] \
   && grep -q "in use by worktree $tmp/caseI3/bs" <<<"$out"; then
  ok "I3: a branch being bisected in a detached worktree is skipped"
else
  bad "I3: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# I4: the apply rebase backend keeps the branch in rebase-apply/head-name.
read -r bare work < <(new_case caseI4)
merged_gone "$work"
git -C "$work" checkout -q -b conf main
commit_in "$work" feat.txt conf
git -C "$work" checkout -q main
git -C "$work" fetch -q --prune
git -C "$work" worktree add -q "$tmp/caseI4/rb" feat
(cd "$tmp/caseI4/rb" && git rebase -q --apply --onto conf HEAD~1 >/dev/null 2>&1)
if [ ! -d "$(git -C "$tmp/caseI4/rb" rev-parse --path-format=absolute --git-path rebase-apply)" ] \
   || [ -n "$(git -C "$tmp/caseI4/rb" symbolic-ref -q HEAD || true)" ]; then
  bad "I4: setup: apply rebase did not stop with a detached HEAD"
fi
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && grep -q "in use by worktree $tmp/caseI4/rb" <<<"$out"; then
  ok "I4: a branch held by rebase-apply/head-name is skipped"
else
  bad "I4: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# I5: the rebasing worktree's directory is gone (prunable), but its admin dir
# still records the rebase; `git branch -d` refuses, so must we.
read -r bare work < <(new_case caseI5)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" worktree add -q "$tmp/caseI5/rb" feat
(cd "$tmp/caseI5/rb" && GIT_SEQUENCE_EDITOR='sed -i 1s/^pick/edit/' \
  git rebase -q -i HEAD~1 >/dev/null 2>&1)
mv "$tmp/caseI5/rb" "$tmp/caseI5/rb-moved"
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && grep -q "in use by worktree $tmp/caseI5/rb" <<<"$out"; then
  ok "I5: a rebase recorded in a worktree whose directory is gone still protects the branch"
else
  bad "I5: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# I5r: worktree.useRelativePaths stores a relative gitdir. An unrelated worktree
# must not make the scan fail (all branches skipped), and a moved rebasing
# worktree must still protect its branch.
read -r bare work < <(new_case caseI5r)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" -c worktree.useRelativePaths=true worktree add -q -b other "$tmp/caseI5r/other"
rel_ok=1
for g in "$(git -C "$work" rev-parse --path-format=absolute --git-common-dir)"/worktrees/*/gitdir; do
  case "$(cat "$g")" in /*) rel_ok=0 ;; esac
done
if [ "$rel_ok" = 0 ]; then
  echo "skip: I5r: this git does not write relative worktree gitdir paths (setup not met)"
else
  out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
  branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
  if [ "$rc" -eq 0 ] && [ "$branch_left" = no ]; then
    ok "I5r: a relative-path worktree does not block reaping a merged branch"
  else
    bad "I5r: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
  fi
fi
read -r bare work < <(new_case caseI5s)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" -c worktree.useRelativePaths=true worktree add -q "$tmp/caseI5s/rb" feat
case "$(cat "$(git -C "$work" rev-parse --path-format=absolute --git-common-dir)"/worktrees/rb/gitdir)" in
  /*) echo "skip: I5s: this git does not write relative worktree gitdir paths (setup not met)" ;;
  *)
    (cd "$tmp/caseI5s/rb" && GIT_SEQUENCE_EDITOR='sed -i 1s/^pick/edit/' \
      git rebase -q -i HEAD~1 >/dev/null 2>&1)
    mv "$tmp/caseI5s/rb" "$tmp/caseI5s/rb-moved"
    out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
    branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
    if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
       && grep -q "in use by worktree $tmp/caseI5s/rb" <<<"$out"; then
      ok "I5s: a moved relative-path rebasing worktree still protects the branch"
    else
      bad "I5s: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
    fi ;;
esac

# I6: `rebase --update-refs` lists branches it will move; one of them (feat) is
# in use although no worktree has it checked out or as head-name.
read -r bare work < <(new_case caseI6)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" worktree add -q -b topic "$tmp/caseI6/rb" feat
commit_in "$tmp/caseI6/rb" topic.txt topic
(cd "$tmp/caseI6/rb" && GIT_SEQUENCE_EDITOR='sed -i 1s/^pick/edit/' \
  git rebase -q -i --update-refs HEAD~2 >/dev/null 2>&1)
if ! grep -q '^refs/heads/feat$' "$(git -C "$tmp/caseI6/rb" rev-parse --path-format=absolute --git-path rebase-merge/update-refs)" 2>/dev/null; then
  bad "I6: setup: update-refs does not list feat"
fi
out="$(cd "$work" && "$src" --no-fetch feat 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && grep -q "in use by worktree $tmp/caseI6/rb" <<<"$out"; then
  ok "I6: a branch listed in rebase-merge/update-refs is skipped"
else
  bad "I6: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- J: worktree listing fails -> the branch is kept, not read as unused ------
read -r bare work < <(new_case caseJ)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseJ/wt" feat
git -C "$work" fetch -q --prune
out="$(cd "$work" && SHIM_FAIL_LIST=1 PATH="$tmp/shim:$PATH" "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseJ/wt" ] \
   && grep -q 'cannot list worktrees' <<<"$out"; then
  ok "J: a failing 'git worktree list' skips the branch instead of deleting it"
else
  bad "J: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- K: branch moves after the gate -> compare-and-swap refuses ---------------
read -r bare work < <(new_case caseK)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseK/wt" feat
git -C "$work" fetch -q --prune
newc="$(git -C "$work" commit-tree 'feat^{tree}' -p feat -m moved)"
out="$(cd "$work" && SHIM_HOOK="\"\$REAL_GIT\" -C '$work' update-ref refs/heads/feat $newc" \
  PATH="$tmp/shim:$PATH" "$src" --no-fetch 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(git -C "$work" rev-parse -q --verify refs/heads/feat || true)" = "$newc" ] \
   && grep -q 'update-ref -d refused' <<<"$out" \
   && [ -n "$(git -C "$work" config --get-regexp '^branch\.feat\.' || true)" ]; then
  ok "K: a branch that moved after the gate is kept (compare-and-swap), with its config"
else
  bad "K: rc=$rc"; sed 's/^/  out| /' <<<"$out"
fi

# --- L: another worktree appears after the first scan -> re-scan skips --------
read -r bare work < <(new_case caseL)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseL/wt" feat
git -C "$work" fetch -q --prune
out="$(cd "$work" && SHIM_HOOK="\"\$REAL_GIT\" -C '$work' worktree add -q -f '$tmp/caseL/other' feat" \
  PATH="$tmp/shim:$PATH" "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseL/other" ] \
   && grep -q 'worktree ALREADY REMOVED; in use by worktree' <<<"$out" \
   && [ -n "$(git -C "$work" config --get-regexp '^branch\.feat\.' || true)" ]; then
  ok "L: a worktree added after the first scan blocks the deletion, config kept"
else
  bad "L: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- L2: the re-scan after `worktree remove` fails -> branch kept, reported ---
read -r bare work < <(new_case caseL2)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseL2/wt" feat
git -C "$work" fetch -q --prune
rm -f "$tmp/caseL2.count"
out="$(cd "$work" && SHIM_FAIL_LIST_FROM=2 SHIM_COUNT_FILE="$tmp/caseL2.count" \
  PATH="$tmp/shim:$PATH" "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && grep -q 'worktree ALREADY REMOVED; cannot list worktrees' <<<"$out"; then
  ok "L2: a failing re-scan after the worktree removal keeps the branch"
else
  bad "L2: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- P: admin dir cannot be mapped -> branch kept as in use ------------------
# (git omits worktrees whose gitdir file is missing/empty/unreadable, so the
# unmappable listing is simulated by the shim.)
read -r bare work < <(new_case caseP)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" worktree add -q "$tmp/caseP/wt" feat
out="$(cd "$work" && SHIM_EXTRA_WT="$tmp/caseP/other" PATH="$tmp/shim:$PATH" "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseP/wt" ] \
   && grep -q 'cannot map worktree .*caseP/other to its admin dir' <<<"$out"; then
  ok "P: a worktree that cannot be mapped to its admin dir keeps the branch"
else
  bad "P: rc=$rc branch_left=$branch_left"
  git -C "$work" worktree list --porcelain | sed 's/^/  wt| /'; sed 's/^/  out| /' <<<"$out"
fi

# --- Q: unreadable rebase state file -> branch kept (fail-closed) ------------
if [ "$(id -u)" = 0 ]; then
  echo "skip: Q: running as root, chmod 000 does not block reads"
else
  read -r bare work < <(new_case caseQ)
  merged_gone "$work"
  git -C "$work" fetch -q --prune
  git -C "$work" worktree add -q "$tmp/caseQ/rb" feat
  (cd "$tmp/caseQ/rb" && GIT_SEQUENCE_EDITOR='sed -i 1s/^pick/edit/' \
    git rebase -q -i HEAD~1 >/dev/null 2>&1)
  hn="$(git -C "$tmp/caseQ/rb" rev-parse --path-format=absolute --git-path rebase-merge/head-name)"
  chmod 000 "$hn"
  if cat "$hn" >/dev/null 2>&1; then bad "Q: setup: head-name still readable"; fi
  out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
  chmod 600 "$hn"
  branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
  if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && grep -q 'cannot read .*head-name' <<<"$out"; then
    ok "Q: an unreadable rebase state file keeps the branch"
  else
    bad "Q: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
  fi
fi

# --- Q2: unreadable worktree gitdir file -> branch kept, report printed -------
if [ "$(id -u)" = 0 ]; then
  echo "skip: Q2: running as root, chmod 000 does not block reads"
else
  read -r bare work < <(new_case caseQ2)
  merged_gone "$work"
  git -C "$work" fetch -q --prune
  git -C "$work" worktree add -q "$tmp/caseQ2/wt" feat
  gd="$(git -C "$tmp/caseQ2/wt" rev-parse --path-format=absolute --git-dir)/gitdir"
  # git prunes a worktree whose gitdir is unreadable during auto maintenance (run by
  # merge), which would hide the case; keep maintenance off so the script sees it.
  git -C "$work" config gc.auto 0; git -C "$work" config maintenance.auto false
  chmod 000 "$gd"
  if cat "$gd" >/dev/null 2>&1; then bad "Q2: setup: gitdir still readable"; fi
  out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
  chmod 600 "$gd"
  branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
  if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && grep -q 'cannot read .*gitdir' <<<"$out"; then
    ok "Q2: an unreadable worktree gitdir file keeps the branch"
  else
    bad "Q2: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
  fi
fi

# --- Q3: unreadable rebase-merge/update-refs -> branch kept (fail-closed) -----
# feat is only listed in update-refs (the rebasing worktree is on topic), so an
# unreadable file that read as empty would leave feat looking unused.
if [ "$(id -u)" = 0 ]; then
  echo "skip: Q3: running as root, chmod 000 does not block reads"
else
  read -r bare work < <(new_case caseQ3)
  merged_gone "$work"
  git -C "$work" fetch -q --prune
  git -C "$work" worktree add -q -b topic "$tmp/caseQ3/rb" feat
  commit_in "$tmp/caseQ3/rb" topic.txt topic
  (cd "$tmp/caseQ3/rb" && GIT_SEQUENCE_EDITOR='sed -i 1s/^pick/edit/' \
    git rebase -q -i --update-refs HEAD~2 >/dev/null 2>&1)
  ur="$(git -C "$tmp/caseQ3/rb" rev-parse --path-format=absolute --git-path rebase-merge/update-refs)"
  if ! grep -q '^refs/heads/feat$' "$ur" 2>/dev/null; then bad "Q3: setup: update-refs does not list feat"; fi
  chmod 000 "$ur"
  if cat "$ur" >/dev/null 2>&1; then bad "Q3: setup: update-refs still readable"; fi
  out="$(cd "$work" && "$src" --no-fetch feat 2>&1)"; rc=$?
  chmod 600 "$ur"
  branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
  if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && grep -q 'cannot read .*update-refs' <<<"$out"; then
    ok "Q3: an unreadable rebase-merge/update-refs keeps the branch"
  else
    bad "Q3: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
  fi
fi

# --- R: the main working tree rebases / bisects the branch -------------------
# Run from a linked worktree; the main worktree's state lives in the common dir.
read -r bare work < <(new_case caseR1)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" checkout -q feat
(cd "$work" && GIT_SEQUENCE_EDITOR='sed -i 1s/^pick/edit/' git rebase -q -i HEAD~1 >/dev/null 2>&1)
git -C "$work" worktree add -q -b runner "$tmp/caseR1/runner" origin/main
out="$(cd "$tmp/caseR1/runner" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && grep -q "in use by worktree $work" <<<"$out"; then
  ok "R: a branch being rebased in the main working tree is skipped"
else
  bad "R1: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi
read -r bare work < <(new_case caseR2)
for i in 1 2 3; do commit_in "$work" "m$i.txt" "m$i"; done
git -C "$work" push -q origin main
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" checkout -q feat
(cd "$work" && git bisect start HEAD HEAD~3 >/dev/null 2>&1)
git -C "$work" worktree add -q -b runner "$tmp/caseR2/runner" origin/main
out="$(cd "$tmp/caseR2/runner" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && grep -q "in use by worktree $work" <<<"$out"; then
  ok "R: a branch being bisected in the main working tree is skipped"
else
  bad "R2: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- S: origin/HEAD missing or dangling -> origin/main is the base ------------
# feat is merged into origin/main only; local main stays stale, so a fall to
# the local main would skip it.
for variant in missing dangling; do
  read -r bare work < <(new_case caseS$variant)
  merged_gone "$work"
  git -C "$work" fetch -q --prune
  git -C "$work" symbolic-ref --delete refs/remotes/origin/HEAD
  [ "$variant" = missing ] || git -C "$work" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/nonexistent
  out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
  branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
  if [ "$rc" -eq 0 ] && [ "$branch_left" = no ] && grep -q 'base: origin/main' <<<"$out" \
     && grep -q 'reaped (1)' <<<"$out" \
     && { [ "$variant" = missing ] || grep -q 'does not resolve; using origin/main' <<<"$out"; }; then
    ok "S: origin/HEAD $variant -> origin/main is the base"
  else
    bad "S($variant): rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
  fi
done
# Merged only into the local main: skipped against origin/main.
read -r bare work < <(new_case caseS3)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" update-ref -d refs/remotes/origin/HEAD 2>/dev/null || git -C "$work" symbolic-ref --delete refs/remotes/origin/HEAD
git -C "$work" checkout -q -b feat2
commit_in "$work" f2.txt f2
git -C "$work" push -q -u origin feat2
git -C "$work" checkout -q main
git -C "$work" merge -q --ff-only feat2
git -C "$work" push -q origin --delete feat2
git -C "$work" fetch -q --prune
out="$(cd "$work" && "$src" --no-fetch feat2 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat2 >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && grep -q 'unintegrated commit(s) ahead of origin/main' <<<"$out"; then
  ok "S: a branch merged only into the local main is skipped when origin/main exists"
else
  bad "S3: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- T: stderr survives scanning a worktree with a state file -----------------
# Another worktree is bisecting (so the scan opens BISECT_START); a locked
# worktree makes `worktree remove` fail with a git message that must still reach
# stderr. A bare `exec 9<f 2>/dev/null` would silence it for the rest of the run.
read -r bare work < <(new_case caseT)
for i in 1 2 3; do commit_in "$work" "m$i.txt" "m$i"; done
git -C "$work" push -q origin main
git -C "$work" checkout -q -b other
git -C "$work" checkout -q main
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" worktree add -q "$tmp/caseT/bs" other
(cd "$tmp/caseT/bs" && git bisect start HEAD HEAD~3 >/dev/null 2>&1)
git -C "$work" worktree add -q "$tmp/caseT/lk" feat
git -C "$work" worktree lock "$tmp/caseT/lk"
git -C "$work" checkout -q --detach 2>/dev/null
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
if [ -f "$(git -C "$tmp/caseT/bs" rev-parse --path-format=absolute --git-path BISECT_START)" ] \
   && grep -q 'cannot remove a locked working tree' <<<"$out"; then
  ok "T: git's stderr is not swallowed after scanning a bisecting worktree"
else
  bad "T: rc=$rc"; sed 's/^/  out| /' <<<"$out"
fi

# T2: the same through rebase-merge/update-refs, which is opened separately.
# Another worktree runs `rebase --update-refs` over an unrelated branch (mid),
# so the scan reads update-refs; the locked worktree's removal error must
# still reach stderr afterwards.
read -r bare work < <(new_case caseT2)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" worktree add -q -b mid "$tmp/caseT2/rb" origin/main
commit_in "$tmp/caseT2/rb" mid.txt mid
git -C "$tmp/caseT2/rb" checkout -q -b topic
commit_in "$tmp/caseT2/rb" topic.txt topic
(cd "$tmp/caseT2/rb" && GIT_SEQUENCE_EDITOR='sed -i 1s/^pick/edit/' \
  git rebase -q -i --update-refs HEAD~2 >/dev/null 2>&1)
ur="$(git -C "$tmp/caseT2/rb" rev-parse --path-format=absolute --git-path rebase-merge/update-refs)"
if ! grep -q '^refs/heads/mid$' "$ur" 2>/dev/null; then bad "T2: setup: update-refs does not list mid"; fi
git -C "$work" worktree add -q "$tmp/caseT2/lk" feat
git -C "$work" worktree lock "$tmp/caseT2/lk"
out="$(cd "$work" && "$src" --no-fetch feat 2>&1)"; rc=$?
if [ -f "$ur" ] && grep -q 'cannot remove a locked working tree' <<<"$out"; then
  ok "T2: git's stderr is not swallowed after reading rebase-merge/update-refs"
else
  bad "T2: rc=$rc"; sed 's/^/  out| /' <<<"$out"
fi

# --- M: a branch name with a slash (delegated branches are fix/foo) ----------
read -r bare work < <(new_case caseM)
merged_gone "$work" main feat/x
git -C "$work" worktree add -q "$tmp/caseM/wt" feat/x
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat/x >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = no ] && [ ! -d "$tmp/caseM/wt" ] \
   && [ -z "$(git -C "$work" config --get-regexp '^branch\.feat/x\.' || true)" ] \
   && grep -q 'reaped (1)' <<<"$out"; then
  ok "M: a slashed branch name is reaped, including its config section"
else
  bad "M: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- N: no origin/HEAD or origin/main -> the local main is the base ----------
read -r bare work < <(new_case caseN1)
merged_gone "$work"
git -C "$work" fetch -q --prune
git -C "$work" merge -q --ff-only feat   # local main (checked out) now has feat
git -C "$work" symbolic-ref --delete refs/remotes/origin/HEAD
git -C "$work" update-ref -d refs/remotes/origin/main
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = no ] && grep -q 'reaped (1)' <<<"$out" \
   && grep -q 'using the LOCAL main as the base' <<<"$out" \
   && grep -q '^git-reap-gone: base: main$' <<<"$out" \
   && ! grep -q '^skipped' <<<"$out"; then   # the [gone] local main is kept out of the sweep by base_local, not skipped
  ok "N: with no origin base, a branch merged into local main is reaped (warned, base: main)"
else
  bad "N1: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

read -r bare work < <(new_case caseN2)
git -C "$work" checkout -q -b feat
commit_in "$work" feat.txt feat
git -C "$work" push -q -u origin feat
git -C "$work" checkout -q main
git -C "$work" push -q origin --delete feat
git -C "$work" fetch -q --prune
git -C "$work" symbolic-ref --delete refs/remotes/origin/HEAD
git -C "$work" update-ref -d refs/remotes/origin/main
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && grep -q 'unintegrated commit(s) ahead of main' <<<"$out" \
   && grep -q 'using the LOCAL main as the base' <<<"$out" \
   && grep -q '^git-reap-gone: base: main$' <<<"$out" \
   && grep -q '^skipped (1):' <<<"$out"; then   # only feat; the local main is not reported as skipped
  ok "N: with no origin base, an unmerged branch is skipped against local main (warned, base: main)"
else
  bad "N2: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- N3: no base resolves at all -> every [gone] branch skipped --------------
# HEAD (other) contains feat, so a sweep that went on without a base (e.g. an
# empty base turning `<base>..<sha>` into `..<sha>`, i.e. HEAD..<sha>) would
# pass the gate and delete feat.
read -r bare work < <(new_case caseN3)
merged_gone "$work"
# A second merged [gone] branch, so "every branch" is checked, not just the first.
git -C "$work" branch feat2 feat
git -C "$work" push -q -u origin feat2
git -C "$work" push -q origin --delete feat2
git -C "$work" fetch -q --prune
# --no-track: an upstream of origin/main would make other [gone] too.
git -C "$work" checkout -q --no-track -b other origin/main
git -C "$work" symbolic-ref --delete refs/remotes/origin/HEAD
git -C "$work" update-ref -d refs/remotes/origin/main
git -C "$work" branch -q -D main
out="$(cd "$work" && "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
branch2_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat2 >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ "$branch2_left" = yes ] \
   && grep -q 'reaped (0)' <<<"$out" && grep -q '^skipped (2):' <<<"$out" \
   && grep -q '^  feat  -- cannot resolve integration base' <<<"$out" \
   && grep -q '^  feat2  -- cannot resolve integration base' <<<"$out" \
   && ! grep -q '^git-reap-gone: base:' <<<"$out"; then
  ok "N3: with no resolvable base, every [gone] branch is skipped"
else
  bad "N3: rc=$rc branch_left=$branch_left branch2_left=$branch2_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- O: a local branch named like the base must not shadow it ----------------
# A local branch "origin/main" would win over refs/remotes/origin/main for a
# short-name base. feat is unmerged; the local "origin/main" contains it.
read -r bare work < <(new_case caseO)
git -C "$work" checkout -q -b feat
commit_in "$work" feat.txt feat
git -C "$work" push -q -u origin feat
git -C "$work" branch -q origin/main feat
git -C "$work" checkout -q main
git -C "$work" push -q origin --delete feat
out="$(cd "$work" && "$src" feat 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] \
   && grep -q 'unintegrated commit(s) ahead of origin/main' <<<"$out"; then
  ok "O: a same-named local ref does not stand in for the remote base"
else
  bad "O: rc=$rc branch_left=$branch_left"; sed 's/^/  out| /' <<<"$out"
fi

# --- U: worktree stash holds an entry -> skipped, entry kept ------------------
# refs/worktree/stash (git-wt-stash) lives in the worktree's own git dir, so
# `git worktree remove` would take it along. The worktree is otherwise
# reapable (case A is the same setup without the entry).
read -r bare work < <(new_case caseU)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseU/wt" feat
git -C "$tmp/caseU/wt" update-ref --create-reflog -m kept refs/worktree/stash HEAD
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
stash_left=$(git -C "$tmp/caseU/wt" rev-parse -q --verify refs/worktree/stash >/dev/null 2>&1 && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseU/wt" ] && [ "$stash_left" = yes ] \
   && grep -q 'worktree stash ref exists' <<<"$out" \
   && grep -q 'git-wt-stash list' <<<"$out"; then
  ok "U: a worktree with a worktree stash entry is skipped, entry intact"
else
  bad "U: rc=$rc branch_left=$branch_left stash_left=$stash_left worktree=$([ -d "$tmp/caseU/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# --- V: the stash check itself fails -> skipped, not treated as "no stash" ----
read -r bare work < <(new_case caseV)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseV/wt" feat
git -C "$work" fetch -q --prune
out="$(cd "$work" && SHIM_FAIL_STASH_CHECK=1 PATH="$tmp/shim:$PATH" "$src" --no-fetch 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseV/wt" ] \
   && grep -q 'could not check the worktree stash' <<<"$out"; then
  ok "V: a failing stash check skips the worktree (fail closed)"
else
  bad "V: rc=$rc branch_left=$branch_left worktree=$([ -d "$tmp/caseV/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# --- W: only the main working tree has a worktree stash -> target is reaped --
# refs/worktree/stash resolves per worktree, so the check must ask the target
# (git -C "$wt"), not the worktree reap runs in. Asking the wrong one skips a
# reapable worktree.
read -r bare work < <(new_case caseW)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseW/wt" feat
git -C "$work" update-ref --create-reflog -m main-entry refs/worktree/stash HEAD
out="$(cd "$work" && "$src" feat 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
main_stash=$(git -C "$work" rev-parse -q --verify refs/worktree/stash >/dev/null 2>&1 && echo yes || echo no)
if [ "$rc" -eq 0 ] && [ "$branch_left" = no ] && [ ! -d "$tmp/caseW/wt" ] && [ "$main_stash" = yes ] \
   && grep -q 'reaped (1)' <<<"$out"; then
  ok "W: a stash only in the main working tree does not block reaping the target"
else
  bad "W: rc=$rc branch_left=$branch_left main_stash=$main_stash worktree=$([ -d "$tmp/caseW/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# --- X-Z: the git-wt-stash lock ($common/git-wt-stash.lock) ------------------
# X: a running holder -> reap waits, then stops with exit 1, nothing removed.
read -r bare work < <(new_case caseX)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseX/wt" feat
# A second [gone] branch (feat2) sorts after feat: the sweep stops at feat, so
# feat2 is neither waited for nor reported.
git -C "$work" branch feat2 feat
git -C "$work" push -q -u origin feat2
git -C "$work" push -q origin --delete feat2
git -C "$work" worktree add -q "$tmp/caseX/wt2" feat2
sleep 60 & live=$!
mkdir "$work/.git/git-wt-stash.lock"; echo "$live" >"$work/.git/git-wt-stash.lock/pid"
: >"$SLEEP_LOG"
out="$(cd "$work" && PATH="$tmp/nosleep:$PATH" "$src" 2>&1)"; rc=$?
waited="$(slept)"
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
branch2_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat2 >/dev/null && echo yes || echo no)
holder=$(cat "$work/.git/git-wt-stash.lock/pid" 2>/dev/null)
kill "$live" 2>/dev/null; wait "$live" 2>/dev/null
if [ "$rc" -eq 1 ] && [ "$waited" -ge 4 ] && [ "$waited" -lt 8 ] && [ "$branch_left" = yes ] && [ -d "$tmp/caseX/wt" ] \
   && [ "$branch2_left" = yes ] && [ -d "$tmp/caseX/wt2" ] \
   && [ "$holder" = "$live" ] \
   && grep -q "pid $live" <<<"$out" \
   && [ "$(grep -c 'could not take the git-wt-stash lock' <<<"$out")" -eq 1 ] \
   && ! grep -q 'feat2' <<<"$out"; then
  ok "X: a live git-wt-stash lock makes reap wait, then stop without removing anything or touching later branches"
else
  bad "X: rc=$rc waited=$waited branch_left=$branch_left branch2_left=$branch2_left holder=$holder worktree=$([ -d "$tmp/caseX/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# Y: the holder is no longer running -> the lock is reclaimed and reap proceeds.
read -r bare work < <(new_case caseY)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseY/wt" feat
sh -c 'exit 0' & dead=$!; wait "$dead"
mkdir "$work/.git/git-wt-stash.lock"; echo "$dead" >"$work/.git/git-wt-stash.lock/pid"
out="$(cd "$work" && "$src" feat 2>&1)"; rc=$?
branch_left=$(git -C "$work" rev-parse --verify -q refs/heads/feat >/dev/null && echo yes || echo no)
leftover=$(cd "$work/.git" && ls -d git-wt-stash.lock* 2>/dev/null)
if [ "$rc" -eq 0 ] && [ "$branch_left" = no ] && [ ! -d "$tmp/caseY/wt" ] && [ -z "$leftover" ]; then
  ok "Y: a stale git-wt-stash lock is reclaimed and the worktree is reaped"
else
  bad "Y: rc=$rc branch_left=$branch_left leftover=$leftover worktree=$([ -d "$tmp/caseY/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# Z: reap holds the lock at `git worktree remove` (the shim's parent is reap)
# and releases it afterwards.
read -r bare work < <(new_case caseZ)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseZ/wt" feat
git -C "$work" fetch -q --prune
# shellcheck disable=SC2016 # expanded by the shim
# The stash check runs in a command substitution, so the shim's parent may be that
# subshell: its parent (reap) is accepted too.
held_hook='p=$(cat "$(git rev-parse --git-common-dir)/git-wt-stash.lock/pid" 2>/dev/null); { [ "$p" = "$PPID" ] || [ "$p" = "$(ps -o ppid= -p "$PPID" | tr -d " ")" ]; } && echo held >>"'"$tmp/caseZ/seen"'"'
out="$(cd "$work" && SHIM_HOOK="$held_hook" SHIM_HOOK_STASH="$held_hook" \
  PATH="$tmp/shim:$PATH" "$src" --no-fetch feat 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$tmp/caseZ/seen" 2>/dev/null)" = $'held\nheld' ] && [ ! -d "$tmp/caseZ/wt" ] \
   && [ ! -e "$work/.git/git-wt-stash.lock" ]; then
  ok "Z: the lock is held at the stash check and at git worktree remove, and released afterwards"
else
  bad "Z: rc=$rc seen=$(cat "$tmp/caseZ/seen" 2>/dev/null | tr '\n' ,) lock=$([ -e "$work/.git/git-wt-stash.lock" ] && echo left || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# Z2: one sweep reaps two worktrees: the lock taken for the first is released
# before the second takes it (holding it would wait on itself and stop).
read -r bare work < <(new_case caseZ2)
merged_gone "$work"
# feat2 sits on the already merged commit, so it is [gone] and integrated too.
git -C "$work" branch feat2 feat
git -C "$work" push -q -u origin feat2
git -C "$work" push -q origin --delete feat2
git -C "$work" worktree add -q "$tmp/caseZ2/wt1" feat
git -C "$work" worktree add -q "$tmp/caseZ2/wt2" feat2
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -d "$tmp/caseZ2/wt1" ] && [ ! -d "$tmp/caseZ2/wt2" ] \
   && grep -q 'reaped (2)' <<<"$out"; then
  ok "Z2: one sweep reaps two worktrees, taking the lock for each in turn"
else
  bad "Z2: rc=$rc wt1=$([ -d "$tmp/caseZ2/wt1" ] && echo kept || echo gone) wt2=$([ -d "$tmp/caseZ2/wt2" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# Z3: the first worktree is skipped (its refs/worktree/stash exists) and the
# second is reaped: the skip path releases the lock, or the second would wait
# on it for 5 s and stop the sweep.
read -r bare work < <(new_case caseZ3)
merged_gone "$work"
git -C "$work" branch feat2 feat
git -C "$work" push -q -u origin feat2
git -C "$work" push -q origin --delete feat2
git -C "$work" worktree add -q "$tmp/caseZ3/wt1" feat
git -C "$work" worktree add -q "$tmp/caseZ3/wt2" feat2
git -C "$tmp/caseZ3/wt1" update-ref --create-reflog -m kept refs/worktree/stash HEAD
start=$SECONDS
out="$(cd "$work" && "$src" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ $((SECONDS - start)) -lt 4 ] && [ -d "$tmp/caseZ3/wt1" ] && [ ! -d "$tmp/caseZ3/wt2" ] \
   && grep -q 'reaped (1)' <<<"$out" && grep -q 'worktree stash ref exists' <<<"$out" \
   && [ ! -e "$work/.git/git-wt-stash.lock" ]; then
  ok "Z3: a worktree skipped for its stash releases the lock before the next one"
else
  bad "Z3: rc=$rc wt1=$([ -d "$tmp/caseZ3/wt1" ] && echo kept || echo gone) wt2=$([ -d "$tmp/caseZ3/wt2" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# Z4: the lock is held by a running process that lets go after about 0.5 s: reap
# waits, then takes it and reaps.
read -r bare work < <(new_case caseZ4)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseZ4/wt" feat
bash -c 'sleep 0.5; rm -rf "$1"' _ "$work/.git/git-wt-stash.lock" & holder=$!
mkdir "$work/.git/git-wt-stash.lock"; echo "$holder" >"$work/.git/git-wt-stash.lock/pid"
out="$(cd "$work" && timeout 8 "$src" feat 2>&1)"; rc=$?
wait "$holder" 2>/dev/null
if [ "$rc" -eq 0 ] && [ ! -d "$tmp/caseZ4/wt" ] && grep -q 'reaped (1)' <<<"$out" \
   && [ ! -e "$work/.git/git-wt-stash.lock" ]; then
  ok "Z4: reap waits for a holder that lets go, then reaps"
else
  bad "Z4: rc=$rc worktree=$([ -d "$tmp/caseZ4/wt" ] && echo kept || echo gone)"
  sed 's/^/  out| /' <<<"$out"
fi

# Z5: the lock dir cannot be removed at release (a stray file in it): reap warns
# naming the dir, still prints its report, and exits 0 (it runs with set -e).
read -r bare work < <(new_case caseZ5)
merged_gone "$work"
git -C "$work" worktree add -q "$tmp/caseZ5/wt" feat
git -C "$work" fetch -q --prune
# shellcheck disable=SC2016 # expanded by the shim
out="$(cd "$work" && SHIM_HOOK='touch "$(git rev-parse --git-common-dir)/git-wt-stash.lock/extra"' \
  PATH="$tmp/shim:$PATH" "$src" --no-fetch feat 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'reaped (1)' <<<"$out" \
   && grep -q "could not remove the lock .*git-wt-stash.lock" <<<"$out"; then
  ok "Z5: a lock dir that cannot be removed is warned about and the sweep goes on"
else
  bad "Z5: rc=$rc"
  sed 's/^/  out| /' <<<"$out"
fi

exit "$fail"
