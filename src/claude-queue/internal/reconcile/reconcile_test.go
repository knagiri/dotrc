package reconcile

import (
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"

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

	live, err := db.LiveSessions(conn)
	if err != nil {
		t.Fatalf("LiveSessions: %v", err)
	}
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
	conn, err := db.Open(filepath.Join(t.TempDir(), "s.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	for _, q := range []string{
		"INSERT INTO sessions(session_id, kind, transcript_path) VALUES " +
			"('done-run-0000', 'background', '/cfg/x/projects/-x/done-run-0000.jsonl'), " +
			"('open-run-0000', 'background', '/cfg/x/projects/-x/open-run-0000.jsonl'), " +
			"('done-ia-00000', 'interactive', '/cfg/x/projects/-x/done-ia-00000.jsonl')",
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
		everyDir,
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
	}, everyDir, stop); err != nil {
		t.Fatal(err)
	}
	if called {
		t.Error("an open session was stopped")
	}

	conn = sweepFixture(t)
	res, err := sweep(conn, func() ([]string, error) { return nil, errors.New("roster down") }, everyDir, stop)
	if err == nil {
		t.Error("a sweep on an unreadable roster did not report an error")
	}
	if res.Closed != 0 {
		t.Errorf("a sweep on an unreadable roster closed %d row(s)", res.Closed)
	}
	if live, err := db.LiveSessions(conn); err != nil || len(live) != 3 {
		t.Errorf("rows left open after an unreadable roster = %v (%v), want all 3", live, err)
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
		everyDir,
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
	conn, err := db.Open(filepath.Join(t.TempDir(), "empty.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	reads := 0
	list := func() ([]string, error) { reads++; return nil, errors.New("must not be read") }
	if res, err := sweep(conn, list, everyDir, func(string) error { return nil }); err != nil || !reflect.DeepEqual(res, Result{}) || reads != 0 {
		t.Errorf("nothing tracked: res=%+v err=%v reads=%d; want zero Result, no error, no read", res, err, reads)
	}

	conn = sweepFixture(t)
	reads = 0
	list = func() ([]string, error) { reads++; return nil, nil }
	if _, err := sweep(conn, list, everyDir, func(string) error { return nil }); err != nil {
		t.Fatal(err)
	}
	if reads != 1 {
		t.Errorf("tracked sessions: roster read %d times, want once", reads)
	}
}

// everyDir accepts every transcript path, for the tests whose subject is not
// the config dir.
func everyDir(string) bool { return true }

// configDirFixture is a ledger of live rows that the roster does not list:
// one under the roster's config dir, one under another config dir and one
// with no transcript path recorded.
func configDirFixture(t *testing.T) *sql.DB {
	t.Helper()
	conn, err := db.Open(filepath.Join(t.TempDir(), "c.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	if _, err := conn.Exec(
		"INSERT INTO sessions(session_id, transcript_path) VALUES " +
			"('mine-gone', '/cfg/mine/projects/-x/mine-gone.jsonl'), " +
			"('other-alive', '/cfg/other/projects/-x/other-alive.jsonl'), " +
			"('no-path', NULL)",
	); err != nil {
		t.Fatal(err)
	}
	return conn
}

func liveIDsOf(t *testing.T, conn *sql.DB) []string {
	t.Helper()
	ids, err := db.LiveSessions(conn)
	if err != nil {
		t.Fatal(err)
	}
	return ids
}

// The roster can only rule on the rows of its own config dir: a row recorded
// under another config dir is alive or not regardless of this roster, so it
// must survive a sweep that does not list it, while a missing row of the
// roster's own dir is closed. The row with no transcript path stays live too.
func TestSweep_ClosesOnlyRowsOfTheRosterConfigDir(t *testing.T) {
	conn := configDirFixture(t)
	inMine := func(path string) bool { return strings.HasPrefix(path, "/cfg/mine/projects/") }
	res, err := sweep(conn,
		func() ([]string, error) { return []string{"unrelated"}, nil },
		inMine,
		func(string) error { t.Error("nothing is done, so nothing may be stopped"); return nil },
	)
	if err != nil {
		t.Fatal(err)
	}
	if res.Closed != 1 {
		t.Errorf("Closed = %d, want 1", res.Closed)
	}
	if got, want := liveIDsOf(t, conn), []string{"no-path", "other-alive"}; !reflect.DeepEqual(got, want) {
		t.Errorf("live after sweep = %v, want %v", got, want)
	}
}

// A row with no transcript path names no config dir, so it is never closed --
// even by a config dir test that would accept any path.
func TestSweep_KeepsRowsWithoutTranscriptPath(t *testing.T) {
	conn := configDirFixture(t)
	if _, err := conn.Exec("UPDATE sessions SET transcript_path = '' WHERE session_id = 'other-alive'"); err != nil {
		t.Fatal(err)
	}
	res, err := sweep(conn,
		func() ([]string, error) { return nil, nil },
		everyDir,
		func(string) error { return nil },
	)
	if err != nil {
		t.Fatal(err)
	}
	if res.Closed != 1 {
		t.Errorf("Closed = %d, want 1", res.Closed)
	}
	if got, want := liveIDsOf(t, conn), []string{"no-path", "other-alive"}; !reflect.DeepEqual(got, want) {
		t.Errorf("live after sweep = %v, want %v (NULL and empty paths kept)", got, want)
	}
}

// Sweep wires the roster and roster.TranscriptInConfigDir together. A fake
// `claude` on a PATH holding nothing else answers `agents --json` with an empty
// roster and fails everything else, so no real session is reached (the fixture
// has no done row, so stop is never called either).
func TestSweep_WiresTheConfigDirTest(t *testing.T) {
	bin := t.TempDir()
	script := "#!/bin/sh\nif [ \"$1\" = agents ] && [ \"$2\" = --json ]; then echo '[]'; exit 0; fi\nexit 1\n"
	if err := os.WriteFile(filepath.Join(bin, "claude"), []byte(script), 0o755); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", bin)
	t.Setenv("CLAUDE_CONFIG_DIR", "/cfg/mine")

	conn := configDirFixture(t)
	res, err := Sweep(conn)
	if err != nil {
		t.Fatal(err)
	}
	if res.Closed != 1 {
		t.Errorf("Closed = %d, want 1", res.Closed)
	}
	if got, want := liveIDsOf(t, conn), []string{"no-path", "other-alive"}; !reflect.DeepEqual(got, want) {
		t.Errorf("live after sweep = %v, want %v", got, want)
	}
}
