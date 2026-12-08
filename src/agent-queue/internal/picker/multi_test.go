package picker

import (
	"bytes"
	"database/sql"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/multiplexer"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
)

type stubAgyPickerProvider struct {
	*provider.AgyProvider
	listFn func() ([]roster.Agent, error)
}

func (s *stubAgyPickerProvider) List() ([]roster.Agent, error) { return s.listFn() }

type openRecMux struct {
	multiplexer.Multiplexer
	openedArgv []string
	openedWin  string
	messages   []string
}

func (m *openRecMux) CurrentPane() string { return "%1" }
func (m *openRecMux) OpenSession(_, _, window, _ string, argv []string) error {
	m.openedWin = window
	m.openedArgv = append([]string(nil), argv...)
	return nil
}
func (m *openRecMux) DisplayMessage(msg string) { m.messages = append(m.messages, msg) }
func (m *openRecMux) FindPane(int) (string, bool) {
	return "", false
}
func (m *openRecMux) PaneExists(string) bool { return false }

func TestListingAndResume_MultiAgentAgy(t *testing.T) {
	appDir := t.TempDir()
	cfgDir := t.TempDir()
	cwd := t.TempDir()
	t.Setenv("ANTIGRAVITY_APP_DATA_DIR", appDir)
	t.Setenv("CLAUDE_CONFIG_DIR", cfgDir)

	convDir := filepath.Join(appDir, "conversations")
	if err := os.MkdirAll(convDir, 0o700); err != nil {
		t.Fatal(err)
	}
	const agyID = "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001"
	const claudeID = "11111111-2222-3333-4444-555555555555"
	_ = os.WriteFile(filepath.Join(convDir, agyID+".db"), []byte("sqlite"), 0o600)
	agyTP := filepath.Join(appDir, "brain", agyID, ".system_generated", "logs", "transcript.jsonl")
	_ = os.MkdirAll(filepath.Dir(agyTP), 0o700)
	_ = os.WriteFile(agyTP, []byte(`{"type":"USER_INPUT","content":"<USER_REQUEST>\nAgy Task Title\n</USER_REQUEST>"}`+"\n"), 0o600)

	dbPath := filepath.Join(t.TempDir(), "q.db")
	conn, err := db.Open(dbPath)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec(`
		INSERT INTO sessions(session_id, agent, cwd, transcript_path, terminated_at) VALUES
			(?, 'agy', ?, ?, 100),
			(?, 'claude', ?, NULL, NULL)
	`, agyID, cwd, agyTP, claudeID, cwd); err != nil {
		t.Fatal(err)
	}
	if _, err := conn.Exec(`
		INSERT INTO events(session_id, event_type, state, created_at) VALUES
			(?, 'Stop', 'idle_done', 200),
			(?, 'Stop', 'idle_done', 150)
	`, agyID, claudeID); err != nil {
		t.Fatal(err)
	}
	conn.Close()

	origReg := defaultRegistry
	origMux := detectMux
	t.Cleanup(func() {
		defaultRegistry = origReg
		detectMux = origMux
	})
	defaultRegistry = func() *provider.Registry {
		return provider.NewRegistry(
			provider.NewClaude(),
			&stubAgyPickerProvider{
				AgyProvider: provider.NewAgyWithTitleLister(func() (string, error) { return "", nil }),
				listFn:      func() ([]roster.Agent, error) { return nil, nil },
			},
		)
	}
	mux := &openRecMux{Multiplexer: multiplexer.Detect()}
	detectMux = func() multiplexer.Multiplexer { return mux }

	t.Setenv("AGENT_QUEUE_DB", dbPath)
	t.Setenv("AGENT_QUEUE_ASCII", "")
	t.Setenv("CLAUDE_QUEUE_ASCII", "")

	// 1. Listing shows [G] and [C] tags inside colTitle while preserving hidden columns 6..9.
	var listOut bytes.Buffer
	run([]string{"--list", "--show-working"}, &listOut, func(*sql.DB) {}, nil, 300)
	lines := strings.Split(strings.TrimRight(listOut.String(), "\n"), "\n")
	if len(lines) != 2 {
		t.Fatalf("got %d lines, want 2:\n%s", len(lines), listOut.String())
	}
	agyLine := lines[0]
	fields := strings.Split(agyLine, "\t")
	if len(fields) != colCount {
		t.Fatalf("field count = %d, want %d", len(fields), colCount)
	}
	if !strings.Contains(fields[colTitle], "[G] ") || fields[colSessionID] != agyID || fields[colCwd] != cwd {
		t.Errorf("unexpected agy row: title=%q sid=%q cwd=%q", fields[colTitle], fields[colSessionID], fields[colCwd])
	}
	if !strings.Contains(strings.Split(lines[1], "\t")[colTitle], "[C] ") {
		t.Errorf("claude row missing [C] tag: %q", lines[1])
	}

	// If fzf is installed, verify [G] query matches only the agy row via --nth.
	if _, err := exec.LookPath("fzf"); err == nil {
		var keep []string
		for _, a := range fzfArgs() {
			if strings.HasPrefix(a, "--delimiter=") || strings.HasPrefix(a, "--with-nth=") || strings.HasPrefix(a, "--nth=") || a == "--ansi" {
				keep = append(keep, a)
			}
		}
		cmd := exec.Command("fzf", append(keep, "--filter=[G]")...)
		cmd.Stdin = strings.NewReader(listOut.String())
		out, err := cmd.Output()
		if err != nil {
			t.Fatalf("fzf --filter=[G]: %v", err)
		}
		matched := strings.Split(strings.TrimRight(string(out), "\n"), "\n")
		if len(matched) != 1 || !strings.Contains(matched[0], agyID) {
			t.Errorf("fzf --filter=[G] = %v, want only agy row", matched)
		}
	}

	// 2. Picking the gone agy row launches `agy --resume <id>`.
	run([]string{"--show-working"}, &bytes.Buffer{}, func(*sql.DB) {}, func(input string, _ []string) (string, error) {
		return agyLine, nil
	}, 300)
	if !slices.Equal(mux.openedArgv, []string{"agy", "--resume", agyID}) {
		t.Errorf("openedArgv = %v, want [agy --resume %s]", mux.openedArgv, agyID)
	}

	// 3. Removing conversations/<id>.db refuses resume cleanly.
	_ = os.Remove(filepath.Join(convDir, agyID+".db"))
	mux.openedArgv = nil
	mux.messages = nil
	run([]string{"--show-working"}, &bytes.Buffer{}, func(*sql.DB) {}, func(string, []string) (string, error) {
		return agyLine, nil
	}, 300)
	if len(mux.openedArgv) != 0 {
		t.Errorf("resumed agy despite missing .db: %v", mux.openedArgv)
	}
	if len(mux.messages) == 0 || !strings.Contains(mux.messages[0], "cannot resume") {
		t.Errorf("expected refusal message on missing .db, got %v", mux.messages)
	}
}

func TestDecideAction_AgyResumeWithoutTranscriptPath(t *testing.T) {
	// agy conversation .db exists even when transcript_path was never recorded
	// (e.g. right after SessionStart): resume must be allowed as long as cwd exists.
	target := Target{
		SessionID:        "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001",
		Agent:            provider.Agy,
		RosterOK:         true,
		Cwd:              "/tmp/repo",
		CwdExists:        true,
		TranscriptPath:   "",
		ResumePath:       "/tmp/app/conversations/aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001.db",
		TranscriptExists: true,
	}
	act := DecideAction(target)
	if act.Kind != "resume" {
		t.Fatalf("DecideAction(agy .db exists, empty transcript_path) = %+v, want resume", act)
	}

	// Missing cwd must still block resume even when .db exists.
	target.CwdExists = false
	act = DecideAction(target)
	if act.Kind != "none" || !strings.Contains(act.Reason, "working directory") {
		t.Fatalf("DecideAction(agy missing cwd) = %+v, want none mentioning working directory", act)
	}
}

func TestWalkHistory_MultiAgentRoster(t *testing.T) {
	conn, err := db.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	for _, q := range []string{
		`INSERT INTO sessions(session_id, agent, tmux_pane) VALUES ('c-1', 'claude', '%1'), ('g-1', 'agy', '%2')`,
		`INSERT INTO events(session_id, event_type, state) VALUES ('c-1', 'Stop', 'idle_done'), ('g-1', 'Stop', 'idle_done')`,
	} {
		if _, err := conn.Exec(q); err != nil {
			t.Fatal(err)
		}
	}
	if err := db.PushNav(conn, "c-1", "g-1"); err != nil {
		t.Fatal(err)
	}

	var switched string
	var asked []string
	mux := &fakeNavMux{panes: map[int]string{10: "%1", 20: "%2"}}
	moved, err := walkHistory(conn, -1, "%2", navDeps{
		Mux: mux,
		ListFor: func(agent string) ([]roster.Agent, error) {
			asked = append(asked, agent)
			if agent == provider.Claude {
				return []roster.Agent{{SessionID: "c-1", PID: 10, Kind: roster.KindInteractive}}, nil
			}
			return []roster.Agent{{SessionID: "g-1", PID: 20, Kind: roster.KindInteractive}}, nil
		},
		Switch: func(p string) error { switched = p; return nil },
	})
	if err != nil || !moved || switched != "%1" {
		t.Fatalf("walkHistory back = (moved=%v, switched=%q, err=%v), want true %%1", moved, switched, err)
	}
	if !slices.Equal(asked, []string{provider.Claude}) {
		t.Errorf("ListFor asked %v, want [claude] only", asked)
	}
}

type fakeNavMux struct {
	multiplexer.Multiplexer
	panes map[int]string
}

func (f *fakeNavMux) FindPane(pid int) (string, bool) {
	p, ok := f.panes[pid]
	return p, ok
}
func (f *fakeNavMux) PaneExists(string) bool { return false }
