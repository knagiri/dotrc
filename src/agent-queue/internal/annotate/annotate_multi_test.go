package annotate

import (
	"bytes"
	"path/filepath"
	"testing"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
)

func TestRunResolvesAgyConversationID(t *testing.T) {
	conn, err := db.Open(filepath.Join(t.TempDir(), "q.db"))
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	const agyID = "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001"
	const claudeID = "11111111-2222-3333-4444-555555555555"
	for _, s := range []struct{ id, agent string }{
		{agyID, db.AgentAgy},
		{claudeID, db.AgentClaude},
	} {
		if _, err := conn.Exec("INSERT INTO sessions(session_id, agent) VALUES (?, ?)", s.id, s.agent); err != nil {
			t.Fatal(err)
		}
		if _, err := conn.Exec("INSERT INTO events(session_id, event_type, state) VALUES (?, 'Stop', 'idle_done')", s.id); err != nil {
			t.Fatal(err)
		}
	}

	// ANTIGRAVITY_CONVERSATION_ID works without --session.
	var out, errOut bytes.Buffer
	getenv := func(k string) string {
		if k == agySessionEnv {
			return agyID
		}
		return ""
	}
	if err := run(conn, "memo", []string{"from agy"}, getenv, time.Now, &out, &errOut); err != nil {
		t.Fatalf("memo via ANTIGRAVITY_CONVERSATION_ID: %v (stderr=%q)", err, errOut.String())
	}
	if got, err := db.Memo(conn, agyID); err != nil || got != "from agy" {
		t.Fatalf("db.Memo(agyID) = (%q, %v), want %q", got, err, "from agy")
	}

	// When both vars are set, ANTIGRAVITY_CONVERSATION_ID takes precedence
	// (matching bin/lib/agent-role.sh).
	bothEnv := func(k string) string {
		switch k {
		case agySessionEnv:
			return agyID
		case claudeSessionEnv:
			return claudeID
		default:
			return ""
		}
	}
	if err := run(conn, "memo", []string{"agy wins"}, bothEnv, time.Now, &out, &errOut); err != nil {
		t.Fatalf("memo with both envs: %v", err)
	}
	if got, _ := db.Memo(conn, agyID); got != "agy wins" {
		t.Errorf("db.Memo(agyID) = %q, want %q", got, "agy wins")
	}
	if got, _ := db.Memo(conn, claudeID); got != "" {
		t.Errorf("db.Memo(claudeID) = %q, want empty", got)
	}
}
