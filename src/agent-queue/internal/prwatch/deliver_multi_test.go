package prwatch

import (
	"bytes"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/hibernate"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
)

type stubAgyForPR struct {
	*provider.AgyProvider
	listFn func() ([]roster.Agent, error)
}

func (s *stubAgyForPR) List() ([]roster.Agent, error) { return s.listFn() }

func TestDeliver_AgyRequiresConversationDBAndLaunchesWithDashI(t *testing.T) {
	appDir := t.TempDir()
	t.Setenv("ANTIGRAVITY_APP_DATA_DIR", appDir)
	cwd := t.TempDir()
	convDir := filepath.Join(appDir, "conversations")
	if err := os.MkdirAll(convDir, 0o700); err != nil {
		t.Fatal(err)
	}

	const sid = "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001"
	reg := provider.NewRegistry(
		provider.NewClaude(),
		&stubAgyForPR{
			AgyProvider: provider.NewAgy(),
			listFn:      func() ([]roster.Agent, error) { return nil, nil },
		},
	)
	var launched []string
	deps := Deps{
		Registry:         reg,
		RunningDelegates: func() (map[string]int, error) { return map[string]int{}, nil },
		IsDir:            isDir,
		SessionName:      func(string) string { return "dotrc" },
		SessionExists:    func(string) bool { return true },
		TmuxServerRunning: func() bool {
			return true
		},
		Hibernate: hibernate.Deps{
			ListFor: func(string) ([]roster.Agent, error) { return nil, nil },
		},
		Run: func(argv, _ []string, _ string) error {
			launched = append([]string(nil), argv...)
			return nil
		},
	}

	p := db.PRWatch{SessionID: sid, Agent: provider.Agy, PR: "example-org/example-repo#1", Cwd: cwd, Gone: true}

	// Without conversations/<id>.db, Deliver must skip and never invoke agy --resume.
	if err := Deliver(p, "wake up", deps); !hibernate.IsSkip(err) {
		t.Fatalf("Deliver without conversations/<id>.db = %v, want SkipError", err)
	}
	if len(launched) != 0 {
		t.Fatalf("Deliver launched command despite missing .db: %v", launched)
	}

	// Create conversations/<id>.db: Deliver launches detached tmux window with `agy --resume <id> -i <msg>`.
	if err := os.WriteFile(filepath.Join(convDir, sid+".db"), []byte("sqlite"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := Deliver(p, "wake up", deps); err != nil {
		t.Fatalf("Deliver with .db present failed: %v", err)
	}
	joined := strings.Join(launched, " ")
	for _, want := range []string{"tmux new-window -d", "'agy' '--resume' '" + sid + "' '-i' 'wake up'"} {
		if !strings.Contains(joined, want) {
			t.Errorf("launched argv %q lacks %q", joined, want)
		}
	}
}

func TestPass_ConfirmsAgyDeliveryOnPreInvocation(t *testing.T) {
	conn, err := db.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	const sid = "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001"
	const prRef = "example-org/example-repo#42"
	now := time.Unix(1_800_000_000, 0)
	if _, err := conn.Exec(`INSERT INTO sessions(session_id, agent, cwd) VALUES (?, 'agy', '/repo')`, sid); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec(`INSERT INTO events(session_id, event_type, state, created_at) VALUES (?, 'Stop', 'idle_done', ?)`, sid, now.Unix()-60); err != nil {
		t.Fatal(err)
	}
	if err := db.SetPRWatch(conn, sid, prRef, nil, now.Add(-10*time.Minute)); err != nil {
		t.Fatal(err)
	}
	upTo := now.Add(-2 * time.Minute)
	if err := db.SetPRDelivered(conn, sid, prRef, now.Unix()-30, upTo); err != nil {
		t.Fatal(err)
	}
	// Agy emits PreInvocation (not UserPromptSubmit) when the resumed prompt runs.
	if _, err := conn.Exec(`INSERT INTO events(session_id, event_type, state, created_at) VALUES (?, 'PreInvocation', 'working', ?)`, sid, now.Unix()-10); err != nil {
		t.Fatal(err)
	}

	var out bytes.Buffer
	Pass(conn, now, DefaultDebounce, Deps{}, &out)
	if !strings.Contains(out.String(), "took the delivery") {
		t.Fatalf("expected PreInvocation to confirm delivery, got:\n%s", out.String())
	}
	ws, err := db.PRWatches(conn)
	if err != nil || len(ws) != 1 || ws[0].DeliveredAt != 0 || !ws[0].Cursor.Equal(upTo.UTC()) {
		t.Fatalf("watch after confirm = %+v (err=%v), want delivered_at=0 cursor=%v", ws, err, upTo.UTC())
	}
}
