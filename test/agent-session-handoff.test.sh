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

# Verify restored claude-session --help contract details are present.
help_out="$("$bin" --help 2>&1)"
if grep -q 'meta.json (format 1)' <<<"$help_out" \
   && grep -q 'Not carried:' <<<"$help_out" \
   && grep -q 'auto mode' <<<"$help_out" \
   && grep -q 'creating the session if absent' <<<"$help_out" \
   && grep -q 'total_turns > 4' <<<"$help_out" \
   && grep -q '112640 bytes' <<<"$help_out" \
   && grep -q '114688 bytes' <<<"$help_out"; then
  pass "--help retains claude-session contract rationale and documents handoff auto mode & Map-Reduce guards"
else
  nope "--help missing expected contract details"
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
{"type":"assistant","cwd":"$repo","sessionId":"$cid","message":{"role":"assistant","content":[{"type":"text","text":"I added empty-string validation in app.txt."},{"type":"tool_use","id":"u1","name":"Edit","input":{"file_path":"$repo/app.txt"}},{"type":"tool_use","id":"u2","name":"Read","input":{"file_path":"$repo/README.md"}},{"type":"tool_use","id":"u3","name":"Bash","input":{"command":"bash test/widget.test.sh\necho second-line"}}]}}
{"truncated_trailing_line
EOF

mkdir -p "$agy_app/brain/$gid/.system_generated/logs"
g_transcript="$agy_app/brain/$gid/.system_generated/logs/transcript.jsonl"
cat >"$g_transcript" <<'EOF'
{"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>\nDesign the new retry policy for worker jobs.\n</USER_REQUEST>\n<ADDITIONAL_METADATA>\ntime\n</ADDITIONAL_METADATA>"}
{"step_index":1,"type":"GENERIC","content":"raw command output should be skipped"}
{"step_index":2,"type":"PLANNER_RESPONSE","content":"Agreed on exponential backoff with jitter capped at 30s.","tool_calls":[{"name":"edit_file","args":{"Path":"/repo/worker.go"}},{"name":"read_file","args":{"Path":"/repo/retry.go"}},{"name":"run_command","args":{"CommandLine":"go test ./internal/worker"}}]}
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
if [ -n "${CLAUDE_STUB_LOG_DIR:-}" ]; then
  mkdir -p "$CLAUDE_STUB_LOG_DIR"
  seq_f="$CLAUDE_STUB_LOG_DIR/call-$$-$RANDOM"
  printf '%s\n' "$@" >"${seq_f}.argv"
  cat >"${seq_f}.stdin"
else
  [ -z "${CLAUDE_STUB_ARGV:-}" ] || printf '%s\n' "$@" >"$CLAUDE_STUB_ARGV"
  [ -z "${CLAUDE_STUB_ENV:-}" ] || env | sort >"$CLAUDE_STUB_ENV"
  if [ -n "${CLAUDE_STUB_STDIN:-}" ]; then cat >"$CLAUDE_STUB_STDIN"; else cat >/dev/null; fi
fi
[ -z "${CLAUDE_STUB_ERR:-}" ] || printf '%s\n' "$CLAUDE_STUB_ERR" >&2
[ -z "${CLAUDE_STUB_OUT:-}" ] || printf '%s\n' "$CLAUDE_STUB_OUT"
exit "${CLAUDE_STUB_RC:-0}"
EOF
chmod +x "$stubs/claude"

cat >"$stubs/agy" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ -n "${AGY_STUB_LOG_DIR:-}" ]; then
  mkdir -p "$AGY_STUB_LOG_DIR"
  seq_f="$AGY_STUB_LOG_DIR/call-$$-$RANDOM"
  printf '%s\n' "$@" >"${seq_f}.argv"
fi
[ -z "${AGY_STUB_ARGV:-}" ] || printf '%s\n' "$@" >"$AGY_STUB_ARGV"
[ -z "${AGY_STUB_ENV:-}" ] || env | sort >"$AGY_STUB_ENV"
if [ -n "${AGY_STUB_FAIL_PATTERN:-}" ] && printf '%s\n' "$@" | grep -qE "$AGY_STUB_FAIL_PATTERN"; then
  [ -z "${AGY_STUB_ERR:-}" ] || printf '%s\n' "$AGY_STUB_ERR" >&2
  exit "${AGY_STUB_FAIL_RC:-1}"
fi
[ -z "${AGY_STUB_ERR:-}" ] || printf '%s\n' "$AGY_STUB_ERR" >&2
if [ -n "${AGY_STUB_MAP_OUT:-}" ] && printf '%s\n' "$@" | grep -q 'Chunk '; then
  printf '%s\n' "$AGY_STUB_MAP_OUT"
elif [ -n "${AGY_STUB_OUT:-}" ]; then
  printf '%s\n' "$AGY_STUB_OUT"
fi
exit "${AGY_STUB_RC:-0}"
EOF
chmod +x "$stubs/agy"

cat >"$stubs/tmux" <<'EOF'
#!/usr/bin/env bash
set -eu
case "${1:-}" in
  has-session)
    exit "${TMUX_STUB_HAS:-1}"
    ;;
  list-panes)
    if [ "${TMUX_STUB_PANE_STATE+set}" = set ]; then
      [ -z "$TMUX_STUB_PANE_STATE" ] || printf '%s\n' "$TMUX_STUB_PANE_STATE"
    else
      printf '%%42 0\n'
    fi
    exit 0
    ;;
esac
[ -z "${TMUX_STUB_ARGV:-}" ] || printf '%s\n' "$@" >"$TMUX_STUB_ARGV"
[ -z "${TMUX_STUB_ENV:-}" ] || env | sort >"$TMUX_STUB_ENV"
if [ "${TMUX_STUB_CREATE_RC:-0}" -ne 0 ]; then
  echo "tmux stub: simulated create failure" >&2
  exit "$TMUX_STUB_CREATE_RC"
fi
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
    -u TMUX -u TMUX_PANE \
    -u AGENT_SESSION_HANDOFF_TIMEOUT -u AGENT_HANDOFF_TIER \
    -u AGENT_HANDOFF_ONESHOT_MAX_BYTES -u AGENT_HANDOFF_CHUNK_BYTES -u AGENT_HANDOFF_MAX_CHUNKS \
    -u AGENT_HANDOFF_MAP_PARALLEL \
    PATH="$stubs:$PATH" \
    CLAUDE_CONFIG_DIR="$claude_cfg" \
    ANTIGRAVITY_APP_DATA_DIR="$agy_app" \
    XDG_STATE_HOME="$state_home" \
    AGENT_QUEUE_DB="$qdb" \
    AGENT_MODEL_CLAUDE_STANDARD="stub-claude-std" \
    AGENT_MODEL_CLAUDE_LIGHT="stub-claude-light" \
    AGENT_MODEL_AGY_STANDARD="stub-agy-std" \
    AGENT_MODEL_AGY_LIGHT="stub-agy-light" \
    AGENT_SESSION_LAUNCH_CHECK_DELAY="0" \
    "${extra[@]}" \
    "$bin" handoff "$@" 2>"$tmp/err")"
  rc=$?
  err="$(cat "$tmp/err")"
}

llm_md='## 最初の依頼
Validate empty strings.

## 主要な決定事項・HOW と制約
Check empty input before processing. Rejected regex-only check as brittle.

## 実施済み変更と関連ファイル
- app.txt

## 残タスク・未解決の質問
- Next step: add unit tests.'

# --- 1. Claude -> agy 1-shot handoff via DB + standard tier + tool metadata --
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
   && grep -q 'summary_mode: llm (agy standard, 1-shot)' "$hpath" \
   && grep -q 'coverage: from-start (2 turns, 1-shot)' "$hpath" \
   && grep -q 'Validate empty strings.' "$hpath" \
   && grep -q '## ツール活動履歴（自動収集）' "$hpath" \
   && grep -q "$repo/app.txt" "$hpath" \
   && grep -q 'bash test/widget.test.sh' "$hpath" \
   && grep -q 'initial commit' "$hpath" \
   && grep -q 'M app.txt' "$hpath" \
   && grep -qx -- '--sandbox' "$tmp/agy.argv" \
   && grep -q 'read_file(\*)' "$tmp/agy.argv" \
   && grep -q 'write_file(\*)' "$tmp/agy.argv" \
   && grep -q 'edit_file(\*)' "$tmp/agy.argv" \
   && grep -q 'command(\*)' "$tmp/agy.argv" \
   && grep -qx -- 'stub-agy-std' "$tmp/agy.argv" \
   && grep -q 'BEGIN-DATA-[0-9a-f]\{16\}' "$tmp/agy.argv" \
   && grep -q '\[ORIGIN_REQUEST\]' "$tmp/agy.argv" \
   && grep -q '\[TOOL_ACTIVITY\]' "$tmp/agy.argv" \
   && grep -q 'Implement widget validation for empty strings' "$tmp/agy.argv" \
   && ! grep -q 'ignored tool result' "$tmp/agy.argv" \
   && grep -qx 'AGENT_QUEUE_IGNORE=1' "$tmp/agy.env" \
   && ! grep -q '^TMUX_PANE=' "$tmp/agy.env" \
   && ! grep -q '^CLAUDE_CODE_SESSION_ID=' "$tmp/agy.env"; then
  pass "Claude -> agy 1-shot uses standard tier, isolates env, extracts tools & origin, writes mode-600 summary"
else
  nope "Claude -> agy handoff failed (rc=$rc hpath=$hpath out=$out err=$err)"
fi

# --- 2. agy -> Claude handoff via 8-hex prefix + standard tier ---------------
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
   && grep -q '/repo/worker.go' "$hpath2" \
   && grep -q 'go test ./internal/worker' "$hpath2" \
   && grep -qx -- '--no-session-persistence' "$tmp/claude.argv" \
   && grep -A1 -Fx -- '--tools' "$tmp/claude.argv" | grep -Fxq '' \
   && grep -qx -- 'stub-claude-std' "$tmp/claude.argv" \
   && grep -q 'Design the new retry policy for worker jobs.' "$tmp/claude.prompt" \
   && grep -q 'Agreed on exponential backoff with jitter capped at 30s.' "$tmp/claude.prompt" \
   && ! grep -q 'raw command output should be skipped' "$tmp/claude.prompt" \
   && grep -qx 'AGENT_QUEUE_IGNORE=1' "$tmp/claude.env" \
   && ! grep -q '^ANTIGRAVITY_CONVERSATION_ID=' "$tmp/claude.env"; then
  pass "agy -> Claude handoff resolves 8-hex prefix, extracts agy tool_calls, runs claude standard with --tools ''"
else
  nope "agy -> Claude handoff failed (rc=$rc out=$out err=$err)"
fi

# --- 2b. Claude compaction summary + isSidechain exclusion + `<error>` kept ---
cp_cid="55555555-6666-4777-8888-999999999999"
cp_c_tp="$claude_cfg/projects/$enc_repo/$cp_cid.jsonl"
cat >"$cp_c_tp" <<EOF
{"type":"user","cwd":"$repo","isSidechain":false,"message":{"role":"user","content":"Initial goal: migrate auth to OIDC"}}
{"type":"assistant","cwd":"$repo","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"PRE_COMPACT_NOISE_SHOULD_NOT_APPEAR"}]}}
{"type":"user","cwd":"$repo","isSidechain":true,"message":{"role":"user","content":"SIDECHAIN_PROMPT_MUST_BE_EXCLUDED"}}
{"type":"system","subtype":"compact_boundary","isSidechain":false}
{"type":"user","cwd":"$repo","isCompactSummary":true,"isSidechain":false,"message":{"role":"user","content":"CLAUDE_COMPACT_SUMMARY_BODY: Decided PKCE flow, rejected implicit grant."}}
{"type":"user","cwd":"$repo","isSidechain":false,"message":{"role":"user","content":"<error> token refresh failed with 401"}}
{"type":"assistant","cwd":"$repo","isSidechain":false,"message":{"role":"assistant","content":[{"type":"text","text":"Investigating 401 refresh path."}]}}
EOF
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$cp_cid', '$repo', '$cp_c_tp', 'claude');"

run_handoff AGY_STUB_ARGV="$tmp/cp-claude.argv" AGY_STUB_OUT="$llm_md" -- "$cp_cid"
hpath_cp_c="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_cp_c" ] \
   && grep -q 'coverage: from-checkpoint(claude) (2 turns, 1-shot)' "$hpath_cp_c" \
   && grep -q 'Initial goal: migrate auth to OIDC' "$tmp/cp-claude.argv" \
   && grep -q 'CLAUDE_COMPACT_SUMMARY_BODY: Decided PKCE flow' "$tmp/cp-claude.argv" \
   && grep -q '<error> token refresh failed with 401' "$tmp/cp-claude.argv" \
   && ! grep -q 'PRE_COMPACT_NOISE_SHOULD_NOT_APPEAR' "$tmp/cp-claude.argv" \
   && ! grep -q 'SIDECHAIN_PROMPT_MUST_BE_EXCLUDED' "$tmp/cp-claude.argv"; then
  pass "Claude compaction anchors origin + isCompactSummary, excludes isSidechain, keeps non-system '<' user text"
else
  nope "Claude compaction extraction failed (rc=$rc out=$out err=$err)"
fi

# --- 2c. agy CHECKPOINT with truncated_fields pulls full summary from transcript_full.jsonl ---
cp_gid="bbbbbbbb-cccc-4ddd-8eee-ffffffff0002"
mkdir -p "$agy_app/brain/$cp_gid/.system_generated/logs"
cp_g_tp="$agy_app/brain/$cp_gid/.system_generated/logs/transcript.jsonl"
cp_g_full="$agy_app/brain/$cp_gid/.system_generated/logs/transcript_full.jsonl"
cat >"$cp_g_tp" <<'EOF'
{"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>\nOriginal agy objective: redesign cache\n</USER_REQUEST>"}
{"step_index":1,"type":"PLANNER_RESPONSE","content":"PRE_CHECKPOINT_TURN_OLD"}
{"step_index":5,"type":"CHECKPOINT","truncated_fields":["content"],"content":"TRUNCATED_AGY_CHECKPOINT_SHORT"}
{"step_index":6,"type":"USER_INPUT","content":"<USER_REQUEST>\nProceed with LRU eviction\n</USER_REQUEST>"}
{"step_index":7,"type":"PLANNER_RESPONSE","content":"Implementing LRU eviction."}
EOF
cat >"$cp_g_full" <<'EOF'
{"step_index":0,"type":"USER_INPUT","content":"<USER_REQUEST>\nOriginal agy objective: redesign cache\n</USER_REQUEST>"}
{"step_index":5,"type":"CHECKPOINT","truncated_fields":null,"content":"FULL_AGY_CHECKPOINT_FROM_FULL_TRANSCRIPT: decided bounded LRU with metrics."}
EOF
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$cp_gid', '$wt', '$cp_g_tp', 'agy');"

run_handoff CLAUDE_STUB_STDIN="$tmp/cp-agy.prompt" CLAUDE_STUB_OUT="$llm_md" -- "$cp_gid"
hpath_cp_g="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_cp_g" ] \
   && grep -q 'coverage: from-checkpoint(agy-full) (2 turns, 1-shot)' "$hpath_cp_g" \
   && grep -q 'Original agy objective: redesign cache' "$tmp/cp-agy.prompt" \
   && grep -q 'FULL_AGY_CHECKPOINT_FROM_FULL_TRANSCRIPT' "$tmp/cp-agy.prompt" \
   && grep -q 'Proceed with LRU eviction' "$tmp/cp-agy.prompt" \
   && ! grep -q 'PRE_CHECKPOINT_TURN_OLD' "$tmp/cp-agy.prompt" \
   && ! grep -q 'TRUNCATED_AGY_CHECKPOINT_SHORT' "$tmp/cp-agy.prompt"; then
  pass "agy CHECKPOINT streams full summary from transcript_full.jsonl and anchors origin + post-checkpoint turns"
else
  nope "agy CHECKPOINT extraction failed (rc=$rc out=$out err=$err)"
fi

# --- 2d. 2-stage Map-Reduce (payload > oneshot_max) + chunk cap omission -----
mr_cid="66666666-7777-4888-8999-aaaaaaaaaaaa"
mr_tp="$claude_cfg/projects/$enc_repo/$mr_cid.jsonl"
: >"$mr_tp"
for ((i = 1; i <= 12; i++)); do
  printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"Turn %d user request with substantial context padding alpha beta gamma delta epsilon zeta eta theta iota kappa."}}\n' "$repo" "$i" >>"$mr_tp"
  printf '{"type":"assistant","cwd":"%s","message":{"role":"assistant","content":[{"type":"text","text":"Turn %d assistant decision noting constraint-%d and file-%d.go with extra detail."}]}}\n' "$repo" "$i" "$i" "$i" >>"$mr_tp"
done
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$mr_cid', '$repo', '$mr_tp', 'claude');"

mr_logs="$tmp/mr-logs"
rm -rf "$mr_logs"
map_md='### [Chunk] 決定事項・制約
- Preserved mid-session constraints.'
run_handoff \
  AGENT_HANDOFF_ONESHOT_MAX_BYTES=600 \
  AGENT_HANDOFF_CHUNK_BYTES=500 \
  AGENT_HANDOFF_MAX_CHUNKS=8 \
  AGY_STUB_LOG_DIR="$mr_logs" \
  AGY_STUB_MAP_OUT="$map_md" \
  AGY_STUB_OUT="$llm_md" \
  -- "$mr_cid"
hpath_mr="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
map_calls="$(grep -rl 'stub-agy-light' "$mr_logs"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
reduce_calls="$(grep -rl 'stub-agy-std' "$mr_logs"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
reduce_argv="$(grep -rl 'stub-agy-std' "$mr_logs"/*.argv 2>/dev/null | head -n 1)"
if [ "$rc" -eq 0 ] && [ -f "$hpath_mr" ] \
   && [ "$map_calls" -ge 2 ] && [ "$reduce_calls" -eq 1 ] \
   && grep -q 'summary_mode: llm (agy map:light+reduce:standard,' "$hpath_mr" \
   && grep -q 'coverage: from-start (24 turns, map-reduce ' "$hpath_mr" \
   && grep -q '\[ORIGIN_REQUEST\]' "$reduce_argv" \
   && grep -q '\[CHUNK_SUMMARIES\]' "$reduce_argv" \
   && grep -q '\[RECENT_TURNS_RAW\]' "$reduce_argv" \
   && grep -q 'Turn 12 assistant decision' "$reduce_argv"; then
  pass "2-stage Map-Reduce maps chunks on light tier and reduces with standard tier + origin + raw tail"
else
  nope "Map-Reduce failed (rc=$rc map_calls=$map_calls reduce_calls=$reduce_calls out=$out err=$err)"
fi

# Chunk cap omission: max_chunks=1 must record omitted turn range explicitly.
mr_logs2="$tmp/mr-logs2"
rm -rf "$mr_logs2"
run_handoff \
  AGENT_HANDOFF_ONESHOT_MAX_BYTES=600 \
  AGENT_HANDOFF_CHUNK_BYTES=500 \
  AGENT_HANDOFF_MAX_CHUNKS=1 \
  AGY_STUB_LOG_DIR="$mr_logs2" \
  AGY_STUB_MAP_OUT="$map_md" \
  AGY_STUB_OUT="$llm_md" \
  -- "$mr_cid"
hpath_mr2="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_mr2" ] \
   && grep -q 'omitted: turns ' "$hpath_mr2" \
   && grep -q 'exceeded 1 chunks; omitting turns ' <<<"$err"; then
  pass "Map-Reduce exceeding max chunks warns and records omitted turns in coverage header"
else
  nope "Map-Reduce max chunks omission check failed (rc=$rc out=$out err=$err)"
fi

# Map chunk failure + partial batch early break: remaining batches must not run.
mr_logs_mapfail="$tmp/mr-logs-mapfail"
rm -rf "$mr_logs_mapfail"
run_handoff \
  AGENT_HANDOFF_ONESHOT_MAX_BYTES=600 \
  AGENT_HANDOFF_CHUNK_BYTES=500 \
  AGENT_HANDOFF_MAX_CHUNKS=8 \
  AGENT_HANDOFF_MAP_PARALLEL=2 \
  AGY_STUB_LOG_DIR="$mr_logs_mapfail" \
  AGY_STUB_FAIL_PATTERN='Chunk 1/' \
  AGY_STUB_ERR='map chunk 1 boom' \
  AGY_STUB_MAP_OUT="$map_md" \
  AGY_STUB_OUT="$llm_md" \
  -- "$mr_cid"
hpath_mf="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
mf_map_calls="$(grep -rl 'stub-agy-light' "$mr_logs_mapfail"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
mf_reduce_calls="$(grep -rl 'stub-agy-std' "$mr_logs_mapfail"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" -eq 0 ] && [ -f "$hpath_mf" ] \
   && [ "$mf_map_calls" -le 2 ] && [ "$mf_map_calls" -ge 1 ] && [ "$mf_reduce_calls" -eq 0 ] \
   && grep -q 'map stage failed; falling back to deterministic summary' <<<"$err" \
   && grep -q 'summary_mode: deterministic' "$hpath_mf"; then
  pass "Map-Reduce map failure breaks early after partial batch and falls back to deterministic"
else
  nope "Map-Reduce map failure check failed (rc=$rc map=$mf_map_calls reduce=$mf_reduce_calls err=$err)"
fi

# Reduce failure after successful maps falls back to deterministic summary.
mr_logs_redfail="$tmp/mr-logs-redfail"
rm -rf "$mr_logs_redfail"
run_handoff \
  AGENT_HANDOFF_ONESHOT_MAX_BYTES=600 \
  AGENT_HANDOFF_CHUNK_BYTES=500 \
  AGENT_HANDOFF_MAX_CHUNKS=8 \
  AGY_STUB_LOG_DIR="$mr_logs_redfail" \
  AGY_STUB_FAIL_PATTERN='\[CHUNK_SUMMARIES\]' \
  AGY_STUB_ERR='reduce boom' \
  AGY_STUB_MAP_OUT="$map_md" \
  AGY_STUB_OUT="$llm_md" \
  -- "$mr_cid"
hpath_rf="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
rf_map_calls="$(grep -rl 'stub-agy-light' "$mr_logs_redfail"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
rf_reduce_calls="$(grep -rl 'stub-agy-std' "$mr_logs_redfail"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" -eq 0 ] && [ -f "$hpath_rf" ] \
   && [ "$rf_map_calls" -ge 2 ] && [ "$rf_reduce_calls" -eq 1 ] \
   && grep -q 'reduce stage failed; falling back to deterministic summary' <<<"$err" \
   && grep -q 'summary_mode: deterministic' "$hpath_rf"; then
  pass "Map-Reduce reduce failure after successful maps falls back to deterministic"
else
  nope "Map-Reduce reduce failure check failed (rc=$rc map=$rf_map_calls reduce=$rf_reduce_calls err=$err)"
fi

# agy 1-shot prompt exceeding 112640 bytes with total_turns > 4 auto-switches to Map-Reduce.
big_cid="66666666-7777-4888-8999-bbbbbbbbbbbb"
big_tp="$claude_cfg/projects/$enc_repo/$big_cid.jsonl"
: >"$big_tp"
pad_3400="$(printf 'x%.0s' {1..3400})"
for ((i = 1; i <= 18; i++)); do
  printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"Turn %d user %s"}}\n' "$repo" "$i" "$pad_3400" >>"$big_tp"
  printf '{"type":"assistant","cwd":"%s","message":{"role":"assistant","content":[{"type":"text","text":"Turn %d asst %s"}]}}\n' "$repo" "$i" "$pad_3400" >>"$big_tp"
done
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$big_cid', '$repo', '$big_tp', 'claude');"

mr_logs_auto="$tmp/mr-logs-auto"
rm -rf "$mr_logs_auto"
run_handoff \
  AGENT_HANDOFF_ONESHOT_MAX_BYTES=500000 \
  AGENT_HANDOFF_CHUNK_BYTES=40960 \
  AGENT_HANDOFF_MAX_CHUNKS=8 \
  AGY_STUB_LOG_DIR="$mr_logs_auto" \
  AGY_STUB_MAP_OUT="$map_md" \
  AGY_STUB_OUT="$llm_md" \
  -- "$big_cid"
hpath_auto="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
auto_map_calls="$(grep -rl 'stub-agy-light' "$mr_logs_auto"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
auto_reduce_calls="$(grep -rl 'stub-agy-std' "$mr_logs_auto"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" -eq 0 ] && [ -f "$hpath_auto" ] \
   && [ "$auto_map_calls" -ge 2 ] && [ "$auto_reduce_calls" -eq 1 ] \
   && grep -q 'summary_mode: llm (agy map:light+reduce:standard,' "$hpath_auto"; then
  pass "agy 1-shot prompt >112640 bytes with total_turns > 4 auto-switches to Map-Reduce"
else
  nope "agy >112640B auto Map-Reduce check failed (rc=$rc map=$auto_map_calls reduce=$auto_reduce_calls err=$err)"
fi

# run_handoff_summarizer refuses agy prompts > 114688 bytes (e.g. oversized reduce prompt).
big_map_out="$(printf '### [Chunk] 決定事項・制約\n- %s' "$(printf 'm%.0s' {1..4200})")"
mr_logs_over="$tmp/mr-logs-over"
rm -rf "$mr_logs_over"
run_handoff \
  AGENT_HANDOFF_ONESHOT_MAX_BYTES=600 \
  AGENT_HANDOFF_CHUNK_BYTES=3500 \
  AGENT_HANDOFF_MAX_CHUNKS=35 \
  AGY_STUB_LOG_DIR="$mr_logs_over" \
  AGY_STUB_MAP_OUT="$big_map_out" \
  AGY_STUB_OUT="$llm_md" \
  -- "$big_cid"
hpath_over="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
over_reduce_calls="$(grep -rl 'stub-agy-std' "$mr_logs_over"/*.argv 2>/dev/null | wc -l | tr -d ' ')"
if [ "$rc" -eq 0 ] && [ -f "$hpath_over" ] \
   && [ "$over_reduce_calls" -eq 0 ] \
   && grep -q 'exceeds agy argv safety limit (112 KiB)' <<<"$err" \
   && grep -q 'reduce stage failed; falling back to deterministic summary' <<<"$err" \
   && grep -q 'summary_mode: deterministic' "$hpath_over"; then
  pass "run_handoff_summarizer refuses agy prompt >114688 bytes before invoking agy and falls back"
else
  nope "agy >114688B refusal check failed (rc=$rc reduce=$over_reduce_calls err=$err)"
fi

# --- 3. Summarizer failure diagnostics + heading validation + dynamic fence ---
run_handoff AGY_STUB_RC=1 AGY_STUB_ERR="agy: rate limited 429" -- "$cid"
hpath3="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath3" ] \
   && grep -q 'exit 1 -- agy: rate limited 429' <<<"$err" \
   && grep -q 'falling back to deterministic summary' <<<"$err" \
   && grep -q 'summary_mode: deterministic' "$hpath3" \
   && grep -q 'Implement widget validation for empty strings' "$hpath3"; then
  pass "agy summarizer failure surfaces exit code & stderr reason and falls back cleanly"
else
  nope "agy summarizer fallback failed (rc=$rc out=$out err=$err)"
fi

# Claude-target summarizer failure fallback.
run_handoff CLAUDE_STUB_RC=124 CLAUDE_STUB_ERR="timed out" -- "$gid"
hpath3c="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath3c" ] \
   && grep -q 'timeout after 120s (rc=124)' <<<"$err" \
   && grep -q 'summary_mode: deterministic' "$hpath3c"; then
  pass "claude summarizer timeout surfaces timeout diagnostic and falls back cleanly"
else
  nope "claude summarizer fallback failed (rc=$rc out=$out err=$err)"
fi

# Invalid model output (missing 4 required headings) must be rejected, not written.
run_handoff AGY_STUB_OUT="Sorry, I cannot summarize this right now." -- "$cid"
hpath_bad_h="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_bad_h" ] \
   && grep -q 'missing one or more required headings' <<<"$err" \
   && grep -q 'summary_mode: deterministic' "$hpath_bad_h" \
   && ! grep -q 'Sorry, I cannot summarize' "$hpath_bad_h"; then
  pass "summarizer output missing required headings is rejected and falls back cleanly"
else
  nope "heading validation fallback failed (rc=$rc out=$out err=$err)"
fi

# Deterministic fallback with embedded `~~~~` uses a longer fence & keeps compaction summary.
fence_cid="77777777-8888-4999-8aaa-bbbbbbbbbbbb"
fence_tp="$claude_cfg/projects/$enc_repo/$fence_cid.jsonl"
cat >"$fence_tp" <<EOF
{"type":"user","cwd":"$repo","message":{"role":"user","content":"Fix fence escaping with ~~~~ inside markdown"}}
{"type":"user","cwd":"$repo","isCompactSummary":true,"message":{"role":"user","content":"COMPACT_FOR_FALLBACK_TEST"}}
EOF
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$fence_cid', '$repo', '$fence_tp', 'claude');"
run_handoff -- --no-llm "$fence_cid"
hpath_f="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_f" ] \
   && grep -q '^~~~~~text$' "$hpath_f" \
   && grep -q 'COMPACT_FOR_FALLBACK_TEST' "$hpath_f"; then
  pass "deterministic fallback uses dynamic tilde fence (>4) and includes compaction summary"
else
  nope "dynamic fence / compaction fallback failed (rc=$rc hpath=$hpath_f err=$err)"
fi

# Corrupt transcript (no valid JSON objects) without --no-llm: emits stderr warning,
# skips LLM summarizer completely, prints (transcript excerpt unavailable), and omits
# tool activity block when no tools ran.
bad_cid="88888888-9999-4aaa-8bbb-cccccccccccc"
bad_tp="$claude_cfg/projects/$enc_repo/$bad_cid.jsonl"
printf 'not json at all\nstill broken\n' >"$bad_tp"
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$bad_cid', '$repo', '$bad_tp', 'claude');"
rm -f "$tmp/bad-agy.argv"
run_handoff AGY_STUB_ARGV="$tmp/bad-agy.argv" -- "$bad_cid"
hpath_bad="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_bad" ] \
   && [ ! -e "$tmp/bad-agy.argv" ] \
   && grep -q 'contained no valid JSON objects' <<<"$err" \
   && grep -q '(transcript excerpt unavailable)' "$hpath_bad" \
   && ! grep -q '\[DIALOGUE\]' "$hpath_bad" \
   && ! grep -q '## ツール活動履歴（自動収集）' "$hpath_bad"; then
  pass "corrupt transcript without --no-llm warns, skips LLM, omits empty dialogue/tool sections"
else
  nope "corrupt transcript handling failed (rc=$rc err=$err)"
fi

# Turnless valid transcript (0 visible turns) without --no-llm: skips LLM and warns.
turnless_cid="88888888-9999-4aaa-8bbb-dddddddddddd"
turnless_tp="$claude_cfg/projects/$enc_repo/$turnless_cid.jsonl"
printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"<command-name>/clear</command-name>"}}\n' "$repo" >"$turnless_tp"
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$turnless_cid', '$repo', '$turnless_tp', 'claude');"
rm -f "$tmp/turnless-agy.argv"
run_handoff AGY_STUB_ARGV="$tmp/turnless-agy.argv" -- "$turnless_cid"
hpath_tl="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_tl" ] \
   && [ ! -e "$tmp/turnless-agy.argv" ] \
   && grep -q 'yielded no visible dialogue or compaction summary' <<<"$err" \
   && grep -q '(transcript excerpt unavailable)' "$hpath_tl" \
   && ! grep -q '## ツール活動履歴（自動収集）' "$hpath_tl"; then
  pass "turnless valid transcript without --no-llm warns, skips LLM, emits unavailable marker"
else
  nope "turnless valid transcript handling failed (rc=$rc err=$err)"
fi

# Single mid-file malformed JSONL line warns (unlike trailing truncated line).
midbad_cid="88888888-9999-4aaa-8bbb-eeeeeeeeeeee"
midbad_tp="$claude_cfg/projects/$enc_repo/$midbad_cid.jsonl"
cat >"$midbad_tp" <<EOF
{"type":"user","cwd":"$repo","message":{"role":"user","content":"First valid turn"}}
{"corrupt_mid_line
{"type":"assistant","cwd":"$repo","message":{"role":"assistant","content":[{"type":"text","text":"Second valid turn"}]}}
EOF
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$midbad_cid', '$repo', '$midbad_tp', 'claude');"
run_handoff -- --no-llm "$midbad_cid"
if [ "$rc" -eq 0 ] && grep -q 'skipped 1 malformed JSONL lines' <<<"$err"; then
  pass "single mid-file malformed JSONL line emits warning"
else
  nope "single mid-file malformed JSONL warning missing (rc=$rc err=$err)"
fi

# Multiple malformed lines + 0 visible turns emits both malformed and no-dialogue warnings.
bothwarn_cid="88888888-9999-4aaa-8bbb-ffffffffffff"
bothwarn_tp="$claude_cfg/projects/$enc_repo/$bothwarn_cid.jsonl"
cat >"$bothwarn_tp" <<EOF
{"bad1
{"type":"user","cwd":"$repo","message":{"role":"user","content":"<command-name>/clear</command-name>"}}
{"bad2
EOF
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$bothwarn_cid', '$repo', '$bothwarn_tp', 'claude');"
run_handoff -- --no-llm "$bothwarn_cid"
if [ "$rc" -eq 0 ] \
   && grep -q 'skipped 2 malformed JSONL lines' <<<"$err" \
   && grep -q 'yielded no visible dialogue or compaction summary' <<<"$err"; then
  pass "malformed JSONL lines with zero visible turns emit both warnings independently"
else
  nope "combined malformed + no-dialogue warnings missing (rc=$rc err=$err)"
fi

# Stale nonexistent transcript_path in DB emits warning and clears stale path from metadata.
stale_cid="a1111111-aaaa-4bbb-8ccc-111111111111"
stale_tp="$tmp/nonexistent-stale-transcript.jsonl"
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$stale_cid', '$repo', '$stale_tp', 'claude');"
run_handoff -- --no-llm "$stale_cid"
hpath_stale="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_stale" ] \
   && grep -q "transcript not found: $stale_tp" <<<"$err" \
   && grep -q 'source_transcript (read-only): (unavailable)' "$hpath_stale" \
   && ! grep -q "$stale_tp" "$hpath_stale"; then
  pass "stale nonexistent transcript_path warns on stderr and clears stale path from metadata"
else
  nope "stale nonexistent transcript handling failed (rc=$rc err=$err)"
fi

# 0-byte transcript file emits stderr warning and falls back to git-only handoff.
zero_cid="a2222222-aaaa-4bbb-8ccc-222222222222"
zero_tp="$claude_cfg/projects/$enc_repo/$zero_cid.jsonl"
: >"$zero_tp"
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$zero_cid', '$repo', '$zero_tp', 'claude');"
run_handoff -- --no-llm "$zero_cid"
hpath_zero="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_zero" ] \
   && grep -q 'empty (0 bytes)' <<<"$err" \
   && grep -q '(transcript excerpt unavailable)' "$hpath_zero"; then
  pass "0-byte transcript emits stderr warning and falls back cleanly"
else
  nope "0-byte transcript handling failed (rc=$rc err=$err)"
fi

# Unreadable transcript file emits stderr warning (when non-root).
if [ "$(id -u)" -ne 0 ]; then
  unreadable_cid="a3333333-aaaa-4bbb-8ccc-333333333333"
  unreadable_tp="$claude_cfg/projects/$enc_repo/$unreadable_cid.jsonl"
  printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"secret"}}\n' "$repo" >"$unreadable_tp"
  chmod 000 "$unreadable_tp"
  sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$unreadable_cid', '$repo', '$unreadable_tp', 'claude');"
  run_handoff -- --no-llm "$unreadable_cid"
  chmod 600 "$unreadable_tp"
  if [ "$rc" -eq 0 ] && grep -q 'transcript is unreadable' <<<"$err"; then
    pass "unreadable transcript emits stderr warning and falls back cleanly"
  else
    nope "unreadable transcript handling failed (rc=$rc err=$err)"
  fi
fi

# --- 4. --no-llm skips summarizer completely ---------------------------------
rm -f "$tmp/agy-nollm.argv"
run_handoff AGY_STUB_ARGV="$tmp/agy-nollm.argv" -- --no-llm "$cid"
if [ "$rc" -eq 0 ] && [ ! -e "$tmp/agy-nollm.argv" ] && grep -q 'summary  : deterministic' <<<"$out"; then
  pass "--no-llm skips LLM summarizer and writes deterministic summary"
else
  nope "--no-llm failed (rc=$rc out=$out err=$err)"
fi

# --- 5. --launch on main checkout & linked worktree + --mark-done + liveness --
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
   && grep -qx -- 'mise' "$tmp/tmux-main.argv" \
   && grep -qx -- 'agy' "$tmp/tmux-main.argv" \
   && grep -qx -- '-i' "$tmp/tmux-main.argv" \
   && ! grep -q '^CLAUDE_CODE_SESSION_ID=' "$tmp/tmux-main.env" \
   && [ "$(cat "$aq_log")" = "done $cid" ] \
   && grep -q 'marked   : done' <<<"$out"; then
  pass "--launch on main checkout sanitizes tmux session name, uses mise exec, checks pane liveness, and marks done"
else
  nope "--launch main + --mark-done failed (rc=$rc out=$out err=$err)"
fi

# Linked worktree under .worktrees/ -> canonical tmux session `<repo>_<wt>` + mise exec -C $wt claude.
run_handoff \
  TMUX_STUB_HAS=1 TMUX_STUB_ARGV="$tmp/tmux-wt.argv" \
  -- --no-llm --launch "$gid"
if [ "$rc" -eq 0 ] \
   && grep -qx -- 'new-session' "$tmp/tmux-wt.argv" \
   && grep -qx -- 'my_repo_feat-x' "$tmp/tmux-wt.argv" \
   && grep -qx -- 'mise' "$tmp/tmux-wt.argv" \
   && grep -qx -- '-C' "$tmp/tmux-wt.argv" \
   && grep -qx -- "$wt" "$tmp/tmux-wt.argv" \
   && grep -qx -- 'claude' "$tmp/tmux-wt.argv" \
   && grep -qx -- '--permission-mode' "$tmp/tmux-wt.argv"; then
  pass "--launch on .worktrees/<wt> creates canonical <repo>_<wt> tmux session with mise exec -C and launches claude"
else
  nope "--launch linked worktree failed (rc=$rc out=$out err=$err)"
fi

# agy launched in a linked worktree: auto mode's command sandbox cannot see the
# shared git dir, so --settings grants it (settings.json's allow list kept
# first, since --settings replaces it). In the main checkout (the first --launch
# case above) no --settings is passed at all.
printf '{"permissions":{"allow":["command(git log)"]}}\n' >"$agy_app/settings.json"
run_handoff \
  TMUX_STUB_HAS=1 TMUX_STUB_ARGV="$tmp/tmux-wt-agy.argv" \
  -- --no-llm --launch --to agy "$gid"
wt_agy_settings="$(grep -A1 -Fx -- '--settings' "$tmp/tmux-wt-agy.argv" | tail -n1)"
want_wt_agy="$(jq -cn --arg c "$repo/.git" '{permissions: {allow: ["command(git log)",
  "read_file(\($c))", "write_file(\($c)/objects)", "write_file(\($c)/refs)",
  "write_file(\($c)/logs)", "write_file(\($c)/worktrees/feat-x)"]}}')"
if [ "$rc" -eq 0 ] \
   && grep -qx -- 'agy' "$tmp/tmux-wt-agy.argv" \
   && [ "$wt_agy_settings" = "$want_wt_agy" ] \
   && ! grep -qx -- '--settings' "$tmp/tmux-main.argv"; then
  pass "--launch agy in a linked worktree grants the shared git dir via --settings (none in the main checkout)"
else
  nope "--launch agy linked worktree settings (rc=$rc got=$wt_agy_settings want=$want_wt_agy err=$err)"
fi

# Unparsable settings.json in a linked worktree: launching would drop the user's
# allow list, so the launch aborts (handoff stays saved) before tmux and mark-done.
printf '{"permissions":{"allow":' >"$agy_app/settings.json"
aq_bad_log="$tmp/aq-bad.log"; : >"$aq_bad_log"
rm -f "$tmp/tmux-bad.argv"
run_handoff \
  TMUX_STUB_HAS=1 TMUX_STUB_ARGV="$tmp/tmux-bad.argv" AQ_STUB_LOG="$aq_bad_log" \
  -- --no-llm --launch --to agy --mark-done "$gid"
if [ "$rc" -ne 0 ] \
   && grep -q 'unreadable agy settings.json or failed to build --settings git grants (handoff saved at' <<<"$err" \
   && [ ! -s "$tmp/tmux-bad.argv" ] && [ ! -s "$aq_bad_log" ]; then
  pass "--launch agy in a linked worktree aborts on unparsable settings.json: no tmux, no mark-done"
else
  nope "--launch agy bad settings.json (rc=$rc err=$err tmux=$(cat "$tmp/tmux-bad.argv" 2>/dev/null) aq=$(cat "$aq_bad_log"))"
fi

# Main checkout needs no grants, so the same bad settings.json must not block it.
rm -f "$tmp/tmux-bad-main.argv"
run_handoff \
  TMUX_STUB_HAS=1 TMUX_STUB_ARGV="$tmp/tmux-bad-main.argv" \
  CLAUDE_CODE_SESSION_ID="$cid" TMUX_PANE=%3 \
  -- --no-llm --launch --to agy "$cid"
if [ "$rc" -eq 0 ] && grep -qx -- 'agy' "$tmp/tmux-bad-main.argv" && ! grep -qx -- '--settings' "$tmp/tmux-bad-main.argv"; then
  pass "--launch agy in the main checkout ignores an unparsable settings.json"
else
  nope "--launch agy main checkout with bad settings.json (rc=$rc err=$err)"
fi
rm -f "$agy_app/settings.json"

# Immediate pane exit must fail and MUST NOT run --mark-done.
aq_dead_log="$tmp/aq-dead.log"; : >"$aq_dead_log"
run_handoff \
  TMUX_STUB_HAS=0 TMUX_STUB_PANE_STATE="" \
  AQ_STUB_LOG="$aq_dead_log" \
  -- --no-llm --launch --mark-done "$cid"
if [ "$rc" -ne 0 ] && grep -q 'exited immediately (handoff saved at' <<<"$err" && [ ! -s "$aq_dead_log" ]; then
  pass "--launch aborts before --mark-done when launched tmux pane exits immediately"
else
  nope "--launch dead pane check failed (rc=$rc err=$err aq=$(cat "$aq_dead_log"))"
fi

# tmux new-window failure reports saved handoff path and exits non-zero.
run_handoff TMUX_STUB_HAS=0 TMUX_STUB_CREATE_RC=1 -- --no-llm --launch "$cid"
if [ "$rc" -ne 0 ] && grep -q 'failed (handoff saved at' <<<"$err"; then
  pass "--launch reports saved handoff path when tmux creation fails"
else
  nope "--launch tmux create failure check failed (rc=$rc err=$err)"
fi

# --- 6. Filesystem discovery, corrupt DB warning, empty fields, --mark-done ---
run_handoff AGENT_QUEUE_DB="$tmp/missing.db" -- --no-llm --to claude "$cid"
if [ "$rc" -eq 0 ] && grep -q 'from     : claude' <<<"$out" && grep -q 'to       : claude' <<<"$out"; then
  pass "handoff resolves session from local store without queue DB and honors explicit --to"
else
  nope "no-DB handoff failed (rc=$rc out=$out err=$err)"
fi

# Corrupt existing DB file (rc 3) emits warning before falling back.
corrupt_db="$tmp/corrupt.db"
printf 'not a sqlite file\n' >"$corrupt_db"
run_handoff AGENT_QUEUE_DB="$corrupt_db" -- --no-llm "$cid"
if [ "$rc" -eq 0 ] && grep -q 'queue DB read failed' <<<"$err"; then
  pass "corrupt queue DB (rc 3) emits stderr warning before falling back to local stores"
else
  nope "corrupt DB warning check failed (rc=$rc err=$err)"
fi

# Ambiguous 8-hex prefix across claude + agy local stores (no DB).
amb_c="deadbeef-0000-4000-8000-000000000001"
amb_g="deadbeef-0000-4000-8000-000000000002"
printf '{"type":"user","cwd":"%s","message":{"role":"user","content":"hi"}}\n' "$repo" >"$claude_cfg/projects/$enc_repo/$amb_c.jsonl"
: >"$agy_app/conversations/$amb_g.db"
run_handoff AGENT_QUEUE_DB="$tmp/missing.db" -- --no-llm deadbeef
if [ "$rc" -ne 0 ] && grep -q 'matched 2 local sessions' <<<"$err"; then
  pass "rejects ambiguous 8-hex prefix across claude and agy local stores"
else
  nope "cross-store ambiguous prefix check failed (rc=$rc err=$err)"
fi

empty_id="22222222-3333-4444-5555-666666666666"
ambig1="33333333-0000-0000-0000-000000000001"
ambig2="33333333-0000-0000-0000-000000000002"
sqlite3 "$qdb" <<EOF
INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES
  ('$empty_id', '$repo', '', 'claude'),
  ('$ambig1', '$repo', '', 'claude'),
  ('$ambig2', '$repo', '', 'agy');
EOF

run_handoff -- --no-llm "$empty_id"
if [ "$rc" -eq 0 ] && grep -q "from     : claude ($empty_id)" <<<"$out"; then
  pass "handoff handles DB row with empty trailing transcript_path under set -euo pipefail"
else
  nope "empty transcript_path DB row failed (rc=$rc out=$out err=$err)"
fi

# --launch with empty cwd in DB fails cleanly before creating handoff.
nocwd_id="ccccdddd-aaaa-4bbb-8ccc-dddddddddddd"
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$nocwd_id', '', '', 'agy');"
run_handoff -- --no-llm --launch "$nocwd_id"
if [ "$rc" -ne 0 ] && grep -q -- '--launch requires an existing session cwd' <<<"$err"; then
  pass "--launch rejects missing session cwd cleanly"
else
  nope "--launch missing cwd check failed (rc=$rc err=$err)"
fi

# Claude cwd backfill when DB cwd is empty: skips malformed lines & picks matching enc_dir cwd.
backfill_cid="ddddeeee-1111-4222-8333-444444444444"
backfill_tp="$claude_cfg/projects/$enc_repo/$backfill_cid.jsonl"
other_cwd="$tmp/other-dir"
mkdir -p "$other_cwd"
cat >"$backfill_tp" <<EOF
{"malformed_prefix_line
{"type":"user","cwd":"$other_cwd","message":{"role":"user","content":"Before /cd"}}
{"type":"user","cwd":"$repo","message":{"role":"user","content":"After /cd in target repo"}}
EOF
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$backfill_cid', '', '$backfill_tp', 'claude');"
run_handoff TMUX_STUB_HAS=0 TMUX_STUB_ARGV="$tmp/tmux-backfill.argv" -- --no-llm --launch "$backfill_cid"
if [ "$rc" -eq 0 ] \
   && grep -q "cwd      : $repo" <<<"$out" \
   && grep -qx -- "$repo" "$tmp/tmux-backfill.argv" \
   && ! grep -q 'falling back to first recorded cwd' <<<"$err"; then
  pass "Claude cwd backfill skips malformed lines, matches enc_dir across multiple cwds, and passes resolved cwd to tmux -c"
else
  nope "Claude cwd backfill failed (rc=$rc out=$out err=$err)"
fi

# Unmatched Claude cwd backfill falls back to first absolute cwd and emits stderr warning.
unmatch_cid="ddddeeee-1111-4222-8333-555555555555"
unmatch_tp="$claude_cfg/projects/$enc_repo/$unmatch_cid.jsonl"
fallback_cwd="$tmp/unmatched-real-dir"
mkdir -p "$fallback_cwd"
cat >"$unmatch_tp" <<EOF
{"malformed_line_before_cwd
{"type":"user","cwd":"$fallback_cwd","message":{"role":"user","content":"Task in unmatched cwd"}}
EOF
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$unmatch_cid', '', '$unmatch_tp', 'claude');"
run_handoff -- --no-llm "$unmatch_cid"
if [ "$rc" -eq 0 ] \
   && grep -q "cwd      : $fallback_cwd" <<<"$out" \
   && grep -q "falling back to first recorded cwd $fallback_cwd" <<<"$err"; then
  pass "unmatched Claude cwd backfill warns on stderr before using first recorded absolute cwd"
else
  nope "unmatched Claude cwd backfill failed (rc=$rc out=$out err=$err)"
fi

# --launch missing tmux / $to_agent on PATH exits non-zero cleanly.
make_filtered_path() {
  local dest="$1" omit="$2" f base t real_p
  local -a links=()
  mkdir -p "$dest"
  for f in "$stubs"/*; do
    [ -e "$f" ] || continue
    base="$(basename "$f")"
    [ "$base" != "$omit" ] || continue
    links+=("$f")
  done
  for t in jq sqlite3 git bash sh awk sed grep tr cut wc head tail cat rm mv mkdir mktemp chmod dirname basename readlink od sleep env date timeout printf ln cp; do
    [ "$t" != "$omit" ] || continue
    [ ! -e "$stubs/$t" ] || continue
    real_p="$(command -v "$t" 2>/dev/null || true)"
    [ -z "$real_p" ] || links+=("$real_p")
  done
  ln -s "${links[@]}" "$dest/"
}

notmux_path="$tmp/path-notmux"
make_filtered_path "$notmux_path" tmux
run_handoff PATH="$notmux_path" -- --no-llm --launch "$cid"
if [ "$rc" -ne 0 ] && grep -q -- '--launch requires tmux on PATH' <<<"$err"; then
  pass "--launch exits non-zero when tmux is missing from PATH"
else
  nope "--launch missing tmux check failed (rc=$rc err=$err)"
fi

noagy_path="$tmp/path-noagy"
make_filtered_path "$noagy_path" agy
run_handoff PATH="$noagy_path" -- --no-llm --launch "$cid"
if [ "$rc" -ne 0 ] && grep -q -- '--launch requires agy on PATH' <<<"$err"; then
  pass "--launch exits non-zero when target agent (agy) is missing from PATH"
else
  nope "--launch missing agy check failed (rc=$rc err=$err)"
fi

noclaude_path="$tmp/path-noclaude"
make_filtered_path "$noclaude_path" claude
run_handoff PATH="$noclaude_path" -- --no-llm --launch "$gid"
if [ "$rc" -ne 0 ] && grep -q -- '--launch requires claude on PATH' <<<"$err"; then
  pass "--launch exits non-zero when target agent (claude) is missing from PATH"
else
  nope "--launch missing claude check failed (rc=$rc err=$err)"
fi

# Detached HEAD reports '(detached)' rather than 'HEAD'; unborn repo reports '(unborn)'.
det_repo="$tmp/detached-repo"
mkdir -p "$det_repo"
git -C "$det_repo" init -q -b main
git -C "$det_repo" config user.name test
git -C "$det_repo" config user.email test@example.com
echo "v1" >"$det_repo/f.txt"
git -C "$det_repo" add f.txt
git -C "$det_repo" commit -q -m "det init"
git -C "$det_repo" checkout -q --detach HEAD
det_cid="eeeeffff-1111-4222-8333-666666666666"
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$det_cid', '$det_repo', '', 'claude');"
run_handoff -- --no-llm "$det_cid"
hpath_det="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_det" ] && grep -q '^- branch: (detached) (' "$hpath_det"; then
  pass "detached HEAD git repo reports branch '(detached)' instead of 'HEAD'"
else
  nope "detached HEAD branch reporting failed (rc=$rc err=$err)"
fi

unborn_repo="$tmp/unborn-repo"
mkdir -p "$unborn_repo"
git -C "$unborn_repo" init -q -b main
unborn_cid="eeeeffff-1111-4222-8333-777777777777"
sqlite3 "$qdb" "INSERT INTO sessions(session_id, cwd, transcript_path, agent) VALUES ('$unborn_cid', '$unborn_repo', '', 'claude');"
run_handoff -- --no-llm "$unborn_cid"
hpath_unb="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$hpath_unb" ] && grep -q '^- branch: (unborn) ((unborn))$' "$hpath_unb"; then
  pass "unborn git repo reports branch '(unborn) ((unborn))'"
else
  nope "unborn git repo branch reporting failed (rc=$rc err=$err)"
fi

# --mark-done failure still saves handoff and prints path, while exiting non-zero.
run_handoff AQ_STUB_RC=1 -- --no-llm --mark-done "$cid"
hpath_md="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -ne 0 ] && [ -n "$hpath_md" ] && [ -f "$hpath_md" ] && grep -q 'failed to mark source session' <<<"$err"; then
  pass "--mark-done failure preserves saved handoff file and exits non-zero"
else
  nope "--mark-done failure handling (rc=$rc hpath=$hpath_md out=$out err=$err)"
fi

# --mark-done when agent-queue/claude-queue are absent from PATH.
noaq_stubs="$tmp/noaq-stubs"
mkdir -p "$noaq_stubs"
cp -a "$stubs/agy" "$stubs/claude" "$stubs/tmux" "$stubs/mise" "$noaq_stubs/"
run_handoff PATH="$noaq_stubs:/usr/bin:/bin" -- --no-llm --mark-done "$cid"
hpath_noaq="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$out")"
if [ "$rc" -ne 0 ] && [ -n "$hpath_noaq" ] && [ -f "$hpath_noaq" ] && grep -q 'agent-queue / claude-queue not found' <<<"$err"; then
  pass "--mark-done without agent-queue preserves handoff file and exits non-zero"
else
  nope "--mark-done missing agent-queue failed (rc=$rc hpath=$hpath_noaq err=$err)"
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

# Mutant C: disable heading validation -> bogus output is accepted as LLM summary (test discriminates).
sed 's|if \[ "\$check_headings" -eq 1 \] && ! validate_handoff_headings "\$out_file"; then|if false; then|' "$bin" >"$mut_dir/agent-session"
chmod +x "$mut_dir/agent-session"
if cmp -s "$bin" "$mut_dir/agent-session"; then
  nope "control C: mutant identical"
else
  mut_out="$(env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
    PATH="$stubs:$PATH" CLAUDE_CONFIG_DIR="$claude_cfg" ANTIGRAVITY_APP_DATA_DIR="$agy_app" \
    XDG_STATE_HOME="$tmp/mut-state-c" AGENT_QUEUE_DB="$qdb" \
    AGENT_MODEL_AGY_STANDARD="stub-agy-std" AGY_STUB_OUT="Bogus single line" \
    "$mut_dir/agent-session" handoff "$cid" 2>/dev/null)"
  mut_path="$(awk -F': ' '$1 ~ /^handoff/ { print $2; exit }' <<<"$mut_out")"
  if [ -f "$mut_path" ] && grep -q 'Bogus single line' "$mut_path"; then
    pass "control C: disabling heading validation leaks invalid summarizer output (test discriminates)"
  else
    nope "control C: mutant did not leak invalid output"
  fi
fi

exit "$fail"
