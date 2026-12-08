package db

import (
	"database/sql"
	"errors"
	"fmt"
)

// Row is one session as surfaced by the queue view.
type Row struct {
	SessionID      string
	Agent          string
	TmuxPane       sql.NullString
	Cwd            sql.NullString
	TranscriptPath sql.NullString
	EventType      string
	RawState       string
	EffectiveState string
	Payload        sql.NullString
	CreatedAt      int64

	// ActivityAt is the time of the latest non-ended event (CreatedAt when
	// there is none): what the listing is ordered by, newest first. Unlike
	// CreatedAt it is not moved by the session ending.
	ActivityAt int64

	// PriorState is the session's latest non-ended state. On a running row it
	// repeats RawState; on a gone row it is what separates "the host went down
	// mid-task" from "it had finished a turn", which decides what the summary
	// column says.
	PriorState sql.NullString

	// Kind is how the session was started (KindInteractive / KindBackground /
	// KindPrint). NULL is a row recorded before the column existed, read as
	// interactive.
	Kind sql.NullString

	// ParentSessionID is the full id of the session that delegated this one,
	// from session_links. NULL means no link was recorded -- not that the
	// parent is done or gone.
	ParentSessionID sql.NullString

	// Marked is the manual "waiting" mark (see ToggleMark), held until it is
	// toggled off. It changes the picker's icon and nothing else -- not the
	// state or the ordering.
	Marked bool

	// Memo and PinNote are the free-text annotations (see SetMemo, SetPin).
	// PinNote is only ever set while Marked is.
	Memo    sql.NullString
	PinNote sql.NullString

	// Watches are the PRs the session watches (see SetPRWatch), ordered by PR.
	// Filled in by ListRows only.
	Watches []RowWatch
}

// RowWatch is one PR a listed session watches: the PR as owner/repo#N, and the
// watch's note, empty when it has none.
type RowWatch struct {
	PR   string
	Note string
}

// Session kinds, as sessions.kind records them.
const (
	KindInteractive = "interactive"
	KindBackground  = "background"
	KindPrint       = "print"
)

// StateGone is the pseudo effective_state of an open session whose process has
// ended (terminated_at set). No hook writes it: the queue view derives it, and
// the session stays listed until its work is marked done.
const StateGone = "gone"

// StateDone is the pseudo effective_state of the rows ListDoneRows returns.
// Like StateGone no hook writes it; the queue view never carries it.
const StateDone = "done"

// ListOpts filters the queue listing.
type ListOpts struct {
	ShowWorking bool
}

// Counts returns { effective_state: count } across the queue view.
func Counts(conn *sql.DB) (map[string]int, error) {
	rows, err := conn.Query(
		"SELECT effective_state, COUNT(*) FROM queue GROUP BY effective_state",
	)
	if err != nil {
		return nil, fmt.Errorf("counts: %w", err)
	}
	defer rows.Close()
	out := map[string]int{}
	for rows.Next() {
		var s string
		var n int
		if err := rows.Scan(&s, &n); err != nil {
			return nil, err
		}
		out[s] = n
	}
	return out, rows.Err()
}

// Includes reports whether a row in effectiveState passes the filter. By
// default working is excluded; with ShowWorking set every known state
// passes, while an unknown state never does. Gone
// rows are always included: the work is open and waiting on a resume, which is
// what the default listing is for.
//
// It is the filter ListRows applies, exposed because the picker reads every
// row and applies it itself: a delegating parent is usually `working`, and the
// picker must still find it to hang the filtered-in children off it.
func (o ListOpts) Includes(effectiveState string) bool {
	switch effectiveState {
	case "awaiting_approval", "idle_done", StateGone:
		return true
	case "working":
		return o.ShowWorking
	}
	return false
}

// ListRows returns rows sorted by activity_at DESC (newest activity first),
// then session id, filtered by opts.Includes, each carrying its recorded
// delegation parent (if any) and the PRs it watches. Watching a PR does not
// move a row.
func ListRows(conn *sql.DB, opts ListOpts) ([]Row, error) {
	rows, err := conn.Query(`
		SELECT q.session_id, q.agent, q.tmux_pane, q.cwd, q.transcript_path,
		       q.event_type, q.raw_state, q.effective_state, q.payload, q.created_at, q.activity_at,
		       q.prior_state, l.parent_session_id, q.marked, q.kind, q.memo, q.pin_note
		FROM queue q
		LEFT JOIN session_links l ON l.child_short = substr(q.session_id, 1, 8)
		ORDER BY q.activity_at DESC, q.session_id
	`)
	if err != nil {
		return nil, fmt.Errorf("list: %w", err)
	}
	all, err := scanRows(rows)
	if err != nil {
		return nil, err
	}
	watches, err := rowWatches(conn)
	if err != nil {
		return nil, err
	}
	var out []Row
	for _, r := range all {
		if opts.Includes(r.EffectiveState) {
			r.Watches = watches[r.SessionID]
			out = append(out, r)
		}
	}
	return out, nil
}

// rowWatches maps each session to the PRs it watches, ordered by PR.
func rowWatches(conn *sql.DB) (map[string][]RowWatch, error) {
	rows, err := conn.Query("SELECT session_id, pr, COALESCE(note, '') FROM pr_watches ORDER BY session_id, pr")
	if err != nil {
		return nil, fmt.Errorf("row watches: %w", err)
	}
	defer rows.Close()
	out := map[string][]RowWatch{}
	for rows.Next() {
		var id string
		var w RowWatch
		if err := rows.Scan(&id, &w.PR, &w.Note); err != nil {
			return nil, fmt.Errorf("row watches: %w", err)
		}
		out[id] = append(out[id], w)
	}
	return out, rows.Err()
}

// LatestEvent returns the state and unix time of a session's latest ledger
// event, read from the same queue view ListRows uses. found is false when the
// view has no entry for the session.
func LatestEvent(conn *sql.DB, sessionID string) (state string, createdAt int64, found bool, err error) {
	err = conn.QueryRow(`SELECT raw_state, created_at FROM queue WHERE session_id = ?`, sessionID).Scan(&state, &createdAt)
	if errors.Is(err, sql.ErrNoRows) {
		return "", 0, false, nil
	}
	if err != nil {
		return "", 0, false, fmt.Errorf("latest event: %w", err)
	}
	return state, createdAt, true, nil
}

// LinkSession records that the session whose id starts with childShort was
// delegated by parentSessionID, on branch of the GitHub repo (owner/repo). An
// empty repo or branch is stored as NULL: unknown. Re-linking a child replaces
// its parent, repo and branch and restarts the GC clock; the PR resolved for
// it is kept only when repo and branch are both unchanged, since it was found
// for them.
func LinkSession(conn *sql.DB, childShort, parentSessionID, repo, branch string) error {
	if _, err := conn.Exec(`
		INSERT INTO session_links(child_short, parent_session_id, repo, branch)
		VALUES (?, ?, NULLIF(?, ''), NULLIF(?, ''))
		ON CONFLICT(child_short) DO UPDATE
		  SET parent_session_id = excluded.parent_session_id,
		      created_at = unixepoch(),
		      pr = CASE WHEN excluded.repo IS session_links.repo
		                 AND excluded.branch IS session_links.branch
		            THEN session_links.pr END,
		      repo = excluded.repo,
		      branch = excluded.branch
	`, childShort, parentSessionID, repo, branch); err != nil {
		return fmt.Errorf("link session: %w", err)
	}
	return nil
}

// LinkSessionIfMissing inserts a session_links row only when child_short has
// not been linked yet, preserving the original created_at (and any resolved
// PR) across subsequent SessionStart events such as resumes.
func LinkSessionIfMissing(conn *sql.DB, childShort, parentSessionID, repo, branch string) error {
	if _, err := conn.Exec(`
		INSERT OR IGNORE INTO session_links(child_short, parent_session_id, repo, branch)
		VALUES (?, ?, NULLIF(?, ''), NULLIF(?, ''))
	`, childShort, parentSessionID, repo, branch); err != nil {
		return fmt.Errorf("link session if missing: %w", err)
	}
	return nil
}

// RefQuery is one (delegator, repo, branch) whose PR is still to be found:
// the PRs of Branch in Repo are to be looked up from Dir (the delegator's
// cwd), taking the newest made at or after Since.
type RefQuery struct {
	ParentSessionID, Repo, Branch, Dir string
	Since                              int64
}

// UnresolvedRefs returns every (delegator, repo, branch) that has at least one
// link with repo and branch known and no PR yet, for open delegators only.
//
// Since is the oldest created_at among ALL the group's links, resolved or not:
// a delegate re-delegated to answer a review is linked after the PR it carries
// on was made, and bounding by its own link would never match that PR. The
// bound still excludes PRs made before the delegation, from an earlier use of
// the same branch name.
func UnresolvedRefs(conn *sql.DB) ([]RefQuery, error) {
	rows, err := conn.Query(`
		SELECT l.parent_session_id, l.repo, l.branch, COALESCE(s.cwd, ''), MIN(l.created_at)
		FROM session_links l
		JOIN sessions s ON s.session_id = l.parent_session_id
		WHERE l.repo IS NOT NULL AND l.branch IS NOT NULL AND s.done_at IS NULL
		GROUP BY l.parent_session_id, l.repo, l.branch
		HAVING SUM(l.pr IS NULL) > 0
		ORDER BY l.parent_session_id, l.repo, l.branch`)
	if err != nil {
		return nil, fmt.Errorf("unresolved refs: %w", err)
	}
	defer rows.Close()
	var out []RefQuery
	for rows.Next() {
		var q RefQuery
		if err := rows.Scan(&q.ParentSessionID, &q.Repo, &q.Branch, &q.Dir, &q.Since); err != nil {
			return nil, fmt.Errorf("unresolved refs: %w", err)
		}
		out = append(out, q)
	}
	return out, rows.Err()
}

// SetLinkPR records pr on the group's links that have none yet.
func SetLinkPR(conn *sql.DB, parentSessionID, repo, branch string, pr int) error {
	if _, err := conn.Exec(`
		UPDATE session_links SET pr = ?
		WHERE parent_session_id = ? AND repo = ? AND branch = ? AND pr IS NULL
	`, pr, parentSessionID, repo, branch); err != nil {
		return fmt.Errorf("set link pr: %w", err)
	}
	return nil
}

// ToggleMark flips the manual "waiting" mark on an open session and reports
// whether it is now marked.
//
// The mark holds until it is toggled off: a session waiting on something
// outside it (a review, another person) still gets touched in the meantime --
// a nudge, a question -- and that must not lift it. A gone session can be
// marked too; it is open work like any other.
//
// The column stores the event id the mark was set at, which nothing reads
// beyond "is it set"; it is kept rather than turned into a flag so a database
// written by the earlier, lapsing mark migrates without a schema change.
//
// Toggling the mark off drops the pin's note with it (see SetPin). The
// session's PR watches are not touched.
//
// A done or unknown session is left alone and reports false.
func ToggleMark(conn *sql.DB, sessionID string) (bool, error) {
	var marked sql.NullBool
	err := conn.QueryRow(`
		UPDATE sessions
		SET waiting_event_id = CASE
		      WHEN waiting_event_id IS NOT NULL THEN NULL
		      ELSE COALESCE((SELECT MAX(id) FROM events WHERE session_id = ?1), 0)
		    END,
		    pin_note = CASE WHEN waiting_event_id IS NOT NULL THEN NULL ELSE pin_note END
		WHERE session_id = ?1 AND done_at IS NULL
		RETURNING waiting_event_id IS NOT NULL
	`, sessionID).Scan(&marked)
	if err == sql.ErrNoRows {
		return false, nil
	}
	if err != nil {
		return false, fmt.Errorf("toggle mark: %w", err)
	}
	return marked.Bool, nil
}

// OpenSessionIDs returns the ids of every session whose work is not done,
// running or gone -- the sessions still able to answer for their delegates.
func OpenSessionIDs(conn *sql.DB) ([]string, error) {
	rows, err := conn.Query("SELECT session_id FROM sessions WHERE done_at IS NULL ORDER BY session_id")
	if err != nil {
		return nil, fmt.Errorf("open sessions: %w", err)
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

// scanRows drains a query shaped like the column list ListRows selects, and
// closes it.
func scanRows(rows *sql.Rows) ([]Row, error) {
	defer rows.Close()
	var out []Row
	for rows.Next() {
		var r Row
		if err := rows.Scan(
			&r.SessionID, &r.Agent, &r.TmuxPane, &r.Cwd, &r.TranscriptPath,
			&r.EventType, &r.RawState, &r.EffectiveState, &r.Payload, &r.CreatedAt, &r.ActivityAt,
			&r.PriorState, &r.ParentSessionID, &r.Marked, &r.Kind, &r.Memo, &r.PinNote,
		); err != nil {
			return nil, err
		}
		r.Agent = NormalizeAgent(r.Agent)
		out = append(out, r)
	}
	return out, rows.Err()
}

// LiveTranscript is a running row of the ledger with the last non-empty
// transcript path recorded for it ("" when none was ever recorded).
type LiveTranscript struct {
	SessionID      string
	Agent          string
	TranscriptPath string
	TmuxPane       string
}

// LiveTranscripts returns every row with terminated_at IS NULL, ordered by
// started_at then session_id, each with its agent, transcript path and pane.
func LiveTranscripts(conn *sql.DB) ([]LiveTranscript, error) {
	rows, err := conn.Query(
		"SELECT session_id, COALESCE(NULLIF(agent, ''), 'claude'), COALESCE(transcript_path, ''), COALESCE(tmux_pane, '') FROM sessions WHERE terminated_at IS NULL ORDER BY started_at, session_id",
	)
	if err != nil {
		return nil, fmt.Errorf("live transcripts: %w", err)
	}
	defer rows.Close()
	var out []LiveTranscript
	for rows.Next() {
		var r LiveTranscript
		if err := rows.Scan(&r.SessionID, &r.Agent, &r.TranscriptPath, &r.TmuxPane); err != nil {
			return nil, fmt.Errorf("live transcripts: %w", err)
		}
		r.Agent = NormalizeAgent(r.Agent)
		out = append(out, r)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("live transcripts: %w", err)
	}
	return out, nil
}

// SessionAgent returns the agent recorded for sessionID (defaulting to
// AgentClaude when empty), and whether the session exists.
func SessionAgent(conn *sql.DB, sessionID string) (string, bool, error) {
	var agent string
	err := conn.QueryRow(
		"SELECT COALESCE(NULLIF(agent, ''), 'claude') FROM sessions WHERE session_id = ?",
		sessionID,
	).Scan(&agent)
	if errors.Is(err, sql.ErrNoRows) {
		return "", false, nil
	}
	if err != nil {
		return "", false, fmt.Errorf("session agent: %w", err)
	}
	return NormalizeAgent(agent), true, nil
}

// sessionIDs runs a query selecting one session_id column and returns the ids.
func sessionIDs(conn *sql.DB, query string, args ...any) ([]string, error) {
	rows, err := conn.Query(query, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out = append(out, id)
	}
	return out, rows.Err()
}

// TerminateSession marks a session's process gone (terminated_at + ForcedEnd
// event), matching the cleanup pattern in hook.forcedEndSiblings. It moves the
// process axis only: the work stays open and the session stays listed, as
// gone, until something explicit marks it done (MarkDone). The reconcile sweep
// is the only caller that decides to close a row: it does so from the live
// agent roster, which is authoritative, rather than from a failed tmux command.
func TerminateSession(conn *sql.DB, sessionID string) error {
	tx, err := conn.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	if _, err := tx.Exec(
		"UPDATE sessions SET terminated_at = unixepoch() WHERE session_id = ?", sessionID,
	); err != nil {
		return fmt.Errorf("terminate session: %w", err)
	}
	if _, err := tx.Exec(
		"INSERT INTO events(session_id, event_type, state) VALUES (?, 'ForcedEnd', 'ended')", sessionID,
	); err != nil {
		return fmt.Errorf("insert ForcedEnd: %w", err)
	}
	return tx.Commit()
}
