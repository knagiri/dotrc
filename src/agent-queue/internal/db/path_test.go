package db

import (
	"errors"
	"path/filepath"
	"testing"
)

func TestResolveDefaultPath(t *testing.T) {
	home := func() (string, error) { return "/home/u", nil }
	noHome := func() (string, error) { return "", errors.New("no home") }

	cases := []struct {
		name   string
		env    map[string]string
		home   func() (string, error)
		exists map[string]bool
		want   string
	}{
		{
			name: "AGENT_QUEUE_DB wins over CLAUDE_QUEUE_DB",
			env:  map[string]string{"AGENT_QUEUE_DB": "/a.db", "CLAUDE_QUEUE_DB": "/c.db"},
			home: home,
			want: "/a.db",
		},
		{
			name: "CLAUDE_QUEUE_DB fallback when AGENT_QUEUE_DB unset",
			env:  map[string]string{"CLAUDE_QUEUE_DB": "/c.db"},
			home: home,
			want: "/c.db",
		},
		{
			name: "CLAUDE_QUEUE_DB fallback when AGENT_QUEUE_DB is empty string",
			env:  map[string]string{"AGENT_QUEUE_DB": "", "CLAUDE_QUEUE_DB": "/c.db"},
			home: home,
			want: "/c.db",
		},
		{
			name: "fresh install uses default XDG state path",
			env:  map[string]string{},
			home: home,
			want: filepath.Join("/home/u", ".local", "state", "agent-queue", "session-queue.db"),
		},
		{
			name: "fresh install honours XDG_STATE_HOME",
			env:  map[string]string{"XDG_STATE_HOME": "/state"},
			home: home,
			want: filepath.Join("/state", "agent-queue", "session-queue.db"),
		},
		{
			name:   "legacy DB taken over seamlessly when new path absent",
			env:    map[string]string{},
			home:   home,
			exists: map[string]bool{filepath.Join("/home/u", ".claude", "session-queue.db"): true},
			want:   filepath.Join("/home/u", ".claude", "session-queue.db"),
		},
		{
			name: "new path wins when both new and legacy DB exist",
			env:  map[string]string{},
			home: home,
			exists: map[string]bool{
				filepath.Join("/home/u", ".local", "state", "agent-queue", "session-queue.db"): true,
				filepath.Join("/home/u", ".claude", "session-queue.db"):                        true,
			},
			want: filepath.Join("/home/u", ".local", "state", "agent-queue", "session-queue.db"),
		},
		{
			name: "no home falls back to relative filename",
			env:  map[string]string{},
			home: noHome,
			want: "session-queue.db",
		},
	}

	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			getenv := func(k string) string { return c.env[k] }
			exists := func(p string) bool { return c.exists[p] }
			if got := resolveDefaultPath(getenv, c.home, exists); got != c.want {
				t.Errorf("resolveDefaultPath() = %q, want %q", got, c.want)
			}
		})
	}
}

func TestLookupBoolEnv(t *testing.T) {
	cases := []struct {
		name string
		env  map[string]string
		want bool
	}{
		{"neither set", map[string]string{}, false},
		{"fallback 1", map[string]string{"CLAUDE_QUEUE_ASCII": "1"}, true},
		{"fallback 0", map[string]string{"CLAUDE_QUEUE_ASCII": "0"}, false},
		{"primary 1 overrides fallback 0", map[string]string{"AGENT_QUEUE_ASCII": "1", "CLAUDE_QUEUE_ASCII": "0"}, true},
		{"primary 0 overrides fallback 1", map[string]string{"AGENT_QUEUE_ASCII": "0", "CLAUDE_QUEUE_ASCII": "1"}, false},
		{"primary empty overrides fallback 1", map[string]string{"AGENT_QUEUE_ASCII": "", "CLAUDE_QUEUE_ASCII": "1"}, false},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			lookup := func(k string) (string, bool) {
				v, ok := c.env[k]
				return v, ok
			}
			if got := lookupBoolEnv(lookup, "AGENT_QUEUE_ASCII", "CLAUDE_QUEUE_ASCII"); got != c.want {
				t.Errorf("lookupBoolEnv() = %v, want %v", got, c.want)
			}
		})
	}
}

func TestOpenCreatesParentDir(t *testing.T) {
	p := filepath.Join(t.TempDir(), "nested", "agent-queue", "session-queue.db")
	conn, err := Open(p)
	if err != nil {
		t.Fatalf("Open(%q): %v", p, err)
	}
	conn.Close()
}
