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

# check_env <settings.json>: prints problems, returns 1 if any.
check_env() {
  local f="$1"
  if ! jq -e '(.env | type == "object") and (.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR == "1")' "$f" >/dev/null 2>&1; then
    echo "$f: env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR must be the string \"1\""
    return 1
  fi
  return 0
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
  local label="$1" expr="$2"
  if ! jq "$expr" "$settings" >"$tmp/settings.json"; then
    echo "FAIL: jq transform failed for $label"
    fail=1
    return
  fi
  if check_env "$tmp/settings.json" >/dev/null; then
    echo "FAIL: $label was accepted"
    fail=1
  else
    echo "ok: rejects $label"
  fi
}

expect_reject "missing env block" 'del(.env)'
expect_reject "missing CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR" 'del(.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR)'
expect_reject "disabled value \"0\"" '.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = "0"'
expect_reject "empty string value" '.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = ""'
expect_reject "numeric 1 instead of string \"1\"" '.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = 1'
expect_reject "boolean true instead of string \"1\"" '.env.CLAUDE_BASH_MAINTAIN_PROJECT_WORKING_DIR = true'

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
