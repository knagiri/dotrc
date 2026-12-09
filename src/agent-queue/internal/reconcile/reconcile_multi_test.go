package reconcile

import (
	"errors"
	"os"
	"path/filepath"
	"testing"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
)

type fakeProvider struct {
	provider.Provider
	name    string
	listFn  func() ([]roster.Agent, error)
	ownsFn  func(string) bool
	healthy bool
	indexFn func() provider.Index
}

func (f *fakeProvider) Name() string                  { return f.name }
func (f *fakeProvider) List() ([]roster.Agent, error) { return f.listFn() }
func (f *fakeProvider) OwnsRow(p string) bool         { return f.ownsFn(p) }
func (f *fakeProvider) StoreHealthy() bool            { return f.healthy }
func (f *fakeProvider) NewIndex() provider.Index {
	if f.indexFn != nil {
		return f.indexFn()
	}
	return f.Provider.NewIndex()
}

func TestSweepWithRegistry_ProviderIndependence(t *testing.T) {
	appDir := t.TempDir()
	t.Setenv("ANTIGRAVITY_APP_DATA_DIR", appDir)
	convDir := filepath.Join(appDir, "conversations")
	if err := os.MkdirAll(convDir, 0o700); err != nil {
		t.Fatal(err)
	}

	conn, err := db.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	claudeTP := "/cfg/projects/repo/c-live.jsonl"
	agyLiveTP := filepath.Join(appDir, "brain", "agy-dead", "transcript.jsonl")
	agyGoneMissingTP := filepath.Join(appDir, "brain", "agy-missing", "transcript.jsonl")
	agyForcedTP := filepath.Join(appDir, "brain", "agy-revive", "transcript.jsonl")
	_ = os.WriteFile(filepath.Join(convDir, "agy-revive.db"), []byte("ok"), 0o600)

	// Claude row (tracked), agy row missing from roster (should close),
	// agy forced-gone row present in roster (should revive), and agy gone row
	// whose conversations/<id>.db is missing (should become done).
	for _, q := range []string{
		`INSERT INTO sessions(session_id, agent, transcript_path) VALUES ('c-live', 'claude', '` + claudeTP + `')`,
		`INSERT INTO events(session_id, event_type, state) VALUES ('c-live', 'Stop', 'idle_done')`,
		`INSERT INTO sessions(session_id, agent, transcript_path) VALUES ('agy-dead', 'agy', '` + agyLiveTP + `')`,
		`INSERT INTO events(session_id, event_type, state) VALUES ('agy-dead', 'Stop', 'idle_done')`,
		`INSERT INTO sessions(session_id, agent, transcript_path, terminated_at) VALUES ('agy-missing', 'agy', '` + agyGoneMissingTP + `', 100)`,
		`INSERT INTO events(session_id, event_type, state) VALUES ('agy-missing', 'ForcedEnd', 'ended')`,
		`INSERT INTO sessions(session_id, agent, transcript_path, terminated_at) VALUES ('agy-revive', 'agy', '` + agyForcedTP + `', 100)`,
		`INSERT INTO events(session_id, event_type, state) VALUES ('agy-revive', 'Stop', 'idle_done')`,
		`INSERT INTO events(session_id, event_type, state) VALUES ('agy-revive', 'ForcedEnd', 'ended')`,
	} {
		if _, err := conn.Exec(q); err != nil {
			t.Fatalf("exec %q: %v", q, err)
		}
	}

	// Claude roster fails; agy roster succeeds and lists only agy-revive.
	claudeProv := &fakeProvider{
		Provider: provider.NewClaude(),
		name:     provider.Claude,
		listFn:   func() ([]roster.Agent, error) { return nil, errors.New("claude agents down") },
		ownsFn:   func(p string) bool { return p == claudeTP },
		healthy:  false,
	}
	agyProv := &fakeProvider{
		Provider: provider.NewAgy(),
		name:     provider.Agy,
		listFn: func() ([]roster.Agent, error) {
			return []roster.Agent{{SessionID: "agy-revive", PID: 42, Kind: roster.KindInteractive}}, nil
		},
		ownsFn:  provider.NewAgy().OwnsRow,
		healthy: true,
	}

	res, err := SweepWithRegistry(conn, provider.NewRegistry(claudeProv, agyProv))
	if err != nil {
		t.Fatalf("SweepWithRegistry returned top-level error on partial provider failure: %v", err)
	}
	if res.ProviderErrors[provider.Claude] == nil {
		t.Errorf("expected ProviderErrors[claude] to record failure, got %v", res.ProviderErrors)
	}
	if res.Closed != 1 || res.NoTranscript != 1 || len(res.Revived) != 1 || res.Revived[0] != "agy-revive" {
		t.Fatalf("unexpected result: %+v", res)
	}

	// Claude row must remain untouched (still running) despite claude roster failure.
	var cTerm *int64
	if err := conn.QueryRow("SELECT terminated_at FROM sessions WHERE session_id = 'c-live'").Scan(&cTerm); err != nil {
		t.Fatal(err)
	}
	if cTerm != nil {
		t.Errorf("c-live was closed even though claude roster failed")
	}

	// agy-dead must be gone, agy-missing must be done, agy-revive must be running.
	var deadTerm, missingDone, reviveTerm *int64
	_ = conn.QueryRow("SELECT terminated_at FROM sessions WHERE session_id = 'agy-dead'").Scan(&deadTerm)
	_ = conn.QueryRow("SELECT done_at FROM sessions WHERE session_id = 'agy-missing'").Scan(&missingDone)
	_ = conn.QueryRow("SELECT terminated_at FROM sessions WHERE session_id = 'agy-revive'").Scan(&reviveTerm)
	if deadTerm == nil {
		t.Error("agy-dead was not closed")
	}
	if missingDone == nil {
		t.Error("agy-missing (no conversations/<id>.db) was not marked done")
	}
	if reviveTerm != nil {
		t.Error("agy-revive was not revived")
	}
}
