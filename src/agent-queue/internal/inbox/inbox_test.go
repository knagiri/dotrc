package inbox

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/notify"
)

const (
	idParent = "aaaaaaaa-0000-0000-0000-000000000000"
	idChild  = "bbbbbbbb-0000-0000-0000-000000000000"
	idChild2 = "cccccccc-0000-0000-0000-000000000000"
	idDone   = "dddddddd-0000-0000-0000-000000000000"
)

type fixture struct {
	conn      *sql.DB
	notifyDir string
	env       map[string]string
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	dir := t.TempDir()
	path := filepath.Join(dir, "q.db")
	conn, err := db.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	for _, id := range []string{idParent, idChild, idChild2, idDone} {
		if _, err := conn.Exec("INSERT INTO sessions(session_id) VALUES (?)", id); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := conn.Exec("UPDATE sessions SET done_at = 1 WHERE session_id = ?", idDone); err != nil {
		t.Fatal(err)
	}
	return &fixture{conn: conn, notifyDir: notify.Dir(path), env: map[string]string{}}
}

func (f *fixture) run(ctx context.Context, cmd string, args ...string) (int, string, string) {
	var out, errOut bytes.Buffer
	code := run(ctx, f.conn, cmd, args, Env{
		Getenv:     func(k string) string { return f.env[k] },
		Now:        time.Now,
		NotifyDir:  f.notifyDir,
		NewWatcher: notify.NewWatcher,
		Out:        &out,
		Err:        &errOut,
	})
	return code, out.String(), errOut.String()
}

func (f *fixture) send(t *testing.T, args ...string) {
	t.Helper()
	if code, _, errOut := f.run(context.Background(), "send", args...); code != 0 {
		t.Fatalf("send %v = %d: %s", args, code, errOut)
	}
}

func decode(t *testing.T, s string) []jsonMessage {
	t.Helper()
	var ms []jsonMessage
	if err := json.Unmarshal([]byte(s), &ms); err != nil {
		t.Fatalf("decode %q: %v", s, err)
	}
	return ms
}

func TestSend_ResolvesAndStores(t *testing.T) {
	f := newFixture(t)
	f.env[claudeSessionEnv] = idChild
	code, out, errOut := f.run(context.Background(), "send", "--to", "aaaaaaaa", "--kind", "question", "--report", "/w/.delegate/report.md", "--", "need", "a", "decision")
	if code != 0 {
		t.Fatalf("send = %d: %s", code, errOut)
	}
	if strings.TrimSpace(out) == "" {
		t.Errorf("no message id printed")
	}
	ms, _ := db.UnreadInbox(f.conn, idParent)
	if len(ms) != 1 || ms[0].FromSessionID != idChild || ms[0].Kind != "question" ||
		ms[0].Summary != "need a decision" || ms[0].ReportPath != "/w/.delegate/report.md" {
		t.Errorf("stored %+v", ms)
	}
	if _, err := os.Stat(filepath.Join(f.notifyDir, idParent)); err != nil {
		t.Errorf("trigger not touched: %v", err)
	}
}

// The agy id wins over the Claude one, as in annotate.
func TestSend_FromEnvOrder(t *testing.T) {
	f := newFixture(t)
	f.env[claudeSessionEnv] = idChild
	f.env[agySessionEnv] = idChild2
	f.send(t, "--to", idParent, "x")
	ms, _ := db.UnreadInbox(f.conn, idParent)
	if ms[0].FromSessionID != idChild2 {
		t.Errorf("from = %q, want the agy id", ms[0].FromSessionID)
	}
}

func TestSend_FromPrefixResolvedOrKeptVerbatim(t *testing.T) {
	f := newFixture(t)
	f.send(t, "--to", idParent, "--from", "bbbbbbbb", "x")
	f.send(t, "--to", idParent, "--from", "zzzzzzzz-not-in-db", "y")
	ms, _ := db.UnreadInbox(f.conn, idParent)
	if ms[0].FromSessionID != idChild || ms[1].FromSessionID != "zzzzzzzz-not-in-db" {
		t.Errorf("from = %q, %q", ms[0].FromSessionID, ms[1].FromSessionID)
	}
}

// A relative --report is stored as an absolute path, against the sender's cwd:
// the recipient runs elsewhere.
func TestSend_ReportPathMadeAbsolute(t *testing.T) {
	f := newFixture(t)
	f.send(t, "--to", idParent, "--report", ".delegate/report.md", "x")
	ms, _ := db.UnreadInbox(f.conn, idParent)
	want, _ := filepath.Abs(".delegate/report.md")
	if len(ms) != 1 || ms[0].ReportPath != want || !filepath.IsAbs(ms[0].ReportPath) {
		t.Errorf("report path = %+v, want %q", ms, want)
	}
}

// An explicit --from is checked: it is stored, shown to the recipient and
// matched as a prefix against delegates.
func TestSend_FromValidated(t *testing.T) {
	f := newFixture(t)
	for name, from := range map[string]string{
		"too short": "bbbbbbb",
		"one char":  "a",
		"bad chars": "bbbbbbbb; rm",
		"slash":     "bbbbbbbb/../x",
		"non-ascii": "bbbbbbbbあ",
	} {
		if code, _, _ := f.run(context.Background(), "send", "--to", idParent, "--from", from, "x"); code != ExitUsage {
			t.Errorf("%s: exit %d, want %d", name, code, ExitUsage)
		}
	}
	// An ambiguous prefix fails the send.
	if _, err := f.conn.Exec("INSERT INTO sessions(session_id) VALUES (?)", "bbbbbbbb-1111-0000-0000-000000000000"); err != nil {
		t.Fatal(err)
	}
	if code, _, _ := f.run(context.Background(), "send", "--to", idParent, "--from", "bbbbbbbb", "x"); code != 1 {
		t.Errorf("ambiguous: exit %d, want 1", code)
	}
	var n int
	_ = f.conn.QueryRow("SELECT COUNT(*) FROM inbox_messages").Scan(&n)
	if n != 0 {
		t.Errorf("%d messages stored", n)
	}
}

// The message is stored and the id printed although the trigger could not be
// written; the failure is a warning.
func TestSend_TouchFailureIsAWarning(t *testing.T) {
	f := newFixture(t)
	blocker := filepath.Join(t.TempDir(), "file")
	if err := os.WriteFile(blocker, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	f.notifyDir = filepath.Join(blocker, "notify") // under a regular file
	code, out, errOut := f.run(context.Background(), "send", "--to", idParent, "x")
	if code != 0 || strings.TrimSpace(out) == "" {
		t.Fatalf("send = %d, out %q: %s", code, out, errOut)
	}
	if !strings.Contains(errOut, "could not wake") {
		t.Errorf("no warning: %q", errOut)
	}
	if ms, _ := db.UnreadInbox(f.conn, idParent); len(ms) != 1 {
		t.Errorf("stored %+v", ms)
	}
}

func TestSend_Refuses(t *testing.T) {
	f := newFixture(t)
	for name, c := range map[string]struct {
		args []string
		code int
	}{
		"no --to":       {[]string{"x"}, ExitUsage},
		"no summary":    {[]string{"--to", idParent}, ExitUsage},
		"bad kind":      {[]string{"--to", idParent, "--kind", "shout", "x"}, ExitUsage},
		"unknown to":    {[]string{"--to", "eeeeeeee", "x"}, 1},
		"done to":       {[]string{"--to", idDone, "x"}, 1},
		"short to":      {[]string{"--to", "aaaa", "x"}, 1},
		"blank summary": {[]string{"--to", idParent, " "}, ExitUsage},
	} {
		if code, _, _ := f.run(context.Background(), "send", c.args...); code != c.code {
			t.Errorf("%s: exit %d, want %d", name, code, c.code)
		}
	}
	var n int
	_ = f.conn.QueryRow("SELECT COUNT(*) FROM inbox_messages").Scan(&n)
	if n != 0 {
		t.Errorf("%d messages stored", n)
	}
}

func TestInbox_ListsMarksAndEmpty(t *testing.T) {
	f := newFixture(t)
	f.env[agySessionEnv] = idParent

	code, out, _ := f.run(context.Background(), "inbox", "--json")
	if code != 0 || strings.TrimSpace(out) != "[]" {
		t.Fatalf("empty inbox = %d %q", code, out)
	}
	if code, out, _ := f.run(context.Background(), "inbox"); code != 0 || out != "" {
		t.Errorf("empty text inbox = %d %q", code, out)
	}

	f.send(t, "--to", idParent, "--from", idChild, "--report", "/w/r.md", "first")
	delete(f.env, agySessionEnv)
	f.send(t, "--to", idParent, "second") // no --from and no env id: no sender
	f.env[agySessionEnv] = idParent
	_, out, _ = f.run(context.Background(), "inbox", "--json")
	ms := decode(t, out)
	if len(ms) != 2 || ms[0].Summary != "first" || *ms[0].FromSessionID != idChild || *ms[0].ReportPath != "/w/r.md" ||
		ms[1].FromSessionID != nil || ms[1].ReportPath != nil {
		t.Errorf("json = %s", out)
	}
	_, out, _ = f.run(context.Background(), "inbox")
	if !strings.Contains(out, "first") || !strings.Contains(out, "report: /w/r.md") || !strings.Contains(out, "from "+idChild) {
		t.Errorf("text = %q", out)
	}
	// Listing without --mark-read leaves them unread.
	if _, out, _ = f.run(context.Background(), "inbox", "--json", "--mark-read"); len(decode(t, out)) != 2 {
		t.Errorf("not listed again: %s", out)
	}
	if _, out, _ = f.run(context.Background(), "inbox", "--json"); len(decode(t, out)) != 0 {
		t.Errorf("--mark-read left: %s", out)
	}
}

func TestInbox_NoSession(t *testing.T) {
	f := newFixture(t)
	if code, _, errOut := f.run(context.Background(), "inbox"); code != ExitUsage || !strings.Contains(errOut, "--session") {
		t.Errorf("= %d %q", code, errOut)
	}
}

func TestWait_ReturnsUnreadAtOnce(t *testing.T) {
	f := newFixture(t)
	f.send(t, "--to", idParent, "--from", idChild, "done")
	start := time.Now()
	code, out, _ := f.run(context.Background(), "wait", "--session", idParent, "--json", "--mark-read")
	if code != 0 || len(decode(t, out)) != 1 || time.Since(start) > 2*time.Second {
		t.Fatalf("= %d %q after %s", code, out, time.Since(start))
	}
	if ms, _ := db.UnreadInbox(f.conn, idParent); len(ms) != 0 {
		t.Errorf("not marked read")
	}
}

// A send while wait is blocked wakes it through the trigger, well before the
// safety poll.
func TestWait_WakesOnSend(t *testing.T) {
	f := newFixture(t)
	defer func(d time.Duration) { SafetyPoll = d }(SafetyPoll)
	SafetyPoll = time.Minute
	type result struct {
		code int
		out  string
	}
	done := make(chan result, 1)
	go func() {
		code, out, _ := f.run(context.Background(), "wait", "--session", idParent, "--json")
		done <- result{code, out}
	}()
	time.Sleep(300 * time.Millisecond)
	f.send(t, "--to", idParent, "--from", idChild, "arrived")
	select {
	case r := <-done:
		if r.code != 0 || len(decode(t, r.out)) != 1 {
			t.Errorf("= %d %q", r.code, r.out)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("wait did not wake on send")
	}
}

func TestWait_FromFiltersSenders(t *testing.T) {
	f := newFixture(t)
	f.send(t, "--to", idParent, "--from", idChild, "from child")
	code, _, _ := f.run(context.Background(), "wait", "--session", idParent, "--from", "cccccccc", "--timeout", "300ms")
	if code != ExitTimeout {
		t.Fatalf("wait for another sender = %d, want timeout", code)
	}
	f.send(t, "--to", idParent, "--from", idChild2, "from child2")
	code, out, _ := f.run(context.Background(), "wait", "--session", idParent, "--from", "cccccccc", "--json", "--mark-read")
	ms := decode(t, out)
	if code != 0 || len(ms) != 1 || ms[0].Summary != "from child2" {
		t.Fatalf("= %d %s", code, out)
	}
	// The other sender's message stays unread.
	if left, _ := db.UnreadInbox(f.conn, idParent); len(left) != 1 || left[0].FromSessionID != idChild {
		t.Errorf("left unread: %+v", left)
	}
}

func TestWait_TimeoutPrintsNothing(t *testing.T) {
	f := newFixture(t)
	start := time.Now()
	code, out, errOut := f.run(context.Background(), "wait", "--session", idParent, "--timeout", "200ms")
	if code != ExitTimeout || out != "" || errOut != "" {
		t.Errorf("= %d %q %q", code, out, errOut)
	}
	if el := time.Since(start); el > 3*time.Second {
		t.Errorf("timeout took %s", el)
	}
}

func TestWait_Interrupted(t *testing.T) {
	f := newFixture(t)
	ctx, cancel := context.WithCancel(context.Background())
	go func() { time.Sleep(100 * time.Millisecond); cancel() }()
	if code, _, _ := f.run(ctx, "wait", "--session", idParent); code != ExitInterrupted {
		t.Errorf("= %d, want %d", code, ExitInterrupted)
	}
}

// Without a trigger directory (or inotify), wait still finds a message by
// polling.
func TestWait_PollFallback(t *testing.T) {
	f := newFixture(t)
	f.notifyDir = ""
	done := make(chan int, 1)
	go func() {
		code, _, _ := f.run(context.Background(), "wait", "--session", idParent, "--timeout", "10s")
		done <- code
	}()
	time.Sleep(200 * time.Millisecond)
	if _, err := db.SendInbox(f.conn, idParent, "", db.InboxReport, "x", ""); err != nil {
		t.Fatal(err)
	}
	select {
	case code := <-done:
		if code != 0 {
			t.Errorf("= %d", code)
		}
	case <-time.After(8 * time.Second):
		t.Fatal("poll fallback did not find the message")
	}
}

// An env id the ledger has no row for is used as it is by inbox and wait.
func TestInbox_UnknownEnvIDUsedAsIs(t *testing.T) {
	f := newFixture(t)
	const stranger = "99999999-1111-0000-0000-000000000000"
	f.env[claudeSessionEnv] = stranger
	if _, err := db.SendInbox(f.conn, stranger, "", db.InboxNote, "for a stranger", ""); err != nil {
		t.Fatal(err)
	}
	for _, cmd := range []string{"inbox", "wait"} {
		code, out, errOut := f.run(context.Background(), cmd, "--json")
		if code != 0 {
			t.Fatalf("%s = %d: %s", cmd, code, errOut)
		}
		if ms := decode(t, out); len(ms) != 1 || ms[0].ToSessionID != stranger {
			t.Errorf("%s: %+v", cmd, ms)
		}
	}
}

// failWriter fails every write.
type failWriter struct{}

func (failWriter) Write([]byte) (int, error) { return 0, errors.New("broken pipe") }

// Messages whose output could not be written stay unread.
func TestInbox_WriteFailureLeavesUnread(t *testing.T) {
	f := newFixture(t)
	f.send(t, "--to", idParent, "x")
	for _, asJSON := range []bool{false, true} {
		args := []string{"--session", idParent, "--mark-read"}
		if asJSON {
			args = append(args, "--json")
		}
		var errOut bytes.Buffer
		code := run(context.Background(), f.conn, "inbox", args, Env{
			Getenv: func(string) string { return "" }, Now: time.Now,
			NotifyDir: f.notifyDir, NewWatcher: notify.NewWatcher,
			Out: failWriter{}, Err: &errOut,
		})
		if code != 1 {
			t.Errorf("json=%v: exit %d, want 1", asJSON, code)
		}
		if ms, _ := db.UnreadInbox(f.conn, idParent); len(ms) != 1 {
			t.Errorf("json=%v: message marked read although it was not written", asJSON)
		}
	}
}

// When the watch cannot be set, wait says it polls.
func TestWait_FallbackNoticeOnStderr(t *testing.T) {
	f := newFixture(t)
	f.send(t, "--to", idParent, "x")
	var out, errOut bytes.Buffer
	code := run(context.Background(), f.conn, "wait", []string{"--session", idParent}, Env{
		Getenv: func(string) string { return "" }, Now: time.Now, NotifyDir: f.notifyDir,
		NewWatcher: func(string) (notify.Watcher, error) { return notify.PollWatcher{}, errors.New("no inotify") },
		Out:        &out, Err: &errOut,
	})
	if code != 0 || !strings.Contains(errOut.String(), "polling every") {
		t.Errorf("exit %d, stderr %q", code, errOut.String())
	}
}

func TestWait_BadFlags(t *testing.T) {
	f := newFixture(t)
	for _, args := range [][]string{
		{"--session", idParent, "--from", "abc"},
		{"--session", idParent, "--timeout", "-1s"},
		{"--session", idParent, "extra"},
	} {
		if code, _, _ := f.run(context.Background(), "wait", args...); code != ExitUsage {
			t.Errorf("%v = %d", args, code)
		}
	}
}

func TestFromSender(t *testing.T) {
	ms := []db.InboxMessage{{ID: 1, FromSessionID: idChild}, {ID: 2, FromSessionID: "bbbbbbbb"}, {ID: 3}, {ID: 4, FromSessionID: idChild2}}
	got := fromSender(ms, idChild)
	if len(got) != 2 || got[0].ID != 1 || got[1].ID != 2 {
		t.Errorf("full id: %+v", got)
	}
	if got := fromSender(ms, "bbbbbbbb"); len(got) != 2 {
		t.Errorf("prefix: %+v", got)
	}
}
