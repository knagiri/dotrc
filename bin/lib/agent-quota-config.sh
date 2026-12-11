# shellcheck shell=bash
#
# agent-quota-config.sh -- builtin default thresholds for agent-quota, shared
# between threshold resolution and config template generation.
#
# Config keys in ${XDG_CONFIG_HOME:-$HOME/.config}/dotrc/config (overridable by
# same-named environment variables via dotrc_config; builtin defaults are
# defined in _AGENT_QUOTA_DEFAULTS below or printed by `dotrc-config-template`):
#
#   AGENT_QUOTA_WEEKLY_HIGH_PCT          alert when weekly used_pct >= N
#   AGENT_QUOTA_WEEKLY_PACE_MARGIN       alert when used_pct - elapsed_pct >= N pt
#   AGENT_QUOTA_WEEKLY_PACE_MIN_ELAPSED  minimum elapsed_pct before pace alert fires
#   AGENT_QUOTA_WEEKLY_PACE_MIN_USED     minimum used_pct before pace alert fires
#   AGENT_QUOTA_STALE_HOURS              ignore snapshots older than N hours
#
# Functions:
#   agent_quota_default <KEY>     prints the builtin default for <KEY>, or returns 2.
#   agent_quota_config_template   prints commented-out `# KEY=default` lines for all keys.

# Single source of truth: "<KEY>:<default>:<short description>"
_AGENT_QUOTA_DEFAULTS=(
  'AGENT_QUOTA_WEEKLY_HIGH_PCT:80:Alert when weekly used_pct >= N'
  'AGENT_QUOTA_WEEKLY_PACE_MARGIN:20:Alert when used_pct - elapsed_pct >= N pt'
  'AGENT_QUOTA_WEEKLY_PACE_MIN_ELAPSED:15:Minimum elapsed_pct before pace alert fires'
  'AGENT_QUOTA_WEEKLY_PACE_MIN_USED:30:Minimum used_pct before pace alert fires'
  'AGENT_QUOTA_STALE_HOURS:24:Ignore quota snapshots older than N hours'
)

agent_quota_default() {
  local key="${1-}" entry rest
  for entry in "${_AGENT_QUOTA_DEFAULTS[@]}"; do
    if [ "${entry%%:*}" = "$key" ]; then
      rest="${entry#*:}"
      printf '%s\n' "${rest%%:*}"
      return 0
    fi
  done
  echo "agent_quota_default: unknown key: ${key}" >&2
  return 2
}

agent_quota_config_template() {
  local entry k d desc
  for entry in "${_AGENT_QUOTA_DEFAULTS[@]}"; do
    IFS=':' read -r k d desc <<<"$entry"
    printf '# %s\n' "$desc"
    printf '# %s=%s\n' "$k" "$d"
  done
}
