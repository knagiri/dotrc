package deliver

import (
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/hibernate"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

const sid = "parentaa-1111-2222"

// world stubs every effect a delivery has; nothing reaches a real tmux or
// claude. The full matrix of delivery cases is exercised through prwatch's
// tests; these cover the policy hooks.
type world struct {
	agents  []roster.Agent
	latest  string
	ran     [][]string
	ended   []int
	stopped []string
}

func (w *world) deps() Deps {
	return Deps{
		Hibernate: hibernate.Deps{
			FindPane:       func(int) (string, bool) { return "%7", true },
			WindowOf:       func(string) (string, error) { return "@3", nil },
			VisibleWindows: func() (map[string]bool, error) { return map[string]bool{}, nil },
			End: func(pid int, _ string) error {
				w.ended = append(w.ended, pid)
				return nil
			},
			PaneExists: func(string) bool { return true },
			KillPane:   func(string) error { return nil },
			Stop: func(id string) error {
				w.stopped = append(w.stopped, id)
				return nil
			},
			List: func() ([]roster.Agent, error) { return w.agents, nil },
			LatestEvent: func(string) (string, int64, bool, error) {
				return w.latest, 100, w.latest != "", nil
			},
		},
		Transcript:          transcript.Resolve,
		InConfigDir:         func(string) bool { return true },
		IsDir:               func(p string) bool { fi, err := os.Stat(p); return err == nil && fi.IsDir() },
		SessionName:         func(string) string { return "example-repo" },
		WindowName:          func(string, string) string { return "w" },
		SessionExists:       func(string) bool { return true },
		LastAttachedSession: func() (string, error) { return "main", nil },
		TmuxServerRunning:   func() bool { return true },
		DaemonRunning:       func() (bool, error) { return true, nil },
		Run: func(argv, _ []string, _ string) error {
			w.ran = append(w.ran, argv)
			return nil
		},
	}
}

func target(t *testing.T, gone bool) Target {
	t.Helper()
	dir := t.TempDir()
	tr := filepath.Join(dir, "t.jsonl")
	if err := os.WriteFile(tr, []byte("{}\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	return Target{SessionID: sid, Cwd: dir, TranscriptPath: tr, Kind: db.KindInteractive, Gone: gone}
}

func listedIdle() []roster.Agent {
	return []roster.Agent{{SessionID: sid, PID: 1 << 30, Kind: roster.KindInteractive, Status: roster.StatusIdle}}
}

func skip(reason string) func() error {
	return func() error { return &hibernate.SkipError{Reason: reason} }
}

// A gone session the listing lacks is resumed without being stopped, so
// BeforeStop is not asked.
func TestDeliver_BeforeStopNotAskedForGone(t *testing.T) {
	w := &world{}
	asked := false
	err := Deliver(target(t, true), "m", w.deps(), Policy{BeforeStop: func() error { asked = true; return errors.New("no") }})
	if err != nil || asked || len(w.ran) != 1 {
		t.Fatalf("err = %v, asked = %v, ran = %v", err, asked, w.ran)
	}
}

// A running session is stopped first; a BeforeStop refusal leaves it running.
func TestDeliver_BeforeStopRefusesRunning(t *testing.T) {
	w := &world{agents: listedIdle(), latest: "idle_done"}
	err := Deliver(target(t, false), "m", w.deps(), Policy{BeforeStop: skip("busy delegate")})
	if !hibernate.IsSkip(err) || !strings.Contains(err.Error(), "busy delegate") {
		t.Fatalf("err = %v", err)
	}
	if len(w.ended)+len(w.stopped)+len(w.ran) != 0 {
		t.Errorf("acted despite the policy: ended %v stopped %v ran %v", w.ended, w.stopped, w.ran)
	}
	// The same session with the policy allowing it is stopped, then resumed.
	w = &world{agents: listedIdle(), latest: "idle_done"}
	if err := Deliver(target(t, false), "m", w.deps(), Policy{BeforeStop: func() error { return nil }}); err != nil {
		t.Fatal(err)
	}
	if len(w.ended) != 1 || len(w.ran) != 1 {
		t.Errorf("ended %v ran %v", w.ended, w.ran)
	}
}

// A gone session the listing still has goes through the stop, so BeforeStop
// is asked, and its refusal names the disagreement.
func TestDeliver_BeforeStopAskedForGoneButListed(t *testing.T) {
	w := &world{agents: listedIdle(), latest: "idle_done"}
	err := Deliver(target(t, true), "m", w.deps(), Policy{BeforeStop: skip("busy delegate")})
	if !hibernate.IsSkip(err) || !strings.Contains(err.Error(), "listing has it") || len(w.ran)+len(w.ended) != 0 {
		t.Fatalf("err = %v, ran %v", err, w.ran)
	}
}

// Precheck runs before anything else, gone or running.
func TestDeliver_PrecheckFirst(t *testing.T) {
	for _, gone := range []bool{true, false} {
		w := &world{agents: listedIdle(), latest: "idle_done"}
		d := w.deps()
		d.Transcript = nil // would panic if reached
		err := Deliver(target(t, gone), "m", d, Policy{Precheck: skip("held")})
		if !hibernate.IsSkip(err) || !strings.Contains(err.Error(), "held") {
			t.Errorf("gone=%v: err = %v", gone, err)
		}
	}
}
