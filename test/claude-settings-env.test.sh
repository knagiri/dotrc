#!/usr/bin/env bash
# Static check on required env entries in dot/claude/settings.json:
#   - env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR must be the string "1", so
#     Claude Code resets Bash tool cwd back to the project working directory
#     after each command instead of carrying over `cd` into later calls.
#
# Runs against the real settings.json, then against mutated copies to verify
# the check discriminates. No test framework; run with bash. SETTINGS_JSON
# overrides the target file.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
settings="${SETTINGS_JSON:-$here/../dot/claude/settings.json}"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

# check_env <settings.json>: prints problems, returns 0 if valid, non-zero otherwise.
check_env() {
  local f="$1" err="" rc=0
  err="$(jq -e '(type == "object") and (.env | type == "object") and (.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR == "1")' "$f" 2>&1 >/dev/null)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    return 0
  elif [ "$rc" -eq 1 ]; then
    echo "$f: env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR must be the string \"1\""
    return 1
  elif [ -n "$err" ]; then
    echo "$f: jq failed (exit $rc): $err"
    return "$rc"
  else
    echo "$f: invalid or empty JSON (jq exit $rc)"
    return "$rc"
  fi
}

# --- Real tree -----------------------------------------------------------------

if out="$(check_env "$settings")"; then
  echo "ok: dot/claude/settings.json sets env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR to \"1\""
else
  echo "FAIL: $out"
  fail=1
fi

# --- Discrimination: mutated copies must fail ----------------------------------

expect_reject() { # <label> <jq transform>
  local label="$1" expr="$2" out="" rc=0
  if ! jq "$expr" "$settings" >"$tmp/settings.json"; then
    echo "FAIL: jq transform failed for $label"
    fail=1
    return
  fi
  out="$(check_env "$tmp/settings.json")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "FAIL: $label was accepted"
    fail=1
  elif [ "$rc" -ne 1 ] || [[ "$out" != *'env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR must be the string "1"'* ]]; then
    echo "FAIL: $label failed with unexpected rc=$rc out=$out"
    fail=1
  else
    echo "ok: rejects $label"
  fi
}

expect_jq_error() { # <label> <file> <expected diagnostic substring>
  local label="$1" target="$2" expected="$3" out="" rc=0
  out="$(check_env "$target")" || rc=$?
  if [ "$rc" -eq 0 ]; then
    echo "FAIL: $label was accepted"
    fail=1
  elif [ "$rc" -eq 1 ] || [[ "$out" == *'must be the string "1"'* ]]; then
    echo "FAIL: $label was misreported as env value error (rc=$rc out=$out)"
    fail=1
  elif [ -n "$expected" ] && [[ "$out" != *"$expected"* ]]; then
    echo "FAIL: $label did not include expected diagnostic '$expected' (out=$out)"
    fail=1
  else
    echo "ok: rejects $label (exit $rc)"
  fi
}

expect_reject "missing env block" 'del(.env)'
expect_reject "missing CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR" 'del(.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR)'
expect_reject "disabled value \"0\"" '.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = "0"'
expect_reject "empty string value" '.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = ""'
expect_reject "numeric 1 instead of string \"1\"" '.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = 1'
expect_reject "boolean true instead of string \"1\"" '.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = true'

printf '{broken\n' >"$tmp/broken.json"
expect_jq_error "broken JSON" "$tmp/broken.json" "parse error"

: >"$tmp/empty.json"
expect_jq_error "empty JSON file" "$tmp/empty.json" "empty JSON"

expect_jq_error "missing file" "$tmp/does-not-exist.json" "Could not open file"

PATH=/nonexistent expect_jq_error "missing jq binary" "$settings" "jq"

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
