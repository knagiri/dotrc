package db

import (
	"database/sql"
	"errors"
	"fmt"
	"strings"
)

// execer is what MarkDone needs from its connection, satisfied by both *sql.DB
// and *sql.Tx so the hook can mark a session done inside the transaction that
// records its end.
type execer interface {
	Exec(string, ...any) (sql.Result, error)
	Query(string, ...any) (*sql.Rows, error)
}

// MarkDone declares the work of sessionID and of every session it delegated,
// transitively, done as of now, and reports how many sessions it changed.
//
// Descendants follow session_links: a child is linked by its 8-char short id,
// so it is matched on the prefix of its full id. The recursive CTE uses UNION,
// which discards rows it has already produced, so a cycle in the links ends
// the walk instead of looping. A session already done keeps its earlier
// done_at -- its first time is the one the GC ages -- but is still walked
// through, so a child left open under a done parent is caught. A session
// reopened (Reopen) and marked done again is aged from the new time, since
// the write only touches rows whose done_at is NULL.
//
// Only the work axis moves. A descendant whose process is still running is
// left running; stopping it is reconcile's job (see DoneButRunning).
func MarkDone(x execer, sessionID string, now int64) (int, error) {
	res, err := x.Exec(`
		WITH RECURSIVE tree(id) AS (
		  SELECT ?1
		  UNION
		  SELECT s.session_id
		  FROM tree t
		  JOIN session_links l ON l.parent_session_id = t.id
		  JOIN sessions s ON substr(s.session_id, 1, 8) = l.child_short
		)
		UPDATE sessions SET done_at = ?2
		WHERE done_at IS NULL AND session_id IN (SELECT id FROM tree)
	`, sessionID, now)
	if err != nil {
		return 0, fmt.Errorf("mark done: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return 0, fmt.Errorf("mark done: %w", err)
	}
	return int(n), nil
}

// GoneSession is an open session whose process has ended, with the agent and
// transcript path the ledger recorded for it ("" when none was).
type GoneSession struct {
	SessionID      string
	Agent          string
	TranscriptPath string
}

// GoneOpen returns the sessions the queue view shows as gone: process ended,
// work still open. Ordered by session id for a stable sweep.
func GoneOpen(conn *sql.DB) ([]GoneSession, error) {
	rows, err := conn.Query(
		"SELECT session_id, agent, COALESCE(transcript_path, '') FROM queue WHERE effective_state = ? ORDER BY session_id",
		StateGone,
	)
	if err != nil {
		return nil, fmt.Errorf("gone sessions: %w", err)
	}
	defer rows.Close()
	var out []GoneSession
	for rows.Next() {
		var g GoneSession
		if err := rows.Scan(&g.SessionID, &g.Agent, &g.TranscriptPath); err != nil {
			return nil, fmt.Errorf("gone sessions: %w", err)
		}
		g.Agent = NormalizeAgent(g.Agent)
		out = append(out, g)
	}
	return out, rows.Err()
}

// MarkGoneDone marks sessionID done as of now, if it is still gone and open,
// and reports whether it did. Unlike MarkDone it does not cascade: the
// session's delegates keep their own state. The gone check is part of the
// write, so a session resumed after its caller looked (any hook event
// other than SessionEnd clears terminated_at) is left open.
func MarkGoneDone(conn *sql.DB, sessionID string, now int64) (bool, error) {
	res, err := conn.Exec(
		"UPDATE sessions SET done_at = ? WHERE session_id = ? AND done_at IS NULL AND terminated_at IS NOT NULL",
		now, sessionID,
	)
	if err != nil {
		return false, fmt.Errorf("mark gone done: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("mark gone done: %w", err)
	}
	return n > 0, nil
}

// ForcedGone returns the open sessions whose process the ledger has as gone
// because of a ForcedEnd: done_at is NULL, terminated_at is set and the latest
// event is a ForcedEnd. Whichever wrote the ForcedEnd (reconcile's close or the
// hook's sibling end) counts. A session that ended through its own SessionEnd
// is not returned. Ordered by session_id.
//
// Done rows are left out because the schema cannot tell which writer a
// ForcedEnd came from: the hook's sibling end marks a /clear'd session done
// in the same write, and reviving such a row would make it done but running,
// which DoneButRunning then has reconcile `claude stop` -- stopping a process
// that is still there. A done row has nothing to gain from a revive anyway: it
// is not listed in the queue.
func ForcedGone(conn *sql.DB) ([]GoneSession, error) {
	rows, err := conn.Query(`
		SELECT s.session_id, COALESCE(NULLIF(s.agent, ''), 'claude'), COALESCE(s.transcript_path, '')
		FROM sessions s
		WHERE s.terminated_at IS NOT NULL AND s.done_at IS NULL
		  AND (SELECT event_type FROM events e WHERE e.session_id = s.session_id ORDER BY e.id DESC LIMIT 1) = 'ForcedEnd'
		ORDER BY s.session_id
	`)
	if err != nil {
		return nil, fmt.Errorf("forced gone: %w", err)
	}
	defer rows.Close()
	var out []GoneSession
	for rows.Next() {
		var g GoneSession
		if err := rows.Scan(&g.SessionID, &g.Agent, &g.TranscriptPath); err != nil {
			return nil, fmt.Errorf("forced gone: %w", err)
		}
		g.Agent = NormalizeAgent(g.Agent)
		out = append(out, g)
	}
	return out, rows.Err()
}

// Revive takes back a ForcedEnd, whichever wrote it: it deletes the ForcedEnd events after
// sessionID's last other event and clears terminated_at, in one transaction,
// and reports whether it did. The session's latest event is then the one
// before the ForcedEnd, so its state, prior state and activity time are what
// they were before it was ended; no event is added, since one would move the
// activity time to now. done_at is only read, never written.
//
// The conditions are part of the write: only a session still gone and still
// open (see ForcedGone for why done rows are left out) whose latest event is
// still a ForcedEnd, and which has an event other than ForcedEnd to fall back
// to, is revived. A session that ended through
// SessionEnd, or whose own hook event came in after the caller looked, is
// left as it is, and a session with no other event is not left without
// events (the queue view lists a session through its latest event).
func Revive(conn *sql.DB, sessionID string) (bool, error) {
	tx, err := conn.Begin()
	if err != nil {
		return false, fmt.Errorf("revive: %w", err)
	}
	defer tx.Rollback()
	// The write comes first, so the transaction holds the write lock before
	// it reads anything the delete depends on.
	res, err := tx.Exec(`
		UPDATE sessions SET terminated_at = NULL
		WHERE session_id = ?1 AND terminated_at IS NOT NULL AND done_at IS NULL
		  AND (SELECT event_type FROM events WHERE session_id = ?1 ORDER BY id DESC LIMIT 1) = 'ForcedEnd'
		  AND EXISTS (SELECT 1 FROM events WHERE session_id = ?1 AND event_type != 'ForcedEnd')
	`, sessionID)
	if err != nil {
		return false, fmt.Errorf("revive: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("revive: %w", err)
	}
	if n == 0 {
		return false, nil
	}
	if _, err := tx.Exec(`
		DELETE FROM events
		WHERE session_id = ?1 AND event_type = 'ForcedEnd'
		  AND id > (SELECT MAX(id) FROM events WHERE session_id = ?1 AND event_type != 'ForcedEnd')
	`, sessionID); err != nil {
		return false, fmt.Errorf("revive: delete ForcedEnd: %w", err)
	}
	if err := tx.Commit(); err != nil {
		return false, fmt.Errorf("revive: %w", err)
	}
	return true, nil
}

// Reopen takes back a done: it clears sessionID's done_at, and reports false
// when the session is not done (open already, or not in the ledger). It is
// the only thing that clears done_at -- no hook event does, a resume included.
//
// Unlike MarkDone it does not cascade. The delegates a done marked with it
// stay done: the session reopened is the one a human picked, and which of its
// delegates also deserve it back is theirs to say, one at a time.
func Reopen(x execer, sessionID string) (bool, error) {
	res, err := x.Exec(
		"UPDATE sessions SET done_at = NULL WHERE session_id = ? AND done_at IS NOT NULL",
		sessionID,
	)
	if err != nil {
		return false, fmt.Errorf("reopen: %w", err)
	}
	n, err := res.RowsAffected()
	if err != nil {
		return false, fmt.Errorf("reopen: %w", err)
	}
	return n > 0, nil
}

// DoneRetentionSec is how long a done session is kept before the GC deletes
// it: the window in which it can still be reopened, and so how far back the
// picker's done list reaches.
const DoneRetentionSec = 7 * 24 * 3600

// ListDoneRows returns the sessions done within the last maxAgeSec, most
// recently done first -- the picker's done list, which a reopen picks from.
//
// They are not in the queue view, which is open sessions only, so the row is
// built here with what the list shows: EffectiveState is the pseudo state
// "done", and CreatedAt (the age column) and ActivityAt are done_at, so the
// age reads how long ago the session was marked done. No pane is carried: a
// done row is reopened, never switched to.
func ListDoneRows(conn *sql.DB, maxAgeSec int64) ([]Row, error) {
	rows, err := conn.Query(`
		SELECT session_id, COALESCE(NULLIF(agent, ''), 'claude'), cwd, transcript_path, kind, memo, done_at
		FROM sessions
		WHERE done_at IS NOT NULL AND done_at >= unixepoch() - ?
		ORDER BY done_at DESC, session_id
	`, maxAgeSec)
	if err != nil {
		return nil, fmt.Errorf("list done: %w", err)
	}
	defer rows.Close()
	var out []Row
	for rows.Next() {
		r := Row{EffectiveState: StateDone, RawState: StateDone}
		if err := rows.Scan(&r.SessionID, &r.Agent, &r.Cwd, &r.TranscriptPath, &r.Kind, &r.Memo, &r.CreatedAt); err != nil {
			return nil, err
		}
		r.Agent = NormalizeAgent(r.Agent)
		r.ActivityAt = r.CreatedAt
		out = append(out, r)
	}
	return out, rows.Err()
}

// minPrefix is the shortest id prefix ResolveSessionID accepts: the 8 chars
// `claude --bg` prints and every message about a session uses.
const minPrefix = 8

// noSessionError is ResolveSessionID's answer for a prefix no session has.
type noSessionError struct{ prefix string }

func (e noSessionError) Error() string {
	return fmt.Sprintf("no session in the queue DB starts with %q", e.prefix)
}

// IsNoSession reports whether err is ResolveSessionID finding no session (as
// against an ambiguous prefix or a DB error).
func IsNoSession(err error) bool {
	var e noSessionError
	return errors.As(err, &e)
}

// ResolveSessionID returns the one full session id that starts with prefix.
// It refuses a prefix shorter than 8 chars, and one that matches no session
// or more than one -- marking the wrong session done hides it from the list.
func ResolveSessionID(conn *sql.DB, prefix string) (string, error) {
	if len(prefix) < minPrefix {
		return "", fmt.Errorf("session id %q is shorter than %d chars", prefix, minPrefix)
	}
	rows, err := conn.Query(
		"SELECT session_id FROM sessions WHERE substr(session_id, 1, ?) = ? ORDER BY session_id LIMIT 2",
		len(prefix), prefix,
	)
	if err != nil {
		return "", fmt.Errorf("resolve session id: %w", err)
	}
	defer rows.Close()
	var ids []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return "", err
		}
		ids = append(ids, id)
	}
	if err := rows.Err(); err != nil {
		return "", err
	}
	switch len(ids) {
	case 0:
		return "", noSessionError{prefix}
	case 1:
		return ids[0], nil
	}
	return "", fmt.Errorf("session id %q is ambiguous (%s, ...): give more of it", prefix, strings.Join(ids, ", "))
}

// DoneButRunning returns the background sessions whose work is done but whose
// process the ledger still has running -- what a cascade leaves behind when it
// marks a running delegate done. A session reopened before reconcile gets to
// it is open again, so it drops out of this list and keeps running.
// Interactive sessions are not returned: their process is a REPL a human may
// be looking at, and ending it is theirs to do.
func DoneButRunning(conn *sql.DB) ([]string, error) {
	ids, err := sessionIDs(conn, `
		SELECT session_id FROM sessions
		WHERE done_at IS NOT NULL AND terminated_at IS NULL AND kind = ?
		ORDER BY started_at, session_id
	`, KindBackground)
	if err != nil {
		return nil, fmt.Errorf("done but running: %w", err)
	}
	return ids, nil
}

// DoneButRunningForAgent is DoneButRunning filtered to sessions owned by agent.
func DoneButRunningForAgent(conn *sql.DB, agent string) ([]string, error) {
	ids, err := sessionIDs(conn, `
		SELECT session_id FROM sessions
		WHERE done_at IS NOT NULL AND terminated_at IS NULL AND kind = ?
		  AND COALESCE(NULLIF(agent, ''), 'claude') = ?
		ORDER BY started_at, session_id
	`, KindBackground, NormalizeAgent(agent))
	if err != nil {
		return nil, fmt.Errorf("done but running (%s): %w", agent, err)
	}
	return ids, nil
}

// GC deletes the sessions (and their events and PR watches) whose work has been done for
// longer than maxAgeSec, and the delegation links older than that with no open
// session at either end. Until then a done session can be reopened (Reopen);
// after, it is gone for good.
//
// A gone session is never collected, however long ago its process ended: its
// work is still open, and deleting it is exactly the silent loss of WIP the
// work axis exists to prevent. A link is aged by its own created_at rather than
// by its child's row, because the child may never have written one.
func GC(conn *sql.DB, maxAgeSec int64) error {
	tx, err := conn.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()

	if _, err := tx.Exec(`
		DELETE FROM events
		WHERE session_id IN (
			SELECT session_id FROM sessions
			WHERE done_at IS NOT NULL AND done_at < unixepoch() - ?
		)
	`, maxAgeSec); err != nil {
		return fmt.Errorf("gc events: %w", err)
	}
	if _, err := tx.Exec(`
		DELETE FROM pr_watches
		WHERE session_id IN (
			SELECT session_id FROM sessions
			WHERE done_at IS NOT NULL AND done_at < unixepoch() - ?
		)
	`, maxAgeSec); err != nil {
		return fmt.Errorf("gc pr_watches: %w", err)
	}
	if _, err := tx.Exec(`
		DELETE FROM sessions
		WHERE done_at IS NOT NULL AND done_at < unixepoch() - ?
	`, maxAgeSec); err != nil {
		return fmt.Errorf("gc sessions: %w", err)
	}
	if _, err := tx.Exec(`
		DELETE FROM session_links
		WHERE created_at < unixepoch() - ?
		  AND parent_session_id NOT IN (SELECT session_id FROM sessions WHERE done_at IS NULL)
		  AND child_short NOT IN (SELECT substr(session_id, 1, 8) FROM sessions WHERE done_at IS NULL)
	`, maxAgeSec); err != nil {
		return fmt.Errorf("gc session_links: %w", err)
	}
	// Read messages age out; an unread one only when its recipient is no
	// longer open, so an open session never loses what it has not read.
	if _, err := tx.Exec(`
		DELETE FROM inbox_messages
		WHERE (read_at IS NOT NULL AND read_at < unixepoch() - ?1)
		   OR (read_at IS NULL AND created_at < unixepoch() - ?1
		       AND to_session_id NOT IN (SELECT session_id FROM sessions WHERE done_at IS NULL))
	`, maxAgeSec); err != nil {
		return fmt.Errorf("gc inbox_messages: %w", err)
	}
	return tx.Commit()
}

// RunningDelegateCounts maps each session to how many of its delegates are
// still running with their work open -- the delegates that may yet send it a
// report. A delegate is matched by its 8-char short id, as session_links
// records it.
func RunningDelegateCounts(conn *sql.DB) (map[string]int, error) {
	rows, err := conn.Query(`
		SELECT l.parent_session_id, COUNT(*)
		FROM session_links l
		JOIN sessions s ON substr(s.session_id, 1, 8) = l.child_short
		WHERE s.done_at IS NULL AND s.terminated_at IS NULL
		GROUP BY l.parent_session_id
	`)
	if err != nil {
		return nil, fmt.Errorf("running delegates: %w", err)
	}
	defer rows.Close()
	out := map[string]int{}
	for rows.Next() {
		var id string
		var n int
		if err := rows.Scan(&id, &n); err != nil {
			return nil, err
		}
		out[id] = n
	}
	return out, rows.Err()
}
