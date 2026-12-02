package reconcile

import (
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/knagiri/dotrc/src/claude-queue/internal/db"
	"github.com/knagiri/dotrc/src/claude-queue/internal/roster"
)

func TestToClose(t *testing.T) {
	cases := []struct {
		name    string
		tracked []string
		live    []string
		want    []string
	}{
		{
			name:    "roster lists every tracked session",
			tracked: []string{"a", "b"},
			live:    []string{"b", "a", "c"},
			want:    nil,
		},
		{
			name:    "sessions missing from the roster are closed, in tracked order",
			tracked: []string{"a", "b", "c"},
			live:    []string{"b"},
			want:    []string{"a", "c"},
		},
		{
			// The disappearance this whole package exists for: an empty roster
			// really does mean nothing is running, so everything tracked
			// closes. It is only an UNREADABLE roster that must not reach
			// here -- Sweep returns before calling ToClose in that case.
			name:    "an empty roster closes everything tracked",
			tracked: []string{"a", "b"},
			live:    []string{},
			want:    []string{"a", "b"},
		},
		{
			name:    "nothing tracked is a no-op",
			tracked: nil,
			live:    []string{"a"},
			want:    nil,
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := ToClose(tc.tracked, tc.live)
			if !reflect.DeepEqual(got, tc.want) {
				t.Errorf("ToClose(%v, %v) = %v, want %v", tc.tracked, tc.live, got, tc.want)
			}
		})
	}
}

// The ledger side of the sweep: rows named by ToClose must actually leave the
// queue view, and rows still on the roster must stay.
func TestTerminateSessionRemovesRowFromQueue(t *testing.T) {
	conn, err := db.Open(filepath.Join(t.TempDir(), "test.db"))
	if err != nil {
		t.Fatalf("Open: %v", err)
	}
	defer conn.Close()

	for _, id := range []string{"ghost", "alive", "alive-2"} {
		if _, err := conn.Exec("INSERT INTO sessions(session_id) VALUES (?)", id); err != nil {
			t.Fatalf("insert session %s: %v", id, err)
		}
		if _, err := conn.Exec(
			"INSERT INTO events(session_id, event_type, state) VALUES (?, 'Stop', 'idle_done')", id,
		); err != nil {
			t.Fatalf("insert event %s: %v", id, err)
		}
	}

	live := liveIDsOf(t, conn)
	closing := ToClose(live, []string{"alive", "alive-2"})
	if !reflect.DeepEqual(closing, []string{"ghost"}) {
		t.Fatalf("ToClose = %v, want [ghost]", closing)
	}
	for _, id := range closing {
		if err := db.TerminateSession(conn, id); err != nil {
			t.Fatalf("TerminateSession %s: %v", id, err)
		}
	}

	var remaining []string
	// The ghost stays in the view as gone -- its work is still open -- so only
	// the running rows are compared.
	qrows, err := conn.Query("SELECT session_id FROM queue WHERE effective_state != 'gone' ORDER BY session_id")
	if err != nil {
		t.Fatalf("query queue: %v", err)
	}
	defer qrows.Close()
	for qrows.Next() {
		var id string
		if err := qrows.Scan(&id); err != nil {
			t.Fatalf("scan: %v", err)
		}
		remaining = append(remaining, id)
	}
	if !reflect.DeepEqual(remaining, []string{"alive", "alive-2"}) {
		t.Errorf("queue after sweep = %v, want [alive alive-2]", remaining)
	}
}

// The projection Sweep feeds to ToClose. An agent without a session id has to be
// dropped rather than passed through as "": ToClose matches on equality, so a ""
// in the live set would spare any tracked row that also lost its id.
func TestSessionIDs(t *testing.T) {
	got := sessionIDs([]roster.Agent{
		{SessionID: "a", PID: 1},
		{SessionID: "", PID: 2},
		{SessionID: "b", PID: 3},
	})
	if !reflect.DeepEqual(got, []string{"a", "b"}) {
		t.Errorf("sessionIDs = %v, want [a b]", got)
	}
	if got := sessionIDs(nil); len(got) != 0 {
		t.Errorf("sessionIDs(nil) = %v, want empty", got)
	}
}

// sweepFixture is a ledger with one background session of each kind the stop
// pass must tell apart.
func sweepFixture(t *testing.T) *sql.DB {
	t.Helper()
	// The rows lie under the config dir, so the roster rules on them (so a
	// roster that cannot be read must close nothing, not trivially); and the
	// sweep's transcript lookup stays off the real config dir. <dir>/projects
	// does not exist, so the transcript step is skipped.
	dir := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", dir)
	tp := func(id string) string { return filepath.Join(dir, "projects", "-x", id+".jsonl") }
	conn, err := db.Open(filepath.Join(t.TempDir(), "s.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	for _, q := range []string{
		"INSERT INTO sessions(session_id, kind, transcript_path) VALUES " +
			"('done-run-0000', 'background', '" + tp("done-run-0000") + "'), " +
			"('open-run-0000', 'background', '" + tp("open-run-0000") + "'), " +
			"('done-ia-00000', 'interactive', '" + tp("done-ia-00000") + "')",
		"UPDATE sessions SET done_at = unixepoch() WHERE session_id IN ('done-run-0000', 'done-ia-00000')",
	} {
		if _, err := conn.Exec(q); err != nil {
			t.Fatal(err)
		}
	}
	return conn
}

func TestSweep_StopsDoneButRunningBackground(t *testing.T) {
	conn := sweepFixture(t)
	var stopped []string
	res, err := sweep(conn,
		func() ([]string, error) {
			return []string{"done-run-0000", "open-run-0000", "done-ia-00000"}, nil
		},
		func(id string) error { stopped = append(stopped, id); return nil },
	)
	if err != nil {
		t.Fatal(err)
	}
	if want := []string{"done-run-0000"}; !reflect.DeepEqual(stopped, want) {
		t.Errorf("stopped = %v, want %v", stopped, want)
	}
	if res.Stopped != 1 || res.Closed != 0 {
		t.Errorf("result = %+v, want Stopped 1, Closed 0", res)
	}
}

// Open work is never stopped, and neither is a done session the roster cannot
// vouch for: an unreadable roster is no evidence anything is running.
func TestSweep_DoesNotStopOpenSession(t *testing.T) {
	conn := sweepFixture(t)
	if _, err := conn.Exec("UPDATE sessions SET done_at = NULL WHERE session_id = 'done-run-0000'"); err != nil {
		t.Fatal(err)
	}
	called := false
	stop := func(string) error { called = true; return nil }
	if _, err := sweep(conn, func() ([]string, error) {
		return []string{"done-run-0000", "open-run-0000", "done-ia-00000"}, nil
	}, stop); err != nil {
		t.Fatal(err)
	}
	if called {
		t.Error("an open session was stopped")
	}

	conn = sweepFixture(t)
	res, err := sweep(conn, func() ([]string, error) { return nil, errors.New("roster down") }, stop)
	if err == nil {
		t.Error("a sweep on an unreadable roster did not report an error")
	}
	if res.Closed != 0 {
		t.Errorf("a sweep on an unreadable roster closed %d row(s)", res.Closed)
	}
	if live := liveIDsOf(t, conn); len(live) != 3 {
		t.Errorf("rows left open after an unreadable roster = %v, want all 3", live)
	}
	if called {
		t.Error("a session was stopped on an unreadable roster")
	}
}

// A failed stop is reported, not fatal: the session stays done and the next
// sweep tries again.
func TestSweep_StopFailureIsReported(t *testing.T) {
	conn := sweepFixture(t)
	res, err := sweep(conn,
		func() ([]string, error) {
			return []string{"done-run-0000", "open-run-0000", "done-ia-00000"}, nil
		},
		func(string) error { return errors.New("boom") },
	)
	if err != nil {
		t.Fatal(err)
	}
	if res.Stopped != 0 || len(res.StopErrors) != 1 {
		t.Errorf("result = %+v, want one stop error", res)
	}
}

// The roster costs a subprocess, so it is read only when something is tracked
// (and then exactly once).
func TestSweep_ReadsTheRosterOnlyWhenSomethingIsTracked(t *testing.T) {
	t.Setenv("CLAUDE_CONFIG_DIR", t.TempDir())
	conn, err := db.Open(filepath.Join(t.TempDir(), "empty.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	reads := 0
	list := func() ([]string, error) { reads++; return nil, errors.New("must not be read") }
	if res, err := sweep(conn, list, func(string) error { return nil }); err != nil || !reflect.DeepEqual(res, Result{}) || reads != 0 {
		t.Errorf("nothing tracked: res=%+v err=%v reads=%d; want zero Result, no error, no read", res, err, reads)
	}

	conn = sweepFixture(t)
	reads = 0
	list = func() ([]string, error) { reads++; return nil, nil }
	if _, err := sweep(conn, list, func(string) error { return nil }); err != nil {
		t.Fatal(err)
	}
	if reads != 1 {
		t.Errorf("tracked sessions: roster read %d times, want once", reads)
	}
}

// Ids shaped like real ones: delegates are linked by their 8-char prefix, and
// the transcript is looked up as <id>.jsonl.
const (
	idMissing = "aaaaaaaa-0000-0000-0000-000000000000" // gone, no transcript anywhere
	idChild   = "bbbbbbbb-0000-0000-0000-000000000000" // its delegate, gone, transcript on disk
	idAmbig   = "cccccccc-0000-0000-0000-000000000000" // gone, transcript in two project dirs
	idMoved   = "dddddddd-0000-0000-0000-000000000000" // gone, recorded path wrong, found elsewhere
	idWorking = "eeeeeeee-0000-0000-0000-000000000000" // running, no transcript
	idForeign = "ffffffff-0000-0000-0000-000000000000" // gone, recorded under another config dir
	idNoPath  = "99999999-0000-0000-0000-000000000000" // gone, no recorded path
)

// transcriptFixture is a ledger of gone and running sessions over a config
// dir of its own, which the sweep's transcript lookup reads.
func transcriptFixture(t *testing.T) (*sql.DB, string) {
	t.Helper()
	cfg := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", cfg)
	touch := func(rel string) string {
		p := filepath.Join(cfg, rel)
		if err := os.MkdirAll(filepath.Dir(p), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(p, nil, 0o644); err != nil {
			t.Fatal(err)
		}
		return p
	}
	child := touch("projects/-repo/" + idChild + ".jsonl")
	touch("projects/-a/" + idAmbig + ".jsonl")
	touch("projects/-b/" + idAmbig + ".jsonl")
	touch("projects/-repo/" + idMoved + ".jsonl")
	nowhere := func(id string) string { return filepath.Join(cfg, "projects", "-repo-sub", id+".jsonl") }

	conn, err := db.Open(filepath.Join(t.TempDir(), "t.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	for _, s := range []struct {
		id, transcript string
		gone           bool
	}{
		{idMissing, nowhere(idMissing), true},
		{idChild, child, true},
		{idAmbig, nowhere(idAmbig), true},
		{idMoved, nowhere(idMoved), true},
		{idWorking, nowhere(idWorking), false},
		{idForeign, filepath.Join(t.TempDir(), "projects", "-repo", idForeign+".jsonl"), true},
		{idNoPath, "", true},
	} {
		var term any
		if s.gone {
			term = 1
		}
		if _, err := conn.Exec("INSERT INTO sessions(session_id, transcript_path, kind, terminated_at, memo) VALUES (?, ?, 'interactive', ?, 'note')",
			s.id, s.transcript, term); err != nil {
			t.Fatal(err)
		}
		if _, err := conn.Exec("INSERT INTO events(session_id, event_type, state) VALUES (?, 'Stop', 'idle_done')", s.id); err != nil {
			t.Fatal(err)
		}
	}
	if err := db.LinkSession(conn, idChild[:8], idMissing, "", ""); err != nil {
		t.Fatal(err)
	}
	return conn, cfg
}

func doneIDs(t *testing.T, conn *sql.DB) []string {
	t.Helper()
	rows, err := conn.Query("SELECT session_id FROM sessions WHERE done_at IS NOT NULL ORDER BY session_id")
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var id string
		if err := rows.Scan(&id); err != nil {
			t.Fatal(err)
		}
		out = append(out, id)
	}
	return out
}

// Only a gone session whose transcript is established missing is marked done.
// An ambiguous one and one found under another project dir stay open, a
// running one stays open whatever its transcript says, one recorded outside
// this config dir or with no path is not judged, and the done does not cascade
// to the session's delegate. The memo is left as it was. done_at is the time of
// the sweep.
func TestSweep_DonesGoneSessionsWithoutTranscript(t *testing.T) {
	conn, _ := transcriptFixture(t)
	before := time.Now().Unix()
	res, err := sweep(conn, func() ([]string, error) { return []string{idWorking}, nil }, func(string) error { return nil })
	after := time.Now().Unix()
	if err != nil {
		t.Fatal(err)
	}
	var doneAt int64
	if err := conn.QueryRow("SELECT done_at FROM sessions WHERE session_id = ?", idMissing).Scan(&doneAt); err != nil {
		t.Fatal(err)
	}
	if doneAt < before || doneAt > after {
		t.Errorf("done_at = %d, want the sweep's time in [%d, %d]", doneAt, before, after)
	}
	if res.NoTranscript != 1 || res.Closed != 0 {
		t.Errorf("result = %+v, want NoTranscript 1, Closed 0", res)
	}
	if got, want := doneIDs(t, conn), []string{idMissing}; !reflect.DeepEqual(got, want) {
		t.Errorf("done = %v, want %v", got, want)
	}
	var memo sql.NullString
	if err := conn.QueryRow("SELECT memo FROM sessions WHERE session_id = ?", idMissing).Scan(&memo); err != nil || memo.String != "note" {
		t.Errorf("memo = %v (%v), want it kept", memo, err)
	}

	// A second sweep finds nothing more to do.
	if res, err := sweep(conn, func() ([]string, error) { return []string{idWorking}, nil }, func(string) error { return nil }); err != nil || res.NoTranscript != 0 {
		t.Errorf("second sweep: %+v, %v; want nothing marked", res, err)
	}
}

// The step reads no roster, so it runs when nothing is tracked and when the
// roster cannot be read. It judges only the sessions already gone when the sweep
// started: one closed by the same sweep is left for the next, since that close
// rests on one roster snapshot. A close can be undone by the session's next hook
// event and a done cannot, so a close is not promoted to done in the same sweep.
func TestSweep_DonesWithoutTranscriptBeforeTheRoster(t *testing.T) {
	conn, _ := transcriptFixture(t)
	for _, q := range []string{"DELETE FROM events WHERE session_id = ?", "DELETE FROM sessions WHERE session_id = ?"} {
		if _, err := conn.Exec(q, idWorking); err != nil {
			t.Fatal(err)
		}
	}
	list := func() ([]string, error) { return nil, errors.New("must not be read") }
	res, err := sweep(conn, list, func(string) error { return nil })
	if err != nil || res.NoTranscript != 1 {
		t.Errorf("nothing tracked: res=%+v err=%v; want one marked, no roster read", res, err)
	}

	// An unreadable roster is still an error, and the step has run.
	conn, _ = transcriptFixture(t)
	res, err = sweep(conn, func() ([]string, error) { return nil, errors.New("roster down") }, func(string) error { return nil })
	if err == nil || res.NoTranscript != 1 || res.Closed != 0 {
		t.Errorf("roster down: res=%+v err=%v; want the error, one marked, none closed", res, err)
	}

	// A session this sweep closes is not marked in it; the next sweep does.
	conn, _ = transcriptFixture(t)
	empty := func() ([]string, error) { return nil, nil }
	res, err = sweep(conn, empty, func(string) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	if res.Closed != 1 || res.NoTranscript != 1 {
		t.Errorf("result = %+v, want the running session closed and only the already-gone one marked", res)
	}
	if got, want := doneIDs(t, conn), []string{idMissing}; !reflect.DeepEqual(got, want) {
		t.Errorf("done = %v, want %v", got, want)
	}
	res, err = sweep(conn, empty, func(string) error { return nil })
	if err != nil || res.NoTranscript != 1 {
		t.Errorf("next sweep: res=%+v err=%v; want the closed one marked now", res, err)
	}
	if got, want := doneIDs(t, conn), []string{idMissing, idWorking}; !reflect.DeepEqual(got, want) {
		t.Errorf("done = %v, want %v", got, want)
	}
}

// A lookup that failed is not absence: the row stays open.
func TestSweep_UnknownLookupIsNotDone(t *testing.T) {
	conn, cfg := transcriptFixture(t)
	projects := filepath.Join(cfg, "projects")
	if err := os.Chmod(projects, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(projects, 0o755) })
	if _, err := os.ReadDir(projects); err == nil {
		t.Skip("projects dir stays readable (running as root?)")
	}
	res, err := sweep(conn, func() ([]string, error) { return []string{idWorking}, nil }, func(string) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	if res.NoTranscript != 0 {
		t.Errorf("NoTranscript = %d, want 0 for an unreadable projects dir", res.NoTranscript)
	}
	if got := doneIDs(t, conn); len(got) != 0 {
		t.Errorf("done = %v, want none", got)
	}
}

// A failure of the transcript step is its own error: the closes the same sweep
// made are still reported, and the sweep itself does not fail.
func TestSweep_TranscriptStepFailureKeepsTheOtherCounts(t *testing.T) {
	conn, _ := transcriptFixture(t)
	if _, err := conn.Exec("CREATE TRIGGER no_done BEFORE UPDATE OF done_at ON sessions BEGIN SELECT RAISE(ABORT, 'boom'); END"); err != nil {
		t.Fatal(err)
	}
	res, err := sweep(conn, func() ([]string, error) { return nil, nil }, func(string) error { return nil })
	if err != nil {
		t.Fatalf("sweep error = %v, want the step's failure kept out of it", err)
	}
	if res.NoTranscriptErr == nil || res.Closed != 1 {
		t.Errorf("result = %+v, want NoTranscriptErr set and the close reported", res)
	}
}

// With no <config dir>/projects the step is skipped: the recorded paths point
// under a directory that is gone, which is an environment fault, not the absence
// of each session's transcript.
func TestSweep_NoProjectsDirIsNotDone(t *testing.T) {
	conn, cfg := transcriptFixture(t)
	if err := os.RemoveAll(filepath.Join(cfg, "projects")); err != nil {
		t.Fatal(err)
	}
	res, err := sweep(conn, func() ([]string, error) { return []string{idWorking}, nil }, func(string) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	if res.NoTranscript != 0 || res.NoTranscriptErr != nil {
		t.Errorf("result = %+v, want the step skipped", res)
	}
	if got := doneIDs(t, conn); len(got) != 0 {
		t.Errorf("done = %v, want none", got)
	}
}

// A reopen clears only done_at, so while the transcript stays missing the next
// sweep marks the session done again, at the later time.
func TestSweep_ReopenedWithoutTranscriptIsDoneAgain(t *testing.T) {
	conn, _ := transcriptFixture(t)
	live := func() ([]string, error) { return []string{idWorking}, nil }
	if _, err := sweep(conn, live, func(string) error { return nil }); err != nil {
		t.Fatal(err)
	}
	// Age the first done so the second is distinguishable.
	if _, err := conn.Exec("UPDATE sessions SET done_at = 1 WHERE session_id = ?", idMissing); err != nil {
		t.Fatal(err)
	}
	if ok, err := db.Reopen(conn, idMissing); err != nil || !ok {
		t.Fatalf("reopen: ok=%v err=%v", ok, err)
	}
	if got := doneIDs(t, conn); len(got) != 0 {
		t.Fatalf("done after reopen = %v, want none", got)
	}
	res, err := sweep(conn, live, func(string) error { return nil })
	if err != nil || res.NoTranscript != 1 {
		t.Fatalf("second sweep: %+v, %v; want the session marked again", res, err)
	}
	var doneAt int64
	if err := conn.QueryRow("SELECT done_at FROM sessions WHERE session_id = ?", idMissing).Scan(&doneAt); err != nil || doneAt <= 1 {
		t.Errorf("done_at = %d (%v), want the second sweep's time", doneAt, err)
	}
}

// A failure part-way still reports the rows already marked, next to the error.
func TestSweep_TranscriptStepFailurePartWayKeepsCount(t *testing.T) {
	conn, _ := transcriptFixture(t)
	const idMissing2 = "00000000-0000-0000-0000-000000000000" // sorts before idMissing
	cfg := os.Getenv("CLAUDE_CONFIG_DIR")
	if _, err := conn.Exec("INSERT INTO sessions(session_id, transcript_path, kind, terminated_at) VALUES (?, ?, 'interactive', 1)",
		idMissing2, filepath.Join(cfg, "projects", "-repo-sub", idMissing2+".jsonl")); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec("INSERT INTO events(session_id, event_type, state) VALUES (?, 'Stop', 'idle_done')", idMissing2); err != nil {
		t.Fatal(err)
	}
	// GoneOpen is ordered by session_id: idMissing2 is marked, idMissing fails.
	if _, err := conn.Exec("CREATE TRIGGER second_fails BEFORE UPDATE OF done_at ON sessions WHEN NEW.session_id = '" + idMissing + "' BEGIN SELECT RAISE(ABORT, 'boom'); END"); err != nil {
		t.Fatal(err)
	}
	res, err := sweep(conn, func() ([]string, error) { return []string{idWorking}, nil }, func(string) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	if res.NoTranscript != 1 || res.NoTranscriptErr == nil {
		t.Errorf("result = %+v, want NoTranscript 1 and NoTranscriptErr set", res)
	}
	if got, want := doneIDs(t, conn), []string{idMissing2}; !reflect.DeepEqual(got, want) {
		t.Errorf("done = %v, want %v", got, want)
	}
}

// configDirFixture is a ledger of live rows that the roster does not list, run
// from a temporary config dir: one under that config dir, one under another
// config dir, one with a NULL transcript path and one with an empty one.
// <config dir>/projects does not exist, so the transcript step is skipped.
func configDirFixture(t *testing.T) *sql.DB {
	t.Helper()
	dir := t.TempDir()
	other := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", dir)
	conn, err := db.Open(filepath.Join(t.TempDir(), "c.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	if _, err := conn.Exec(
		"INSERT INTO sessions(session_id, transcript_path) VALUES " +
			"('mine-gone', '" + filepath.Join(dir, "projects", "-x", "mine-gone.jsonl") + "'), " +
			"('other-alive', '" + filepath.Join(other, "projects", "-x", "other-alive.jsonl") + "'), " +
			"('null-path', NULL), " +
			"('empty-path', '')",
	); err != nil {
		t.Fatal(err)
	}
	return conn
}

func liveIDsOf(t *testing.T, conn *sql.DB) []string {
	t.Helper()
	rows, err := db.LiveTranscripts(conn)
	if err != nil {
		t.Fatal(err)
	}
	ids := make([]string, 0, len(rows))
	for _, r := range rows {
		ids = append(ids, r.SessionID)
	}
	return ids
}

// The roster can only rule on the rows of its own config dir: a row recorded
// under another config dir is alive or not regardless of this roster, so it
// must survive a sweep that does not list it, while a missing row of the
// roster's own dir is closed. A row with no transcript path (NULL or empty)
// names no config dir and stays live too.
func TestSweep_ClosesOnlyRowsOfTheRosterConfigDir(t *testing.T) {
	conn := configDirFixture(t)
	res, err := sweep(conn,
		func() ([]string, error) { return []string{"unrelated"}, nil },
		func(string) error { t.Error("nothing is done, so nothing may be stopped"); return nil },
	)
	if err != nil {
		t.Fatal(err)
	}
	if res.Closed != 1 {
		t.Errorf("Closed = %d, want 1", res.Closed)
	}
	if got, want := liveIDsOf(t, conn), []string{"empty-path", "null-path", "other-alive"}; !reflect.DeepEqual(got, want) {
		t.Errorf("live after sweep = %v, want %v", got, want)
	}
}

// Sweep wires the roster and the config dir test together. A fake `claude` on
// a PATH holding nothing else answers `agents --json` with an empty roster and
// fails everything else, so no real session is reached (the fixture has no
// done row, so stop is never called either).
func TestSweep_WiresTheRoster(t *testing.T) {
	bin := t.TempDir()
	script := "#!/bin/sh\nif [ \"$1\" = agents ] && [ \"$2\" = --json ]; then echo '[]'; exit 0; fi\nexit 1\n"
	if err := os.WriteFile(filepath.Join(bin, "claude"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin)

	conn := configDirFixture(t)
	res, err := Sweep(conn)
	if err != nil {
		t.Fatal(err)
	}
	if res.Closed != 1 {
		t.Errorf("Closed = %d, want 1", res.Closed)
	}
	if got, want := liveIDsOf(t, conn), []string{"empty-path", "null-path", "other-alive"}; !reflect.DeepEqual(got, want) {
		t.Errorf("live after sweep = %v, want %v", got, want)
	}
}

// The stop step does not look at transcript paths: a done background session
// the roster lists is stopped whatever its path says (NULL, or another config
// dir), because the roster listing it is the evidence it is reachable here.
func TestSweep_StopsListedDoneRowsRegardlessOfTranscriptPath(t *testing.T) {
	conn := sweepFixture(t)
	other := t.TempDir()
	if _, err := conn.Exec(
		"INSERT INTO sessions(session_id, kind, transcript_path, done_at) VALUES " +
			"('null-bg-00000', 'background', NULL, unixepoch()), " +
			"('other-bg-0000', 'background', '" + filepath.Join(other, "projects", "-x", "other-bg-0000.jsonl") + "', unixepoch())",
	); err != nil {
		t.Fatal(err)
	}
	var stopped []string
	res, err := sweep(conn,
		func() ([]string, error) { return []string{"null-bg-00000", "other-bg-0000"}, nil },
		func(id string) error { stopped = append(stopped, id); return nil },
	)
	if err != nil {
		t.Fatal(err)
	}
	slices.Sort(stopped)
	if want := []string{"null-bg-00000", "other-bg-0000"}; !reflect.DeepEqual(stopped, want) || res.Stopped != 2 {
		t.Errorf("stopped = %v, Stopped = %d; want %v, 2", stopped, res.Stopped, want)
	}
}

// With no resolvable config dir the roster can rule on no row, so a sweep
// closes nothing even for rows the roster does not list.
func TestSweep_UnresolvableConfigDirClosesNothing(t *testing.T) {
	conn := configDirFixture(t)
	t.Setenv("CLAUDE_CONFIG_DIR", "")
	t.Setenv("HOME", "")
	if _, err := roster.ConfigDir(); err == nil {
		t.Skip("config dir resolves without HOME on this platform")
	}
	res, err := sweep(conn,
		func() ([]string, error) { return nil, nil },
		func(string) error { return nil },
	)
	if err != nil {
		t.Fatal(err)
	}
	if res.Closed != 0 {
		t.Errorf("Closed = %d, want 0", res.Closed)
	}
	if got := liveIDsOf(t, conn); len(got) != 4 {
		t.Errorf("live after sweep = %v, want all 4", got)
	}
}

// reviveFixture is a ledger in which every row is gone (so nothing is tracked
// and only the revive step can need the roster), run from a temporary config
// dir. Each row's events are listed oldest first, with created_at 100, 200, ...
// <config dir>/projects does not exist, so the transcript step is skipped.
func reviveFixture(t *testing.T) *sql.DB {
	t.Helper()
	dir := t.TempDir()
	other := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", dir)
	conn, err := db.Open(filepath.Join(t.TempDir(), "r.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	mine := func(id string) any { return filepath.Join(dir, "projects", "-x", id+".jsonl") }
	for _, s := range []struct {
		id     string
		path   any
		events []string // event_type:state
	}{
		{"forced-listed", mine("forced-listed"), []string{"UserPromptSubmit:working", "Stop:idle_done", "ForcedEnd:ended"}},
		{"ended-listed", mine("ended-listed"), []string{"Stop:idle_done", "SessionEnd:ended"}},
		{"other-dir", filepath.Join(other, "projects", "-x", "other-dir.jsonl"), []string{"Stop:idle_done", "ForcedEnd:ended"}},
		{"empty-path", "", []string{"Stop:idle_done", "ForcedEnd:ended"}},
		{"null-path", nil, []string{"Stop:idle_done", "ForcedEnd:ended"}},
		{"forced-unlisted", mine("forced-unlisted"), []string{"Stop:idle_done", "ForcedEnd:ended"}},
		{"forced-twice", mine("forced-twice"), []string{"Stop:idle_done", "ForcedEnd:ended", "UserPromptSubmit:working", "ForcedEnd:ended", "ForcedEnd:ended"}},
		{"only-forced", mine("only-forced"), []string{"ForcedEnd:ended"}},
	} {
		if _, err := conn.Exec("INSERT INTO sessions(session_id, transcript_path, kind, terminated_at) VALUES (?, ?, 'interactive', 1)", s.id, s.path); err != nil {
			t.Fatal(err)
		}
		for i, e := range s.events {
			typ, state, _ := strings.Cut(e, ":")
			if _, err := conn.Exec("INSERT INTO events(session_id, event_type, state, created_at) VALUES (?, ?, ?, ?)", s.id, typ, state, 100*(i+1)); err != nil {
				t.Fatal(err)
			}
		}
	}
	return conn
}

// reviveListed is a roster listing every row of reviveFixture but forced-unlisted.
func reviveListed() ([]string, error) {
	return []string{"forced-listed", "ended-listed", "other-dir", "empty-path", "null-path", "forced-twice", "only-forced"}, nil
}

func eventTypes(t *testing.T, conn *sql.DB, id string) []string {
	t.Helper()
	rows, err := conn.Query("SELECT event_type FROM events WHERE session_id = ? ORDER BY id", id)
	if err != nil {
		t.Fatal(err)
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			t.Fatal(err)
		}
		out = append(out, s)
	}
	return out
}

// A row gone through a ForcedEnd, under this config dir and on the roster, is
// put back as it was before the ForcedEnd: the trailing ForcedEnd events are
// gone, terminated_at is cleared, and the queue view shows its earlier state
// and activity time. Rows that ended through SessionEnd, that belong to another
// config dir or name none, that the roster does not list, or that have no event
// but ForcedEnds to fall back to, stay as they were. The roster is read even
// though nothing is tracked.
func TestSweep_RevivesForcedEndedRowsTheRosterLists(t *testing.T) {
	conn := reviveFixture(t)
	reads := 0
	res, err := sweep(conn,
		func() ([]string, error) { reads++; return reviveListed() },
		func(string) error { t.Error("nothing is done, so nothing may be stopped"); return nil },
	)
	if err != nil {
		t.Fatal(err)
	}
	if reads != 1 {
		t.Errorf("roster read %d times, want once", reads)
	}
	if want := []string{"forced-listed", "forced-twice"}; !reflect.DeepEqual(res.Revived, want) || res.Closed != 0 {
		t.Errorf("result = %+v, want Revived %v and nothing closed", res, want)
	}
	if got, want := res.RevivedShort(), []string{"forced-l", "forced-t"}; !reflect.DeepEqual(got, want) {
		t.Errorf("RevivedShort = %v, want %v", got, want)
	}
	if got, want := liveIDsOf(t, conn), []string{"forced-listed", "forced-twice"}; !reflect.DeepEqual(got, want) {
		t.Errorf("live after sweep = %v, want %v", got, want)
	}

	for _, c := range []struct {
		id         string
		events     []string
		state      string
		activityAt int64
	}{
		{"forced-listed", []string{"UserPromptSubmit", "Stop"}, "idle_done", 200},
		// Only the ForcedEnds after the last real event go; an earlier one,
		// followed by the session's own event, stays.
		{"forced-twice", []string{"Stop", "ForcedEnd", "UserPromptSubmit"}, "working", 300},
		{"ended-listed", []string{"Stop", "SessionEnd"}, "gone", 100},
		{"other-dir", []string{"Stop", "ForcedEnd"}, "gone", 100},
		{"empty-path", []string{"Stop", "ForcedEnd"}, "gone", 100},
		{"null-path", []string{"Stop", "ForcedEnd"}, "gone", 100},
		{"forced-unlisted", []string{"Stop", "ForcedEnd"}, "gone", 100},
		{"only-forced", []string{"ForcedEnd"}, "gone", 100},
	} {
		if got := eventTypes(t, conn, c.id); !reflect.DeepEqual(got, c.events) {
			t.Errorf("%s: events = %v, want %v", c.id, got, c.events)
		}
		var state string
		var activityAt int64
		if err := conn.QueryRow("SELECT effective_state, activity_at FROM queue WHERE session_id = ?", c.id).Scan(&state, &activityAt); err != nil {
			t.Errorf("%s: queue row: %v", c.id, err)
			continue
		}
		if state != c.state || activityAt != c.activityAt {
			t.Errorf("%s: effective_state, activity_at = %s, %d; want %s, %d", c.id, state, activityAt, c.state, c.activityAt)
		}
	}

	// A second sweep finds nothing more to revive.
	if res, err := sweep(conn, reviveListed, func(string) error { return nil }); err != nil || len(res.Revived) != 0 {
		t.Errorf("second sweep: %+v, %v; want nothing revived", res, err)
	}
}

// A done row gone through a ForcedEnd is not revived even when the roster lists
// it: a /clear's sibling end marks the row done, and reviving it would hand a
// background row to the stop step (done but running) while its process is
// still there. Two sweeps in a row stop nothing and leave the row as it was.
func TestSweep_DoneForcedEndedRowIsNotRevived(t *testing.T) {
	conn := reviveFixture(t)
	if _, err := conn.Exec("UPDATE sessions SET done_at = 42, kind = 'background' WHERE session_id = 'forced-listed'"); err != nil {
		t.Fatal(err)
	}
	for i := range 2 {
		res, err := sweep(conn, reviveListed, func(id string) error { t.Errorf("sweep %d stopped %s", i, id); return nil })
		if err != nil {
			t.Fatal(err)
		}
		if slices.Contains(res.Revived, "forced-listed") {
			t.Errorf("sweep %d: Revived = %v, want forced-listed left gone", i, res.Revived)
		}
	}
	var doneAt int64
	var terminated sql.NullInt64
	if err := conn.QueryRow("SELECT done_at, terminated_at FROM sessions WHERE session_id = 'forced-listed'").Scan(&doneAt, &terminated); err != nil {
		t.Fatal(err)
	}
	if doneAt != 42 || !terminated.Valid {
		t.Errorf("done_at, terminated_at = %d, %v; want 42 and still set", doneAt, terminated)
	}
	if got, want := eventTypes(t, conn, "forced-listed"), []string{"UserPromptSubmit", "Stop", "ForcedEnd"}; !reflect.DeepEqual(got, want) {
		t.Errorf("events = %v, want %v", got, want)
	}
	// Revive checks it again in its write, for a row marked done after the
	// candidates were read.
	if ok, err := db.Revive(conn, "forced-listed"); err != nil || ok {
		t.Errorf("Revive on a done row = %v, %v; want false, nil", ok, err)
	}
}

// An unreadable roster revives nothing and is an error, like it closes nothing.
func TestSweep_UnreadableRosterRevivesNothing(t *testing.T) {
	conn := reviveFixture(t)
	res, err := sweep(conn, func() ([]string, error) { return nil, errors.New("roster down") }, func(string) error { return nil })
	if err == nil {
		t.Error("a sweep on an unreadable roster did not report an error")
	}
	if len(res.Revived) != 0 {
		t.Errorf("Revived = %v, want none", res.Revived)
	}
	if got := liveIDsOf(t, conn); len(got) != 0 {
		t.Errorf("live after sweep = %v, want none", got)
	}
	if got, want := eventTypes(t, conn, "forced-listed"), []string{"UserPromptSubmit", "Stop", "ForcedEnd"}; !reflect.DeepEqual(got, want) {
		t.Errorf("events = %v, want %v", got, want)
	}
}

// Revive's guard is part of its write: a session whose own event came in after
// the candidates were read (here a SessionEnd) is not revived.
func TestRevive_RechecksTheLatestEvent(t *testing.T) {
	conn := reviveFixture(t)
	if _, err := conn.Exec("INSERT INTO events(session_id, event_type, state) VALUES ('forced-listed', 'SessionEnd', 'ended')"); err != nil {
		t.Fatal(err)
	}
	ok, err := db.Revive(conn, "forced-listed")
	if err != nil || ok {
		t.Errorf("Revive = %v, %v; want false, nil", ok, err)
	}
	if got := liveIDsOf(t, conn); len(got) != 0 {
		t.Errorf("live = %v, want none", got)
	}
}

// The candidates are the open rows whose latest event is a ForcedEnd, whatever
// their path; a row that ended through SessionEnd is not one. (Revive checks
// the same again, so this is tested on its own.)
func TestForcedGone(t *testing.T) {
	conn := reviveFixture(t)
	if _, err := conn.Exec("UPDATE sessions SET terminated_at = NULL WHERE session_id = 'forced-unlisted'"); err != nil {
		t.Fatal(err)
	}
	// A done row is not a candidate (see db.ForcedGone).
	if _, err := conn.Exec("UPDATE sessions SET done_at = 42 WHERE session_id = 'other-dir'"); err != nil {
		t.Fatal(err)
	}
	got, err := db.ForcedGone(conn)
	if err != nil {
		t.Fatal(err)
	}
	var ids []string
	for _, g := range got {
		ids = append(ids, g.SessionID)
	}
	if want := []string{"empty-path", "forced-listed", "forced-twice", "null-path", "only-forced"}; !reflect.DeepEqual(ids, want) {
		t.Errorf("ForcedGone = %v, want %v", ids, want)
	}
}

// addTracked adds live (not terminated) rows under the fixture's config dir.
func addTracked(t *testing.T, conn *sql.DB, kind string, done bool, ids ...string) {
	t.Helper()
	dir := os.Getenv("CLAUDE_CONFIG_DIR")
	for _, id := range ids {
		doneAt := "NULL"
		if done {
			doneAt = "unixepoch()"
		}
		if _, err := conn.Exec(
			"INSERT INTO sessions(session_id, transcript_path, kind, done_at) VALUES (?, ?, ?, "+doneAt+")",
			id, filepath.Join(dir, "projects", "-x", id+".jsonl"), kind); err != nil {
			t.Fatal(err)
		}
	}
}

// A close and a revive in one sweep: the tracked row the roster does not list
// is closed, the ForcedEnd-gone row it lists is revived, and the roster is read
// once for both.
func TestSweep_ClosesAndRevivesAgainstOneRosterRead(t *testing.T) {
	conn := reviveFixture(t)
	addTracked(t, conn, "interactive", false, "tracked-missing")
	reads := 0
	res, err := sweep(conn,
		func() ([]string, error) { reads++; return []string{"forced-listed"}, nil },
		func(string) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	if res.Closed != 1 || !reflect.DeepEqual(res.Revived, []string{"forced-listed"}) || reads != 1 {
		t.Errorf("Closed=%d Revived=%v reads=%d; want 1, [forced-listed], 1", res.Closed, res.Revived, reads)
	}
}

// A failing revive is recorded and the rest of the sweep stands: the close, the
// stop and the revives of the other rows are still reported.
func TestSweep_ReviveFailureKeepsTheRest(t *testing.T) {
	conn := reviveFixture(t)
	addTracked(t, conn, "interactive", false, "tracked-missing")
	addTracked(t, conn, "background", true, "done-bg")
	if _, err := conn.Exec(`CREATE TRIGGER no_revive BEFORE UPDATE OF terminated_at ON sessions
		WHEN NEW.terminated_at IS NULL AND NEW.session_id = 'forced-listed'
		BEGIN SELECT RAISE(ABORT, 'boom'); END`); err != nil {
		t.Fatal(err)
	}
	var stopped []string
	res, err := sweep(conn,
		func() ([]string, error) { return append(reviveListed2(), "done-bg"), nil },
		func(id string) error { stopped = append(stopped, id); return nil })
	if err != nil {
		t.Fatalf("a revive failure failed the sweep: %v", err)
	}
	if len(res.ReviveErrors) != 1 || !strings.Contains(res.ReviveErrors[0], "boom") {
		t.Errorf("ReviveErrors = %v, want one mentioning boom", res.ReviveErrors)
	}
	if res.Closed != 1 || res.Stopped != 1 || !reflect.DeepEqual(stopped, []string{"done-bg"}) {
		t.Errorf("Closed=%d Stopped=%d stopped=%v; want 1, 1, [done-bg]", res.Closed, res.Stopped, stopped)
	}
	// forced-twice sorts after the failing row and is still revived.
	if !reflect.DeepEqual(res.Revived, []string{"forced-twice"}) {
		t.Errorf("Revived = %v, want [forced-twice]", res.Revived)
	}
}

func reviveListed2() []string {
	ids, _ := reviveListed()
	return ids
}

// A ForcedEnd-gone row of another config dir is no reason to read the roster.
func TestSweep_ForeignForcedRowAloneDoesNotReadTheRoster(t *testing.T) {
	conn := reviveFixture(t)
	// Keep only the rows another config dir, no path or a SessionEnd explains.
	keep := "('other-dir', 'empty-path', 'null-path', 'ended-listed')"
	for _, q := range []string{
		"DELETE FROM events WHERE session_id NOT IN " + keep,
		"DELETE FROM sessions WHERE session_id NOT IN " + keep,
	} {
		if _, err := conn.Exec(q); err != nil {
			t.Fatal(err)
		}
	}
	reads := 0
	res, err := sweep(conn, func() ([]string, error) { reads++; return reviveListed() }, func(string) error { return nil })
	if err != nil || reads != 0 || len(res.Revived) != 0 {
		t.Errorf("err=%v reads=%d Revived=%v; want no error, no read, nothing revived", err, reads, res.Revived)
	}
}

func TestRevivedSummary(t *testing.T) {
	if got := (Result{}).RevivedSummary(); got != "" {
		t.Errorf("empty = %q, want empty", got)
	}
	got := Result{Revived: []string{"abcdef01-2345", "xyz"}}.RevivedSummary()
	if want := "revived 2 session(s) the `claude agents` listing has: abcdef01 xyz"; got != want {
		t.Errorf("summary = %q, want %q", got, want)
	}
}
