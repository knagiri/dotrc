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

# 6. Multi-agent DB helpers (current schema & legacy schema without agent/session_links).
if command -v sqlite3 >/dev/null 2>&1; then
  ndb="$tmp/new.db"
  sqlite3 "$ndb" "
    CREATE TABLE sessions (session_id TEXT PRIMARY KEY, agent TEXT NOT NULL DEFAULT 'claude', kind TEXT, transcript_path TEXT);
    CREATE TABLE session_links (child_short TEXT PRIMARY KEY, parent_session_id TEXT NOT NULL);
    INSERT INTO sessions VALUES ('aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001', 'agy', 'interactive', NULL);
    INSERT INTO sessions VALUES ('bbbb2222-cccc-4ddd-8eee-ffffffff0002', 'claude', 'background', NULL);
    INSERT INTO sessions VALUES ('cccc3333-dddd-4eee-8fff-aaaaaaaa0003', 'agy', 'interactive', NULL);
    INSERT INTO sessions VALUES ('cccc3333-eeee-4fff-8000-bbbbbbbb0004', 'claude', 'background', NULL);
    INSERT INTO session_links VALUES ('aaaa1111', 'parent-1');
  "
  check "cq_agent_for returns agy" "agy" "$(AGENT_QUEUE_DB="$ndb" cq_agent_for aaaa1111)"
  check "cq_agent_for returns claude" "claude" "$(AGENT_QUEUE_DB="$ndb" cq_agent_for bbbb2222)"
  check "cq_agent_for returns ambiguous across agents" "ambiguous" "$(AGENT_QUEUE_DB="$ndb" cq_agent_for cccc3333)"
  check "cq_agent_for returns none for absent id" "none" "$(AGENT_QUEUE_DB="$ndb" cq_agent_for 99999999)"
  check "cq_session_ids_for returns full id" "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001" "$(AGENT_QUEUE_DB="$ndb" cq_session_ids_for aaaa1111)"
  AGENT_QUEUE_DB="$ndb" cq_is_delegated_child aaaa1111; check "cq_is_delegated_child true for linked child" "0" "$?"
  AGENT_QUEUE_DB="$ndb" cq_is_delegated_child bbbb2222; check "cq_is_delegated_child false for unlinked" "1" "$?"

  ldb="$tmp/legacy.db"
  sqlite3 "$ldb" "
    CREATE TABLE sessions (session_id TEXT PRIMARY KEY, kind TEXT);
    INSERT INTO sessions VALUES ('dddd4444-1111-2222-3333-444444444444', 'background');
  "
  check "cq_agent_for treats legacy schema row as claude" "claude" "$(AGENT_QUEUE_DB="$ldb" cq_agent_for dddd4444)"
  AGENT_QUEUE_DB="$ldb" cq_is_delegated_child dddd4444; check "cq_is_delegated_child false without session_links table" "1" "$?"
fi

exit "$fail"
