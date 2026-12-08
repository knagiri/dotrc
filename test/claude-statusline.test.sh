#!/usr/bin/env bash
# Tests for bin/claude-statusline and dot/claude/settings.json statusLine wiring.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert

repo="$(cd "$here/.." && pwd)"
sut="$repo/bin/claude-statusline"
settings="$repo/dot/claude/settings.json"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

run_sl() {
  local state_dir="$1" now="$2" input="$3"
  shift 3
  out="$(AGENT_QUOTA_STATE_DIR="$state_dir" AGENT_QUOTA_NOW="$now" AGENT_QUOTA_HOST="testhost" "$@" "$sut" <<<"$input" 2>"$tmp/err")"
  rc=$?
  err="$(cat "$tmp/err")"
}

# --- 1. settings.json carries valid statusLine config -------------------------
if jq -e '.statusLine.type == "command" and .statusLine.command == "claude-statusline"' "$settings" >/dev/null 2>&1; then
  pass "settings.json has statusLine command=claude-statusline"
else
  nope "settings.json missing or invalid statusLine"
fi

# --- 2. Formatting and initial write ------------------------------------------
st1="$tmp/st1"
payload_full='{
  "model": {"id": "claude-opus-5-5", "display_name": "Claude Opus 5.5"},
  "context_window": {"used_percentage": 42.3},
  "rate_limits": {
    "five_hour": {"used_percentage": 23.4, "resets_at": 1796726284},
    "seven_day": {"used_percentage": 6.1, "resets_at": 1797238992}
  }
}'
run_sl "$st1" 1796710000 "$payload_full"
if [ "$rc" -eq 0 ] && [ "$out" = "Claude Opus 5.5 | ctx 42% | 5h 23% 7d 6%" ] && [ -z "$err" ]; then
  pass "formats full statusLine cleanly"
else
  nope "full statusLine (rc=$rc out='$out' err='$err')"
fi

hist="$st1/quota-history.jsonl"
if [ -f "$hist" ] && [ "$(wc -l <"$hist")" -eq 2 ]; then
  if jq -se '
    length == 2
    and .[0].ts == "2026-12-08T06:06:40Z"
    and .[0].host == "testhost"
    and .[0].source == "claude"
    and .[0].bucket == "claude-5h"
    and .[0].used_pct == 23.4
    and .[0].resets_at == "2026-12-08T10:38:04Z"
    and .[1].bucket == "claude-7d"
    and .[1].used_pct == 6.1
    and .[1].resets_at == "2026-12-14T09:03:12Z"
  ' "$hist" >/dev/null; then
    pass "initial call writes 2 normalized JSONL records"
  else
    nope "initial JSONL content mismatch: $(cat "$hist")"
  fi
else
  nope "expected 2 lines in $hist"
fi

# --- 3. Throttling: skip when within interval, small delta, same resets_at ----
payload_small_delta='{
  "model": {"display_name": "Claude Opus 5.5"},
  "context_window": {"used_percentage": 44.0},
  "rate_limits": {
    "five_hour": {"used_percentage": 25.0, "resets_at": 1796726284},
    "seven_day": {"used_percentage": 7.0, "resets_at": 1797238992}
  }
}'
run_sl "$st1" 1796710120 "$payload_small_delta"
if [ "$rc" -eq 0 ] && [ "$out" = "Claude Opus 5.5 | ctx 44% | 5h 25% 7d 7%" ] && [ "$(wc -l <"$hist")" -eq 2 ]; then
  pass "throttles write when interval < 300s and delta < 5pt"
else
  nope "throttle failed (lines=$(wc -l <"$hist"))"
fi

# --- 4. Delta trigger (>= 5pt within interval) --------------------------------
payload_delta_hit='{
  "model": {"display_name": "Claude Opus 5.5"},
  "context_window": {"used_percentage": 50.0},
  "rate_limits": {
    "five_hour": {"used_percentage": 28.4, "resets_at": 1796726284},
    "seven_day": {"used_percentage": 7.0, "resets_at": 1797238992}
  }
}'
run_sl "$st1" 1796710150 "$payload_delta_hit"
if [ "$rc" -eq 0 ] && [ "$(wc -l <"$hist")" -eq 4 ]; then
  pass "writes immediately when delta >= 5pt"
else
  nope "delta trigger failed (lines=$(wc -l <"$hist"))"
fi

# --- 5. Interval trigger (>= 300s with identical values) ----------------------
run_sl "$st1" 1796710450 "$payload_delta_hit"
if [ "$rc" -eq 0 ] && [ "$(wc -l <"$hist")" -eq 6 ]; then
  pass "writes when interval >= 300s"
else
  nope "interval trigger failed (lines=$(wc -l <"$hist"))"
fi

# --- 6. resets_at change trigger within interval and small delta --------------
payload_reset_change='{
  "model": {"display_name": "Claude Opus 5.5"},
  "context_window": {"used_percentage": 50.0},
  "rate_limits": {
    "five_hour": {"used_percentage": 29.0, "resets_at": 1796744284},
    "seven_day": {"used_percentage": 7.0, "resets_at": 1797238992}
  }
}'
run_sl "$st1" 1796710480 "$payload_reset_change"
if [ "$rc" -eq 0 ] && [ "$(wc -l <"$hist")" -eq 8 ]; then
  pass "writes when resets_at changes"
else
  nope "resets_at change trigger failed (lines=$(wc -l <"$hist"))"
fi

# --- 7. Partial fields & no rate_limits (no history written) ------------------
st2="$tmp/st2"
payload_no_rl='{"model": {"id": "claude-sonnet-5-5"}, "context_window": {"used_percentage": 12.8}}'
run_sl "$st2" 1796710000 "$payload_no_rl"
if [ "$rc" -eq 0 ] && [ "$out" = "claude-sonnet-5-5 | ctx 13%" ] && [ ! -e "$st2/quota-history.jsonl" ]; then
  pass "falls back to model.id and skips recording when rate_limits absent"
else
  nope "no rate_limits case (rc=$rc out='$out')"
fi

# --- 8. Single bucket only + resets_at=0 normalized to null -------------------
st3="$tmp/st3"
payload_one_bucket='{"model": {"display_name": "Opus"}, "rate_limits": {"five_hour": {"used_percentage": 15, "resets_at": 0}}}'
run_sl "$st3" 1796710000 "$payload_one_bucket"
if [ "$rc" -eq 0 ] && [ "$out" = "Opus | 5h 15%" ] \
  && jq -se 'length == 1 and .[0].bucket == "claude-5h" and .[0].resets_at == null' "$st3/quota-history.jsonl" >/dev/null; then
  pass "handles single bucket and normalizes epoch 0 resets_at to null"
else
  nope "single bucket case (rc=$rc out='$out')"
fi

# --- 9. Malformed JSON and empty input never crash or pollute stderr ----------
st4="$tmp/st4"
out="$(AGENT_QUOTA_STATE_DIR="$st4" "$sut" </dev/null 2>"$tmp/err")"; rc=$?; err="$(cat "$tmp/err")"
if [ "$rc" -eq 0 ] && [ -z "$err" ] && [ ! -e "$st4/quota-history.jsonl" ]; then
  pass "empty stdin exits 0 with clean stderr"
else
  nope "empty stdin (rc=$rc err='$err')"
fi

run_sl "$st4" 1796710000 "{not-valid-json"
if [ "$rc" -eq 0 ] && [ -z "$err" ] && [ ! -e "$st4/quota-history.jsonl" ]; then
  pass "invalid JSON exits 0 with clean stderr"
else
  nope "invalid JSON (rc=$rc err='$err')"
fi

# --- 10. Append cleanly when existing history lacks trailing newline ----------
st_nonl="$tmp/st_nonl"
mkdir -p "$st_nonl"
printf '{"ts":"2026-12-08T00:00:00Z","host":"old","source":"claude","bucket":"claude-5h","used_pct":1,"resets_at":null}' >"$st_nonl/quota-history.jsonl"
run_sl "$st_nonl" 1796710000 "$payload_one_bucket"
if [ "$rc" -eq 0 ] && [ "$(wc -l <"$st_nonl/quota-history.jsonl")" -eq 2 ] \
  && jq -se 'length == 2 and .[0].used_pct == 1 and .[1].used_pct == 15' "$st_nonl/quota-history.jsonl" >/dev/null; then
  pass "appends cleanly when existing quota-history.jsonl lacks trailing newline"
else
  nope "no-trailing-newline append failed: $(cat "$st_nonl/quota-history.jsonl")"
fi

# --- 11. Unwritable state dir still outputs statusLine cleanly ----------------
ro_parent="$tmp/ro_parent"
mkdir -p "$ro_parent"
chmod 500 "$ro_parent"
if [ ! -w "$ro_parent" ]; then
  run_sl "$ro_parent/nested" 1796710000 "$payload_full"
  if [ "$rc" -eq 0 ] && [ "$out" = "Claude Opus 5.5 | ctx 42% | 5h 23% 7d 6%" ] && [ -z "$err" ]; then
    pass "unwritable parent state dir suppresses recording error and prints statusLine"
  else
    nope "unwritable parent state dir (rc=$rc out='$out' err='$err')"
  fi
  run_sl "$ro_parent" 1796710000 "$payload_full"
  if [ "$rc" -eq 0 ] && [ "$out" = "Claude Opus 5.5 | ctx 42% | 5h 23% 7d 6%" ] && [ -z "$err" ]; then
    pass "existing read-only state dir (exec lock failure) suppresses error and prints statusLine"
  else
    nope "existing read-only state dir (rc=$rc out='$out' err='$err')"
  fi
else
  echo "skip: unwritable directory check (running as root?)"
fi
chmod 700 "$ro_parent"

# --- 12. 0-byte and whitespace-only last state file recover cleanly -----------
st_empty_last="$tmp/st_empty_last"
mkdir -p "$st_empty_last"
: >"$st_empty_last/quota-statusline-last.json"
run_sl "$st_empty_last" 1796710000 "$payload_full"
if [ "$rc" -eq 0 ] && [ -z "$err" ] \
  && [ -f "$st_empty_last/quota-history.jsonl" ] \
  && [ "$(wc -l <"$st_empty_last/quota-history.jsonl")" -eq 2 ] \
  && jq -e '.ts_epoch == 1796710000' "$st_empty_last/quota-statusline-last.json" >/dev/null; then
  pass "recovers from 0-byte quota-statusline-last.json and records snapshot"
else
  nope "0-byte last state failed (rc=$rc err='$err')"
fi

st_ws_last="$tmp/st_ws_last"
mkdir -p "$st_ws_last"
printf '   \n\t\n' >"$st_ws_last/quota-statusline-last.json"
run_sl "$st_ws_last" 1796710000 "$payload_full"
if [ "$rc" -eq 0 ] && [ -z "$err" ] \
  && [ -f "$st_ws_last/quota-history.jsonl" ] \
  && [ "$(wc -l <"$st_ws_last/quota-history.jsonl")" -eq 2 ] \
  && jq -e '.ts_epoch == 1796710000' "$st_ws_last/quota-statusline-last.json" >/dev/null; then
  pass "recovers from whitespace-only quota-statusline-last.json and records snapshot"
else
  nope "whitespace-only last state failed (rc=$rc err='$err')"
fi

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
