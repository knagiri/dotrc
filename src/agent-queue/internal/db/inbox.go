package db

import (
	"database/sql"
	"errors"
	"fmt"
	"strings"
)

// Inbox message kinds (inbox_messages.kind).
const (
	InboxReport   = "report"
	InboxQuestion = "question"
	InboxBlocked  = "blocked"
	InboxNote     = "note"
)

// InboxKinds lists every kind a message may have, in the order usage shows them.
var InboxKinds = []string{InboxReport, InboxQuestion, InboxBlocked, InboxNote}

// ValidInboxKind reports whether kind is one of InboxKinds.
func ValidInboxKind(kind string) bool {
	for _, k := range InboxKinds {
		if k == kind {
			return true
		}
	}
	return false
}

// InboxMessage is one row of inbox_messages.
type InboxMessage struct {
	ID            int64
	ToSessionID   string
	FromSessionID string
	Kind          string
	Summary       string
	ReportPath    string
	CreatedAt     int64
	// DeliveredAt and Failures are the watch pass's delivery record (see
	// inboxwatch); 0 is none.
	DeliveredAt int64
	Failures    int
}

// SendInbox stores a message for the session to and returns its id. from and
// reportPath may be empty (stored as NULL). summary is flattened to one line
// like a memo, and an empty one is refused; so is a kind outside InboxKinds.
// to is stored as given: resolving it and refusing a done recipient is the
// caller's.
func SendInbox(conn *sql.DB, to, from, kind, summary, reportPath string) (int64, error) {
	if to == "" {
		return 0, errors.New("send: no recipient")
	}
	if !ValidInboxKind(kind) {
		return 0, fmt.Errorf("send: kind %q is not one of %s", kind, strings.Join(InboxKinds, ", "))
	}
	summary = flatten(summary)
	if summary == "" {
		return 0, errors.New("send: empty summary")
	}
	var id int64
	err := conn.QueryRow(`
		INSERT INTO inbox_messages(to_session_id, from_session_id, kind, summary, report_path)
		VALUES (?, ?, ?, ?, ?) RETURNING id`,
		to, nullIfEmpty(from), kind, summary, nullIfEmpty(strings.TrimSpace(reportPath))).Scan(&id)
	if err != nil {
		return 0, fmt.Errorf("send: %w", err)
	}
	return id, nil
}

const inboxColumns = `id, to_session_id, COALESCE(from_session_id, ''), kind, summary,
	COALESCE(report_path, ''), created_at, COALESCE(delivered_at, 0), failures`

func scanInbox(rows *sql.Rows) ([]InboxMessage, error) {
	defer rows.Close()
	out := []InboxMessage{}
	for rows.Next() {
		var m InboxMessage
		if err := rows.Scan(&m.ID, &m.ToSessionID, &m.FromSessionID, &m.Kind, &m.Summary,
			&m.ReportPath, &m.CreatedAt, &m.DeliveredAt, &m.Failures); err != nil {
			return nil, fmt.Errorf("scan inbox: %w", err)
		}
		out = append(out, m)
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("scan inbox: %w", err)
	}
	return out, nil
}

// UnreadInbox returns the unread messages for the session to, oldest first. It
// is never nil.
func UnreadInbox(conn *sql.DB, to string) ([]InboxMessage, error) {
	rows, err := conn.Query(`SELECT `+inboxColumns+` FROM inbox_messages
		WHERE to_session_id = ? AND read_at IS NULL ORDER BY id`, to)
	if err != nil {
		return nil, fmt.Errorf("unread inbox: %w", err)
	}
	return scanInbox(rows)
}

// MarkInboxRead marks the messages ids as read at unix time at. Only these ids
// are touched, so a message that arrived after the caller read its list stays
// unread; one already read keeps its read_at.
func MarkInboxRead(conn *sql.DB, ids []int64, at int64) error {
	return updateInboxIDs(conn, "mark inbox read", `UPDATE inbox_messages SET read_at = ? WHERE read_at IS NULL AND id IN `, at, ids)
}

// SetInboxDelivered records (at > 0) that the watch pass is resuming the
// recipient with the unread messages ids at unix time at, or clears that
// record (at == 0).
func SetInboxDelivered(conn *sql.DB, ids []int64, at int64) error {
	return updateInboxIDs(conn, "set inbox delivered", `UPDATE inbox_messages SET delivered_at = ? WHERE read_at IS NULL AND id IN `,
		sql.NullInt64{Int64: at, Valid: at > 0}, ids)
}

func updateInboxIDs(conn *sql.DB, what, stmt string, first any, ids []int64) error {
	if len(ids) == 0 {
		return nil
	}
	args := make([]any, 0, len(ids)+1)
	args = append(args, first)
	for _, id := range ids {
		args = append(args, id)
	}
	ph := strings.TrimSuffix(strings.Repeat("?,", len(ids)), ",")
	if _, err := conn.Exec(stmt+"("+ph+")", args...); err != nil {
		return fmt.Errorf("%s: %w", what, err)
	}
	return nil
}

// ConfirmInboxDelivery marks the unread messages of the session to that were
// delivered at unix time deliveredAt as read at now, and reports how many.
func ConfirmInboxDelivery(conn *sql.DB, to string, deliveredAt, now int64) (int64, error) {
	res, err := conn.Exec(`UPDATE inbox_messages SET read_at = ?3
		WHERE to_session_id = ?1 AND delivered_at = ?2 AND read_at IS NULL`, to, deliveredAt, now)
	if err != nil {
		return 0, fmt.Errorf("confirm inbox delivery: %w", err)
	}
	return res.RowsAffected()
}

// FailInboxDelivery records that the delivery of the session to's unread
// messages at unix time deliveredAt was never confirmed: it drops the record
// and counts one more failure on each of them. It returns the highest failure
// count among them (0 when none was still unread).
func FailInboxDelivery(conn *sql.DB, to string, deliveredAt int64) (int, error) {
	rows, err := conn.Query(`
		UPDATE inbox_messages SET delivered_at = NULL, failures = failures + 1
		WHERE to_session_id = ?1 AND delivered_at = ?2 AND read_at IS NULL
		RETURNING failures`, to, deliveredAt)
	if err != nil {
		return 0, fmt.Errorf("fail inbox delivery: %w", err)
	}
	defer rows.Close()
	hi := 0
	for rows.Next() {
		var f int
		if err := rows.Scan(&f); err != nil {
			return 0, fmt.Errorf("fail inbox delivery: %w", err)
		}
		hi = max(hi, f)
	}
	if err := rows.Err(); err != nil {
		return 0, fmt.Errorf("fail inbox delivery: %w", err)
	}
	return hi, nil
}

// InboxRecipient is an open session with unread messages the watch pass may
// deliver, with what a delivery to it needs.
type InboxRecipient struct {
	SessionID      string
	Agent          string
	Cwd            string
	TranscriptPath string
	Kind           string
	Gone           bool
	// DeliveredAt is the delivery awaiting confirmation (the latest
	// delivered_at among its unread messages), 0 when there is none.
	DeliveredAt int64
	// Messages are its unread messages that are either awaiting confirmation
	// or below maxFailures, oldest first.
	Messages []InboxMessage
	// Halted counts its unread messages delivery has given up on (failures at
	// or above maxFailures, no delivery awaiting confirmation).
	Halted int
}

// InboxRecipients returns every open session that has unread messages, in
// session id order. A recipient with no sessions row, or a done one, is left
// out: nothing could be resumed.
func InboxRecipients(conn *sql.DB, maxFailures int) ([]InboxRecipient, error) {
	rows, err := conn.Query(`
		SELECT m.id, m.to_session_id, COALESCE(m.from_session_id, ''), m.kind, m.summary,
		       COALESCE(m.report_path, ''), m.created_at, COALESCE(m.delivered_at, 0), m.failures,
		       COALESCE(NULLIF(s.agent, ''), 'claude'), COALESCE(s.cwd, ''), COALESCE(s.transcript_path, ''),
		       COALESCE(s.kind, ''), s.terminated_at IS NOT NULL
		FROM inbox_messages m
		JOIN sessions s ON s.session_id = m.to_session_id
		WHERE m.read_at IS NULL AND s.done_at IS NULL
		ORDER BY m.to_session_id, m.id`)
	if err != nil {
		return nil, fmt.Errorf("inbox recipients: %w", err)
	}
	defer rows.Close()
	var out []InboxRecipient
	for rows.Next() {
		var m InboxMessage
		var r InboxRecipient
		if err := rows.Scan(&m.ID, &m.ToSessionID, &m.FromSessionID, &m.Kind, &m.Summary,
			&m.ReportPath, &m.CreatedAt, &m.DeliveredAt, &m.Failures,
			&r.Agent, &r.Cwd, &r.TranscriptPath, &r.Kind, &r.Gone); err != nil {
			return nil, fmt.Errorf("inbox recipients: %w", err)
		}
		if len(out) == 0 || out[len(out)-1].SessionID != m.ToSessionID {
			r.SessionID = m.ToSessionID
			r.Agent = NormalizeAgent(r.Agent)
			out = append(out, r)
		}
		cur := &out[len(out)-1]
		switch {
		case m.DeliveredAt != 0:
			if m.DeliveredAt > cur.DeliveredAt {
				cur.DeliveredAt = m.DeliveredAt
			}
			cur.Messages = append(cur.Messages, m)
		case m.Failures < maxFailures:
			cur.Messages = append(cur.Messages, m)
		default:
			cur.Halted++
		}
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("inbox recipients: %w", err)
	}
	return out, nil
}

// PRDeliveriesInFlight returns the sessions with a PR watch delivery awaiting
// confirmation (pr_watches.delivered_at set).
func PRDeliveriesInFlight(conn *sql.DB) (map[string]bool, error) {
	rows, err := conn.Query(`SELECT DISTINCT session_id FROM pr_watches WHERE delivered_at IS NOT NULL`)
	if err != nil {
		return nil, fmt.Errorf("PR deliveries in flight: %w", err)
	}
	defer rows.Close()
	out := map[string]bool{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, fmt.Errorf("PR deliveries in flight: %w", err)
		}
		out[id] = true
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("PR deliveries in flight: %w", err)
	}
	return out, nil
}

// InboxDeliveriesInFlight returns the sessions with an inbox delivery awaiting
// confirmation: an unread message with delivered_at set.
func InboxDeliveriesInFlight(conn *sql.DB) (map[string]bool, error) {
	rows, err := conn.Query(`SELECT DISTINCT to_session_id FROM inbox_messages
		WHERE read_at IS NULL AND delivered_at IS NOT NULL`)
	if err != nil {
		return nil, fmt.Errorf("inbox deliveries in flight: %w", err)
	}
	defer rows.Close()
	out := map[string]bool{}
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return nil, fmt.Errorf("inbox deliveries in flight: %w", err)
		}
		out[id] = true
	}
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("inbox deliveries in flight: %w", err)
	}
	return out, nil
}

// RunningClaudeDelegatesExcluding counts the delegates of parent (linked by
// session_links) that are Claude Code sessions still running with their work
// open, leaving out any whose session id equals, or starts with, one of
// exclude (an entry shorter than 8 chars excludes nothing: see matchesAny).
func RunningClaudeDelegatesExcluding(conn *sql.DB, parent string, exclude []string) (int, error) {
	rows, err := conn.Query(`
		SELECT s.session_id
		FROM session_links l
		JOIN sessions s ON substr(s.session_id, 1, 8) = l.child_short
		WHERE l.parent_session_id = ?
		  AND COALESCE(NULLIF(s.agent, ''), 'claude') = 'claude'
		  AND s.done_at IS NULL AND s.terminated_at IS NULL`, parent)
	if err != nil {
		return 0, fmt.Errorf("running claude delegates: %w", err)
	}
	defer rows.Close()
	n := 0
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			return 0, fmt.Errorf("running claude delegates: %w", err)
		}
		if !matchesAny(id, exclude) {
			n++
		}
	}
	if err := rows.Err(); err != nil {
		return 0, fmt.Errorf("running claude delegates: %w", err)
	}
	return n, nil
}

// matchesAny reports whether id equals, or starts with, one of the prefixes of
// at least minPrefix chars: a shorter one would match unrelated sessions.
func matchesAny(id string, prefixes []string) bool {
	for _, p := range prefixes {
		if len(p) >= minPrefix && strings.HasPrefix(id, p) {
			return true
		}
	}
	return false
}
