# shellcheck shell=bash
#
# agent-role.sh -- resolve which agent (`claude` or `agy`) handles a pipeline
# role, using machine-local config (bin/lib/dotrc-config.sh) and caller env.
#
# Config keys in ${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/config (overridable by
# same-named environment variables via dotrc_config; builtin defaults are
# defined in _AGENT_DEFAULT_BUILTIN / _AGENT_ROLE_DEFAULTS /
# _AGENT_MODEL_DEFAULTS below or printed by `dotrc-config-template`):
#
#   AGENT_DEFAULT               fallback agent when caller is unknown
#   AGENT_ROLE_DELEGATE         routing rule for delegate role
#   AGENT_ROLE_REVIEW           routing rule for review role
#   AGENT_ROLE_SECOND_OPINION   routing rule for second-opinion role
#   AGENT_ROLE_CRAWL            routing rule for issue crawl role
#   AGENT_ROLE_SPINOFF          routing rule for spin-off role
#   AGENT_MODEL_CLAUDE_ULTRA    Claude model for ultra tier
#   AGENT_MODEL_CLAUDE_HEAVY    Claude model for heavy tier
#   AGENT_MODEL_CLAUDE_STANDARD Claude model for standard tier
#   AGENT_MODEL_CLAUDE_LIGHT    Claude model for light tier
#   AGENT_MODEL_AGY_ULTRA       Antigravity model for ultra tier
#   AGENT_MODEL_AGY_HEAVY       Antigravity model for heavy tier
#   AGENT_MODEL_AGY_STANDARD    Antigravity model for standard tier
#   AGENT_MODEL_AGY_LIGHT       Antigravity model for light tier
#
# Model tier ranking (strongest to lightest): ultra > heavy > standard > light.
# Family capability rankings used for the builtin defaults:
#   - claude: fable > opus > sonnet > haiku
#   - agy (Gemini 4): carbon > neon > hydrogen (ordered further by thinking
#     level: xhigh > high > medium > low; verify IDs with `agy models`).
#
# Allowed values for AGENT_ROLE_<ROLE>: claude | agy | inherit | opposite.
# Allowed values for AGENT_DEFAULT and an explicit --agent override: claude | agy.
#
# Resolution order in `agent_resolve_role <ROLE> [<explicit>]`:
#   1. Non-empty <explicit> (must be claude or agy).
#   2. dotrc_config AGENT_ROLE_<ROLE> <builtin-default>:
#      - claude | agy: returned directly
#      - inherit: caller from env (ANTIGRAVITY_CONVERSATION_ID -> agy,
#                 CLAUDE_CODE_SESSION_ID -> claude), else AGENT_DEFAULT
#      - opposite: inverse of caller, else AGENT_DEFAULT
#   3. AGENT_DEFAULT (builtin default: _AGENT_DEFAULT_BUILTIN).
#
# Resolution in `agent_resolve_model <agent> <tier-or-name>`:
#   - <agent> must be claude or agy; <tier-or-name> must be non-empty.
#   - Tier names (`ultra` | `heavy` | `standard` | `light`) resolve via
#     `dotrc_config AGENT_MODEL_<AGENT>_<TIER> <builtin-default>`.
#   - Any other non-empty string is treated as a concrete model name / alias
#     and returned verbatim.
#
# Any unrecognized role name, agent value, empty model, or config read error
# prints a diagnostic to stderr and returns 2.
#
# `agent_role_config_template` prints commented-out `# KEY=default` lines for
# all keys above using the same builtin default definitions.

# shellcheck source=bin/lib/dotrc-config.sh
. "$(dirname "${BASH_SOURCE[0]}")/dotrc-config.sh"

agent_is_valid() {
  case "${1-}" in
    claude|agy) return 0 ;;
    *) return 1 ;;
  esac
}

# agent_detect_caller -- prints `agy` or `claude` when running inside that
# agent's session, or nothing when outside both. ANTIGRAVITY_CONVERSATION_ID is
# checked before CLAUDE_CODE_SESSION_ID so an agy session launched from a shell
# that leaked Claude env vars still identifies itself as agy.
agent_detect_caller() {
  if [ -n "${ANTIGRAVITY_CONVERSATION_ID-}" ]; then
    printf '%s\n' agy
  elif [ -n "${CLAUDE_CODE_SESSION_ID-}" ]; then
    printf '%s\n' claude
  fi
}

agent_opposite() {
  case "${1-}" in
    claude) printf '%s\n' agy ;;
    agy)    printf '%s\n' claude ;;
    *)
      echo "agent_opposite: unknown agent: ${1-}" >&2
      return 2
      ;;
  esac
}

# Single source of truth for builtin defaults shared by runtime resolution and
# agent_role_config_template.
_AGENT_DEFAULT_BUILTIN='claude'

_AGENT_ROLE_DEFAULTS=(
  'DELEGATE:inherit'
  'REVIEW:opposite'
  'SECOND_OPINION:opposite'
  'CRAWL:agy'
  'SPINOFF:inherit'
)

_AGENT_MODEL_DEFAULTS=(
  'claude:ultra:fable'
  'claude:heavy:opus'
  'claude:standard:sonnet'
  'claude:light:haiku'
  'agy:ultra:gemini-4-carbon-high'
  'agy:heavy:gemini-4-neon-high'
  'agy:standard:gemini-4-neon-medium'
  'agy:light:gemini-4-hydrogen-medium'
)

agent_role_default() {
  local role="${1-}" entry
  for entry in "${_AGENT_ROLE_DEFAULTS[@]}"; do
    if [ "${entry%%:*}" = "$role" ]; then
      printf '%s\n' "${entry#*:}"
      return 0
    fi
  done
  echo "agent_resolve_role: unknown role: ${role}" >&2
  return 2
}

agent_default_agent() {
  local def
  def="$(dotrc_config AGENT_DEFAULT "$_AGENT_DEFAULT_BUILTIN")" || return 2
  if ! agent_is_valid "$def"; then
    echo "agent_resolve_role: invalid AGENT_DEFAULT (want claude or agy): $def" >&2
    return 2
  fi
  printf '%s\n' "$def"
}

agent_resolve_role() {
  local role="${1-}" explicit="${2-}" def_rule rule caller
  if [ -n "$explicit" ]; then
    if ! agent_is_valid "$explicit"; then
      echo "agent_resolve_role: invalid agent (want claude or agy): $explicit" >&2
      return 2
    fi
    printf '%s\n' "$explicit"
    return 0
  fi

  def_rule="$(agent_role_default "$role")" || return 2
  rule="$(dotrc_config "AGENT_ROLE_${role}" "$def_rule")" || return 2

  case "$rule" in
    claude|agy)
      printf '%s\n' "$rule"
      ;;
    inherit)
      caller="$(agent_detect_caller)"
      if [ -n "$caller" ]; then
        printf '%s\n' "$caller"
      else
        agent_default_agent
      fi
      ;;
    opposite)
      caller="$(agent_detect_caller)"
      if [ -n "$caller" ]; then
        agent_opposite "$caller"
      else
        agent_default_agent
      fi
      ;;
    *)
      echo "agent_resolve_role: invalid AGENT_ROLE_${role} (want claude, agy, inherit or opposite): $rule" >&2
      return 2
      ;;
  esac
}

agent_resolve_model() {
  local agent="${1-}" spec="${2-}" entry e_agent e_tier e_def
  if ! agent_is_valid "$agent"; then
    echo "agent_resolve_model: invalid agent (want claude or agy): $agent" >&2
    return 2
  fi
  if [ -z "$spec" ]; then
    echo "agent_resolve_model: model tier or name must be non-empty" >&2
    return 2
  fi
  for entry in "${_AGENT_MODEL_DEFAULTS[@]}"; do
    IFS=':' read -r e_agent e_tier e_def <<<"$entry"
    if [ "$e_agent" = "$agent" ] && [ "$e_tier" = "$spec" ]; then
      dotrc_config "AGENT_MODEL_${agent^^}_${spec^^}" "$e_def"
      return
    fi
  done
  printf '%s\n' "$spec"
}

agent_role_config_template() {
  local entry role def agent tier
  printf '# Fallback agent when caller is unknown (claude | agy)\n'
  printf '# AGENT_DEFAULT=%s\n' "$_AGENT_DEFAULT_BUILTIN"
  printf '\n'
  printf '# Role routing (claude | agy | inherit | opposite)\n'
  for entry in "${_AGENT_ROLE_DEFAULTS[@]}"; do
    role="${entry%%:*}"
    def="${entry#*:}"
    printf '# AGENT_ROLE_%s=%s\n' "$role" "$def"
  done
  printf '\n'
  printf '# Model tier mapping (ultra > heavy > standard > light)\n'
  for entry in "${_AGENT_MODEL_DEFAULTS[@]}"; do
    IFS=':' read -r agent tier def <<<"$entry"
    printf '# AGENT_MODEL_%s_%s=%s\n' "${agent^^}" "${tier^^}" "$def"
  done
}
