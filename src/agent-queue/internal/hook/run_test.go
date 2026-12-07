package hook

import (
	"bytes"
	"errors"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/multiplexer"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
)

func TestParseHookArgs(t *testing.T) {
	cases := []struct {
		name      string
		args      []string
		wantAgent string
		wantEvent string
		wantOK    bool
	}{
		{"legacy event only", []string{"SessionStart"}, provider.Claude, "SessionStart", true},
		{"explicit claude", []string{"--agent", "claude", "Stop"}, provider.Claude, "Stop", true},
		{"explicit agy", []string{"--agent", "agy", "PreInvocation"}, provider.Agy, "PreInvocation", true},
		{"trailing flag rejected", []string{"Stop", "--agent", "agy"}, "", "", false},
		{"missing event", []string{"--agent", "agy"}, "", "", false},
		{"empty args", nil, "", "", false},
		{"bad flag", []string{"--unknown", "Stop"}, "", "", false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			agent, ev, ok := parseHookArgs(c.args)
			if ok != c.wantOK || agent != c.wantAgent || ev != c.wantEvent {
				t.Errorf("parseHookArgs(%v) = (%q, %q, %v), want (%q, %q, %v)",
					c.args, agent, ev, ok, c.wantAgent, c.wantEvent, c.wantOK)
			}
		})
	}
}

func TestDispatchRecordsAndPreservesAgent(t *testing.T) {
	conn, err := db.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	if err := Dispatch(&Deps{DB: conn, Pane: "%1"}, "SessionStart", &Input{SessionID: "s-default", Cwd: "/repo"}); err != nil {
		t.Fatalf("Dispatch default: %v", err)
	}
	if err := Dispatch(&Deps{DB: conn, Pane: "%2", Agent: db.AgentAgy}, "SessionStart", &Input{SessionID: "s-agy", Cwd: "/repo"}); err != nil {
		t.Fatalf("Dispatch agy: %v", err)
	}
	// A follow-up Dispatch with empty Agent must not clobber an existing 'agy' row.
	if err := Dispatch(&Deps{DB: conn, Pane: "%2"}, "Stop", &Input{SessionID: "s-agy", Cwd: "/repo"}); err != nil {
		t.Fatalf("Dispatch empty agent on agy row: %v", err)
	}

	gotDefault, ok, err := db.SessionAgent(conn, "s-default")
	if err != nil || !ok || gotDefault != db.AgentClaude {
		t.Fatalf("SessionAgent(s-default) = (%q, %v, %v), want claude", gotDefault, ok, err)
	}
	gotAgy, ok, err := db.SessionAgent(conn, "s-agy")
	if err != nil || !ok || gotAgy != db.AgentAgy {
		t.Fatalf("SessionAgent(s-agy) = (%q, %v, %v), want agy", gotAgy, ok, err)
	}
}

// stubProvider wraps ClaudeProvider so runArgs paths (ignore, error, nil input,
// EmitHookOutput) can be exercised without touching external tools.
type stubProvider struct {
	*provider.ClaudeProvider
	name      string
	parseFn   func(event string, r io.Reader) (*provider.HookInput, bool, error)
	emitBytes string
}

func (s *stubProvider) Name() string { return s.name }
func (s *stubProvider) ParseHook(ev string, r io.Reader) (*provider.HookInput, bool, error) {
	return s.parseFn(ev, r)
}
func (s *stubProvider) EmitHookOutput(w io.Writer) {
	if s.emitBytes != "" {
		_, _ = io.WriteString(w, s.emitBytes)
	}
}

func TestRunArgsGuards(t *testing.T) {
	noopMux := func() multiplexer.Multiplexer { return multiplexer.Detect() }

	t.Run("AGENT_QUEUE_IGNORE=1 skips DB and still emits hook output", func(t *testing.T) {
		dbFile := filepath.Join(t.TempDir(), "should-not-exist.db")
		var out bytes.Buffer
		p := &stubProvider{
			ClaudeProvider: provider.NewClaude(),
			name:           "stub",
			emitBytes:      "{}\n",
			parseFn: func(string, io.Reader) (*provider.HookInput, bool, error) {
				t.Error("ParseHook called when AGENT_QUEUE_IGNORE=1")
				return nil, false, nil
			},
		}
		reg := provider.NewRegistry(p)
		getenv := func(k string) string {
			if k == "AGENT_QUEUE_IGNORE" {
				return "1"
			}
			return ""
		}
		runArgs([]string{"--agent", "stub", "SessionStart"}, strings.NewReader(`{}`), &out, reg, getenv, func() string { return dbFile }, noopMux)
		if out.String() != "{}\n" {
			t.Errorf("stdout = %q, want %q", out.String(), "{}\n")
		}
		if _, err := os.Stat(dbFile); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("DB file created despite AGENT_QUEUE_IGNORE=1 (stat err=%v)", err)
		}
	})

	t.Run("ParseHook ignore=true skips DB and emits hook output", func(t *testing.T) {
		dbFile := filepath.Join(t.TempDir(), "should-not-exist.db")
		var out bytes.Buffer
		p := &stubProvider{
			ClaudeProvider: provider.NewClaude(),
			name:           "stub",
			emitBytes:      "{}\n",
			parseFn: func(string, io.Reader) (*provider.HookInput, bool, error) {
				return &provider.HookInput{SessionID: "sub-1"}, true, nil
			},
		}
		reg := provider.NewRegistry(p)
		runArgs([]string{"--agent", "stub", "SessionStart"}, strings.NewReader(`{}`), &out, reg, func(string) string { return "" }, func() string { return dbFile }, noopMux)
		if out.String() != "{}\n" {
			t.Errorf("stdout = %q, want %q", out.String(), "{}\n")
		}
		if _, err := os.Stat(dbFile); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("DB file created despite ignore=true (stat err=%v)", err)
		}
	})

	t.Run("ParseHook nil input or error does not panic and emits hook output", func(t *testing.T) {
		for _, tc := range []struct {
			name string
			err  error
		}{
			{"nil without err", nil},
			{"parse error", errors.New("bad json")},
		} {
			t.Run(tc.name, func(t *testing.T) {
				dbFile := filepath.Join(t.TempDir(), "should-not-exist.db")
				var out bytes.Buffer
				p := &stubProvider{
					ClaudeProvider: provider.NewClaude(),
					name:           "stub",
					emitBytes:      "{}\n",
					parseFn: func(string, io.Reader) (*provider.HookInput, bool, error) {
						return nil, false, tc.err
					},
				}
				reg := provider.NewRegistry(p)
				runArgs([]string{"--agent", "stub", "Stop"}, strings.NewReader(`{}`), &out, reg, func(string) string { return "" }, func() string { return dbFile }, noopMux)
				if out.String() != "{}\n" {
					t.Errorf("stdout = %q, want %q", out.String(), "{}\n")
				}
				if _, err := os.Stat(dbFile); !errors.Is(err, os.ErrNotExist) {
					t.Errorf("DB file created on nil/err input (stat err=%v)", err)
				}
			})
		}
	})

	t.Run("unknown agent exits cleanly without creating DB", func(t *testing.T) {
		dbFile := filepath.Join(t.TempDir(), "should-not-exist.db")
		var out bytes.Buffer
		runArgs([]string{"--agent", "nope", "Stop"}, strings.NewReader(`{}`), &out, provider.DefaultRegistry(), func(string) string { return "" }, func() string { return dbFile }, noopMux)
		if _, err := os.Stat(dbFile); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("DB file created for unknown agent (stat err=%v)", err)
		}
	})
}
