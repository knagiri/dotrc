# shellcheck shell=bash
#
# claude-queue-db.sh -- read claude-queue's queue DB from shell.
#
# sqlite3 is optional: without it, or without a queue DB, cq_sqlite_available is
# false and the lookups below (cq_kind_for, cq_transcripts_for) fail rather than
# answer.

# cq_db_path -- the queue DB, honouring the same override and fallback order the
# Go side reads (src/agent-queue/internal/db/path.go):
#   1. AGENT_QUEUE_DB (if non-empty)
#   2. CLAUDE_QUEUE_DB (if non-empty)
#   3. ${XDG_STATE_HOME:-$HOME/.local/state}/agent-queue/session-queue.db (if present)
#   4. $HOME/.claude/session-queue.db (if present; seamless legacy takeover)
#   5. ${XDG_STATE_HOME:-$HOME/.local/state}/agent-queue/session-queue.db (default)
cq_db_path() {
  if [ -n "${AGENT_QUEUE_DB:-}" ]; then
    printf '%s\n' "$AGENT_QUEUE_DB"
    return
  fi
  if [ -n "${CLAUDE_QUEUE_DB:-}" ]; then
    printf '%s\n' "$CLAUDE_QUEUE_DB"
    return
  fi
  local state_home new_path old_path
  state_home="${XDG_STATE_HOME:-$HOME/.local/state}"
  new_path="$state_home/agent-queue/session-queue.db"
  old_path="$HOME/.claude/session-queue.db"
  if [ -f "$new_path" ]; then
    printf '%s\n' "$new_path"
  elif [ -f "$old_path" ]; then
    printf '%s\n' "$old_path"
  else
    printf '%s\n' "$new_path"
  fi
}

# cq_sqlite_available -- true when the sqlite3 command exists and the queue DB
# file exists.
cq_sqlite_available() {
  command -v sqlite3 >/dev/null 2>&1 && [ -f "$(cq_db_path)" ]
}

# cq_kind_for <short-id> -- the kind the queue DB recorded for the session whose
# id starts with short-id, on stdout: interactive, background or print. A row
# that recorded none (written before the column existed) reads as interactive,
# the same as on the Go side. "none" when the queue DB holds no row for the id,
# "ambiguous" when rows of different kinds share the prefix.
#
# Exit 1, printing nothing, when the queue DB cannot be read or the query fails:
# a caller deciding whether it may touch a session must not read a failed
# lookup as "no such session".
cq_kind_for() {
  local short="$1" out
  [[ "$short" =~ ^[0-9a-f]{8}$ ]] || return 1
  cq_sqlite_available || return 1
  out="$(sqlite3 "$(cq_db_path)" \
    "SELECT DISTINCT COALESCE(NULLIF(kind, ''), 'interactive')
       FROM sessions WHERE substr(session_id, 1, 8) = '$short'" 2>/dev/null)" || return 1
  case "$(printf '%s' "$out" | grep -c .)" in
    0) echo none ;;
    1) printf '%s\n' "$out" ;;
    *) echo ambiguous ;;
  esac
}

# cq_transcripts_for <short-id> -- the transcript_path of each queue DB row whose
# id starts with short-id, one per line on stdout (rows that recorded none are
# omitted). Nothing is printed for an id the queue DB does not hold.
#
# Exit 1, printing nothing, when the queue DB cannot be read or the query fails.
cq_transcripts_for() {
  local short="$1"
  [[ "$short" =~ ^[0-9a-f]{8}$ ]] || return 1
  cq_sqlite_available || return 1
  sqlite3 "$(cq_db_path)" \
    "SELECT transcript_path FROM sessions
       WHERE substr(session_id, 1, 8) = '$short' AND COALESCE(transcript_path, '') <> ''" 2>/dev/null
}

# cq_agent_for <short-id> -- the agent recorded for sessions whose id starts
# with short-id: claude, agy, none, or ambiguous. Tolerates legacy schemas
# lacking the `agent` column (any matching row reads as claude).
#
# Exit 1, printing nothing, when the queue DB cannot be read or the query fails.
cq_agent_for() {
  local short="${1-}" db has_col out
  [[ "$short" =~ ^[0-9a-f]{8}$ ]] || return 1
  cq_sqlite_available || return 1
  db="$(cq_db_path)"
  has_col="$(sqlite3 "$db" "SELECT COUNT(*) FROM pragma_table_info('sessions') WHERE name = 'agent'" 2>/dev/null)" || return 1
  if [ "${has_col:-0}" -gt 0 ]; then
    out="$(sqlite3 "$db" \
      "SELECT DISTINCT COALESCE(NULLIF(agent, ''), 'claude')
         FROM sessions WHERE substr(session_id, 1, 8) = '$short'" 2>/dev/null)" || return 1
  else
    out="$(sqlite3 "$db" \
      "SELECT DISTINCT 'claude'
         FROM sessions WHERE substr(session_id, 1, 8) = '$short'" 2>/dev/null)" || return 1
  fi
  case "$(printf '%s' "$out" | grep -c .)" in
    0) echo none ;;
    1) printf '%s\n' "$out" ;;
    *) echo ambiguous ;;
  esac
}

# cq_session_ids_for <short-id> -- full session_id values matching short-id,
# one per line on stdout. Exit 1 when the queue DB cannot be read.
cq_session_ids_for() {
  local short="${1-}"
  [[ "$short" =~ ^[0-9a-f]{8}$ ]] || return 1
  cq_sqlite_available || return 1
  sqlite3 "$(cq_db_path)" \
    "SELECT session_id FROM sessions WHERE substr(session_id, 1, 8) = '$short'" 2>/dev/null
}

# cq_is_delegated_child <short-id> -- returns 0 when session_links records
# short-id as a delegated child, 1 when it does not (or the table does not
# exist), and 2 when the queue DB cannot be read or the query fails.
cq_is_delegated_child() {
  local short="${1-}" db has_tbl found
  [[ "$short" =~ ^[0-9a-f]{8}$ ]] || return 2
  cq_sqlite_available || return 2
  db="$(cq_db_path)"
  has_tbl="$(sqlite3 "$db" \
    "SELECT COUNT(*) FROM sqlite_master WHERE type = 'table' AND name = 'session_links'" 2>/dev/null)" || return 2
  [ "${has_tbl:-0}" -gt 0 ] || return 1
  found="$(sqlite3 "$db" \
    "SELECT COUNT(*) FROM session_links WHERE child_short = '$short'" 2>/dev/null)" || return 2
  [ "${found:-0}" -gt 0 ]
}
