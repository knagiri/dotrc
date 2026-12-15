#!/usr/bin/env bash
# Functional tests for bin/claude-hook-main-branch-guard. Every fixture repo is made
# with `git init` under a mktemp dir. Each case feeds a PreToolUse hook input
# on stdin and checks the permissionDecision that comes back ("none" when the
# hook prints nothing).
#
# $CLAUDE_HOOK_MAIN_BRANCH_GUARD_BIN overrides the script under test, which is how the
# discrimination check is run (point it at a mutated copy).
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src="${CLAUDE_HOOK_MAIN_BRANCH_GUARD_BIN:-$here/../bin/claude-hook-main-branch-guard}"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t \
       GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

# run_hook <cwd> <command> -> prints the decision (or "none")
run_hook() {
  local out
  out="$(jq -n --arg c "$2" --arg d "$1" \
    '{hook_event_name: "PreToolUse", tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' \
    | "$src")"
  if [ -z "$out" ]; then echo none; else jq -r '.hookSpecificOutput.permissionDecision' <<<"$out"; fi
}

# expect <name> <want> <cwd> <command>
expect() {
  local got
  got="$(run_hook "$3" "$4")"
  if [ "$got" = "$2" ]; then echo "ok: $1"; else echo "FAIL: $1 (want $2, got $got)"; fail=1; fi
}

commit_in() { # <repo> <file> <msg>
  echo "$3" >>"$1/$2"
  git -C "$1" add "$2"
  git -C "$1" commit -q -m "$3"
}

# clone_with_remote <dir> <default-branch> -> a clone of a bare remote whose
# HEAD is <default-branch>, with one commit; origin/HEAD is set by the clone.
clone_with_remote() {
  local d="$1" defb="$2"
  mkdir -p "$d"
  git init -q -b "$defb" "$d/seed"
  commit_in "$d/seed" init.txt init
  git init -q --bare -b "$defb" "$d/remote.git"
  git -C "$d/seed" push -q "$d/remote.git" "HEAD:refs/heads/$defb"
  git clone -q "$d/remote.git" "$d/work"
}

mkdir -p "$tmp/elsewhere"

# ===================== branch creation in a main working tree =====================
clone_with_remote "$tmp/b1" main
bm="$tmp/b1/work"                       # main working tree
git -C "$bm" worktree add -q -b featb "$tmp/b1/wt"
bw="$tmp/b1/wt"                         # linked worktree
mkdir -p "$bm/sub"

expect "branch: switch -c in main working tree -> ask" ask "$bm" "git switch -c foo"
expect "branch: checkout -b in main working tree -> ask" ask "$bm" "git checkout -b foo"
expect "branch: switch -C -> ask" ask "$bm" "git switch -C foo"
expect "branch: switch --create -> ask" ask "$bm" "git switch --create foo"
expect "branch: switch --force-create -> ask" ask "$bm" "git switch --force-create foo origin/main"
expect "branch: switch --create=foo -> ask" ask "$bm" "git switch --create=foo"
expect "branch: switch -cfoo (glued) -> ask" ask "$bm" "git switch -cfoo"
expect "branch: switch --force-create=foo -> ask" ask "$bm" "git switch --force-create=foo"
expect "branch: switch --orphan -> ask" ask "$bm" "git switch --orphan foo"
expect "branch: switch --orphan=foo -> ask" ask "$bm" "git switch --orphan=foo"
expect "branch: checkout --orphan -> ask" ask "$bm" "git checkout --orphan foo"
expect "branch: checkout --orphan=foo -> ask" ask "$bm" "git checkout --orphan=foo"
expect "branch: checkout -bfoo (glued) -> ask" ask "$bm" "git checkout -bfoo"
expect "branch: checkout -B -> ask" ask "$bm" "git checkout -B foo"
expect "branch: checkout -q -b (flag after another) -> ask" ask "$bm" "git checkout -q -b foo origin/main"
expect "branch: subdir of main working tree -> ask" ask "$bm/sub" "git switch -c foo"
expect "branch: wrapper and && before -> ask" ask "$bm" "true && timeout 5 git switch -c foo"
expect "branch: git -C <main> from linked worktree -> ask" ask "$bw" "git -C $bm switch -c foo"
expect "branch: switch -c in linked worktree -> none" none "$bw" "git switch -c foo"
expect "branch: checkout -b in linked worktree -> none" none "$bw" "git checkout -b foo"
expect "branch: git -C <wt> from main working tree -> none" none "$bm" "git -C $bw switch -c foo"
expect "branch: plain switch in main working tree -> none" none "$bm" "git switch main"
expect "branch: plain checkout in main working tree -> none" none "$bm" "git checkout main"
expect "branch: checkout -- <path> -> none" none "$bm" "git checkout -- -b"
expect "branch: worktree add -b in main working tree -> none" none "$bm" "git worktree add -b x ../x"
expect "branch: checkout -qb (bundled, known limit) -> none" none "$bm" "git checkout -qb foo"
expect "branch: git branch <name> -> none" none "$bm" "git branch foo"
expect "branch: not a git repo -> none" none "$tmp/elsewhere" "git switch -c foo"
expect "branch: unresolved -C -> none" none "$bm" 'git -C "$PWD" switch -c foo'
# Known limit: cd is not followed.
expect "branch: cd <wt> && switch -c from main (cd not followed) -> ask" ask "$bm" "cd $bw && git switch -c foo"
# git commit is not judged here (githooks/pre-commit does it), even in a main
# working tree on the integration branch.
expect "commit: main working tree on main -> none" none "$bm" "git commit -m x"

# Submodule checkout: its git dir is both paths -> treated as a main working tree.
git init -q -b main "$tmp/b2-sub"; commit_in "$tmp/b2-sub" a.txt a
git -C "$bm" -c protocol.file.allow=always submodule add -q "$tmp/b2-sub" smod >/dev/null 2>&1
expect "branch: submodule checkout -> ask" ask "$bm/smod" "git switch -c foo"

reason="$(jq -n --arg c "git switch -c foo" --arg d "$bm" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' \
  | "$src" | jq -r '.hookSpecificOutput.permissionDecisionReason')"
case "$reason" in
  *"main working tree"*"一手の修正"*"会話として詰め"*delegate-to-worktree*"担い手に明示指定されたときだけ claude-worktree"*"main checkout での作業を名指ししたときだけ"*"この場で"*"場所の許可ではない"*"worktree へ移らせる"*) echo "ok: branch: ask reason names delegation and main-only approval" ;;
  *) echo "FAIL: branch: ask reason: $reason"; fail=1 ;;
esac

# ============================ command-string parsing ============================
# Separators: ; && || | and newlines cut parts.
expect "parse: pipe then switch -c -> ask" ask "$bm" "echo hi | git switch -c foo"
expect "parse: newline-separated switch -c -> ask" ask "$bm" $'echo hi\ngit switch -c foo'
expect "parse: commit then switch -c -> ask" ask "$bm" "git commit -m x; git switch -c foo"
expect "parse: || then switch -c -> ask" ask "$bm" "false || git switch -c foo"

# Redirections are dropped, and a spaced redirect target is not taken as a flag.
expect "parse: redirections around switch -c -> ask" ask "$bm" "git switch -c foo 2>&1 >/dev/null | tail -1"
expect "parse: spaced redirect target is not taken as a flag -> none" none "$bm" "git switch main 2> -c"
expect "parse: spaced &> redirect target is not taken as a flag -> none" none "$bm" "git checkout main &> -b"
# Quotes are stripped from arguments.
expect "parse: quoted flag -> ask" ask "$bm" 'git checkout "-b" foo'
expect "parse: single-quoted flag -> ask" ask "$bm" "git switch '-c' foo"

# Only a git at the start of a part counts.
expect "parse: rg \"git switch -c\" docs -> none" none "$bm" 'rg "git switch -c foo" docs'
expect "parse: echo \"git switch -c\" -> none" none "$bm" 'echo "git switch -c foo"'
expect "parse: echo git switch -c (unquoted) -> none" none "$bm" "echo git switch -c foo"
expect "parse: git log --grep switch -> none" none "$bm" "git log --grep switch"

# Quoted text is not read, so a commit message line reading `git switch -c`
# is seen. That is accepted: it only costs an approval prompt.
expect "parse: 'git switch -c' in a commit message, main working tree -> ask" ask "$bm" $'git commit -m "x\ngit switch -c foo\n"'
expect "parse: 'git switch -c' in a commit message, linked worktree -> none" none "$bw" $'git commit -m "x\ngit switch -c foo\n"'

# Env assignments and wrappers before git.
expect "parse: env assignment before git -> ask" ask "$bm" "GIT_PAGER=cat git switch -c foo"
expect "parse: timeout wrapper -> ask" ask "$bm" "timeout 30 git switch -c foo"
expect "parse: timeout -k wrapper -> ask" ask "$bm" "timeout -k 5 30 git switch -c foo"
expect "parse: nice -n wrapper -> ask" ask "$bm" "nice -n 10 git switch -c foo"
expect "parse: nice -10 wrapper -> ask" ask "$bm" "nice -10 git switch -c foo"
expect "parse: nohup wrapper -> ask" ask "$bm" "nohup git switch -c foo"
expect "parse: stdbuf wrapper -> ask" ask "$bm" "stdbuf -oL git switch -c foo"
expect "parse: time wrapper -> ask" ask "$bm" "time git switch -c foo"
expect "parse: command wrapper -> ask" ask "$bm" "command git switch -c foo"
expect "parse: env wrapper -> ask" ask "$bm" "env X=1 git switch -c foo"
expect "parse: env -u wrapper -> ask" ask "$bm" "env -u X git switch -c foo"
expect "parse: xargs wrapper -> ask" ask "$bm" "echo x | xargs -n 1 git switch -c"
expect "parse: wrapper in a linked worktree -> none" none "$bw" "timeout 30 git switch -c foo"
expect "parse: wrapped non-git command -> none" none "$bm" "timeout 30 ls"

# Global options before the subcommand, and path forms of git.
expect "parse: git -c k=v switch -c -> ask" ask "$bm" "git -c core.pager=cat switch -c foo"
expect "parse: /usr/bin/git -> ask" ask "$bm" "/usr/bin/git switch -c foo"
expect "parse: space-separated --git-dir skipped -> ask" ask "$bm" "git --git-dir .git switch -c foo"
expect "parse: --work-tree <dir> skipped -> ask" ask "$bm" "git --work-tree . switch -c foo"

# -C values apply in order, each relative to the previous dir.
expect "parse: -C given twice, ending in main -> ask" ask "$tmp" "git -C $tmp/b1 -C work switch -c foo"
expect "parse: -C given twice, ending in wt -> none" none "$tmp" "git -C $tmp/b1 -C wt switch -c foo"
expect "parse: -C relative to cwd -> ask" ask "$tmp/b1" "git -C work switch -c foo"
expect "parse: quoted literal -C path -> ask" ask "$bw" "git -C \"$bm\" switch -c foo"
expect "parse: -C missing dir -> none" none "$bm" "git -C $tmp/nonexistent switch -c foo"
expect "parse: -C \$(pwd) -> none" none "$bm" 'git -C $(pwd) switch -c foo'

# cwd missing from the hook input: falls back to the process cwd.
out="$(cd "$bm" && jq -n --arg c "git switch -c foo" '{tool_name:"Bash",tool_input:{command:$c}}' | "$src" | jq -r '.hookSpecificOutput.permissionDecision')"
if [ "$out" = ask ]; then echo "ok: parse: no cwd in input falls back to \$PWD"; else echo "FAIL: parse: no cwd fallback (got '$out')"; fail=1; fi

# ~ in a -C value resolves against $HOME: from a linked worktree cwd, the call
# is asked about only when ~/work resolved to the main working tree.
out="$(jq -n --arg c "git -C ~/work switch -c foo" --arg d "$bw" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' \
  | HOME="$tmp/b1" "$src" | jq -r '.hookSpecificOutput.permissionDecision')"
if [ "$out" = ask ]; then echo "ok: parse: -C ~/<main> resolves HOME -> ask"; else echo "FAIL: parse: -C ~ (got '$out')"; fail=1; fi

# Known limit: a -C value containing a space is not seen, so the call passes.
clone_with_remote "$tmp/sp ace" main
expect "parse: -C value with a space is not detected (known limit) -> none" none "$bw" "git -C \"$tmp/sp ace/work\" switch -c foo"

# Several hits in one call: one ask, with one reason line per hit.
out="$(jq -n --arg c "git switch -c foo; git checkout -b bar" --arg d "$bm" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' | "$src")"
d="$(jq -r '.hookSpecificOutput.permissionDecision' <<<"$out")"
r="$(jq -r '.hookSpecificOutput.permissionDecisionReason' <<<"$out")"
if [ "$d" = ask ] && [ "$(grep -c 'を確認する:' <<<"$r")" = 2 ]; then
  echo "ok: two hits in one call -> ask with two reason lines"
else echo "FAIL: two hits (got $d / $r)"; fail=1; fi

# The output carries the event name Claude Code expects.
ev="$(jq -n --arg c "git switch -c foo" --arg d "$bm" '{tool_name:"Bash",tool_input:{command:$c},cwd:$d}' \
  | "$src" | jq -r '.hookSpecificOutput.hookEventName')"
if [ "$ev" = PreToolUse ]; then echo "ok: output hookEventName is PreToolUse"; else echo "FAIL: hookEventName: $ev"; fail=1; fi

# A missing jq or git: one stderr line, exit 1.
bin_without() { # <tool-to-omit> -> a PATH dir holding the other one only
  local d="$tmp/path-without-$1" t
  mkdir -p "$d"
  for t in jq git; do [ "$t" = "$1" ] || ln -sf "$(command -v "$t")" "$d/$t"; done
  echo "$d"
}
for missing in jq git; do
  pd="$(bin_without "$missing")"
  err="$(PATH="$pd" "$(command -v bash)" "$src" </dev/null 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" = 1 ] && [ "$(wc -l <<<"$err")" = 1 ] && [[ $err == *"$missing not found"* ]]; then
    echo "ok: missing $missing -> exit 1 with one stderr line"
  else
    echo "FAIL: missing $missing (rc=$rc, err=$err)"; fail=1
  fi
done

# Not a Bash tool call -> nothing.
out="$(jq -n --arg d "$bm" '{tool_name:"Edit",tool_input:{command:"git switch -c foo"},cwd:$d}' | "$src")"
if [ -z "$out" ]; then echo "ok: non-Bash tool -> none"; else echo "FAIL: non-Bash tool printed $out"; fail=1; fi

# git stash is no longer judged here (permissions deny it; git-wt-stash
# replaces it).
expect "stash: git stash pop -> none" none "$bm" "git stash pop"

# settings.json registers this hook under its current name. A stale or
# misspelled name is only a runtime "command not found" (non-blocking), which
# would silently disable the guard. $CLAUDE_HOOK_MAIN_BRANCH_GUARD_SETTINGS
# overrides the file for the discrimination check.
settings="${CLAUDE_HOOK_MAIN_BRANCH_GUARD_SETTINGS:-$here/../dot/claude/settings.json}"
settings_check() { # <label> <jq filter>
  if jq -e "$2" "$settings" >/dev/null; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi
}
settings_check "settings: PreToolUse Bash registers claude-hook-main-branch-guard" \
  '[.hooks.PreToolUse[] | select(.matcher=="Bash") | .hooks[] | select(.type=="command" and .command=="claude-hook-main-branch-guard")] | length >= 1'
settings_check "settings: no hook still uses the old claude-hook-git-guard name" \
  '[.hooks[][]?.hooks[]? | select(.command=="claude-hook-git-guard")] | length == 0'
if [ -x "$here/../bin/claude-hook-main-branch-guard" ]; then
  echo "ok: bin/claude-hook-main-branch-guard is executable"
else echo "FAIL: bin/claude-hook-main-branch-guard is not executable"; fail=1; fi

exit "$fail"
