// Package inboxwatch is the watch pass's inbox delivery: it resumes every open
// session that has unread inbox messages (see package inbox) with a prompt
// telling it to read them. It does not tell whether the session is waiting for
// them: a live session that runs `agent-queue wait` normally reads them before
// the pass gets to them, so only a gone (hibernated, rebooted) or idle-out-of-
// sight one is left to resume.
package inboxwatch

import (
	"database/sql"
	"fmt"
	"io"
	"strings"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/deliver"
	"github.com/knagiri/dotrc/src/agent-queue/internal/hibernate"
)

// Deps is every effect a pass has besides the DB.
type Deps struct {
	// Deliver is deliver.Deliver with its Deps bound.
	Deliver func(t deliver.Target, msg string, policy deliver.Policy) error
}

// Message is what a woken session is given as its first input. It carries
// only what the pass generates -- a count, the kinds, the senders' short ids
// -- and never a summary: a summary is free text another agent wrote, and the
// woken session would take it as its own user's words. The session reads the
// messages itself with `agent-queue inbox`, where they arrive as tool output.
func Message(msgs []db.InboxMessage) string {
	var kinds, from []string
	seenKind, seenFrom := map[string]bool{}, map[string]bool{}
	for _, m := range msgs {
		if !seenKind[m.Kind] {
			seenKind[m.Kind] = true
			kinds = append(kinds, m.Kind)
		}
		f := "不明"
		if m.FromSessionID != "" {
			f = deliver.Short(m.FromSessionID)
		}
		if !seenFrom[f] {
			seenFrom[f] = true
			from = append(from, f)
		}
	}
	return fmt.Sprintf("[agent-queue 受信通知] 未読メッセージが %d 件あります（種別: %s / 送信元: %s）。\n"+
		"`agent-queue inbox --mark-read` で内容を確認し、report パスがあれば読んで対応してください。",
		len(msgs), strings.Join(kinds, ", "), strings.Join(from, ", "))
}

// Pass delivers what is due to every open session with unread messages, and
// adds the sessions it resumed to resumed, which holds those the PR watch
// already resumed in this pass: neither is resumed twice in one pass, and the
// hibernation that follows leaves them alone. Like the rest of the watch pass
// it reports failures as lines on out and goes on.
//
// A session's unread messages go in one delivery, which a later pass confirms
// from the ledger the way the PR watch does: a prompt of the session
// (UserPromptSubmit / PreInvocation, db.PromptSince) since the delivery marks
// the delivered messages read; none within deliver.ConfirmWindow drops the
// record and counts a failure on each, and a message at deliver.MaxFailures is
// no longer delivered (it stays unread for `agent-queue inbox`). The record is
// written before the launch, and no launch happens if it cannot be written; a
// skipped or failed launch drops it again.
//
// One delivery per session at a time: a session with a delivery awaiting
// confirmation -- this inbox's or a PR watch's -- takes no new one, because one
// prompt would confirm both. The PR watch holds back for an inbox delivery the
// same way (db.InboxDeliveriesInFlight), so the exclusion goes both ways.
//
// A skip (hibernate.SkipError) is not counted as a failure: it never reaches
// deliver.MaxFailures, and nothing but the "skipped" log line shows it.
//
// What may hold a delivery back is the caller's policy (deliver.Policy). A
// gone recipient the `claude agents` listing does not have is resumed without
// being stopped, and nothing holds it back: its delegates -- including the
// sender -- are often still running, and waiting for them would never
// deliver. A gone recipient the listing does have is treated as running
// (deliver.Deliver), so the policy below applies to it. A running recipient
// is stopped first, and is skipped while one of its Claude Code delegates
// other than this delivery's senders is still running: such a delegate may
// report through SendMessage, which needs the recipient's process, while a
// sender has already reported and may itself be running until the recipient
// answers.
func Pass(conn *sql.DB, now time.Time, resumed map[string]bool, deps Deps, out io.Writer) {
	recips, err := db.InboxRecipients(conn, deliver.MaxFailures)
	if err != nil {
		fmt.Fprintln(out, "inbox-watch: failed:", err)
		return
	}
	if len(recips) == 0 {
		return
	}
	prInFlight, err := db.PRDeliveriesInFlight(conn)
	if err != nil {
		fmt.Fprintln(out, "inbox-watch: failed:", err)
		return
	}
	for _, r := range recips {
		id := deliver.Short(r.SessionID)
		if r.DeliveredAt != 0 {
			confirm(conn, r, now, out)
			continue
		}
		if len(r.Messages) == 0 {
			fmt.Fprintf(out, "inbox-watch: %s: %d unread message(s), delivery stopped after %d unconfirmed resumes\n", id, r.Halted, deliver.MaxFailures)
			continue
		}
		if resumed[r.SessionID] || prInFlight[r.SessionID] {
			fmt.Fprintf(out, "inbox-watch: %s: another delivery to this session comes first, delivering on a later pass\n", id)
			continue
		}
		ids := make([]int64, 0, len(r.Messages))
		var senders []string
		for _, m := range r.Messages {
			ids = append(ids, m.ID)
			if m.FromSessionID != "" {
				senders = append(senders, m.FromSessionID)
			}
		}
		if err := db.SetInboxDelivered(conn, ids, now.Unix()); err != nil {
			fmt.Fprintf(out, "inbox-watch: failed %s: %v\n", id, err)
			continue
		}
		target := deliver.Target{
			SessionID:      r.SessionID,
			Agent:          r.Agent,
			Cwd:            r.Cwd,
			TranscriptPath: r.TranscriptPath,
			Kind:           r.Kind,
			Gone:           r.Gone,
		}
		policy := deliver.Policy{BeforeStop: func() error {
			n, err := db.RunningClaudeDelegatesExcluding(conn, r.SessionID, senders)
			if err != nil {
				return &hibernate.SkipError{Reason: fmt.Sprintf("cannot read its delegates: %v", err)}
			}
			if n > 0 {
				return &hibernate.SkipError{Reason: fmt.Sprintf("%d other Claude delegate(s) still running", n)}
			}
			return nil
		}}
		if err := deps.Deliver(target, Message(r.Messages), policy); err != nil {
			// Nothing is known to have been launched: drop the record so the
			// next pass tries again. If that fails too, confirm settles it.
			if err := db.SetInboxDelivered(conn, ids, 0); err != nil {
				fmt.Fprintf(out, "inbox-watch: failed %s: %v\n", id, err)
			}
			if hibernate.IsSkip(err) {
				fmt.Fprintf(out, "inbox-watch: skipped %s: %v\n", id, err)
			} else {
				fmt.Fprintf(out, "inbox-watch: failed %s: %v\n", id, err)
			}
			continue
		}
		resumed[r.SessionID] = true
		fmt.Fprintf(out, "inbox-watch: woke %s (%d message(s)), awaiting its prompt\n", id, len(r.Messages))
	}
}

// confirm settles the delivery recorded on r's messages.
func confirm(conn *sql.DB, r db.InboxRecipient, now time.Time, out io.Writer) {
	id := deliver.Short(r.SessionID)
	ok, err := db.PromptSince(conn, r.SessionID, r.DeliveredAt)
	switch {
	case err != nil:
		fmt.Fprintf(out, "inbox-watch: failed %s: %v\n", id, err)
	case ok:
		if _, err := db.ConfirmInboxDelivery(conn, r.SessionID, r.DeliveredAt, now.Unix()); err != nil {
			fmt.Fprintf(out, "inbox-watch: failed %s: %v\n", id, err)
			return
		}
		fmt.Fprintf(out, "inbox-watch: %s took the delivery\n", id)
	case now.Sub(time.Unix(r.DeliveredAt, 0)) >= deliver.ConfirmWindow:
		n, err := db.FailInboxDelivery(conn, r.SessionID, r.DeliveredAt)
		switch {
		case err != nil:
			fmt.Fprintf(out, "inbox-watch: failed %s: %v\n", id, err)
		case n >= deliver.MaxFailures:
			fmt.Fprintf(out, "inbox-watch: %s: no prompt within %s of the delivery, %d times in a row; delivery stopped\n", id, hibernate.Minutes(deliver.ConfirmWindow), n)
		default:
			fmt.Fprintf(out, "inbox-watch: %s: no prompt within %s of the delivery (%d of %d), delivering again on the next pass\n", id, hibernate.Minutes(deliver.ConfirmWindow), n, deliver.MaxFailures)
		}
	default:
		fmt.Fprintf(out, "inbox-watch: %s: awaiting its prompt\n", id)
	}
}
