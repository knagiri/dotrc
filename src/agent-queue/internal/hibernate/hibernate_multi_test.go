package hibernate

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
)

type stubAgyProvider struct {
	*provider.AgyProvider
	listFn func() ([]roster.Agent, error)
}

func (s *stubAgyProvider) List() ([]roster.Agent, error) { return s.listFn() }

type failingClaudeProvider struct {
	*provider.ClaudeProvider
}

func (*failingClaudeProvider) List() ([]roster.Agent, error) {
	return nil, errors.New("claude agents down")
}

func TestCandidatesWithRegistry_AgyIndependentAndSendMessageGate(t *testing.T) {
	conn, err := db.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	dir := t.TempDir()
	tpIdle := filepath.Join(dir, "idle.jsonl")
	tpWait := filepath.Join(dir, "wait.jsonl")
	_ = os.WriteFile(tpIdle, []byte(`{"type":"USER_INPUT","content":"hi"}`+"\n"+`{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"read_file"}]}`+"\n"), 0o600)
	_ = os.WriteFile(tpWait, []byte(`{"type":"USER_INPUT","content":"hi"}`+"\n"+`{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"send_message"}]}`+"\n"), 0o600)

	now := int64(1_800_000_000)
	oldAt := now - int64((3 * time.Hour).Seconds())
	for _, q := range []string{
		`INSERT INTO sessions(session_id, agent, cwd, transcript_path) VALUES ('c-1', 'claude', '/repo', '` + tpIdle + `')`,
		`INSERT INTO events(session_id, event_type, state, created_at) VALUES ('c-1', 'Stop', 'idle_done', 1799989200)`,
		`INSERT INTO sessions(session_id, agent, cwd, transcript_path) VALUES ('g-idle', 'agy', '/repo', '` + tpIdle + `')`,
		`INSERT INTO events(session_id, event_type, state, created_at) VALUES ('g-idle', 'Stop', 'idle_done', 1799989200)`,
		`INSERT INTO sessions(session_id, agent, cwd, transcript_path) VALUES ('g-wait', 'agy', '/repo', '` + tpWait + `')`,
		`INSERT INTO events(session_id, event_type, state, created_at) VALUES ('g-wait', 'Stop', 'idle_done', 1799989200)`,
	} {
		_ = oldAt
		if _, err := conn.Exec(q); err != nil {
			t.Fatal(err)
		}
	}

	reg := provider.NewRegistry(
		&failingClaudeProvider{ClaudeProvider: provider.NewClaude()},
		&stubAgyProvider{
			AgyProvider: provider.NewAgy(),
			listFn: func() ([]roster.Agent, error) {
				// Even if Status is empty/busy, agy relies on DB idle_done, not roster Status.
				return []roster.Agent{
					{SessionID: "g-idle", PID: 101, Kind: roster.KindInteractive, Status: "active"},
					{SessionID: "g-wait", PID: 102, Kind: roster.KindInteractive, Status: "active"},
				}, nil
			},
		},
	)

	cands, skips, err := CandidatesWithRegistry(conn, now, 2*time.Hour, reg)
	if err != nil {
		t.Fatalf("CandidatesWithRegistry: %v", err)
	}
	if len(cands) != 1 || cands[0].SessionID != "g-idle" || cands[0].Agent != provider.Agy {
		t.Fatalf("cands = %+v, want only g-idle (agy); skips = %+v", cands, skips)
	}
	if len(skips) != 2 {
		t.Fatalf("skips = %+v, want 2 (c-1 and g-wait)", skips)
	}
}

func TestHibernate_AgyTerminatesLedgerAfterKillPane(t *testing.T) {
	terminated := ""
	killedPane := ""
	deps := Deps{
		ListFor: func(agent string) ([]roster.Agent, error) {
			if agent != provider.Agy {
				t.Errorf("unexpected agent %q", agent)
			}
			return []roster.Agent{{SessionID: "g-1", PID: 55, Kind: roster.KindInteractive, Status: "active"}}, nil
		},
		RequiresIdleStatus: func(agent string) bool { return agent != provider.Agy },
		HasSessionEnd:      func(agent string) bool { return agent != provider.Agy },
		LatestEvent:        func(string) (string, int64, bool, error) { return "idle_done", 100, true, nil },
		FindPane:           func(int) (string, bool) { return "%9", true },
		WindowOf:           func(string) (string, error) { return "@2", nil },
		VisibleWindows:     func() (map[string]bool, error) { return map[string]bool{"@1": true}, nil },
		EndFor:             func(string, int, string) error { return nil },
		PaneExists:         func(string) bool { return true },
		KillPane:           func(p string) error { killedPane = p; return nil },
		TerminateSession:   func(id string) error { terminated = id; return nil },
	}
	c := Candidate{SessionID: "g-1", Agent: provider.Agy, Kind: roster.KindInteractive, PID: 55, IdleSince: 100}
	if err := Hibernate(c, deps); err != nil {
		t.Fatalf("Hibernate(agy): %v", err)
	}
	if killedPane != "%9" || terminated != "g-1" {
		t.Errorf("killedPane=%q terminated=%q, want %%9 and g-1", killedPane, terminated)
	}
}
