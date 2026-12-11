#!/usr/bin/env bash
# Tests for bin/lib/agent-role.sh (agent_resolve_role, agent_resolve_model,
# agent_detect_caller, agent_opposite). No test framework; run with bash. HOME is the sandbox's.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
lib="$here/../bin/lib/agent-role.sh"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

cfg="$HOME/.config/dotrc/config"
mkdir -p "${cfg%/*}"

# call_role <env-assignments-as-args...> -- <role> [explicit]
call_role() {
  local -a env_args=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    env_args+=("$1"); shift
  done
  [ "${1-}" = "--" ] && shift
  out="$(env \
    -u ANTIGRAVITY_CONVERSATION_ID -u CLAUDE_CODE_SESSION_ID \
    -u AGENT_DEFAULT -u AGENT_ROLE_DELEGATE -u AGENT_ROLE_REVIEW \
    -u AGENT_ROLE_SECOND_OPINION -u AGENT_ROLE_CRAWL -u AGENT_ROLE_SPINOFF \
    "${env_args[@]}" \
    bash -c '. "$1"; shift; agent_resolve_role "$@"' _ "$lib" "$@" 2>"$tmp/err")"
  rc=$?
  err="$(cat "$tmp/err")"
}

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1 (rc=$rc out=$out err=$err)"; fail=1; }
expect() {
  if [ "$rc" -eq "$2" ] && [ "$out" = "$3" ]; then pass "$1"; else nope "$1"; fi
}

# --- defaults with no config file --------------------------------------------
rm -f "$cfg"

call_role -- DELEGATE
expect "DELEGATE with no caller falls back to AGENT_DEFAULT (claude)" 0 "claude"

call_role CLAUDE_CODE_SESSION_ID=c1 -- DELEGATE
expect "DELEGATE inherits claude caller" 0 "claude"

call_role ANTIGRAVITY_CONVERSATION_ID=g1 -- DELEGATE
expect "DELEGATE inherits agy caller" 0 "agy"

call_role CLAUDE_CODE_SESSION_ID=c1 ANTIGRAVITY_CONVERSATION_ID=g1 -- DELEGATE
expect "ANTIGRAVITY_CONVERSATION_ID wins when both caller vars are set" 0 "agy"

call_role CLAUDE_CODE_SESSION_ID=c1 -- REVIEW
expect "REVIEW defaults to opposite (claude -> agy)" 0 "agy"

call_role ANTIGRAVITY_CONVERSATION_ID=g1 -- REVIEW
expect "REVIEW defaults to opposite (agy -> claude)" 0 "claude"

call_role -- REVIEW
expect "REVIEW with no caller falls back to AGENT_DEFAULT (claude)" 0 "claude"

call_role CLAUDE_CODE_SESSION_ID=c1 -- SECOND_OPINION
expect "SECOND_OPINION defaults to opposite (claude -> agy)" 0 "agy"

call_role -- CRAWL
expect "CRAWL defaults to agy" 0 "agy"

call_role ANTIGRAVITY_CONVERSATION_ID=g1 -- SPINOFF
expect "SPINOFF inherits agy caller" 0 "agy"

# --- explicit override beats config and caller -------------------------------
printf '%s\n' 'AGENT_ROLE_DELEGATE=agy' 'AGENT_DEFAULT=agy' >"$cfg"

call_role ANTIGRAVITY_CONVERSATION_ID=g1 -- DELEGATE claude
expect "explicit agent overrides config and caller" 0 "claude"

call_role -- DELEGATE
expect "config file AGENT_ROLE_DELEGATE=agy is honoured" 0 "agy"

call_role AGENT_ROLE_DELEGATE=claude -- DELEGATE
expect "env var AGENT_ROLE_DELEGATE overrides config file" 0 "claude"

printf '%s\n' 'AGENT_DEFAULT=agy' >"$cfg"
call_role -- REVIEW
expect "AGENT_DEFAULT=agy is used when opposite has no caller" 0 "agy"

# --- validation errors -------------------------------------------------------
rm -f "$cfg"

call_role -- DELEGATE bogus
expect "invalid explicit agent fails with rc=2" 2 ""

call_role -- UNKNOWN_ROLE
expect "unknown role fails with rc=2" 2 ""

call_role AGENT_ROLE_REVIEW=bogus -- REVIEW
expect "invalid AGENT_ROLE_* value fails with rc=2" 2 ""

call_role AGENT_DEFAULT=bogus -- DELEGATE
expect "invalid AGENT_DEFAULT fails with rc=2" 2 ""

# --- agent_resolve_model -----------------------------------------------------
call_model() {
  local -a env_args=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    env_args+=("$1"); shift
  done
  [ "${1-}" = "--" ] && shift
  out="$(env \
    -u AGENT_MODEL_CLAUDE_ULTRA -u AGENT_MODEL_CLAUDE_HEAVY -u AGENT_MODEL_CLAUDE_STANDARD -u AGENT_MODEL_CLAUDE_LIGHT \
    -u AGENT_MODEL_AGY_ULTRA -u AGENT_MODEL_AGY_HEAVY -u AGENT_MODEL_AGY_STANDARD -u AGENT_MODEL_AGY_LIGHT \
    "${env_args[@]}" \
    bash -c '. "$1"; shift; agent_resolve_model "$@"' _ "$lib" "$@" 2>"$tmp/err")"
  rc=$?
  err="$(cat "$tmp/err")"
}

rm -f "$cfg"

call_model -- claude ultra
expect "claude ultra defaults to fable" 0 "fable"

call_model -- claude heavy
expect "claude heavy defaults to opus" 0 "opus"

call_model -- claude standard
expect "claude standard defaults to sonnet" 0 "sonnet"

call_model -- claude light
expect "claude light defaults to haiku" 0 "haiku"

call_model -- agy ultra
expect "agy ultra defaults to gemini-4-carbon-high" 0 "gemini-4-carbon-high"

call_model -- agy heavy
expect "agy heavy defaults to gemini-4-neon-high" 0 "gemini-4-neon-high"

call_model -- agy standard
expect "agy standard defaults to gemini-4-neon-medium" 0 "gemini-4-neon-medium"

call_model -- agy light
expect "agy light defaults to gemini-4-hydrogen-medium" 0 "gemini-4-hydrogen-medium"

call_model -- claude opus
expect "concrete claude model passes through verbatim" 0 "opus"

call_model -- agy gemini-4-neon-xhigh
expect "concrete agy model passes through verbatim" 0 "gemini-4-neon-xhigh"

printf '%s\n' \
  'AGENT_MODEL_CLAUDE_ULTRA=fable-next' \
  'AGENT_MODEL_CLAUDE_HEAVY=fable' \
  'AGENT_MODEL_AGY_ULTRA=gemini-4-carbon-xhigh' \
  'AGENT_MODEL_AGY_HEAVY=gemini-4-neon-xhigh' >"$cfg"
call_model -- claude ultra
expect "config overrides claude ultra tier" 0 "fable-next"

call_model AGENT_MODEL_CLAUDE_ULTRA=fable-env -- claude ultra
expect "env overrides config for claude ultra tier" 0 "fable-env"

call_model -- claude heavy
expect "config overrides claude heavy tier" 0 "fable"

call_model -- agy ultra
expect "config overrides agy ultra tier" 0 "gemini-4-carbon-xhigh"

call_model AGENT_MODEL_AGY_ULTRA=gemini-4-carbon-env -- agy ultra
expect "env overrides config for agy ultra tier" 0 "gemini-4-carbon-env"

call_model -- agy heavy
expect "config overrides agy heavy tier" 0 "gemini-4-neon-xhigh"

call_model AGENT_MODEL_AGY_HEAVY=gemini-4-hydrogen-high -- agy heavy
expect "env overrides config for agy heavy tier" 0 "gemini-4-hydrogen-high"

rm -f "$cfg"
call_model -- bogus heavy
expect "agent_resolve_model rejects invalid agent with rc=2" 2 ""

call_model -- claude ""
expect "agent_resolve_model rejects empty model with rc=2" 2 ""

# --- discrimination control --------------------------------------------------
# Strip the ANTIGRAVITY_CONVERSATION_ID branch so inherit cannot detect agy.
mut="$tmp/agent-role-mut.sh"
cp "$here/../bin/lib/dotrc-config.sh" "$tmp/dotrc-config.sh"
sed 's|if \[ -n "\${ANTIGRAVITY_CONVERSATION_ID-}" \]; then|if false; then|' "$lib" >"$mut"
if cmp -s "$lib" "$mut"; then
  echo "FAIL: mutant did not differ from lib"; fail=1
else
  mut_out="$(env -u CLAUDE_CODE_SESSION_ID -u AGENT_DEFAULT -u AGENT_ROLE_DELEGATE \
    ANTIGRAVITY_CONVERSATION_ID=g1 \
    bash -c '. "$1"; agent_resolve_role DELEGATE' _ "$mut" 2>/dev/null)"
  if [ "$mut_out" = "claude" ]; then
    pass "control: without ANTIGRAVITY_CONVERSATION_ID check, agy caller falls back to claude"
  else
    echo "FAIL: control expected claude, got $mut_out"; fail=1
  fi
fi

mut_model="$tmp/agent-role-mut-model.sh"
sed "s|'claude:heavy:opus'|'claude:heavy:sonnet'|" "$lib" >"$mut_model"
if cmp -s "$lib" "$mut_model"; then
  echo "FAIL: model mutant did not differ from lib"; fail=1
else
  mut_m="$(env -u AGENT_MODEL_CLAUDE_HEAVY bash -c '. "$1"; agent_resolve_model claude heavy' _ "$mut_model" 2>/dev/null)"
  if [ "$mut_m" = "sonnet" ]; then
    pass "control: mutating claude:heavy default changes agent_resolve_model output"
  else
    echo "FAIL: model control expected sonnet, got $mut_m"; fail=1
  fi
fi

exit "$fail"
