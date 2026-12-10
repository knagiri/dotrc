package db

import (
	"database/sql"
	"path/filepath"
	"testing"
)

func inboxReadAt(t *testing.T, conn *sql.DB, id int64) sql.NullInt64 {
	t.Helper()
	var at sql.NullInt64
	if err := conn.QueryRow("SELECT read_at FROM inbox_messages WHERE id = ?", id).Scan(&at); err != nil {
		t.Fatalf("read read_at %d: %v", id, err)
	}
	return at
}

func inboxCount(t *testing.T, conn *sql.DB) int {
	t.Helper()
	var n int
	if err := conn.QueryRow("SELECT COUNT(*) FROM inbox_messages").Scan(&n); err != nil {
		t.Fatal(err)
	}
	return n
}

func mustSend(t *testing.T, conn *sql.DB, to, from, kind, summary string) int64 {
	t.Helper()
	id, err := SendInbox(conn, to, from, kind, summary, "")
	if err != nil {
		t.Fatalf("SendInbox: %v", err)
	}
	return id
}

func TestSendInbox_StoresFlattenedAndReadsBack(t *testing.T) {
	conn := openTest(t)
	id, err := SendInbox(conn, idParent, idChild, InboxQuestion, "line one\n\tline two  ", " /w/.delegate/report.md ")
	if err != nil {
		t.Fatalf("SendInbox: %v", err)
	}
	got, err := UnreadInbox(conn, idParent)
	if err != nil {
		t.Fatal(err)
	}
	if len(got) != 1 {
		t.Fatalf("unread = %+v", got)
	}
	m := got[0]
	if m.ID != id || m.ToSessionID != idParent || m.FromSessionID != idChild || m.Kind != InboxQuestion ||
		m.Summary != "line one  line two" || m.ReportPath != "/w/.delegate/report.md" || m.CreatedAt == 0 {
		t.Errorf("message = %+v", m)
	}
}

func TestSendInbox_NullFromAndReport(t *testing.T) {
	conn := openTest(t)
	id := mustSend(t, conn, idParent, "", InboxReport, "done")
	var from, report sql.NullString
	if err := conn.QueryRow("SELECT from_session_id, report_path FROM inbox_messages WHERE id = ?", id).Scan(&from, &report); err != nil {
		t.Fatal(err)
	}
	if from.Valid || report.Valid {
		t.Errorf("from = %v, report = %v, want both NULL", from, report)
	}
}

func TestSendInbox_Refuses(t *testing.T) {
	conn := openTest(t)
	for name, c := range map[string]struct{ to, kind, summary string }{
		"empty summary": {idParent, InboxReport, " \n\t "},
		"bad kind":      {idParent, "shout", "x"},
		"no recipient":  {"", InboxReport, "x"},
	} {
		if _, err := SendInbox(conn, c.to, "", c.kind, c.summary, ""); err == nil {
			t.Errorf("%s: no error", name)
		}
	}
	if n := inboxCount(t, conn); n != 0 {
		t.Errorf("%d rows stored", n)
	}
}

// Marking read touches only the ids given: a message that arrived after the
// list was read stays unread.
func TestMarkInboxRead_OnlyTheGivenIDs(t *testing.T) {
	conn := openTest(t)
	a := mustSend(t, conn, idParent, "", InboxReport, "a")
	list, _ := UnreadInbox(conn, idParent)
	late := mustSend(t, conn, idParent, "", InboxReport, "late")
	ids := []int64{}
	for _, m := range list {
		ids = append(ids, m.ID)
	}
	if err := MarkInboxRead(conn, ids, 1234); err != nil {
		t.Fatal(err)
	}
	if at := inboxReadAt(t, conn, a); at.Int64 != 1234 {
		t.Errorf("listed message read_at = %v", at)
	}
	if at := inboxReadAt(t, conn, late); at.Valid {
		t.Errorf("late message marked read: %v", at)
	}
	// An already-read message keeps its time.
	if err := MarkInboxRead(conn, []int64{a}, 9999); err != nil {
		t.Fatal(err)
	}
	if at := inboxReadAt(t, conn, a); at.Int64 != 1234 {
		t.Errorf("re-read moved read_at to %v", at)
	}
}

func TestUnreadInbox_EmptyIsNotNil(t *testing.T) {
	conn := openTest(t)
	got, err := UnreadInbox(conn, idParent)
	if err != nil || got == nil || len(got) != 0 {
		t.Errorf("UnreadInbox = %#v, %v", got, err)
	}
}

func TestOpen_AddsInboxToAnExistingDatabase(t *testing.T) {
	path := filepath.Join(t.TempDir(), "q.db")
	conn, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec("DROP TABLE inbox_messages"); err != nil {
		t.Fatal(err)
	}
	conn.Close()
	conn, err = Open(path)
	if err != nil {
		t.Fatalf("reopen: %v", err)
	}
	defer conn.Close()
	if _, err := SendInbox(conn, idParent, "", InboxReport, "x", ""); err != nil {
		t.Errorf("inbox not there after reopen: %v", err)
	}
	var idx int
	_ = conn.QueryRow("SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name = 'idx_inbox_unread'").Scan(&idx)
	if idx != 1 {
		t.Errorf("idx_inbox_unread missing")
	}
}

func TestGC_Inbox(t *testing.T) {
	conn := openTest(t)
	insertSession(t, conn, idParent, "") // open
	insertSession(t, conn, idOther, "")
	setDone(t, conn, idOther, 30*day)
	old := ago(conn, 30*day)

	readOld := mustSend(t, conn, idParent, "", InboxReport, "read long ago")
	readNew := mustSend(t, conn, idParent, "", InboxReport, "read just now")
	unreadOpen := mustSend(t, conn, idParent, "", InboxReport, "unread, open recipient")
	unreadDone := mustSend(t, conn, idOther, "", InboxReport, "unread, done recipient")
	unreadMissing := mustSend(t, conn, "eeeeeeee-gone", "", InboxReport, "unread, no recipient row")
	unreadDoneFresh := mustSend(t, conn, idOther, "", InboxReport, "unread, done recipient, fresh")
	if _, err := conn.Exec("UPDATE inbox_messages SET created_at = ? WHERE id IN (?, ?, ?, ?, ?)", old, readOld, readNew, unreadOpen, unreadDone, unreadMissing); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec("UPDATE inbox_messages SET read_at = ? WHERE id = ?", old, readOld); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec("UPDATE inbox_messages SET read_at = ? WHERE id = ?", ago(conn, 60), readNew); err != nil {
		t.Fatal(err)
	}

	if err := GC(conn, 7*day); err != nil {
		t.Fatalf("GC: %v", err)
	}
	exists := func(id int64) bool {
		var n int
		_ = conn.QueryRow("SELECT COUNT(*) FROM inbox_messages WHERE id = ?", id).Scan(&n)
		return n == 1
	}
	for id, want := range map[int64]bool{
		readOld: false, readNew: true, unreadOpen: true,
		unreadDone: false, unreadMissing: false, unreadDoneFresh: true,
	} {
		if got := exists(id); got != want {
			t.Errorf("message %d kept = %v, want %v", id, got, want)
		}
	}
}

func TestInboxDelivery_ConfirmAndFail(t *testing.T) {
	conn := openTest(t)
	insertSession(t, conn, idParent, "")
	a := mustSend(t, conn, idParent, idChild, InboxReport, "a")
	b := mustSend(t, conn, idParent, idChild, InboxReport, "b")
	if err := SetInboxDelivered(conn, []int64{a, b}, 500); err != nil {
		t.Fatal(err)
	}
	rs, err := InboxRecipients(conn, 3)
	if err != nil || len(rs) != 1 || rs[0].DeliveredAt != 500 || len(rs[0].Messages) != 2 {
		t.Fatalf("recipients = %+v, %v", rs, err)
	}

	n, err := FailInboxDelivery(conn, idParent, 500)
	if err != nil || n != 1 {
		t.Fatalf("FailInboxDelivery = %d, %v", n, err)
	}
	rs, _ = InboxRecipients(conn, 3)
	if rs[0].DeliveredAt != 0 || rs[0].Messages[0].Failures != 1 {
		t.Errorf("after fail: %+v", rs[0])
	}

	if err := SetInboxDelivered(conn, []int64{a, b}, 700); err != nil {
		t.Fatal(err)
	}
	if n, err := ConfirmInboxDelivery(conn, idParent, 700, 800); err != nil || n != 2 {
		t.Fatalf("ConfirmInboxDelivery = %d, %v", n, err)
	}
	if at := inboxReadAt(t, conn, b); at.Int64 != 800 {
		t.Errorf("read_at = %v", at)
	}
	if rs, _ := InboxRecipients(conn, 3); len(rs) != 0 {
		t.Errorf("recipients after confirm = %+v", rs)
	}
}

func TestInboxRecipients_SplitsHaltedAndSkipsDoneOrUnknown(t *testing.T) {
	conn := openTest(t)
	insertSession(t, conn, idParent, "")
	insertSession(t, conn, idOther, "")
	setDone(t, conn, idOther, 10)
	ok := mustSend(t, conn, idParent, "", InboxReport, "ok")
	halted := mustSend(t, conn, idParent, "", InboxReport, "halted")
	mustSend(t, conn, idOther, "", InboxReport, "to done")
	mustSend(t, conn, "ffffffff-unknown", "", InboxReport, "to unknown")
	if _, err := conn.Exec("UPDATE inbox_messages SET failures = 3 WHERE id = ?", halted); err != nil {
		t.Fatal(err)
	}
	rs, err := InboxRecipients(conn, 3)
	if err != nil {
		t.Fatal(err)
	}
	if len(rs) != 1 || rs[0].SessionID != idParent || rs[0].Agent != AgentClaude {
		t.Fatalf("recipients = %+v", rs)
	}
	if len(rs[0].Messages) != 1 || rs[0].Messages[0].ID != ok || rs[0].Halted != 1 {
		t.Errorf("messages = %+v, halted = %d", rs[0].Messages, rs[0].Halted)
	}
}

func TestRunningClaudeDelegatesExcluding(t *testing.T) {
	conn := openTest(t)
	const (
		idAgy    = "eeeeeeee-0000-0000-0000-000000000000"
		idGone   = "ffffffff-0000-0000-0000-000000000000"
		idClosed = "99999999-0000-0000-0000-000000000000"
	)
	for _, id := range []string{idParent, idChild, idOther, idAgy, idGone, idClosed} {
		insertSession(t, conn, id, "")
	}
	for _, id := range []string{idChild, idOther, idAgy, idGone, idClosed} {
		if err := LinkSession(conn, id[:8], idParent, "", ""); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := conn.Exec("UPDATE sessions SET agent = 'agy' WHERE session_id = ?", idAgy); err != nil {
		t.Fatal(err)
	}
	terminate(t, conn, idGone, 10)
	setDone(t, conn, idClosed, 10)

	for name, c := range map[string]struct {
		exclude []string
		want    int
	}{
		"none":         {nil, 2},
		"full id":      {[]string{idChild}, 1},
		"short prefix": {[]string{idChild[:8]}, 1},
		"both":         {[]string{idChild, idOther[:8]}, 0},
		"empty entry":  {[]string{""}, 2},
		"too short":    {[]string{idChild[:7], "b"}, 2},
		"unrelated id": {[]string{idAgy}, 2},
	} {
		n, err := RunningClaudeDelegatesExcluding(conn, idParent, c.exclude)
		if err != nil || n != c.want {
			t.Errorf("%s: = %d, %v; want %d", name, n, err, c.want)
		}
	}
}
