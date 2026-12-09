package provider

import (
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

func TestRegistryDefault(t *testing.T) {
	reg := DefaultRegistry()
	p, ok := reg.Get("")
	if !ok || p.Name() != Claude {
		t.Fatalf("Get(\"\") = (%v, %v), want claude", p, ok)
	}
	p, ok = reg.Get(Claude)
	if !ok || p.Tag() != "[C]" {
		t.Fatalf("Get(claude) = (%v, %v), want [C]", p, ok)
	}
	if _, err := reg.Lookup("unknown"); err == nil {
		t.Error("Lookup(unknown) returned nil error")
	}
}

func TestClaudeParseHook(t *testing.T) {
	p := NewClaude()
	in, ignore, err := p.ParseHook("PermissionRequest", strings.NewReader(`{
		"session_id":"abc12345-0000-0000-0000-000000000000",
		"transcript_path":"/tmp/t.jsonl",
		"cwd":"/repo",
		"hook_event_name":"PermissionRequest",
		"tool_name":"Bash",
		"tool_input":{"command":"ls"}
	}`))
	if err != nil || ignore {
		t.Fatalf("ParseHook = (%+v, ignore=%v, err=%v)", in, ignore, err)
	}
	if in.SessionID != "abc12345-0000-0000-0000-000000000000" || in.ToolName != "Bash" || in.Cwd != "/repo" {
		t.Errorf("unexpected parsed input: %+v", in)
	}
}

func TestClaudeArgs(t *testing.T) {
	p := NewClaude()
	attach, ok := p.AttachArgs("abcd1234")
	if !ok || !slices.Equal(attach, []string{"claude", "attach", "abcd1234"}) {
		t.Errorf("AttachArgs = (%v, %v)", attach, ok)
	}
	cases := []struct {
		kind, msg string
		want      []string
	}{
		{db.KindInteractive, "", []string{"claude", "--resume", "sid"}},
		{db.KindInteractive, "hello", []string{"claude", "--resume", "sid", "hello"}},
		{db.KindBackground, "", []string{"claude", "--bg", "--resume", "sid"}},
		{db.KindBackground, "hello", []string{"claude", "--bg", "--resume", "sid", "hello"}},
	}
	for _, c := range cases {
		got, err := p.ResumeArgs("sid", c.kind, c.msg)
		if err != nil || !slices.Equal(got, c.want) {
			t.Errorf("ResumeArgs(%q, %q) = (%v, %v), want %v", c.kind, c.msg, got, err, c.want)
		}
	}
}

func TestClaudeIndexResolveResumeAndStoreHealthy(t *testing.T) {
	cfg := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", cfg)
	p := NewClaude()
	if p.StoreHealthy() {
		t.Fatal("StoreHealthy() = true before projects dir exists")
	}
	proj := filepath.Join(cfg, "projects", "repo")
	if err := os.MkdirAll(proj, 0o700); err != nil {
		t.Fatal(err)
	}
	if !p.StoreHealthy() {
		t.Fatal("StoreHealthy() = false after projects dir exists")
	}
	tp := filepath.Join(proj, "sid-1.jsonl")
	if err := os.WriteFile(tp, []byte(`{"type":"ai-title","aiTitle":"Hello World"}`+"\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	idx := p.NewIndex()
	res := idx.ResolveResume("", "sid-1")
	if res.Status != transcript.Found || res.TranscriptPath != tp || res.Foreign {
		t.Errorf("ResolveResume = %+v, want Found at %q", res, tp)
	}
	if got := idx.DisplayTitle("", "sid-1", 40); got != "Hello World" {
		t.Errorf("DisplayTitle = %q, want %q", got, "Hello World")
	}
	if got := idx.WindowLabel("", "sid-1"); got != "Hello-World-sid-1" {
		t.Errorf("WindowLabel = %q, want %q", got, "Hello-World-sid-1")
	}
}
