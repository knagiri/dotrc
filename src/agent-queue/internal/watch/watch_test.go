package watch

import (
	"bytes"
	"database/sql"
	"errors"
	"io"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/hibernate"
	"github.com/knagiri/dotrc/src/agent-queue/internal/reconcile"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
)

var now = time.Unix(1_800_000_000, 0)

// ledger holds two running sessions idle for 3h: one the roster reports idle,
// one it reports busy.
func ledger(t *testing.T) *sql.DB {
	t.Helper()
	conn, err := db.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { conn.Close() })
	for _, id := range []string{"idleidle-1", "busybusy-1"} {
		if _, err := conn.Exec("INSERT INTO sessions(session_id, transcript_path) VALUES (?, '/t.jsonl')", id); err != nil {
			t.Fatal(err)
		}
		if _, err := conn.Exec("INSERT INTO events(session_id, event_type, state, created_at) VALUES (?, 'Stop', 'idle_done', ?)", id, now.Unix()-3*3600); err != nil {
			t.Fatal(err)
		}
	}
	return conn
}

type calls struct {
	sweeps    int
	prWatches int
	prRefs    int
	resumed   map[string]bool
	// inboxWatches counts the inbox watch's calls, inboxSaw is the resumed
	// set it was handed, and inboxWakes is what it adds to it.
	inboxWatches int
	inboxSaw     map[string]bool
	inboxWakes   []string
	hibernated   []string
	checked      []string
}

func (c *calls) deps(hibernateErr error) Deps {
	return Deps{
		Sweep: func(*sql.DB) (reconcile.Result, error) {
			c.sweeps++
			return reconcile.Result{Closed: 1}, nil
		},
		List: func() ([]roster.Agent, error) {
			return []roster.Agent{
				{SessionID: "idleidle-1", PID: 1 << 30, Kind: roster.KindBackground, Status: roster.StatusIdle},
				{SessionID: "busybusy-1", PID: 1 << 30, Kind: roster.KindBackground, Status: "busy"},
			}, nil
		},
		LastTurnSendsMessage: func(string) (bool, error) { return false, nil },
		Hibernate: func(cand hibernate.Candidate) error {
			c.hibernated = append(c.hibernated, cand.SessionID)
			return hibernateErr
		},
		Check: func(cand hibernate.Candidate) error {
			c.checked = append(c.checked, cand.SessionID)
			return hibernateErr
		},
		PRWatch: func(*sql.DB, time.Time, time.Duration, io.Writer) map[string]bool {
			c.prWatches++
			return c.resumed
		},
		InboxWatch: func(_ *sql.DB, _ time.Time, resumed map[string]bool, _ io.Writer) {
			c.inboxWatches++
			c.inboxSaw = map[string]bool{}
			for id := range resumed {
				c.inboxSaw[id] = true
			}
			for _, id := range c.inboxWakes {
				resumed[id] = true
			}
		},
		PRRefs: func(*sql.DB, io.Writer) { c.prRefs++ },
		Now:    func() time.Time { return now },
	}
}

// The reconcile and the stop both land on the stubs on the pass's own path,
// which is what lets the dry-run test below trust a zero count.
func TestWatch_StubsCatchEveryEffect(t *testing.T) {
	c := &calls{}
	var out bytes.Buffer
	Pass(ledger(t), Options{Idle: 2 * time.Hour}, c.deps(nil), &out)
	if c.sweeps != 1 || c.prWatches != 1 || c.prRefs != 1 || len(c.hibernated) != 1 || c.hibernated[0] != "idleidle-1" {
		t.Fatalf("sweeps = %d, PR watches = %d, PR refs = %d, hibernated = %v; output:\n%s", c.sweeps, c.prWatches, c.prRefs, c.hibernated, &out)
	}
	for _, want := range []string{"reconcile: closed 1", "hibernated idleidle (background, idle 3h)", "skipped busybusy: status in the `claude agents` listing is \"busy\""} {
		if !strings.Contains(out.String(), want) {
			t.Errorf("output lacks %q:\n%s", want, &out)
		}
	}
}

// The transcript step's outcome is reported whether or not the roster could be
// read, under messages that name the step; a roster failure is reported as the
// close/stop part failing.
func TestWatch_ReportsTranscriptStepOutcome(t *testing.T) {
	run := func(res reconcile.Result, err error) string {
		c := &calls{}
		d := c.deps(nil)
		d.Sweep = func(*sql.DB) (reconcile.Result, error) { return res, err }
		var out bytes.Buffer
		Pass(ledger(t), Options{Idle: 2 * time.Hour}, d, &out)
		return out.String()
	}
	got := run(reconcile.Result{NoTranscript: 2}, errors.New("roster down"))
	for _, want := range []string{"reconcile: done 2 session(s) with no transcript", "reconcile: close/stop/revive failed: roster down"} {
		if !strings.Contains(got, want) {
			t.Errorf("output lacks %q:\n%s", want, got)
		}
	}
	got = run(reconcile.Result{Revived: []string{"aaaaaaaa-0000", "bbbbbbbb-0000"}}, nil)
	if !strings.Contains(got, "reconcile: revived 2 session(s) the `claude agents` listing has: aaaaaaaa bbbbbbbb") {
		t.Errorf("revived sessions not reported by short id:\n%s", got)
	}
	got = run(reconcile.Result{NoTranscriptErr: errors.New("boom")}, nil)
	if !strings.Contains(got, "reconcile: marking sessions with no transcript done failed: boom") {
		t.Errorf("step failure not reported:\n%s", got)
	}
}

func TestWatch_DryRunStopsNothing(t *testing.T) {
	c := &calls{}
	var out bytes.Buffer
	Pass(ledger(t), Options{Idle: 2 * time.Hour, DryRun: true}, c.deps(nil), &out)
	if c.sweeps != 0 || c.prWatches != 0 || c.prRefs != 0 || len(c.hibernated) != 0 {
		t.Fatalf("dry run: sweeps = %d, PR watches = %d, PR refs = %d, hibernated = %v", c.sweeps, c.prWatches, c.prRefs, c.hibernated)
	}
	if !strings.Contains(out.String(), "pr-refs: skipped (dry run)") {
		t.Errorf("dry run did not report the skipped PR refs pass:\n%s", &out)
	}
	if !strings.Contains(out.String(), "would hibernate idleidle") || len(c.checked) != 1 {
		t.Fatalf("dry run did not check and report the candidate (checked %v):\n%s", c.checked, &out)
	}
	// A dry run reports the pane-level skips too, from the read-only check.
	out.Reset()
	Pass(ledger(t), Options{Idle: 2 * time.Hour, DryRun: true}, (&calls{}).deps(&hibernate.SkipError{Reason: "pane %5 is on screen"}), &out)
	if !strings.Contains(out.String(), "skipped idleidle: pane %5 is on screen") {
		t.Fatalf("dry run did not report the check's skip:\n%s", &out)
	}
}

func TestWatch_ReportsSkipsAndFailures(t *testing.T) {
	var out bytes.Buffer
	Pass(ledger(t), Options{Idle: 2 * time.Hour}, (&calls{}).deps(&hibernate.SkipError{Reason: "pane %5 is on screen"}), &out)
	if !strings.Contains(out.String(), "skipped idleidle: pane %5 is on screen") {
		t.Fatalf("skip not reported:\n%s", &out)
	}
	out.Reset()
	Pass(ledger(t), Options{Idle: 2 * time.Hour}, (&calls{}).deps(errors.New("still in the `claude agents` listing")), &out)
	if !strings.Contains(out.String(), "failed idleidle: still in the `claude agents` listing") {
		t.Fatalf("failure not reported:\n%s", &out)
	}
}

// A session the PR watch has just resumed is idle by its old idle_done event
// until its first hook lands, and must not be stopped again in the same pass.
func TestWatch_ResumedSessionNotHibernated(t *testing.T) {
	c := &calls{resumed: map[string]bool{"idleidle-1": true}}
	var out bytes.Buffer
	Pass(ledger(t), Options{Idle: 2 * time.Hour}, c.deps(nil), &out)
	if len(c.hibernated) != 0 {
		t.Fatalf("hibernated %v right after the PR watch woke it:\n%s", c.hibernated, &out)
	}
	if !strings.Contains(out.String(), "skipped idleidle: woken by the PR watch in this pass") {
		t.Errorf("skip not reported:\n%s", &out)
	}
}

// The inbox watch runs after the PR watch, sees what it resumed, and what it
// resumes itself is not hibernated either.
func TestWatch_InboxWatchAfterPRWatchAndNotHibernated(t *testing.T) {
	c := &calls{resumed: map[string]bool{"busybusy-1": true}, inboxWakes: []string{"idleidle-1"}}
	var out bytes.Buffer
	Pass(ledger(t), Options{Idle: 2 * time.Hour}, c.deps(nil), &out)
	if c.inboxWatches != 1 || !c.inboxSaw["busybusy-1"] {
		t.Fatalf("inbox watch calls = %d, saw %v", c.inboxWatches, c.inboxSaw)
	}
	if len(c.hibernated) != 0 {
		t.Fatalf("hibernated %v right after the inbox watch woke it:\n%s", c.hibernated, &out)
	}
	if !strings.Contains(out.String(), "skipped idleidle: woken by the inbox watch in this pass") {
		t.Errorf("skip not reported:\n%s", &out)
	}
}

// With no PR watch resume (a nil set), the inbox watch still gets a set to add to.
func TestWatch_InboxWatchGetsASetWhenPRWatchReturnsNil(t *testing.T) {
	c := &calls{inboxWakes: []string{"idleidle-1"}}
	var out bytes.Buffer
	Pass(ledger(t), Options{Idle: 2 * time.Hour}, c.deps(nil), &out)
	if len(c.hibernated) != 0 {
		t.Fatalf("hibernated %v:\n%s", c.hibernated, &out)
	}
}

func TestWatch_DryRunSkipsInboxWatch(t *testing.T) {
	c := &calls{}
	var out bytes.Buffer
	Pass(ledger(t), Options{Idle: 2 * time.Hour, DryRun: true}, c.deps(nil), &out)
	if c.inboxWatches != 0 || !strings.Contains(out.String(), "inbox-watch: skipped (dry run)") {
		t.Fatalf("inbox watches = %d:\n%s", c.inboxWatches, &out)
	}
}
