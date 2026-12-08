#!/usr/bin/env bash
# Tests for bin/agent-quota and dot/systemd-user/agent-quota-*.{service,timer}.
# All external commands (agy, gh-issue-file) are stubbed inside the sandbox.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert

repo="$(cd "$here/.." && pwd)"
sut="$repo/bin/agent-quota"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

# Fixed reference time: 2026-12-08T12:00:00Z = 1796731200
NOW=1796731200

# --- 1. collect ---------------------------------------------------------------
stub_dir="$tmp/stubs"
mkdir -p "$stub_dir"

cat >"$stub_dir/agy-ok" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" != "usage" ] || [ "${2:-}" != "--json" ]; then
  echo "unexpected args: $*" >&2
  exit 2
fi
cat <<'JSON'
{
  "status": "SUCCESS",
  "command": {
    "name": "usage",
    "data": {
      "groups": [
        {
          "name": "Gemini Models",
          "buckets": [
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8684612512588501,"reset_time":"2026-12-14T09:03:12Z"},
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.8560362458229065,"reset_time":"2026-12-08T15:38:04Z"}
          ]
        },
        {
          "name": "Claude and GPT models",
          "buckets": [
            {"id":"3p-weekly","window":"weekly","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"},
            {"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}
          ]
        }
      ]
    }
  }
}
JSON
EOF
chmod +x "$stub_dir/agy-ok"

cat >"$stub_dir/agy-bad-status" <<'EOF'
#!/usr/bin/env bash
printf '{"status":"ERROR","command":{"name":"usage","data":{}}}\n'
EOF
chmod +x "$stub_dir/agy-bad-status"

cat >"$stub_dir/agy-no-groups" <<'EOF'
#!/usr/bin/env bash
printf '{"status":"SUCCESS","command":{"name":"usage","data":{"groups":"nope"}}}\n'
EOF
chmod +x "$stub_dir/agy-no-groups"

st_col="$tmp/st_col"
if AGENT_QUOTA_STATE_DIR="$st_col" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="host-a" \
   AGY_BIN="$stub_dir/agy-ok" "$sut" collect; then
  if jq -se '
    length == 4
    and (map(.source) | unique) == ["agy"]
    and (map(.host) | unique) == ["host-a"]
    and (map(.ts) | unique) == ["2026-12-08T12:00:00Z"]
    and (map(select(.bucket == "gemini-weekly"))[0] | .used_pct == 13.15 and .resets_at == "2026-12-14T09:03:12Z")
    and (map(select(.bucket == "gemini-5h"))[0] | .used_pct == 14.4 and .resets_at == "2026-12-08T15:38:04Z")
    and (map(select(.bucket == "3p-weekly"))[0] | .used_pct == 0 and .resets_at == null)
    and (map(select(.bucket == "3p-5h"))[0] | .used_pct == 0 and .resets_at == null)
  ' "$st_col/quota-history.jsonl" >/dev/null; then
    pass "collect parses agy usage JSON, computes used_pct, normalizes epoch reset_time"
  else
    nope "collect output mismatch: $(cat "$st_col/quota-history.jsonl")"
  fi
else
  nope "collect failed on valid agy stub"
fi

if AGENT_QUOTA_STATE_DIR="$st_col" AGY_BIN="$stub_dir/agy-bad-status" "$sut" collect 2>/dev/null; then
  nope "collect should fail on non-SUCCESS status"
else
  pass "collect rejects non-SUCCESS status"
fi

if AGENT_QUOTA_STATE_DIR="$st_col" AGY_BIN="$stub_dir/agy-no-groups" "$sut" collect 2>/dev/null; then
  nope "collect should fail when groups is not an array"
else
  pass "collect rejects malformed groups payload"
fi

if AGENT_QUOTA_STATE_DIR="$st_col" AGY_BIN="$stub_dir/agy-ok" "$sut" collect --source unknown 2>/dev/null; then
  nope "collect should reject unsupported --source"
else
  pass "collect rejects unsupported --source"
fi

st_col_nonl="$tmp/st_col_nonl"
mkdir -p "$st_col_nonl"
printf '{"ts":"2026-12-08T00:00:00Z","host":"h0","source":"claude","bucket":"claude-5h","used_pct":5,"resets_at":null}' >"$st_col_nonl/quota-history.jsonl"
if AGENT_QUOTA_STATE_DIR="$st_col_nonl" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="host-a" \
   AGY_BIN="$stub_dir/agy-ok" "$sut" collect \
   && jq -se 'length == 5 and .[0].used_pct == 5' "$st_col_nonl/quota-history.jsonl" >/dev/null; then
  pass "collect appends cleanly when existing quota-history.jsonl lacks trailing newline"
else
  nope "collect no-trailing-newline append failed"
fi

# --- 2. status (empty + rollover-aware daily + pace) --------------------------
st_empty="$tmp/st_empty"
out_empty_txt="$(AGENT_QUOTA_STATE_DIR="$st_empty" AGENT_QUOTA_NOW="$NOW" "$sut" status)"
rc_et=$?
out_empty_json="$(AGENT_QUOTA_STATE_DIR="$st_empty" AGENT_QUOTA_NOW="$NOW" "$sut" status --json)"
rc_ej=$?
if [ "$rc_et" -eq 0 ] && [ -n "$out_empty_txt" ] \
  && [ "$rc_ej" -eq 0 ] && printf '%s' "$out_empty_json" | jq -e '.buckets == []' >/dev/null; then
  pass "status handles missing history cleanly in text and JSON modes"
else
  nope "status empty history (rc_et=$rc_et rc_ej=$rc_ej)"
fi

st_stat="$tmp/st_stat"
mkdir -p "$st_stat"
# 7d window resets at 2026-12-11T12:00:00Z (3 days left => elapsed = 4/7 = 57.14%)
# 5h bucket rolls over mid-day: 20 -> 50 (+30) -> reset to 15 (+15) -> 25 (+10) => delta=55, peak=50
cat >"$st_stat/quota-history.jsonl" <<'JSONL'
{"ts":"2026-12-07T10:00:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":40,"resets_at":"2026-12-11T12:00:00Z"}
{"ts":"2026-12-08T10:00:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":70,"resets_at":"2026-12-11T12:00:00Z"}
{"ts":"2026-12-08T01:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":20,"resets_at":"2026-12-08T05:00:00Z"}
{"ts":"2026-12-08T03:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":50,"resets_at":"2026-12-08T05:00:00Z"}
{"ts":"2026-12-08T07:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":15,"resets_at":"2026-12-08T10:00:00Z"}
{"ts":"2026-12-08T09:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":25,"resets_at":"2026-12-08T10:00:00Z"}
JSONL

status_json="$(AGENT_QUOTA_STATE_DIR="$st_stat" AGENT_QUOTA_NOW="$NOW" "$sut" status --days 7 --json)"
if printf '%s' "$status_json" | jq -e '
  (.buckets | map(select(.bucket == "claude-7d"))[0] |
    .used_pct == 70
    and .elapsed_pct == 57.14
    and .pace_delta == 12.86
    and (.daily | map(select(.date == "2026-12-08"))[0] | .peak_pct == 70 and .delta_pct == 30)
  )
  and
  (.buckets | map(select(.bucket == "claude-5h"))[0] |
    .used_pct == 25
    and .elapsed_pct == null
    and .pace_delta == null
    and (.daily | map(select(.date == "2026-12-08"))[0] | .peak_pct == 50 and .delta_pct == 55)
  )
' >/dev/null; then
  pass "status computes elapsed_pct, pace_delta, daily peak, and rollover-aware delta"
else
  nope "status JSON mismatch: $status_json"
fi

status_txt="$(AGENT_QUOTA_STATE_DIR="$st_stat" AGENT_QUOTA_NOW="$NOW" "$sut" status --days 7)"
if [[ "$status_txt" == *"claude-7d"* ]] && [[ "$status_txt" == *"70%"* ]] && [[ "$status_txt" == *"+12.86pt"* ]]; then
  pass "status text output renders expected columns"
else
  nope "status text output mismatch: $status_txt"
fi

# --- 3. check: rules, thresholds, dedup, gh-issue-file stub & exit codes ------
issue_log="$tmp/issue-calls.log"
issue_bodies="$tmp/issue-bodies"
mkdir -p "$issue_bodies"

cat >"$stub_dir/gh-issue-file-stub" <<EOF
#!/usr/bin/env bash
set -euo pipefail
count=0
if [ -f "$issue_log.count" ]; then count="\$(cat "$issue_log.count")"; fi
count=\$((count + 1))
printf '%s\n' "\$count" >"$issue_log.count"
printf '%s\n' "\$*" >>"$issue_log"
body_file=""
while [ \$# -gt 0 ]; do
  case "\$1" in
    --body-file) body_file="\$2"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "\$body_file" ] && [ -r "\$body_file" ]; then
  cp "\$body_file" "$issue_bodies/body-\${count}.md"
fi
rc="\${STUB_ISSUE_RC:-0}"
if [ "\$rc" -eq 0 ] || [ "\$rc" -eq 4 ]; then
  echo "https://github.com/example-org/example-issues/issues/\${count}"
fi
exit "\$rc"
EOF
chmod +x "$stub_dir/gh-issue-file-stub"

# 3a. weekly-high + weekly-pace + 5h-frequent combined in one check run -> 1 issue
st_chk="$tmp/st_chk"
mkdir -p "$st_chk"
# Pre-populate an old (>30d) alert state entry to verify pruning on save.
# 31 days before NOW = 1796731200 - 31*86400 = 1794052800
printf '{"alerts":{"stale-bucket|weekly-high|2026-10-01T00:00:00Z":1794052800}}\n' >"$st_chk/quota-alert-state.json"

# At NOW=2026-12-08T12:00:00Z:
# - claude-7d: used 82%, resets 2026-12-13T12:00:00Z (5d left => elapsed 28.57%, delta +53.43 >= 20) => fires BOTH weekly-high & weekly-pace
# - gemini-weekly: used 55%, resets 2026-12-14T18:00:00Z (6.25d left => elapsed 10.71% < 15%) => suppressed by min_elapsed guard!
# - 3p-weekly: used 90%, ts 2026-12-06T00:00:00Z (> 24h stale) => ignored by stale guard!
# - claude-5h: 2 distinct resets_at >= 85% within 24h => fires 5h-frequent
# - gemini-5h: 2 hits >= 85% but SAME resets_at => must NOT fire 5h-frequent
cat >"$st_chk/quota-history.jsonl" <<'JSONL'
{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":82,"resets_at":"2026-12-13T12:00:00Z"}
{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"agy","bucket":"gemini-weekly","used_pct":55,"resets_at":"2026-12-14T18:00:00Z"}
{"ts":"2026-12-06T00:00:00Z","host":"h1","source":"agy","bucket":"3p-weekly","used_pct":90,"resets_at":"2026-12-13T12:00:00Z"}
{"ts":"2026-12-08T02:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":88,"resets_at":"2026-12-08T05:00:00Z"}
{"ts":"2026-12-08T09:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":91,"resets_at":"2026-12-08T11:00:00Z"}
{"ts":"2026-12-08T07:00:00Z","host":"h1","source":"agy","bucket":"gemini-5h","used_pct":90,"resets_at":"2026-12-08T10:00:00Z"}
{"ts":"2026-12-08T08:00:00Z","host":"h1","source":"agy","bucket":"gemini-5h","used_pct":95,"resets_at":"2026-12-08T10:00:00Z"}
JSONL

# First run with --dry-run --exit-code: must exit 2, NOT call stub, NOT update state
out_dry="$(AGENT_QUOTA_STATE_DIR="$st_chk" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check --dry-run --exit-code)"
rc_dry=$?
if [ "$rc_dry" -eq 2 ] && [ ! -f "$issue_log" ] \
  && [[ "$out_dry" == *"ALERT: [weekly-high] claude-7d"* ]] \
  && [[ "$out_dry" == *"ALERT: [weekly-pace] claude-7d"* ]] \
  && [[ "$out_dry" == *"ALERT: [5h-frequent] claude-5h"* ]] \
  && [[ "$out_dry" != *"gemini-weekly"* ]] \
  && [[ "$out_dry" != *"3p-weekly"* ]] \
  && [[ "$out_dry" != *"gemini-5h"* ]]; then
  pass "check detects weekly-high, weekly-pace, 5h-frequent and enforces stale/min-elapsed/same-window guards"
else
  nope "check dry-run mismatch (rc=$rc_dry out='$out_dry')"
fi

# Real check run: files 1 bundled issue, updates state, prunes >30d state entry
out_run="$(AGENT_QUOTA_STATE_DIR="$st_chk" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check)"
rc_run=$?
if [ "$rc_run" -eq 0 ] && [ -f "$issue_log.count" ] && [ "$(cat "$issue_log.count")" -eq 1 ]; then
  pass "check bundles multiple alerts into one gh-issue-file call and exits 0"
else
  nope "check filing failed (rc=$rc_run out='$out_run')"
fi

# Verify filed body satisfies all required headings in .github/ISSUE_TEMPLATE/harness.md
body1="$issue_bodies/body-1.md"
headings_ok=1
for h in "## やること（WHAT）" "## 設計（HOW）" "## 受け入れ確認" "## 由来"; do
  if ! grep -qxF "$h" "$body1"; then
    echo "  missing heading: $h"
    headings_ok=0
  fi
done
if [ "$headings_ok" -eq 1 ] && grep -qF 'claude-token-analyze --days 14' "$body1" \
  && grep -qF 'claude-7d' "$body1" && grep -qF 'claude-5h' "$body1"; then
  pass "filed issue body has all 4 harness template headings and analysis instructions"
else
  nope "filed issue body missing required sections"
fi

# Verify alert state recorded new keys and pruned >30d entry
if jq -e '
  (.alerts | has("stale-bucket|weekly-high|2026-10-01T00:00:00Z") | not)
  and (.alerts | has("claude-7d|weekly-high|2026-12-13T12:00:00Z"))
  and (.alerts | has("claude-7d|weekly-pace|2026-12-13T12:00:00Z"))
  and (.alerts | has("claude-5h|5h-frequent|2026-12-08T11:00:00Z"))
' "$st_chk/quota-alert-state.json" >/dev/null; then
  pass "alert state records dedup keys and prunes entries older than 30 days"
else
  nope "alert state unexpected: $(cat "$st_chk/quota-alert-state.json")"
fi

# Second check run: all 3 alerts suppressed, stub not called again, --exit-code returns 0
out_dup="$(AGENT_QUOTA_STATE_DIR="$st_chk" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check --exit-code)"
rc_dup=$?
if [ "$rc_dup" -eq 0 ] && [ "$(cat "$issue_log.count")" -eq 1 ] && [[ "$out_dup" == *"0 new alerts (3 suppressed)"* ]]; then
  pass "dedup suppresses repeated alerts for same window/date"
else
  nope "dedup failed (rc=$rc_dup count=$(cat "$issue_log.count") out='$out_dup')"
fi

# 3b. gh-issue-file exit 4 (filed, post-processing failed) -> MUST save state and exit 4
st_rc4="$tmp/st_rc4"
mkdir -p "$st_rc4"
printf '{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":88,"resets_at":"2026-12-13T12:00:00Z"}\n' \
  >"$st_rc4/quota-history.jsonl"
AGENT_QUOTA_STATE_DIR="$st_rc4" AGENT_QUOTA_NOW="$NOW" STUB_ISSUE_RC=4 GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check >/dev/null 2>"$tmp/err4"
rc4=$?
if [ "$rc4" -eq 4 ] && [ -f "$st_rc4/quota-alert-state.json" ] \
  && jq -e '.alerts | has("claude-7d|weekly-high|2026-12-13T12:00:00Z")' "$st_rc4/quota-alert-state.json" >/dev/null; then
  pass "gh-issue-file exit 4 records dedup state to prevent duplicate filing and exits 4"
else
  nope "exit 4 handling failed (rc=$rc4)"
fi

# 3c. gh-issue-file exit 3 (not filed) -> MUST NOT save state and exits 3
st_rc3="$tmp/st_rc3"
mkdir -p "$st_rc3"
printf '{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":88,"resets_at":"2026-12-13T12:00:00Z"}\n' \
  >"$st_rc3/quota-history.jsonl"
AGENT_QUOTA_STATE_DIR="$st_rc3" AGENT_QUOTA_NOW="$NOW" STUB_ISSUE_RC=3 GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check >/dev/null 2>"$tmp/err3"
rc3=$?
if [ "$rc3" -eq 3 ] && [ ! -e "$st_rc3/quota-alert-state.json" ]; then
  pass "gh-issue-file exit 3 leaves alert state untouched and exits 3"
else
  nope "exit 3 handling failed (rc=$rc3)"
fi

# 3d. dotrc_config file threshold override
st_cfg="$tmp/st_cfg"
mkdir -p "$st_cfg" "$HOME/.config/dotrc"
printf 'AGENT_QUOTA_WEEKLY_HIGH_PCT=50\n' >"$HOME/.config/dotrc/config"
printf '{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":55,"resets_at":null}\n' \
  >"$st_cfg/quota-history.jsonl"
out_cfg="$(AGENT_QUOTA_STATE_DIR="$st_cfg" AGENT_QUOTA_NOW="$NOW" "$sut" check --no-issue --exit-code)"
rc_cfg=$?
rm -f "$HOME/.config/dotrc/config"
if [ "$rc_cfg" -eq 2 ] && [[ "$out_cfg" == *"ALERT: [weekly-high] claude-7d"* ]]; then
  pass "check reads thresholds via dotrc_config (~/.config/dotrc/config)"
else
  nope "dotrc_config threshold override failed (rc=$rc_cfg out='$out_cfg')"
fi

# 3e. 5h-frequent fired at 21:00 JST (12:00Z, UTC day D) is suppressed next morning
#     at 12:00 JST (03:00Z, UTC day D+1) while the same 2 windows remain in 24h,
#     and fires again once a newer 3rd high-utilization window appears.
st_5h="$tmp/st_5h"
mkdir -p "$st_5h"
cat >"$st_5h/quota-history.jsonl" <<'JSONL'
{"ts":"2026-12-08T05:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":90,"resets_at":"2026-12-08T08:00:00Z"}
{"ts":"2026-12-08T10:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":92,"resets_at":"2026-12-08T13:00:00Z"}
JSONL
# 2026-12-09T03:00:00Z (12:00 JST next day) = NOW + 15h = 1796785200
NEXT_NOON_JST=$((NOW + 15 * 3600))
cnt_before="$(cat "$issue_log.count")"
AGENT_QUOTA_STATE_DIR="$st_5h" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check >/dev/null
rc_5h_pm=$?
cnt_after_pm="$(cat "$issue_log.count")"
out_5h_am="$(AGENT_QUOTA_STATE_DIR="$st_5h" AGENT_QUOTA_NOW="$NEXT_NOON_JST" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check --exit-code)"
rc_5h_am=$?
cnt_after_am="$(cat "$issue_log.count")"
if [ "$rc_5h_pm" -eq 0 ] && [ "$cnt_after_pm" -eq $((cnt_before + 1)) ] \
  && [ "$rc_5h_am" -eq 0 ] && [ "$cnt_after_am" -eq "$cnt_after_pm" ] \
  && [[ "$out_5h_am" == *"0 new alerts (1 suppressed)"* ]] \
  && jq -e '.alerts | has("claude-5h|5h-frequent|2026-12-08T13:00:00Z")' "$st_5h/quota-alert-state.json" >/dev/null; then
  pass "5h-frequent suppresses duplicate filing across UTC midnight at next 12:00 JST check"
else
  nope "5h-frequent cross-midnight dedup failed (rc_pm=$rc_5h_pm rc_am=$rc_5h_am cnt=$cnt_before->$cnt_after_pm->$cnt_after_am out='$out_5h_am')"
fi

# Adding a newer high-utilization window advances latest resets_at and triggers a new alert
printf '{"ts":"2026-12-09T02:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":89,"resets_at":"2026-12-09T05:00:00Z"}\n' \
  >>"$st_5h/quota-history.jsonl"
out_5h_new="$(AGENT_QUOTA_STATE_DIR="$st_5h" AGENT_QUOTA_NOW="$NEXT_NOON_JST" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check --exit-code)"
rc_5h_new=$?
cnt_after_new="$(cat "$issue_log.count")"
if [ "$rc_5h_new" -eq 2 ] && [ "$cnt_after_new" -eq $((cnt_after_am + 1)) ] \
  && [[ "$out_5h_new" == *"ALERT: [5h-frequent] claude-5h"* ]] \
  && jq -e '.alerts | has("claude-5h|5h-frequent|2026-12-09T05:00:00Z")' "$st_5h/quota-alert-state.json" >/dev/null; then
  pass "5h-frequent fires again when a newer high-utilization window appears"
else
  nope "5h-frequent new-window trigger failed (rc=$rc_5h_new cnt=$cnt_after_am->$cnt_after_new out='$out_5h_new')"
fi

# 3f. 0-byte and whitespace-only quota-alert-state.json fall back cleanly
st_empty_state="$tmp/st_empty_state"
mkdir -p "$st_empty_state"
printf '{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":88,"resets_at":"2026-12-13T12:00:00Z"}\n' \
  >"$st_empty_state/quota-history.jsonl"
: >"$st_empty_state/quota-alert-state.json"
out_es="$(AGENT_QUOTA_STATE_DIR="$st_empty_state" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check 2>"$tmp/err_es")"
rc_es=$?
if [ "$rc_es" -eq 0 ] && [ ! -s "$tmp/err_es" ] && [[ "$out_es" == *"ALERT: [weekly-high] claude-7d"* ]] \
  && jq -e '.alerts | has("claude-7d|weekly-high|2026-12-13T12:00:00Z")' "$st_empty_state/quota-alert-state.json" >/dev/null; then
  pass "check recovers from 0-byte quota-alert-state.json"
else
  nope "0-byte alert state failed (rc=$rc_es err='$(cat "$tmp/err_es")' out='$out_es')"
fi

printf '   \n\t\n' >"$st_empty_state/quota-alert-state.json"
out_ws="$(AGENT_QUOTA_STATE_DIR="$st_empty_state" AGENT_QUOTA_NOW="$NOW" \
  "$sut" check --no-issue --exit-code 2>"$tmp/err_ws")"
rc_ws=$?
if [ "$rc_ws" -eq 2 ] && [ ! -s "$tmp/err_ws" ] && [[ "$out_ws" == *"ALERT: [weekly-high] claude-7d"* ]]; then
  pass "check recovers from whitespace-only quota-alert-state.json"
else
  nope "whitespace-only alert state failed (rc=$rc_ws err='$(cat "$tmp/err_ws")' out='$out_ws')"
fi

# 3g. AGENT_QUOTA_5H_DAILY_HITS boundary (0 rejected with exit 1, 1 accepted)
st_h5_hits="$tmp/st_h5_hits"
mkdir -p "$st_h5_hits"
printf '{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":10,"resets_at":"2026-12-08T15:00:00Z"}\n' \
  >"$st_h5_hits/quota-history.jsonl"
AGENT_QUOTA_STATE_DIR="$st_h5_hits" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_5H_DAILY_HITS=0 \
  "$sut" check --no-issue >/dev/null 2>"$tmp/err_h5_zero"
rc_h5_zero=$?
if [ "$rc_h5_zero" -eq 1 ] && [[ "$(cat "$tmp/err_h5_zero")" == *"AGENT_QUOTA_5H_DAILY_HITS must be >= 1"* ]]; then
  pass "check rejects AGENT_QUOTA_5H_DAILY_HITS=0 with exit 1"
else
  nope "AGENT_QUOTA_5H_DAILY_HITS=0 handling failed (rc=$rc_h5_zero err='$(cat "$tmp/err_h5_zero")')"
fi

out_h5_one="$(AGENT_QUOTA_STATE_DIR="$st_h5_hits" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_5H_DAILY_HITS=1 \
  "$sut" check --no-issue --exit-code 2>"$tmp/err_h5_one")"
rc_h5_one=$?
if [ "$rc_h5_one" -eq 0 ] && [ ! -s "$tmp/err_h5_one" ] && [[ "$out_h5_one" == *"0 new alerts"* ]]; then
  pass "check accepts AGENT_QUOTA_5H_DAILY_HITS=1"
else
  nope "AGENT_QUOTA_5H_DAILY_HITS=1 handling failed (rc=$rc_h5_one err='$(cat "$tmp/err_h5_one")' out='$out_h5_one')"
fi

# --- 4. prune -----------------------------------------------------------------
st_pr="$tmp/st_pr"
mkdir -p "$st_pr"
# NOW = 2026-12-08T12:00:00Z; keep 30 days => cutoff 2026-11-08T12:00:00Z
cat >"$st_pr/quota-history.jsonl" <<'JSONL'
{"ts":"2026-10-01T00:00:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":10,"resets_at":null}
{"ts":"2026-11-08T11:59:59Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":20,"resets_at":null}
{"ts":"2026-11-08T12:00:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":30,"resets_at":null}
{"ts":"2026-12-08T10:00:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":40,"resets_at":null}
JSONL

if AGENT_QUOTA_STATE_DIR="$st_pr" AGENT_QUOTA_NOW="$NOW" "$sut" prune --keep-days 30 \
  && jq -se 'length == 2 and .[0].used_pct == 30 and .[1].used_pct == 40' "$st_pr/quota-history.jsonl" >/dev/null; then
  pass "prune keeps only records >= now - keep_days"
else
  nope "prune failed: $(cat "$st_pr/quota-history.jsonl")"
fi

# --- 5. systemd-user unit files sanity & calendar validation ------------------
units=(
  "$repo/dot/systemd-user/agent-quota-collect.service"
  "$repo/dot/systemd-user/agent-quota-collect.timer"
  "$repo/dot/systemd-user/agent-quota-check.service"
  "$repo/dot/systemd-user/agent-quota-check.timer"
)
units_ok=1
for u in "${units[@]}"; do
  [ -r "$u" ] || { echo "  missing unit: $u"; units_ok=0; }
done
if [ "$units_ok" -eq 1 ]; then
  pass "all 4 systemd-user unit files exist"
else
  nope "missing systemd-user unit file(s)"
fi

if command -v systemd-analyze >/dev/null 2>&1; then
  cal_ok=1
  for tf in "$repo/dot/systemd-user/agent-quota-collect.timer" "$repo/dot/systemd-user/agent-quota-check.timer"; do
    while IFS= read -r spec; do
      if ! systemd-analyze calendar "$spec" >/dev/null 2>&1; then
        echo "  invalid OnCalendar in $(basename "$tf"): $spec"
        cal_ok=0
      fi
    done < <(sed -n 's/^OnCalendar=//p' "$tf")
  done
  if [ "$cal_ok" -eq 1 ]; then
    pass "systemd-analyze calendar accepts all OnCalendar expressions"
  else
    nope "invalid OnCalendar expression in timer unit"
  fi
fi

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
