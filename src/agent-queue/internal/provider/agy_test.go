package provider

import (
	"bytes"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

func TestAgyParseHook(t *testing.T) {
	p := NewAgy()

	t.Run("root conversation normalizes camelCase fields", func(t *testing.T) {
		payload := `{
			"conversationId": "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001",
			"rootConversationId": "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001",
			"transcriptPath": "/home/u/.gemini/antigravity-cli/brain/aaaa1111/transcript.jsonl",
			"cwd": "/repo/app",
			"hookEventName": "PostToolUse",
			"toolCall": {"id": "c1", "name": "run_command", "args": {"CommandLine": "go test"}}
		}`
		in, ignore, err := p.ParseHook("PostToolUse", strings.NewReader(payload))
		if err != nil || ignore {
			t.Fatalf("ParseHook = (%+v, ignore=%v, err=%v)", in, ignore, err)
		}
		if in.SessionID != "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001" || in.Cwd != "/repo/app" || in.ToolName != "run_command" {
			t.Errorf("unexpected HookInput: %+v", in)
		}
	})

	t.Run("workspacePaths fallback when cwd is empty", func(t *testing.T) {
		payload := `{"conversationId":"conv-1","workspacePaths":["/ws/one","/ws/two"],"hookEventName":"SessionStart"}`
		in, ignore, err := p.ParseHook("SessionStart", strings.NewReader(payload))
		if err != nil || ignore || in.Cwd != "/ws/one" {
			t.Fatalf("ParseHook = (%+v, ignore=%v, err=%v), want cwd=/ws/one", in, ignore, err)
		}
	})

	t.Run("subagent conversation is ignored", func(t *testing.T) {
		payload := `{"conversationId":"child-1","rootConversationId":"root-1","hookEventName":"SessionStart"}`
		_, ignore, err := p.ParseHook("SessionStart", strings.NewReader(payload))
		if err != nil || !ignore {
			t.Fatalf("ParseHook subagent = (ignore=%v, err=%v), want ignore=true, err=nil", ignore, err)
		}
	})

	t.Run("missing conversationId errors", func(t *testing.T) {
		if _, _, err := p.ParseHook("Stop", strings.NewReader(`{"hookEventName":"Stop"}`)); err == nil {
			t.Error("expected error when conversationId is empty")
		}
	})

	t.Run("EmitHookOutput writes empty JSON object", func(t *testing.T) {
		var buf bytes.Buffer
		p.EmitHookOutput(&buf)
		if buf.String() != "{}\n" {
			t.Errorf("EmitHookOutput = %q, want %q", buf.String(), "{}\n")
		}
	})
}

func TestAgyArgsAndCapabilities(t *testing.T) {
	p := NewAgy()
	if p.Tag() != "[G]" || p.HasSessionEnd() || p.RequiresIdleStatus() || p.NeedsDaemon(db.KindInteractive) {
		t.Errorf("unexpected agy provider flags")
	}
	if _, ok := p.AttachArgs("abcd1234"); ok {
		t.Error("AttachArgs should be unsupported for agy")
	}
	if err := p.StopBackground("abcd1234"); err == nil {
		t.Error("StopBackground should return an error for agy")
	}
	got, err := p.ResumeArgs("conv-1", db.KindInteractive, "")
	if err != nil || !slices.Equal(got, []string{"agy", "--resume", "conv-1"}) {
		t.Errorf("ResumeArgs no msg = (%v, %v)", got, err)
	}
	got, err = p.ResumeArgs("conv-1", db.KindInteractive, "check PR")
	if err != nil || !slices.Equal(got, []string{"agy", "--resume", "conv-1", "-i", "check PR"}) {
		t.Errorf("ResumeArgs with msg = (%v, %v)", got, err)
	}
}

func TestListAgyAgents(t *testing.T) {
	proc := t.TempDir()
	appDir := t.TempDir()
	presenceDir := filepath.Join(appDir, "presence")
	if err := os.MkdirAll(presenceDir, 0o700); err != nil {
		t.Fatal(err)
	}

	// PID 100: live agy holding presence lock for conv-a (even with duplicate fd).
	p100 := filepath.Join(proc, "100")
	if err := os.MkdirAll(filepath.Join(p100, "fd"), 0o700); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(p100, "comm"), []byte("agy\n"), 0o600)
	lockA := filepath.Join(presenceDir, "conv-a.lock")
	_ = os.WriteFile(lockA, nil, 0o600)
	_ = os.Symlink(lockA, filepath.Join(p100, "fd", "43"))
	_ = os.Symlink(lockA, filepath.Join(p100, "fd", "44"))

	// PID 200: live agy without presence fd, resolved via cmdline fallback.
	p200 := filepath.Join(proc, "200")
	if err := os.MkdirAll(filepath.Join(p200, "fd"), 0o700); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(p200, "comm"), []byte("agy\n"), 0o600)
	_ = os.WriteFile(filepath.Join(p200, "cmdline"), []byte("agy\x00--conversation=conv-b\x00"), 0o600)

	// PID 300: non-agy process holding a presence lock (must be ignored).
	p300 := filepath.Join(proc, "300")
	if err := os.MkdirAll(filepath.Join(p300, "fd"), 0o700); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(filepath.Join(p300, "comm"), []byte("bash\n"), 0o600)
	_ = os.Symlink(filepath.Join(presenceDir, "conv-c.lock"), filepath.Join(p300, "fd", "3"))

	got, err := listAgyAgents(proc, appDir)
	if err != nil {
		t.Fatalf("listAgyAgents: %v", err)
	}
	want := []roster.Agent{
		{SessionID: "conv-a", PID: 100, Kind: roster.KindInteractive, Status: roster.StatusIdle},
		{SessionID: "conv-b", PID: 200, Kind: roster.KindInteractive, Status: roster.StatusIdle},
	}
	if !slices.Equal(got, want) {
		t.Errorf("listAgyAgents = %+v, want %+v", got, want)
	}

	// Unreadable /proc must return an error, never an empty roster.
	if _, err := listAgyAgents(filepath.Join(proc, "nonexistent"), appDir); err == nil {
		t.Error("listAgyAgents on missing procRoot returned nil error")
	}
}

func TestAgyIndexResolveAndTitles(t *testing.T) {
	appDir := t.TempDir()
	t.Setenv("ANTIGRAVITY_APP_DATA_DIR", appDir)
	p := &AgyProvider{
		listTitles: func() (string, error) {
			return `Saved conversations: 2 (total 10.0 MB)

ID                                    SIZE      MODIFIED          STATUS  TITLE
aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001  33.5 MB   2026-12-07 21:35  active  Phase 2 Implementation
bbbb2222-cccc-4ddd-8eee-ffffffff0002  416.0 KB  2026-12-07 19:01  idle    (untitled)

Showing 2 of 2 conversations (use --limit 0 to show all).
`, nil
		},
	}
	if p.StoreHealthy() {
		t.Fatal("StoreHealthy = true before conversations dir exists")
	}
	convDir := filepath.Join(appDir, "conversations")
	if err := os.MkdirAll(convDir, 0o700); err != nil {
		t.Fatal(err)
	}
	if !p.StoreHealthy() {
		t.Fatal("StoreHealthy = false after conversations dir exists")
	}
	id1 := "aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001"
	id2 := "bbbb2222-cccc-4ddd-8eee-ffffffff0002"
	_ = os.WriteFile(filepath.Join(convDir, id1+".db"), []byte("sqlite"), 0o600)
	_ = os.WriteFile(filepath.Join(convDir, id2+".db"), []byte("sqlite"), 0o600)

	tp2 := filepath.Join(appDir, "brain", id2, ".system_generated", "logs", "transcript.jsonl")
	if err := os.MkdirAll(filepath.Dir(tp2), 0o700); err != nil {
		t.Fatal(err)
	}
	_ = os.WriteFile(tp2, []byte(`{"type":"USER_INPUT","content":"<USER_REQUEST>\nFix broken migration\nmore details\n</USER_REQUEST>"}`+"\n"), 0o600)

	idx := p.NewIndex()
	// Existing .db -> Found.
	r1 := idx.ResolveResume("", id1)
	if r1.Status != transcript.Found || r1.ResumePath != filepath.Join(convDir, id1+".db") {
		t.Errorf("ResolveResume(id1) = %+v, want Found", r1)
	}
	// Path traversal / dot session IDs must be rejected as Unknown, never Missing.
	for _, bad := range []string{"", ".", "..", "../escape", "a/b"} {
		if r := idx.ResolveResume("", bad); r.Status != transcript.Unknown {
			t.Errorf("ResolveResume(%q) = %+v, want Unknown", bad, r)
		}
	}
	// Missing .db -> Missing (even if a transcript path was recorded).
	rMissing := idx.ResolveResume(tp2, "00000000-0000-0000-0000-000000000000")
	if rMissing.Status != transcript.Missing {
		t.Errorf("ResolveResume(missing) = %+v, want Missing", rMissing)
	}
	// AI title from `agy conversations list` wins.
	if got := idx.DisplayTitle("", id1, 40); got != "Phase 2 Implementation" {
		t.Errorf("DisplayTitle(id1) = %q, want %q", got, "Phase 2 Implementation")
	}
	// "(untitled)" falls back to <USER_REQUEST> first line in transcript.jsonl.
	if got := idx.DisplayTitle("", id2, 40); got != "Fix broken migration" {
		t.Errorf("DisplayTitle(id2) = %q, want %q", got, "Fix broken migration")
	}
	if got := idx.WindowLabel("", id1); got != "Phase-2-Implemen-aaaa1111" {
		t.Errorf("WindowLabel(id1) = %q, want %q", got, "Phase-2-Implemen-aaaa1111")
	}
	if !p.OwnsRow(tp2) || p.OwnsRow("/elsewhere/transcript.jsonl") || p.OwnsRow("") {
		t.Errorf("OwnsRow boundary check failed")
	}
}

func TestAgyLastTurnSendsMessage(t *testing.T) {
	write := func(lines ...string) string {
		p := filepath.Join(t.TempDir(), "transcript.jsonl")
		_ = os.WriteFile(p, []byte(strings.Join(lines, "\n")+"\n"), 0o600)
		return p
	}
	user := `{"type":"USER_INPUT","content":"<USER_REQUEST>\nhi\n</USER_REQUEST>"}`
	send := `{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"send_message"}]}`
	other := `{"type":"PLANNER_RESPONSE","tool_calls":[{"name":"read_file"}]}`

	if got, err := AgyLastTurnSendsMessage(write(user, send)); err != nil || !got {
		t.Errorf("last turn send_message = (%v, %v), want true", got, err)
	}
	if got, err := AgyLastTurnSendsMessage(write(user, send, user, other)); err != nil || got {
		t.Errorf("earlier turn send_message = (%v, %v), want false", got, err)
	}
	if _, err := AgyLastTurnSendsMessage(write(user, "{bad json")); err == nil {
		t.Error("corrupt jsonl should return error")
	}
}
