# shellcheck shell=bash
#
# agent-env.sh -- shared helpers for multi-agent CLI wrappers:
#   - stripping caller agent session markers before invoking tmux / child agents
#   - canonical tmux session name sanitization (matching agent-queue)
#   - resolving the queue CLI (`agent-queue`, falling back to `claude-queue`)

# agent_populate_strip_env -- populates the caller-visible array AGENT_STRIP_ENV
# with an `env -u ...` prefix that removes session-specific markers from both
# Claude Code and Antigravity CLI, plus delegation handoff env vars.
#
# Deliberately preserves CLAUDE_CONFIG_DIR and ANTIGRAVITY_APP_DATA_DIR so a
# custom store/config directory still reaches the child agent.
agent_populate_strip_env() {
  local var
  # shellcheck disable=SC2034  # populated for callers
  AGENT_STRIP_ENV=(
    env
    -u CLAUDECODE
    -u CLAUDE_PID
    -u CLAUDE_JOB_DIR
    -u CLAUDE_CODE_SESSION_ID
    -u ANTIGRAVITY_CONVERSATION_ID
    -u ANTIGRAVITY_AGENT
    -u ANTIGRAVITY_TRAJECTORY_ID
    -u AGENT_DELEGATOR_SESSION_ID
    -u AGENT_DELEGATE_REPO
    -u AGENT_DELEGATE_BRANCH
  )
  while IFS= read -r var; do
    [ -n "$var" ] || continue
    [ "$var" != "CLAUDE_CODE_SESSION_ID" ] || continue
    AGENT_STRIP_ENV+=(-u "$var")
  done < <(compgen -e | grep '^CLAUDE_CODE_' || true)
  while IFS= read -r var; do
    [ -n "$var" ] || continue
    case "$var" in
      ANTIGRAVITY_APP_DATA_DIR|ANTIGRAVITY_CONVERSATION_ID|ANTIGRAVITY_AGENT|ANTIGRAVITY_TRAJECTORY_ID)
        continue ;;
    esac
    AGENT_STRIP_ENV+=(-u "$var")
  done < <(compgen -e | grep '^ANTIGRAVITY_' || true)
}

# agent_sanitize_tmux_session <raw-name> -- replaces `.` and `:` with `_` so
# tmux target parsing matches src/agent-queue/internal/multiplexer/tmux.go.
agent_sanitize_tmux_session() {
  local s="${1-}"
  s="${s//./_}"
  s="${s//:/_}"
  printf '%s\n' "$s"
}

# agent_queue_cmd -- prints the queue CLI command name available on PATH,
# preferring `agent-queue` and falling back to legacy `claude-queue`.
agent_queue_cmd() {
  if command -v agent-queue >/dev/null 2>&1; then
    printf '%s\n' agent-queue
  elif command -v claude-queue >/dev/null 2>&1; then
    printf '%s\n' claude-queue
  else
    return 1
  fi
}
