#!/usr/bin/env bash
# Tests for bin/agent-quota and dot/systemd-user/agent-quota-*.{service,timer}.
# All external commands (agy, claude, gh-issue-file) are stubbed inside the sandbox.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert

unset AGENT_QUOTA_STATE_DIR AGENT_QUOTA_NOW AGENT_QUOTA_HOST \
  AGENT_QUOTA_WEEKLY_HIGH_PCT AGENT_QUOTA_WEEKLY_PACE_MARGIN \
  AGENT_QUOTA_WEEKLY_PACE_MIN_ELAPSED AGENT_QUOTA_WEEKLY_PACE_MIN_USED \
  AGENT_QUOTA_STALE_HOURS AGY_BIN CLAUDE_BIN GH_ISSUE_FILE_BIN

repo="$(cd "$here/.." && pwd)"
sut="$repo/bin/agent-quota"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

# Fixed reference time: 2026-12-08T12:00:00Z = 1796731200
NOW=1796731200

# --- 1. collect (agy, claude, all, error handling, time boundaries) -----------
stub_dir="$tmp/stubs"
mkdir -p "$stub_dir"

cat >"$stub_dir/agy-ok" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" != "usage" ] || [ "${2:-}" != "--json" ]; then
  echo "unexpected agy args: $*" >&2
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

cat >"$stub_dir/agy-fail" <<'EOF'
#!/usr/bin/env bash
echo "agy boom" >&2
exit 1
EOF
chmod +x "$stub_dir/agy-fail"

# Claude stub: verifies TZ=UTC and exact CLI flags, emits payload from STUB_CLAUDE_JSON
# or default realistic /usage output.
cat >"$stub_dir/claude-ok" <<'EOF'
#!/usr/bin/env bash
if [ "${TZ:-}" != "UTC" ]; then
  echo "expected TZ=UTC, got TZ=${TZ:-<unset>}" >&2
  exit 2
fi
if [ "$*" != "-p /usage --output-format json --no-session-persistence" ]; then
  echo "unexpected claude args: $*" >&2
  exit 2
fi
if [ -n "${STUB_CLAUDE_JSON:-}" ]; then
  printf '%s\n' "$STUB_CLAUDE_JSON"
  exit 0
fi
cat <<'JSON'
{
  "type": "result",
  "subtype": "success",
  "is_error": false,
  "local_command": "usage",
  "num_turns": 0,
  "duration_api_ms": 0,
  "total_cost_usd": 0,
  "result": "You are currently using your subscription to power your Claude Code usage\n\nCurrent session: 14% used · resets Dec 9, 6:30am (UTC)\nCurrent week (all models): 23% used · resets Dec 14, 8pm (UTC)\nCurrent week (Fable): 0% used · resets Dec 14, 8pm (UTC)\n"
}
JSON
EOF
chmod +x "$stub_dir/claude-ok"

cat >"$stub_dir/claude-fail" <<'EOF'
#!/usr/bin/env bash
echo "claude boom" >&2
exit 1
EOF
chmod +x "$stub_dir/claude-fail"

# 1a. --source agy only (does not require claude)
st_agy="$tmp/st_agy"
if AGENT_QUOTA_STATE_DIR="$st_agy" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="host-a" \
   AGY_BIN="$stub_dir/agy-ok" CLAUDE_BIN="$stub_dir/claude-fail" "$sut" collect --source agy; then
  if jq -se '
    length == 4
    and (map(.source) | unique) == ["agy"]
    and (map(.host) | unique) == ["host-a"]
    and (map(.ts) | unique) == ["2026-12-08T12:00:00Z"]
    and (map(select(.bucket == "gemini-weekly"))[0] | .used_pct == 13.15 and .resets_at == "2026-12-14T09:03:12Z")
    and (map(select(.bucket == "gemini-5h"))[0] | .used_pct == 14.4 and .resets_at == "2026-12-08T15:38:04Z")
    and (map(select(.bucket == "3p-weekly"))[0] | .used_pct == 0 and .resets_at == null)
    and (map(select(.bucket == "3p-5h"))[0] | .used_pct == 0 and .resets_at == null)
  ' "$st_agy/quota-history.jsonl" >/dev/null; then
    pass "collect --source agy parses agy usage JSON, computes used_pct, normalizes epoch reset_time"
  else
    nope "collect --source agy output mismatch: $(cat "$st_agy/quota-history.jsonl")"
  fi
else
  nope "collect --source agy failed on valid agy stub"
fi

if AGENT_QUOTA_STATE_DIR="$st_agy" AGY_BIN="$stub_dir/agy-bad-status" "$sut" collect --source agy 2>/dev/null; then
  nope "collect --source agy should fail on non-SUCCESS status"
else
  pass "collect --source agy rejects non-SUCCESS status"
fi

if AGENT_QUOTA_STATE_DIR="$st_agy" AGY_BIN="$stub_dir/agy-no-groups" "$sut" collect --source agy 2>/dev/null; then
  nope "collect --source agy should fail when groups is not an array"
else
  pass "collect --source agy rejects malformed groups payload"
fi

if AGENT_QUOTA_STATE_DIR="$st_agy" AGY_BIN="$stub_dir/agy-ok" "$sut" collect --source unknown 2>/dev/null; then
  nope "collect should reject unsupported --source"
else
  pass "collect rejects unsupported --source"
fi

# 1b. --source claude only (does not require agy; ignores model-specific rows)
st_cl="$tmp/st_cl"
if AGENT_QUOTA_STATE_DIR="$st_cl" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="host-c" \
   AGY_BIN="$stub_dir/agy-fail" CLAUDE_BIN="$stub_dir/claude-ok" "$sut" collect --source claude; then
  if jq -se '
    length == 2
    and (map(.source) | unique) == ["claude"]
    and (map(.host) | unique) == ["host-c"]
    and (map(.ts) | unique) == ["2026-12-08T12:00:00Z"]
    and (map(select(.bucket == "claude-5h"))[0] | .used_pct == 14 and .resets_at == "2026-12-09T06:30:00Z")
    and (map(select(.bucket == "claude-7d"))[0] | .used_pct == 23 and .resets_at == "2026-12-14T20:00:00Z")
  ' "$st_cl/quota-history.jsonl" >/dev/null; then
    pass "collect --source claude parses 5h/7d rows, minute-omitted 8pm, and ignores model-specific rows"
  else
    nope "collect --source claude output mismatch: $(cat "$st_cl/quota-history.jsonl")"
  fi
else
  nope "collect --source claude failed on valid claude stub"
fi

# 1c. claude time parsing boundaries: 12am / 12pm / year rollover / explicit year / same-day / leap year / no resets
st_12h="$tmp/st_12h"
payload_12h='{"is_error":false,"result":"Current session: 5.5% used · resets Dec 9, 12am (UTC)\nCurrent week (all models): 41% used · resets Dec 14, 12pm (UTC)\n"}'
if AGENT_QUOTA_STATE_DIR="$st_12h" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="h1" \
   CLAUDE_BIN="$stub_dir/claude-ok" STUB_CLAUDE_JSON="$payload_12h" "$sut" collect --source claude \
   && jq -se '
     length == 2
     and (map(select(.bucket == "claude-5h"))[0] | .used_pct == 5.5 and .resets_at == "2026-12-09T00:00:00Z")
     and (map(select(.bucket == "claude-7d"))[0] | .used_pct == 41 and .resets_at == "2026-12-14T12:00:00Z")
   ' "$st_12h/quota-history.jsonl" >/dev/null; then
  pass "collect --source claude converts 12am -> 00:00:00Z and 12pm -> 12:00:00Z"
else
  nope "collect 12am/12pm mismatch: $(cat "$st_12h/quota-history.jsonl" 2>/dev/null || true)"
fi

# Year rollover: NOW = 2026-12-30T10:00:00Z (1798624800), resets Jan 5, 5am (UTC) -> 2027-01-05T05:00:00Z
NOW_DEC30=1798624800
st_yroll="$tmp/st_yroll"
payload_yroll='{"is_error":false,"result":"Current session: 10% used · resets Dec 30, 3pm (UTC)\nCurrent week (all models): 62% used · resets Jan 5, 5am (UTC)\n"}'
if AGENT_QUOTA_STATE_DIR="$st_yroll" AGENT_QUOTA_NOW="$NOW_DEC30" AGENT_QUOTA_HOST="h1" \
   CLAUDE_BIN="$stub_dir/claude-ok" STUB_CLAUDE_JSON="$payload_yroll" "$sut" collect --source claude \
   && jq -se '
     length == 2
     and (map(select(.bucket == "claude-5h"))[0] | .resets_at == "2026-12-30T15:00:00Z")
     and (map(select(.bucket == "claude-7d"))[0] | .resets_at == "2027-01-05T05:00:00Z")
   ' "$st_yroll/quota-history.jsonl" >/dev/null; then
  pass "collect --source claude resolves Dec -> Jan year rollover"
else
  nope "collect year rollover mismatch: $(cat "$st_yroll/quota-history.jsonl" 2>/dev/null || true)"
fi

# Explicit year, same-day time-only, and missing resets clause
st_extfmt="$tmp/st_extfmt"
payload_extfmt='{"is_error":false,"result":"Current session: 0% used\nCurrent week (all models): 12% used · resets Jan 5, 2027, 6:45pm (UTC)\n"}'
if AGENT_QUOTA_STATE_DIR="$st_extfmt" AGENT_QUOTA_NOW="$NOW_DEC30" AGENT_QUOTA_HOST="h1" \
   CLAUDE_BIN="$stub_dir/claude-ok" STUB_CLAUDE_JSON="$payload_extfmt" "$sut" collect --source claude \
   && jq -se '
     length == 2
     and (map(select(.bucket == "claude-5h"))[0] | .used_pct == 0 and .resets_at == null)
     and (map(select(.bucket == "claude-7d"))[0] | .used_pct == 12 and .resets_at == "2027-01-05T18:45:00Z")
   ' "$st_extfmt/quota-history.jsonl" >/dev/null; then
  pass "collect --source claude handles explicit-year resets and absent resets clause"
else
  nope "collect explicit-year/absent-resets mismatch: $(cat "$st_extfmt/quota-history.jsonl" 2>/dev/null || true)"
fi

# Same-day time-only format (and midnight rollover) + leap-year Feb 29 rollover
# 2027-12-30T22:00:00Z = 1830204000
NOW_2027_DEC30=1830204000
st_leap="$tmp/st_leap"
payload_leap='{"is_error":false,"result":"Current session: 18% used · resets 2am (UTC)\nCurrent week (all models): 33% used · resets Feb 29, 5am (UTC)\n"}'
if AGENT_QUOTA_STATE_DIR="$st_leap" AGENT_QUOTA_NOW="$NOW_2027_DEC30" AGENT_QUOTA_HOST="h1" \
   CLAUDE_BIN="$stub_dir/claude-ok" STUB_CLAUDE_JSON="$payload_leap" "$sut" collect --source claude \
   && jq -se '
     length == 2
     and (map(select(.bucket == "claude-5h"))[0] | .resets_at == "2027-12-31T02:00:00Z")
     and (map(select(.bucket == "claude-7d"))[0] | .resets_at == "2028-02-29T05:00:00Z")
   ' "$st_leap/quota-history.jsonl" >/dev/null; then
  pass "collect --source claude resolves same-day midnight rollover and leap-year Feb 29"
else
  nope "collect same-day/leap-year mismatch: $(cat "$st_leap/quota-history.jsonl" 2>/dev/null || true)"
fi

# 1d. claude error cases: must write to stderr, exit non-zero, and NOT write junk rows
check_claude_error() {
  local label="$1" payload="$2"
  local st_err="$tmp/st_err_${label//[^a-zA-Z0-9]/_}"
  local err_file="$tmp/err_${label//[^a-zA-Z0-9]/_}"
  if AGENT_QUOTA_STATE_DIR="$st_err" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="h1" \
     CLAUDE_BIN="$stub_dir/claude-ok" STUB_CLAUDE_JSON="$payload" \
     "$sut" collect --source claude 2>"$err_file"; then
    nope "claude error case should fail: $label"
  elif [ ! -s "$err_file" ]; then
    nope "claude error case produced empty stderr: $label"
  elif [ -e "$st_err/quota-history.jsonl" ]; then
    nope "claude error case must not write quota-history.jsonl: $label"
  else
    pass "collect --source claude rejects $label with stderr and no junk rows"
  fi
}

check_claude_error "is_error true" '{"is_error":true,"result":"rate limited"}'
check_claude_error "unknown resets format" '{"is_error":false,"result":"Current session: 10% used · resets tomorrow at noon\nCurrent week (all models): 20% used · resets Dec 14, 8pm (UTC)\n"}'
check_claude_error "non-UTC timezone" '{"is_error":false,"result":"Current session: 10% used · resets Dec 9, 6:30am (JST)\nCurrent week (all models): 20% used · resets Dec 14, 8pm (UTC)\n"}'
check_claude_error "invalid calendar date Feb 29 in non-leap year" '{"is_error":false,"result":"Current session: 10% used · resets Dec 9, 6:30am (UTC)\nCurrent week (all models): 20% used · resets Feb 29, 2026, 8pm (UTC)\n"}'
check_claude_error "out-of-range used_pct" '{"is_error":false,"result":"Current session: 105% used · resets Dec 9, 6:30am (UTC)\nCurrent week (all models): 20% used · resets Dec 14, 8pm (UTC)\n"}'
check_claude_error "missing weekly target line" '{"is_error":false,"result":"Current session: 10% used · resets Dec 9, 6:30am (UTC)\nCurrent week (Fable): 5% used · resets Dec 14, 8pm (UTC)\n"}'
check_claude_error "empty resets clause" '{"is_error":false,"result":"Current session: 10% used · resets\nCurrent week (all models): 20% used · resets Dec 14, 8pm (UTC)\n"}'
check_claude_error "punctuation-only resets clause" '{"is_error":false,"result":"Current session: 10% used · resets .\nCurrent week (all models): 20% used · resets Dec 14, 8pm (UTC)\n"}'

# 1e. --source all (default): collects both agy and claude; partial failure still appends healthy side and exits non-zero
st_all="$tmp/st_all"
if AGENT_QUOTA_STATE_DIR="$st_all" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="host-all" \
   AGY_BIN="$stub_dir/agy-ok" CLAUDE_BIN="$stub_dir/claude-ok" "$sut" collect; then
  if jq -se '
    length == 6
    and (map(.source) | unique) == ["agy", "claude"]
    and (map(select(.bucket == "gemini-weekly")) | length) == 1
    and (map(select(.bucket == "claude-7d")) | length) == 1
  ' "$st_all/quota-history.jsonl" >/dev/null; then
    pass "collect (default --source all) records both agy and claude buckets"
  else
    nope "collect --source all mismatch: $(cat "$st_all/quota-history.jsonl")"
  fi
else
  nope "collect (default --source all) failed when both stubs succeed"
fi

st_pf_cl="$tmp/st_pf_cl"
if AGENT_QUOTA_STATE_DIR="$st_pf_cl" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="host-p1" \
   AGY_BIN="$stub_dir/agy-ok" CLAUDE_BIN="$stub_dir/claude-fail" "$sut" collect 2>"$tmp/err_pf_cl"; then
  nope "collect --source all should exit non-zero when claude fails"
elif [ -s "$tmp/err_pf_cl" ] \
  && jq -se 'length == 4 and (map(.source) | unique) == ["agy"]' "$st_pf_cl/quota-history.jsonl" >/dev/null; then
  pass "collect --source all still records agy when claude fails, and exits non-zero"
else
  nope "collect partial failure (claude failed) mismatch"
fi

st_pf_agy="$tmp/st_pf_agy"
if AGENT_QUOTA_STATE_DIR="$st_pf_agy" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="host-p2" \
   AGY_BIN="$stub_dir/agy-fail" CLAUDE_BIN="$stub_dir/claude-ok" "$sut" collect 2>"$tmp/err_pf_agy"; then
  nope "collect --source all should exit non-zero when agy fails"
elif [ -s "$tmp/err_pf_agy" ] \
  && jq -se 'length == 2 and (map(.source) | unique) == ["claude"]' "$st_pf_agy/quota-history.jsonl" >/dev/null; then
  pass "collect --source all still records claude when agy fails, and exits non-zero"
else
  nope "collect partial failure (agy failed) mismatch"
fi

# 1f. trailing-newline guard when existing history file lacks trailing newline
st_col_nonl="$tmp/st_col_nonl"
mkdir -p "$st_col_nonl"
printf '{"ts":"2026-12-08T00:00:00Z","host":"h0","source":"claude","bucket":"claude-5h","used_pct":5,"resets_at":null}' >"$st_col_nonl/quota-history.jsonl"
if AGENT_QUOTA_STATE_DIR="$st_col_nonl" AGENT_QUOTA_NOW="$NOW" AGENT_QUOTA_HOST="host-a" \
   AGY_BIN="$stub_dir/agy-ok" CLAUDE_BIN="$stub_dir/claude-ok" "$sut" collect \
   && jq -se 'length == 7 and .[0].used_pct == 5' "$st_col_nonl/quota-history.jsonl" >/dev/null; then
  pass "collect appends cleanly when existing quota-history.jsonl lacks trailing newline"
else
  nope "collect no-trailing-newline append failed"
fi

# 1h. host fallback without AGENT_QUOTA_HOST: uses `uname -n` (short form) even
#     when no `hostname` command exists on PATH. Build a PATH farm that links
#     every executable except hostname/uname, then add a uname stub.
host_farm="$tmp/host_farm"
mkdir -p "$host_farm"
IFS=: read -ra _path_dirs <<<"$PATH"
for _d in "${_path_dirs[@]}"; do
  [ -d "$_d" ] || continue
  for _f in "$_d"/*; do
    _n="${_f##*/}"
    case "$_n" in hostname | uname) continue ;; esac
    [ -x "$_f" ] && [ ! -e "$host_farm/$_n" ] && ln -s "$_f" "$host_farm/$_n"
  done
done
host_bin_fqdn="$tmp/host_bin_fqdn"
host_bin_fail="$tmp/host_bin_fail"
host_bin_blank="$tmp/host_bin_blank"
host_bin_plain="$tmp/host_bin_plain"
mkdir -p "$host_bin_fqdn" "$host_bin_fail" "$host_bin_blank" "$host_bin_plain"
cat >"$host_bin_fqdn/uname" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "-n" ] || exit 1
echo foo.example.com
EOF
cat >"$host_bin_fail/uname" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
cat >"$host_bin_blank/uname" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "-n" ] || exit 1
echo ""
exit 0
EOF
cat >"$host_bin_plain/uname" <<'EOF'
#!/usr/bin/env bash
[ "$1" = "-n" ] || exit 1
echo bar
EOF
chmod +x "$host_bin_fqdn/uname" "$host_bin_fail/uname" "$host_bin_blank/uname" "$host_bin_plain/uname"

check_host_fallback() {
  local label="$1" bin="$2" want="$3" st
  st="$tmp/st_host_$label"
  if PATH="$bin:$host_farm" command -v hostname >/dev/null; then
    nope "host fallback ($label): hostname unexpectedly on test PATH"
    return
  fi
  if PATH="$bin:$host_farm" AGENT_QUOTA_STATE_DIR="$st" AGENT_QUOTA_NOW="$NOW" \
     AGY_BIN="$stub_dir/agy-ok" "$sut" collect --source agy \
     && jq -se --arg h "$want" '(map(.host) | unique) == [$h]' "$st/quota-history.jsonl" >/dev/null; then
    pass "collect host fallback ($label) records host=$want without hostname command"
  else
    nope "collect host fallback ($label) mismatch: $(cat "$st/quota-history.jsonl" 2>/dev/null)"
  fi
}
check_host_fallback fqdn "$host_bin_fqdn" foo
check_host_fallback uname-fail "$host_bin_fail" unknown
check_host_fallback uname-empty "$host_bin_blank" unknown
check_host_fallback plain "$host_bin_plain" bar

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
if [[ "$status_txt" == *"claude-7d"* ]] && [[ "$status_txt" == *"claude-5h"* ]] && [[ "$status_txt" == *"70%"* ]] && [[ "$status_txt" == *"+12.86pt"* ]]; then
  pass "status text output renders expected columns including 5h buckets"
else
  nope "status text output mismatch: $status_txt"
fi

# --- 3. check: weekly-only rules, thresholds, dedup, gh-issue-file stub -------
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

# 3a. weekly-high + weekly-pace combined in one check run -> 1 issue;
#     5h buckets at high utilization across multiple windows must NOT fire.
st_chk="$tmp/st_chk"
mkdir -p "$st_chk"
# Pre-populate an old (>30d) alert state entry to verify pruning on save.
# 31 days before NOW = 1796731200 - 31*86400 = 1794052800
printf '{"alerts":{"stale-bucket|weekly-high|2026-10-01T00:00:00Z":1794052800}}\n' >"$st_chk/quota-alert-state.json"

# At NOW=2026-12-08T12:00:00Z:
# - claude-7d: used 82%, resets 2026-12-13T12:00:00Z (5d left => elapsed 28.57%, delta +53.43 >= 20) => fires BOTH weekly-high & weekly-pace
# - gemini-weekly: used 55%, resets 2026-12-14T18:00:00Z (6.25d left => elapsed 10.71% < 15%) => suppressed by min_elapsed guard!
# - 3p-weekly: used 90%, ts 2026-12-06T00:00:00Z (> 24h stale) => ignored by stale guard!
# - claude-5h & gemini-5h: high utilization across multiple windows => ignored (weekly-only alerting)
cat >"$st_chk/quota-history.jsonl" <<'JSONL'
{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":82,"resets_at":"2026-12-13T12:00:00Z"}
{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"agy","bucket":"gemini-weekly","used_pct":55,"resets_at":"2026-12-14T18:00:00Z"}
{"ts":"2026-12-06T00:00:00Z","host":"h1","source":"agy","bucket":"3p-weekly","used_pct":90,"resets_at":"2026-12-13T12:00:00Z"}
{"ts":"2026-12-08T02:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":95,"resets_at":"2026-12-08T05:00:00Z"}
{"ts":"2026-12-08T09:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":98,"resets_at":"2026-12-08T11:00:00Z"}
{"ts":"2026-12-08T07:00:00Z","host":"h1","source":"agy","bucket":"gemini-5h","used_pct":95,"resets_at":"2026-12-08T10:00:00Z"}
JSONL

# First run with --dry-run --exit-code: must exit 2, NOT call stub, NOT update state
out_dry="$(AGENT_QUOTA_STATE_DIR="$st_chk" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check --dry-run --exit-code)"
rc_dry=$?
if [ "$rc_dry" -eq 2 ] && [ ! -f "$issue_log" ] \
  && [[ "$out_dry" == *"ALERT: [weekly-high] claude-7d"* ]] \
  && [[ "$out_dry" == *"ALERT: [weekly-pace] claude-7d"* ]] \
  && [[ "$out_dry" != *"gemini-weekly"* ]] \
  && [[ "$out_dry" != *"3p-weekly"* ]] \
  && [[ "$out_dry" != *"claude-5h"* ]] \
  && [[ "$out_dry" != *"gemini-5h"* ]]; then
  pass "check detects weekly-high and weekly-pace, enforces stale/min-elapsed guards, and ignores 5h buckets"
else
  nope "check dry-run mismatch (rc=$rc_dry out='$out_dry')"
fi

# Real check run: files 1 bundled issue, updates state, prunes >30d state entry
out_run="$(AGENT_QUOTA_STATE_DIR="$st_chk" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check)"
rc_run=$?
if [ "$rc_run" -eq 0 ] && [ -f "$issue_log.count" ] && [ "$(cat "$issue_log.count")" -eq 1 ]; then
  pass "check bundles multiple weekly alerts into one gh-issue-file call and exits 0"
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
  && grep -qF 'claude-7d' "$body1" && ! grep -qF 'claude-5h' "$body1"; then
  pass "filed issue body has all 4 harness template headings and weekly metrics only"
else
  nope "filed issue body missing required sections or unexpectedly included 5h bucket"
fi

# Verify alert state recorded new keys and pruned >30d entry
if jq -e '
  (.alerts | has("stale-bucket|weekly-high|2026-10-01T00:00:00Z") | not)
  and (.alerts | has("claude-7d|weekly-high|2026-12-13T12:00:00Z"))
  and (.alerts | has("claude-7d|weekly-pace|2026-12-13T12:00:00Z"))
  and (.alerts | keys | length) == 2
' "$st_chk/quota-alert-state.json" >/dev/null; then
  pass "alert state records weekly dedup keys and prunes entries older than 30 days"
else
  nope "alert state unexpected: $(cat "$st_chk/quota-alert-state.json")"
fi

# Second check run: both alerts suppressed, stub not called again, --exit-code returns 0
out_dup="$(AGENT_QUOTA_STATE_DIR="$st_chk" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check --exit-code)"
rc_dup=$?
if [ "$rc_dup" -eq 0 ] && [ "$(cat "$issue_log.count")" -eq 1 ] && [[ "$out_dup" == *"0 new alerts (2 suppressed)"* ]]; then
  pass "dedup suppresses repeated alerts for same window/date"
else
  nope "dedup failed (rc=$rc_dup count=$(cat "$issue_log.count") out='$out_dup')"
fi

# 3b. 5h-only high utilization across multiple windows does NOT file any issue
st_5h_only="$tmp/st_5h_only"
mkdir -p "$st_5h_only"
cat >"$st_5h_only/quota-history.jsonl" <<'JSONL'
{"ts":"2026-12-08T01:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":95,"resets_at":"2026-12-08T04:00:00Z"}
{"ts":"2026-12-08T06:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":96,"resets_at":"2026-12-08T09:00:00Z"}
{"ts":"2026-12-08T11:00:00Z","host":"h1","source":"claude","bucket":"claude-5h","used_pct":99,"resets_at":"2026-12-08T14:00:00Z"}
{"ts":"2026-12-08T05:00:00Z","host":"h1","source":"agy","bucket":"gemini-5h","used_pct":95,"resets_at":"2026-12-08T08:00:00Z"}
{"ts":"2026-12-08T10:00:00Z","host":"h1","source":"agy","bucket":"gemini-5h","used_pct":97,"resets_at":"2026-12-08T13:00:00Z"}
JSONL
cnt_before_5h="$(cat "$issue_log.count")"
out_5h_only="$(AGENT_QUOTA_STATE_DIR="$st_5h_only" AGENT_QUOTA_NOW="$NOW" GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-stub" \
  "$sut" check --exit-code)"
rc_5h_only=$?
if [ "$rc_5h_only" -eq 0 ] && [ "$(cat "$issue_log.count")" -eq "$cnt_before_5h" ] \
  && [[ "$out_5h_only" == *"0 new alerts (0 suppressed)"* ]]; then
  pass "check never alerts on 5h buckets even with repeated 95%+ spikes across multiple windows"
else
  nope "5h-only history unexpectedly alerted (rc=$rc_5h_only out='$out_5h_only')"
fi

# 3c. gh-issue-file exit 4 (filed, post-processing failed) -> MUST save state and exit 4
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

# 3d. gh-issue-file exit 3 (not filed) -> MUST NOT save state and exits 3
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

# 3e. dotrc_config file threshold override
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

# 3g. check cleans up temporary body file when set -e aborts mid-function
st_abort="$tmp/st_abort"
td_abort="$tmp/td_abort"
mkdir -p "$st_abort" "$td_abort"
printf '{"ts":"2026-12-08T11:30:00Z","host":"h1","source":"claude","bucket":"claude-7d","used_pct":88,"resets_at":"2026-12-13T12:00:00Z"}\n' \
  >"$st_abort/quota-history.jsonl"
cat >"$stub_dir/gh-issue-file-abort-state" <<EOF
#!/usr/bin/env bash
set -euo pipefail
rm -rf "$st_abort"
: >"$st_abort"
exit 0
EOF
chmod +x "$stub_dir/gh-issue-file-abort-state"
rc_abort=0
TMPDIR="$td_abort" AGENT_QUOTA_STATE_DIR="$st_abort" AGENT_QUOTA_NOW="$NOW" \
  GH_ISSUE_FILE_BIN="$stub_dir/gh-issue-file-abort-state" \
  "$sut" check >/dev/null 2>"$tmp/err_abort" || rc_abort=$?
leftover_tmp="$(find "$td_abort" -mindepth 1)"
if [ "$rc_abort" -ne 0 ] && [ -z "$leftover_tmp" ]; then
  pass "check removes temporary body file even on set -e abort"
else
  nope "check leaked temp body file on set -e abort (rc=$rc_abort leftover='$leftover_tmp')"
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

if grep -qxF 'OnCalendar=*:00:00' "$repo/dot/systemd-user/agent-quota-collect.timer"; then
  pass "agent-quota-collect.timer schedules hourly (OnCalendar=*:00:00)"
else
  nope "agent-quota-collect.timer missing OnCalendar=*:00:00"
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
