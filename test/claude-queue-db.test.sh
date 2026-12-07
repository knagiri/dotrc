#!/usr/bin/env bash
# Functional tests for bin/lib/claude-queue-db.sh path resolution compatibility.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert

# shellcheck source=bin/lib/claude-queue-db.sh
. "$here/../bin/lib/claude-queue-db.sh"

fail=0
check() { # check <description> <want> <got>
  if [ "$2" = "$3" ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1 (want=$2 got=$3)"
    fail=1
  fi
}

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

# 1. AGENT_QUEUE_DB wins over CLAUDE_QUEUE_DB.
got="$(AGENT_QUEUE_DB="$tmp/agent.db" CLAUDE_QUEUE_DB="$tmp/claude.db" cq_db_path)"
check "AGENT_QUEUE_DB wins over CLAUDE_QUEUE_DB" "$tmp/agent.db" "$got"

# 2. CLAUDE_QUEUE_DB fallback when AGENT_QUEUE_DB is unset or empty.
got="$(unset AGENT_QUEUE_DB; CLAUDE_QUEUE_DB="$tmp/claude.db" cq_db_path)"
check "CLAUDE_QUEUE_DB used when AGENT_QUEUE_DB unset" "$tmp/claude.db" "$got"

got="$(AGENT_QUEUE_DB="" CLAUDE_QUEUE_DB="$tmp/claude.db" cq_db_path)"
check "CLAUDE_QUEUE_DB used when AGENT_QUEUE_DB is empty" "$tmp/claude.db" "$got"

# 3. Fresh install (neither file exists) uses XDG_STATE_HOME/agent-queue/session-queue.db.
h1="$tmp/h1"; mkdir -p "$h1"
got="$(unset AGENT_QUEUE_DB CLAUDE_QUEUE_DB XDG_STATE_HOME; HOME="$h1" cq_db_path)"
check "fresh install uses default XDG state path" "$h1/.local/state/agent-queue/session-queue.db" "$got"

got="$(unset AGENT_QUEUE_DB CLAUDE_QUEUE_DB; XDG_STATE_HOME="$tmp/xdg" HOME="$h1" cq_db_path)"
check "fresh install honours XDG_STATE_HOME" "$tmp/xdg/agent-queue/session-queue.db" "$got"

# 4. Seamless legacy takeover: new path absent, ~/.claude/session-queue.db present.
h2="$tmp/h2"; mkdir -p "$h2/.claude"
: >"$h2/.claude/session-queue.db"
got="$(unset AGENT_QUEUE_DB CLAUDE_QUEUE_DB XDG_STATE_HOME; HOME="$h2" cq_db_path)"
check "legacy DB taken over when new path absent" "$h2/.claude/session-queue.db" "$got"

# 5. New path wins when both exist.
mkdir -p "$h2/.local/state/agent-queue"
: >"$h2/.local/state/agent-queue/session-queue.db"
got="$(unset AGENT_QUEUE_DB CLAUDE_QUEUE_DB XDG_STATE_HOME; HOME="$h2" cq_db_path)"
check "new path wins when both new and legacy exist" "$h2/.local/state/agent-queue/session-queue.db" "$got"

exit "$fail"
