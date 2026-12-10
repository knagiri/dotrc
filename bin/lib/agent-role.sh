# shellcheck shell=bash
#
# agent-role.sh -- resolve which agent (`claude` or `agy`) handles a pipeline
# role, using machine-local config (bin/lib/dotrc-config.sh) and caller env.
#
# Config keys in ${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/config (overridable by
# same-named environment variables via dotrc_config):
#
#   AGENT_DEFAULT               fallback agent when caller is unknown (default: claude)
#   AGENT_ROLE_DELEGATE         default: inherit
#   AGENT_ROLE_REVIEW           default: opposite
#   AGENT_ROLE_SECOND_OPINION   default: opposite
#   AGENT_ROLE_CRAWL            default: agy
#   AGENT_ROLE_SPINOFF          default: inherit
#   AGENT_MODEL_CLAUDE_ULTRA    default: fable
#   AGENT_MODEL_CLAUDE_HEAVY    default: opus
#   AGENT_MODEL_CLAUDE_STANDARD default: sonnet
#   AGENT_MODEL_CLAUDE_LIGHT    default: haiku
#   AGENT_MODEL_AGY_ULTRA       default: gemini-4-carbon-high
#   AGENT_MODEL_AGY_HEAVY       default: gemini-4-neon-high
#   AGENT_MODEL_AGY_STANDARD    default: gemini-4-neon-medium
#   AGENT_MODEL_AGY_LIGHT       default: gemini-4-hydrogen-medium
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
#   3. AGENT_DEFAULT (default: claude).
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

agent_role_default() {
  case "${1-}" in
    DELEGATE)       printf '%s\n' inherit ;;
    REVIEW)         printf '%s\n' opposite ;;
    SECOND_OPINION) printf '%s\n' opposite ;;
    CRAWL)          printf '%s\n' agy ;;
    SPINOFF)        printf '%s\n' inherit ;;
    *)
      echo "agent_resolve_role: unknown role: ${1-}" >&2
      return 2
      ;;
  esac
}

agent_default_agent() {
  local def
  def="$(dotrc_config AGENT_DEFAULT claude)" || return 2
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
  local agent="${1-}" spec="${2-}" key def
  if ! agent_is_valid "$agent"; then
    echo "agent_resolve_model: invalid agent (want claude or agy): $agent" >&2
    return 2
  fi
  if [ -z "$spec" ]; then
    echo "agent_resolve_model: model tier or name must be non-empty" >&2
    return 2
  fi
  case "${agent}:${spec}" in
    claude:ultra)    key="AGENT_MODEL_CLAUDE_ULTRA";    def="fable" ;;
    claude:heavy)    key="AGENT_MODEL_CLAUDE_HEAVY";    def="opus" ;;
    claude:standard) key="AGENT_MODEL_CLAUDE_STANDARD"; def="sonnet" ;;
    claude:light)    key="AGENT_MODEL_CLAUDE_LIGHT";    def="haiku" ;;
    agy:ultra)       key="AGENT_MODEL_AGY_ULTRA";       def="gemini-4-carbon-high" ;;
    agy:heavy)       key="AGENT_MODEL_AGY_HEAVY";       def="gemini-4-neon-high" ;;
    agy:standard)    key="AGENT_MODEL_AGY_STANDARD";    def="gemini-4-neon-medium" ;;
    agy:light)       key="AGENT_MODEL_AGY_LIGHT";       def="gemini-4-hydrogen-medium" ;;
    *)
      printf '%s\n' "$spec"
      return 0
      ;;
  esac
  dotrc_config "$key" "$def"
}
