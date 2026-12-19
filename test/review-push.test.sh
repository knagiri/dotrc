#!/usr/bin/env bash
# Tests for bin/review-push. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
bin="$here/../bin/review-push"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

git init -q --bare "$tmp/remote.git"
repo="$tmp/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
git -C "$repo" commit -q --allow-empty -m init
git -C "$repo" remote add origin "$tmp/remote.git"
git -C "$repo" switch -q -c feature/foo
git -C "$repo" commit -q --allow-empty -m change

push_json() { (cd "$repo" && . "$here/../bin/lib/review-list.sh" && d="$(rl_dir)" && cat "$d/push.json" 2>/dev/null); }
remote_head() { git -C "$tmp/remote.git" rev-parse --verify -q refs/heads/feature/foo; }

# --- no_prepush_reports_line + records_push_time + does_not_block_unconverged ---
# No hook of any kind, and no local convergence record: the push still goes.
out="$(cd "$repo" && "$bin" -q origin feature/foo 2>/dev/null)"; rc=$?
head="$(git -C "$repo" rev-parse HEAD)"
rec="$(push_json)"
if [ "$rc" -eq 0 ] && [ "$(remote_head)" = "$head" ]; then pass does_not_block_unconverged; else nope "does_not_block_unconverged: rc=$rc"; fi
if [ "$out" = "push 前のチェック無し。repo-baseline の適用を提案" ]; then pass no_prepush_reports_line; else nope "no_prepush_reports_line: $out"; fi
if [ "$(jq -r .head <<<"$rec")" = "$head" ] \
  && [[ "$(jq -r .time <<<"$rec")" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
  && [ -z "$(git -C "$repo" status --porcelain)" ]; then
  pass records_push_time
else
  nope "records_push_time: $rec"
fi

# --- a configured hook silences the line -------------------------------------
git -C "$repo" config hook.check.event pre-push
git -C "$repo" config hook.check.command true
git -C "$repo" commit -q --allow-empty -m change2
out="$(cd "$repo" && "$bin" -q origin feature/foo 2>/dev/null)"
if [ -z "$out" ] && [ "$(jq -r .head <<<"$(push_json)")" = "$(git -C "$repo" rev-parse HEAD)" ]; then
  pass configured_hook_no_line
else
  nope "configured_hook_no_line: out=$out"
fi

# --- hook_rejected_push_records_nothing --------------------------------------
before="$(push_json)"
git -C "$repo" config hook.check.command false
git -C "$repo" commit -q --allow-empty -m change3
(cd "$repo" && "$bin" -q origin feature/foo >/dev/null 2>&1); rc=$?
if [ "$rc" -ne 0 ] && [ "$(push_json)" = "$before" ] && [ "$(remote_head)" != "$(git -C "$repo" rev-parse HEAD)" ]; then
  pass hook_rejected_push_records_nothing
else
  nope "hook_rejected_push_records_nothing: rc=$rc rec=$(push_json)"
fi
git -C "$repo" config --unset-all hook.check.event
git -C "$repo" config --unset-all hook.check.command

# --- an old Git without `git hook list` --------------------------------------
# A git wrapper that refuses `hook list` the way Git 2.43 does (exit 129).
stub="$tmp/stub"; mkdir -p "$stub"
real_git="$(command -v git)"
cat >"$stub/git" <<STUB
#!/usr/bin/env bash
if [ "\${1:-}" = hook ] && [ "\${2:-}" = list ]; then echo "error: unknown subcommand: \\\`list'" >&2; exit 129; fi
exec "$real_git" "\$@"
STUB
chmod +x "$stub/git"
out="$(cd "$repo" && PATH="$stub:$PATH" "$bin" -q origin feature/foo 2>/dev/null)"
if [ "$out" = $'設定の hook は実行されない\npush 前のチェック無し。repo-baseline の適用を提案' ]; then
  pass old_git_reports_both
else
  nope "old_git_reports_both: $out"
fi
hooks="$(git -C "$repo" rev-parse --path-format=absolute --git-path hooks)"
mkdir -p "$hooks"
printf '#!/bin/sh\nexit 0\n' >"$hooks/pre-push"; chmod +x "$hooks/pre-push"
git -C "$repo" commit -q --allow-empty -m change4
out="$(cd "$repo" && PATH="$stub:$PATH" "$bin" -q origin feature/foo 2>/dev/null)"
if [ "$out" = "設定の hook は実行されない" ]; then pass old_git_with_hookdir_hook; else nope "old_git_with_hookdir_hook: $out"; fi

# --- Git before 2.36: `hook` is an unknown command and exits 1 ---------------
cat >"$stub/git" <<STUB
#!/usr/bin/env bash
if [ "\${1:-}" = hook ]; then echo "git: 'hook' is not a git command. See 'git --help'." >&2; exit 1; fi
exec "$real_git" "\$@"
STUB
git -C "$repo" commit -q --allow-empty -m change4b
out="$(cd "$repo" && PATH="$stub:$PATH" "$bin" -q origin feature/foo 2>/dev/null)"
if [ "$out" = "設定の hook は実行されない" ]; then pass pre_2_36_git_with_hookdir_hook; else nope "pre_2_36_git_with_hookdir_hook: $out"; fi
rm -f "$hooks/pre-push"
git -C "$repo" commit -q --allow-empty -m change4c
out="$(cd "$repo" && PATH="$stub:$PATH" "$bin" -q origin feature/foo 2>/dev/null)"
if [ "$out" = $'設定の hook は実行されない\npush 前のチェック無し。repo-baseline の適用を提案' ]; then pass pre_2_36_git_reports_both; else nope "pre_2_36_git_reports_both: $out"; fi

# --- `git hook list` failing in another way is reported, not read as an old Git ---------
cat >"$stub/git" <<STUB
#!/usr/bin/env bash
if [ "\${1:-}" = hook ] && [ "\${2:-}" = list ]; then echo "fatal: broken" >&2; exit 128; fi
exec "$real_git" "\$@"
STUB
git -C "$repo" commit -q --allow-empty -m change5
out="$(cd "$repo" && PATH="$stub:$PATH" "$bin" -q origin feature/foo 2>"$tmp/err")"; rc=$?
if [ "$rc" -eq 0 ] && [ -z "$out" ] && grep -qF 'review-push: git hook list failed (exit 128)' "$tmp/err" \
  && [ "$(remote_head)" = "$(git -C "$repo" rev-parse HEAD)" ]; then
  pass hook_list_other_failure_reported
else
  nope "hook_list_other_failure_reported: rc=$rc out=$out err=$(cat "$tmp/err")"
fi

exit "$fail"
