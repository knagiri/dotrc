#!/usr/bin/env bash
# Tests for bin/claude-token-analyze (Python 3 stdlib only).
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert

repo="$(cd "$here/.." && pwd)"
sut="$repo/bin/claude-token-analyze"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

# Pick a working python3 executable (sandbox may hide pyenv's homebrew target).
py_bin="python3"
if ! "$py_bin" --version >/dev/null 2>&1; then
  if [ -x /usr/bin/python3 ]; then
    py_bin="/usr/bin/python3"
  fi
fi

# --- 1. Syntax check (py_compile, isolated pycache so repo stays clean) -------
if PYTHONPYCACHEPREFIX="$tmp/pycache" "$py_bin" -m py_compile "$sut"; then
  pass "py_compile passes on bin/claude-token-analyze"
else
  nope "py_compile failed"
fi

# --- 2. Missing projects dir returns empty result cleanly (exit 0) ------------
out_missing="$("$py_bin" "$sut" --projects-dir "$tmp/does-not-exist" --since 2026-12-01 --until 2026-12-08 --json)"
rc_m=$?
if [ "$rc_m" -eq 0 ] && printf '%s' "$out_missing" | jq -e '.summary.requests == 0 and .trend == []' >/dev/null; then
  pass "missing projects dir exits 0 with requests=0"
else
  nope "missing projects dir failed (rc=$rc_m out='$out_missing')"
fi

# --- 3. Synthetic fixture: requestId dedup, wEq, 200k+, 1h CW, subagent meta,
#        synthetic filtering, day/week grouping, mtime skip --------------------
proj="$tmp/projects"
mkdir -p "$proj/example-org-repo-a/subagents" "$proj/example-org-repo-b"

# Parent session in repo-a on 2026-12-07 (Monday) & 2026-12-08 (Tuesday) JST:
# - req-1 appears TWICE (streaming chunks): output 10 then output 100 -> final (100) must win!
#   final req-1: in=1000, out=100, cr=10000, cw_total=2000 (5m=1000, 1h=500, other=500)
#   wEq = 1000*1 + 1000*1.25 + 500*2.0 + 500*1.25 + 10000*0.1 + 100*5.0
#       = 1000 + 1250 + 1000 + 625 + 1000 + 500 = 5375.0
#   ctx = 1000 + 10000 + 2000 = 13000 (< 200k)
# - req-2: high context >= 200k on 2026-12-08 JST (2026-12-08T01:00:00Z = 2026-12-08T10:00:00+09:00)
#   in=5000, out=200, cr=190000, cw_total=10000 (5m=0, 1h=10000, other=0)
#   wEq = 5000 + 20000 + 19000 + 1000 = 45000.0
#   ctx = 5000 + 190000 + 10000 = 205000 (>= 200k!)
# - req-syn: model "<synthetic>" -> excluded by default, included with --include-synthetic
#   in=100, out=10, cr=0, cw_total=0 -> wEq = 150.0
# - non-assistant record & malformed line -> safely ignored
cat >"$proj/example-org-repo-a/sess1111-aaaa-bbbb.jsonl" <<'JSONL'
{"type":"user","timestamp":"2026-12-07T01:00:00Z","message":{"role":"user","content":"hi"}}
{malformed json line
{"type":"assistant","sessionId":"sess1111-aaaa-bbbb","requestId":"req-1","timestamp":"2026-12-07T02:00:00Z","message":{"model":"claude-opus-5-5","usage":{"input_tokens":1000,"output_tokens":10,"cache_read_input_tokens":10000,"cache_creation_input_tokens":2000,"cache_creation":{"ephemeral_5m_input_tokens":1000,"ephemeral_1h_input_tokens":500}}}}
{"type":"assistant","sessionId":"sess1111-aaaa-bbbb","requestId":"req-1","timestamp":"2026-12-07T02:00:02Z","message":{"model":"claude-opus-5-5","usage":{"input_tokens":1000,"output_tokens":100,"cache_read_input_tokens":10000,"cache_creation_input_tokens":2000,"cache_creation":{"ephemeral_5m_input_tokens":1000,"ephemeral_1h_input_tokens":500}}}}
{"type":"assistant","sessionId":"sess1111-aaaa-bbbb","requestId":"req-2","timestamp":"2026-12-08T01:00:00Z","message":{"model":"claude-opus-5-5","usage":{"input_tokens":5000,"output_tokens":200,"cache_read_input_tokens":190000,"cache_creation_input_tokens":10000,"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":10000}}}}
{"type":"assistant","sessionId":"sess1111-aaaa-bbbb","requestId":"req-syn","timestamp":"2026-12-08T01:05:00Z","message":{"model":"<synthetic>","usage":{"input_tokens":100,"output_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}
JSONL

# SubAgent in repo-a with paired .meta.json (on 2026-12-08 JST):
# - no requestId -> counted individually
# - in=2000, out=400, cr=20000, cw_total=0 -> wEq = 2000 + 2000 + 2000 = 6000.0, ctx = 22000
cat >"$proj/example-org-repo-a/subagents/agent-sub99999.meta.json" <<'JSON'
{"agentType": "impl-standard", "model": "sonnet"}
JSON
cat >"$proj/example-org-repo-a/subagents/agent-sub99999.jsonl" <<'JSONL'
{"type":"assistant","sessionId":"sess1111-aaaa-bbbb","agentId":"sub99999-xxxx","isSidechain":true,"timestamp":"2026-12-08T02:00:00Z","message":{"model":"claude-sonnet-5-5","usage":{"input_tokens":2000,"output_tokens":400,"cache_read_input_tokens":20000,"cache_creation_input_tokens":0}}}
JSONL

# Repo-b session on 2026-12-06 (Sunday -> previous week 2026-11-30 when --group-by week):
# - in=4000, out=0, cr=0, cw_total=0 -> wEq = 4000.0, ctx = 4000
cat >"$proj/example-org-repo-b/sess2222-cccc.jsonl" <<'JSONL'
{"type":"assistant","sessionId":"sess2222-cccc","requestId":"req-b1","timestamp":"2026-12-06T03:00:00Z","message":{"model":"claude-sonnet-5-5","usage":{"input_tokens":4000,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}
JSONL

# Set mtime of all fixture files to 2026-12-08T12:00:00Z so they are within the mtime window
# when querying 2026-12-06..2026-12-08.
touch -d '2026-12-08T12:00:00Z' \
  "$proj/example-org-repo-a/sess1111-aaaa-bbbb.jsonl" \
  "$proj/example-org-repo-a/subagents/agent-sub99999.jsonl" \
  "$proj/example-org-repo-b/sess2222-cccc.jsonl"

# Also add an old file whose mtime is far before since - 1 day (2026-11-01) to test mtime skip.
cat >"$proj/example-org-repo-b/old-ignored.jsonl" <<'JSONL'
{"type":"assistant","sessionId":"old00000","requestId":"req-old","timestamp":"2026-12-08T03:00:00Z","message":{"model":"claude-opus-5-5","usage":{"input_tokens":999999,"output_tokens":0,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}
JSONL
touch -d '2026-11-01T00:00:00Z' "$proj/example-org-repo-b/old-ignored.jsonl"

# Expected totals (excluding <synthetic> and mtime-skipped file):
# - parent_sessions=2 (sess1111, sess2222), subagents=1 (sub99999)
# - requests=4 (req-1, req-2, sub99999, req-b1)
# - total wEq = 5375 + 45000 + 6000 + 4000 = 60375.0
# - subagent_weq_ratio = 6000 / 60375 = 0.0994
# - over_200k_req_ratio = 1 / 4 = 0.25
# - over_200k_weq_ratio = 45000 / 60375 = 0.7453
# - 1h CW ratio = (500 + 10000) / (1000 + 500 + 500 + 10000) = 10500 / 12000 = 0.875
# - output_tokens = 100 + 200 + 400 + 0 = 700
out_day="$("$py_bin" "$sut" --projects-dir "$proj" --since 2026-12-06 --until 2026-12-08 --tz Asia/Tokyo --json)"
if printf '%s' "$out_day" | jq -e '
  .summary.parent_sessions == 2
  and .summary.subagents == 1
  and .summary.requests == 4
  and .summary.weq == 60375.0
  and .summary.subagent_weq_ratio == 0.0994
  and .summary.over_200k_req_ratio == 0.25
  and .summary.over_200k_weq_ratio == 0.7453
  and .summary.cw_1h_ratio == 0.875
  and .summary.output_tokens == 700
  and (.trend | length) == 3
  and (.by_model | map(select(.model == "claude-opus-5-5"))[0].weq) == 50375.0
  and (.by_model | map(select(.model == "claude-sonnet-5-5"))[0].weq) == 10000.0
  and (.by_subagent_type | length) == 1
  and .by_subagent_type[0].agent_type == "impl-standard"
  and .by_subagent_type[0].model == "claude-sonnet-5-5"
  and .by_subagent_type[0].runs == 1
  and (.by_project | length) == 2
  and .by_project[0].project == "example-org-repo-a"
  and .top_sessions[0].kind == "parent"
  and .top_sessions[0].session_id == "sess1111"
  and .top_sessions[0].max_ctx == 205000
' >/dev/null; then
  pass "deduplicates requestId, computes wEq/200k+/1h-CW, resolves subagent meta, skips stale mtime"
else
  nope "day JSON mismatch: $out_day"
fi

# --- 4. --include-synthetic includes <synthetic> record -----------------------
out_syn="$("$py_bin" "$sut" --projects-dir "$proj" --since 2026-12-06 --until 2026-12-08 --tz Asia/Tokyo --include-synthetic --json)"
if printf '%s' "$out_syn" | jq -e '.summary.requests == 5 and .summary.weq == 60525.0' >/dev/null; then
  pass "--include-synthetic includes <synthetic> records"
else
  nope "--include-synthetic mismatch: $out_syn"
fi

# --- 5. --group-by week groups Monday-start weeks correctly -------------------
# 2026-12-06 is Sunday -> week 2026-11-30; 2026-12-07 & 2026-12-08 -> week 2026-12-07
out_wk="$("$py_bin" "$sut" --projects-dir "$proj" --since 2026-12-06 --until 2026-12-08 --group-by week --tz Asia/Tokyo --json)"
if printf '%s' "$out_wk" | jq -e '
  (.trend | length) == 2
  and .trend[0].period == "2026-11-30"
  and .trend[0].requests == 1
  and .trend[1].period == "2026-12-07"
  and .trend[1].requests == 3
' >/dev/null; then
  pass "--group-by week aggregates on Monday-start boundaries"
else
  nope "--group-by week mismatch: $out_wk"
fi

# --- 6. --days uses CLAUDE_TOKEN_ANALYZE_NOW and --since overrides --days -----
out_days="$(CLAUDE_TOKEN_ANALYZE_NOW="2026-12-08T15:00:00+09:00" "$py_bin" "$sut" --projects-dir "$proj" --days 2 --tz Asia/Tokyo --json)"
if printf '%s' "$out_days" | jq -e '
  .summary.since == "2026-12-07"
  and .summary.until == "2026-12-08"
  and .summary.requests == 3
' >/dev/null; then
  pass "--days computes inclusive date window from now"
else
  nope "--days window mismatch: $out_days"
fi

# --- 7. Text output mode renders all 6 sections cleanly -----------------------
out_txt="$("$py_bin" "$sut" --projects-dir "$proj" --since 2026-12-06 --until 2026-12-08 --top 1)"
if [[ "$out_txt" == *"== Summary"* ]] \
  && [[ "$out_txt" == *"== Trend =="* ]] \
  && [[ "$out_txt" == *"== By Model =="* ]] \
  && [[ "$out_txt" == *"== By SubAgent Type =="* ]] \
  && [[ "$out_txt" == *"== By Project =="* ]] \
  && [[ "$out_txt" == *"== Top Sessions =="* ]] \
  && [[ "$out_txt" == *"impl-standard"* ]]; then
  pass "text output renders all 6 sections cleanly"
else
  nope "text output missing sections: $out_txt"
fi

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
