#!/usr/bin/env bash
# Tests for `bin/agent-session handoff` (and `bin/lib/claude-queue-db.sh`
# cq_session_meta). No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# Loose umask so mode-600 assertions prove agent-session's own umask 077 works.
umask 022

bin="$here/../bin/agent-session"
compat="$here/../bin/claude-session"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

# Verify compat symlink exists and points to agent-session.
if [ -L "$compat" ] && [ "$(readlink "$compat")" = "agent-session" ]; then
  pass "bin/claude-session is a relative symlink to agent-session"
else
  nope "bin/claude-session symlink check failed"
fi

# --- git fixtures (main checkout + linked worktree under .worktrees/) --------
repo="$tmp/my.repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
echo "base" >"$repo/app.txt"
git -C "$repo" add app.txt
git -C "$repo" commit -q -m "initial commit"
echo "dirty" >>"$repo/app.txt"

wt="$repo/.worktrees/feat-x"
git -C "$repo" worktree add -q -b feat/x "$wt"
echo "wt-change" >"$wt/wt.txt"

# --- fake stores & SQLite queue DB -------------------------------------------
claude_cfg="$tmp/claude-cfg"
agy_app="$tmp/agy-app"
state_home="$tmp/state"
mkdir -p "$claude_cfg/projects" "$agy_app/brain" "$agy_app/conversations" "$state_home"

cid="11111111-2222-3333-4444-555555555555"
gid="aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001"
enc_repo="${repo//\//-}"
enc_repo="${enc_repo//./-}"
mkdir -p "$claude_cfg/projects/$enc_repo"
c_transcript="$claude_cfg/projects/$enc_repo/$cid.jsonl"
cat >"$c_transcript" <<EOF
{"type":"user","cwd":"$repo","sessionId":"$cid","message":{"role":"user","content":"<command-name>/clear</command-name>"}}
{"type":"user","cwd":"$repo","sessionId":"$cid","message":{"role":"user","content":"Implement widget validation for empty strings"}}
{"type":"user","cwd":"$repo","sessionId":"$cid","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ignored tool result"}]}}
{"type":"assistant","cwd":"$repo","sessionId":"$cid","message":{"role":"assistant","content":[{"type":"text","text":"I added empty-string validation in app.txt."}]}}
{"truncated_trailing_line
EOF

mkdir -p "$agy_app/brain/$gid/.system_generated/logs"
g_transcript="$agy_app/brain/$gid/.system_generated/logs/transcript.jsonl"
cat >"$g_transcript" <<'EOF'
{"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>\nDesign the new retry policy for worker jobs.\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>"}
{"step_index":1,"type":"GENERIC","content":"raw command output should be skipped"}
{"step_index":2,"type":"PLANNER_RESPONSE","content":"Agreed on exponential backoff with jitter capped at 30s."}
{"broken_trailing_line
EOF
: >"$agy_app/conversations/$gid.db"

qdb="$tmp/queue.db"
sqlite3 "$qdb" <<EOF
CREATE TABLE sessions (
  session_id TEXT PRIMARY KEY,
  cwd TEXT,
  transcript_path TEXT,
  agent TEXT NOT NULL DEFAULT 'claude'
);
INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES
  ('$cid', '$repo', '$c_transcript', 'claude'),
  ('$gid', '$wt', '$g_transcript', 'agy');
EOF

# --- stubs -------------------------------------------------------------------
stubs="$tmp/stubs"
mkdir -p "$stubs"

cat >"$stubs/claude" <<'EOF'
#!/usr/bin/env bash
set -eu
[ -z "${CLAUDE_STUB_ARGV:-}" ] || printf '%s\n' "$@" >"$CLAUDE_STUB_ARGV"
[ -z "${CLAUDE_STUB_ENV:-}" ] || env | sort >"$CLAUDE_STUB_ENV"
if [ -n "${CLAUDE_STUB_STDIN:-}" ]; then cat >"$CLAUDE_STUB_STDIN"; else cat >/dev/null; fi
[ -z "${CLAUDE_STUB_OUT:-}" ] || printf '%s\n' "$CLAUDE_STUB_OUT"
exit "${CLAUDE_STUB_RC:-0}"
EOF
chmod +x "$stubs/claude"

cat >"$stubs/agy" <<'EOF'
#!/usr/bin/env bash
set -eu
[ -z "${AGY_STUB_ARGV:-}" ] || printf '%s\n' "$@" >"$AGY_STUB_ARGV"
[ -z "${AGY_STUB_ENV:-}" ] || env | sort >"$AGY_STUB_ENV"
[ -z "${AGY_STUB_OUT:-}" ] || printf '%s\n' "$AGY_STUB_OUT"
exit "${AGY_STUB_RC:-0}"
EOF
chmod +x "$stubs/agy"

cat >"$stubs/tmux" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ "${1:-}" = "has-session" ]; then
  exit "${TMUX_STUB_HAS:-1}"
fi
[ -z "${TMUX_STUB_ARGV:-}" ] || printf '%s\n' "$@" >"$TMUX_STUB_ARGV"
[ -z "${TMUX_STUB_ENV:-}" ] || env | sort >"$TMUX_STUB_ENV"
printf 'my_repo:2\t@9\t%%42\n'
EOF
chmod +x "$stubs/tmux"

cat >"$stubs/mise" <<'EOF'
#!/usr/bin/env bash
set -eu
[ -z "${MISE_STUB_ARGV:-}" ] || printf '%s\n' "$@" >"$MISE_STUB_ARGV"
exit 0
EOF
chmod +x "$stubs/mise"

cat >"$stubs/agent-queue" <<'EOF'
#!/usr/bin/env bash
set -eu
[ -z "${AQ_STUB_LOG:-}" ] || printf '%s\n' "$*" >>"$AQ_STUB_LOG"
exit "${AQ_STUB_RC:-0}"
EOF
chmod +x "$stubs/agent-queue"

run_handoff() {
  local -a extra=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do extra+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  out="$(env \
    -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CLAUDE_JOB_DIR \
    -u ANTIGRAVITY_CONVERSATION_ID -u ANTIGRAVITY_AGENT -u ANTIGRAVITY_TRAJECTORY_ID \
    -u TMUX -u TMUX_PANE -u AGENT_MODEL_CLAUDE_LIGHT -u AGENT_MODEL_AGY_LIGHT \
    -u AGENT_SESSION_HANDOFF_TIMEOUT \
    PATH="$stubs:$PATH" \
    CLAUDE_CONFIG_DIR="$claude_cfg" \
    ANTIGRAVITY_APP_DATA_DIR="$agy_app" \
    XDG_STATE_HOME="$state_home" \
    AGENT_QUEUE_DB="$qdb" \
    "${extra[@]}" \
    "$bin" handoff "$@" 2>"$tmp/err")"
  rc=$?
  err="$(cat "$tmp/err")"
}

# --- 1. Claude -> agy handoff via DB + agy light-tier summarizer -------------
llm_md='## 最初の依頼
Validate empty strings.

## 主要な決定事項・HOW と制約
Check empty input before processing.

## 実施済み変更と関連ファイル
- app.txt

## 残タスク・未解決の質問
- Add unit tests.'

run_handoff \
  CLAUDE_CODE_SESSION_ID="$cid" TMUX_PANE=%7 \
  AGY_STUB_ARGV="$tmp/agy.argv" \
  AGY_STUB_ENV="$tmp/agy.env" \
  AGY_STUB_OUT="$llm_md" \
  --
hpath="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -n "$hpath" ] && [ -f "$hpath" ] \
   && [ "$(stat -c %a "$hpath")" = "600" ] \
   && [[ "$hpath" == "$state_home/agent-handoffs/my.repo/"*"-11111111.md" ]] \
   && grep -q 'target_agent: agy' "$hpath" \
   && grep -q 'Validate empty strings.' "$hpath" \
   && grep -q 'initial commit' "$hpath" \
   && grep -q 'M app.txt' "$hpath" \
   && grep -qx -- '--sandbox' "$tmp/agy.argv" \
   && grep -q 'read_file(\*)' "$tmp/agy.argv" \
   && grep -q 'write_file(\*)' "$tmp/agy.argv" \
   && grep -q 'command(\*)' "$tmp/agy.argv" \
   && grep -qx -- 'gemini-4-carbon-low' "$tmp/agy.argv" \
   && grep -q 'BEGIN-DATA-[0-9a-f]\{16\}' "$tmp/agy.argv" \
   && grep -q 'Implement widget validation for empty strings' "$tmp/agy.argv" \
   && ! grep -q 'ignored tool result' "$tmp/agy.argv" \
   && grep -qx 'AGENT_QUEUE_IGNORE=1' "$tmp/agy.env" \
   && ! grep -q '^TMUX_PANE=' "$tmp/agy.env" \
   && ! grep -q '^CLAUDE_CODE_SESSION_ID=' "$tmp/agy.env"; then
  pass "Claude -> agy handoff uses agy light tier, isolates env, omits tool_result, writes mode-600 summary with git state"
else
  nope "Claude -> agy handoff failed (rc=$rc hpath=$hpath out=$out err=$err)"
fi

# --- 2. agy -> Claude handoff via 8-hex prefix + claude light summarizer -----
run_handoff \
  ANTIGRAVITY_CONVERSATION_ID="$gid" TMUX_PANE=%8 \
  CLAUDE_STUB_ARGV="$tmp/claude.argv" \
  CLAUDE_STUB_ENV="$tmp/claude.env" \
  CLAUDE_STUB_STDIN="$tmp/claude.prompt" \
  CLAUDE_STUB_OUT="$llm_md" \
  -- aaaaaaaa
hpath2="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath2" ] \
   && grep -q 'source_agent: agy' "$hpath2" \
   && grep -q 'target_agent: claude' "$hpath2" \
   && grep -q 'linked worktree' "$hpath2" \
   && grep -qx -- '--no-session-persistence' "$tmp/claude.argv" \
   && grep -A1 -Fx -- '--tools' "$tmp/claude.argv" | grep -Fxq '' \
   && grep -qx -- 'haiku' "$tmp/claude.argv" \
   && grep -q 'Design the new retry policy for worker jobs.' "$tmp/claude.prompt" \
   && grep -q 'Agreed on exponential backoff with jitter capped at 30s.' "$tmp/claude.prompt" \
   && ! grep -q 'raw command output should be skipped' "$tmp/claude.prompt" \
   && grep -qx 'AGENT_QUEUE_IGNORE=1' "$tmp/claude.env" \
   && ! grep -q '^ANTIGRAVITY_CONVERSATION_ID=' "$tmp/claude.env"; then
  pass "agy -> Claude handoff resolves 8-hex prefix, parses agy transcript, runs claude haiku with --tools ''"
else
  nope "agy -> Claude handoff failed (rc=$rc out=$out err=$err)"
fi

# --- 3. Summarizer failure falls back to deterministic summary ---------------
run_handoff AGY_STUB_RC=1 -- "$cid"
hpath3="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath3" ] \
   && grep -q 'falling back to deterministic summary' <<<"$err" \
   && grep -q 'summary_mode: deterministic' "$hpath3" \
   && grep -q 'Implement widget validation for empty strings' "$hpath3"; then
  pass "summarizer failure falls back cleanly to deterministic summary with stderr warning"
else
  nope "summarizer fallback failed (rc=$rc out=$out err=$err)"
fi

# --- 4. --no-llm skips summarizer completely ---------------------------------
rm -f "$tmp/agy-nollm.argv"
run_handoff AGY_STUB_ARGV="$tmp/agy-nollm.argv" -- --no-llm "$cid"
if [ "$rc" -eq 0 ] && [ ! -e "$tmp/agy-nollm.argv" ] && grep -q 'summary  : deterministic' <<<"$out"; then
  pass "--no-llm skips LLM summarizer and writes deterministic summary"
else
  nope "--no-llm failed (rc=$rc out=$out err=$err)"
fi

# --- 5. --launch on main checkout & linked worktree + --mark-done ------------
aq_log="$tmp/aq.log"; : >"$aq_log"
run_handoff \
  TMUX_STUB_HAS=0 TMUX_STUB_ARGV="$tmp/tmux-main.argv" TMUX_STUB_ENV="$tmp/tmux-main.env" \
  AQ_STUB_LOG="$aq_log" \
  CLAUDE_CODE_SESSION_ID="$cid" TMUX_PANE=%3 \
  -- --no-llm --launch --mark-done "$cid"
if [ "$rc" -eq 0 ] \
   && grep -qx -- 'new-window' "$tmp/tmux-main.argv" \
   && grep -qx -- '=my_repo:' "$tmp/tmux-main.argv" \
   && grep -qx -- "$repo" "$tmp/tmux-main.argv" \
   && grep -qx -- 'agy' "$tmp/tmux-main.argv" \
   && grep -qx -- '-i' "$tmp/tmux-main.argv" \
   && ! grep -q '^CLAUDE_CODE_SESSION_ID=' "$tmp/tmux-main.env" \
   && [ "$(cat "$aq_log")" = "done $cid" ] \
   && grep -q 'marked   : done' <<<"$out"; then
  pass "--launch on main checkout sanitizes tmux session name, opens new-window, launches agy, and --mark-done marks source done"
else
  nope "--launch main + --mark-done failed (rc=$rc out=$out err=$err)"
fi

# Linked worktree under .worktrees/ -> canonical tmux session `<repo>_<wt>` (new-session when absent).
run_handoff \
  TMUX_STUB_HAS=1 TMUX_STUB_ARGV="$tmp/tmux-wt.argv" \
  -- --no-llm --launch "$gid"
if [ "$rc" -eq 0 ] \
   && grep -qx -- 'new-session' "$tmp/tmux-wt.argv" \
   && grep -qx -- 'my_repo_feat-x' "$tmp/tmux-wt.argv" \
   && grep -qx -- "$wt" "$tmp/tmux-wt.argv" \
   && grep -qx -- 'claude' "$tmp/tmux-wt.argv" \
   && grep -qx -- '--permission-mode' "$tmp/tmux-wt.argv"; then
  pass "--launch on .worktrees/<wt> creates canonical <repo>_<wt> tmux session and launches claude"
else
  nope "--launch linked worktree failed (rc=$rc out=$out err=$err)"
fi

# --- 6. Filesystem discovery without queue DB & explicit --to ----------------
run_handoff AGENT_QUEUE_DB="$tmp/missing.db" -- --no-llm --to claude "$cid"
if [ "$rc" -eq 0 ] && grep -q 'from     : claude' <<<"$out" && grep -q 'to       : claude' <<<"$out"; then
  pass "handoff resolves session from local store without queue DB and honors explicit --to"
else
  nope "no-DB handoff failed (rc=$rc out=$out err=$err)"
fi

# --- 6b. Empty trailing DB fields, --mark-done failure, self-handoff, cq_session_meta ---
empty_id="22222222-3333-4444-5555-666666666666"
ambig1="33333333-0000-0000-0000-000000000001"
ambig2="33333333-0000-0000-0000-000000000002"
sqlite3 "$qdb" <<EOF
INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES
  ('$empty_id', '$repo', '', 'claude'),
  ('$ambig1', '$repo', '', 'claude'),
  ('$ambig2', '$repo', '', 'agy');
EOF

# Empty transcript_path in DB must not crash under set -euo pipefail.
run_handoff -- --no-llm "$empty_id"
if [ "$rc" -eq 0 ] && grep -q "from     : claude ($empty_id)" <<<"$out"; then
  pass "handoff handles DB row with empty trailing transcript_path under set -euo pipefail"
else
  nope "empty transcript_path DB row failed (rc=$rc out=$out err=$err)"
fi

# --mark-done failure still saves handoff and prints path, while exiting non-zero.
run_handoff AQ_STUB_RC=1 -- --no-llm --mark-done "$cid"
hpath_md="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -ne 0 ] && [ -n "$hpath_md" ] && [ -f "$hpath_md" ] && grep -q 'failed to mark source session' <<<"$err"; then
  pass "--mark-done failure preserves saved handoff file and exits non-zero"
else
  nope "--mark-done failure handling (rc=$rc hpath=$hpath_md out=$out err=$err)"
fi

# Self-handoff with no DB row and no local transcript falls back to caller env + PWD.
self_id="44444444-5555-6666-7777-888888888888"
run_handoff AGENT_QUEUE_DB="$tmp/missing.db" ANTIGRAVITY_CONVERSATION_ID="$self_id" -- --no-llm
if [ "$rc" -eq 0 ] && grep -q "from     : agy ($self_id)" <<<"$out" && grep -q 'to       : claude' <<<"$out"; then
  pass "self-handoff without DB or local transcript falls back to caller env and PWD"
else
  nope "self-handoff fallback failed (rc=$rc out=$out err=$err)"
fi

# Direct cq_session_meta unit tests (including legacy DB without agent column under set -e).
legacy_db="$tmp/legacy.db"
sqlite3 "$legacy_db" <<EOF
CREATE TABLE sessions (session_id TEXT PRIMARY KEY, cwd TEXT, transcript_path TEXT);
INSERT INTO sessions VALUES ('$cid', '', '');
EOF
meta_out="$(set -e; AGENT_QUEUE_DB="$legacy_db" bash -euo pipefail -c '. "$1"; cq_session_meta "$2"' _ "$here/../bin/lib/claude-queue-db.sh" "$cid")"
meta_rc=$?
if [ "$meta_rc" -eq 0 ] && grep -qx "$cid" <<<"$meta_out" && grep -qx 'claude' <<<"$meta_out"; then
  pass "cq_session_meta succeeds under set -e on legacy DB lacking agent column"
else
  nope "cq_session_meta legacy DB failed (rc=$meta_rc out=$meta_out)"
fi

AGENT_QUEUE_DB="$qdb" bash -c '. "$1"; cq_session_meta 33333333' _ "$here/../bin/lib/claude-queue-db.sh" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && pass "cq_session_meta returns 2 on ambiguous 8-hex prefix" || nope "cq_session_meta ambiguous rc=$rc"

AGENT_QUEUE_DB="$qdb" bash -c '. "$1"; cq_session_meta 99999999' _ "$here/../bin/lib/claude-queue-db.sh" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 1 ] && pass "cq_session_meta returns 1 when session not found" || nope "cq_session_meta not-found rc=$rc"

AGENT_QUEUE_DB="$tmp/missing.db" bash -c '. "$1"; cq_session_meta "$2"' _ "$here/../bin/lib/claude-queue-db.sh" "$cid" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 3 ] && pass "cq_session_meta returns 3 when DB is missing" || nope "cq_session_meta missing DB rc=$rc"

# --- 7. Validation errors ----------------------------------------------------
run_handoff -- --to bogus "$cid"
[ "$rc" -ne 0 ] && pass "rejects invalid --to" || nope "accepted invalid --to"

run_handoff -- not-a-uuid
[ "$rc" -ne 0 ] && pass "rejects malformed session id" || nope "accepted malformed session id"

run_handoff -- 99999999-9999-9999-9999-999999999999
[ "$rc" -ne 0 ] && pass "rejects unknown session id" || nope "accepted unknown session id"

# --- 8. Discrimination controls ----------------------------------------------
mut_dir="$tmp/mut-bin"
mkdir -p "$mut_dir"
cp -a "$here/../bin/lib" "$mut_dir/lib"

# Mutant A: weaken umask 077 -> umask 022 -> file mode is no longer 600.
sed 's|^umask 077$|umask 022|' "$bin" >"$mut_dir/agent-session"
chmod +x "$mut_dir/agent-session"
if cmp -s "$bin" "$mut_dir/agent-session"; then
  nope "control A: mutant identical"
else
  mut_state="$tmp/mut-state"
  mut_out="$(env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
    PATH="$stubs:$PATH" CLAUDE_CONFIG_DIR="$claude_cfg" ANTIGRAVITY_APP_DATA_DIR="$agy_app" \
    XDG_STATE_HOME="$mut_state" AGENT_QUEUE_DB="$qdb" \
    "$mut_dir/agent-session" handoff --no-llm "$cid" 2>/dev/null)"
  mut_path="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$mut_out")"
  if [ -f "$mut_path" ] && [ "$(stat -c %a "$mut_path")" != "600" ]; then
    pass "control A: weakening umask 077 produces non-600 handoff file (mode test discriminates)"
  else
    nope "control A: mutant mode was still $(stat -c %a "$mut_path" 2>/dev/null || echo missing)"
  fi
fi

# Mutant B: break default opposite resolution -> claude session no longer targets agy.
sed 's|to_agent="$(agent_opposite "$src_agent")"|to_agent="$src_agent"|' "$bin" >"$mut_dir/agent-session"
chmod +x "$mut_dir/agent-session"
if cmp -s "$bin" "$mut_dir/agent-session"; then
  nope "control B: mutant identical"
else
  mut_out="$(env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
    PATH="$stubs:$PATH" CLAUDE_CONFIG_DIR="$claude_cfg" ANTIGRAVITY_APP_DATA_DIR="$agy_app" \
    XDG_STATE_HOME="$tmp/mut-state-b" AGENT_QUEUE_DB="$qdb" \
    "$mut_dir/agent-session" handoff --no-llm "$cid" 2>/dev/null)"
  if grep -q 'to       : claude' <<<"$mut_out"; then
    pass "control B: breaking opposite resolution changes default target to source agent (test discriminates)"
  else
    nope "control B: mutant output unexpected: $mut_out"
  fi
fi

exit "$fail"
