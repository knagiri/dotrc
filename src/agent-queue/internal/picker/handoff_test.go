package picker

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// TestHandoffBind_ConfirmAndCancel verifies that ctrl-s asks before handing
// off, shows the expected direction derived from the row's agent tag, calls
// the sibling `agent-session handoff --launch <id>` (without --mark-done) on
// 'y', and does nothing on 'n' or EOF.
func TestHandoffBind_ConfirmAndCancel(t *testing.T) {
	f := pickerFlags{ShowWorking: true}
	self, _ := stubSelf(t, 0, "")
	handoffLog := filepath.Join(t.TempDir(), "handoff.log")
	agentSession := filepath.Join(filepath.Dir(self), "agent-session")
	stub := "#!/bin/sh\nprintf '%s\\n' \"$*\" >>" + shellQuote(handoffLog) + "\nexit 0\n"
	if err := os.WriteFile(agentSession, []byte(stub), 0o755); err != nil {
		t.Fatal(err)
	}

	bind := handoffBind(self, f)
	if !strings.HasPrefix(bind, "ctrl-s:") {
		t.Fatalf("handoffBind = %q, want ctrl-s:...", bind)
	}
	if !slices.Contains(fzfArgs(bind), bind) {
		t.Errorf("fzfArgs does not carry the ctrl-s bind")
	}

	execCmd := actionArg(t, bind, "execute")
	runBind := func(sid, title, stdin string) string {
		t.Helper()
		cmd := strings.ReplaceAll(execCmd, "{6}", shellQuote(sid))
		cmd = strings.ReplaceAll(cmd, "{2}", shellQuote(title))
		c := exec.Command("sh", "-c", cmd)
		c.Stdin = strings.NewReader(stdin)
		c.Env = append(os.Environ(), "PATH="+filepath.Dir(self)+":/usr/bin:/bin")
		out, err := c.CombinedOutput()
		if err != nil {
			t.Fatalf("%s: %v\nout: %s", cmd, err, out)
		}
		return string(out)
	}

	// Confirming on a Claude row prints claude -> agy and invokes handoff --launch.
	out := runBind("11111111-2222-3333-4444-555555555555", "[C] work on feature", "y")
	if !strings.Contains(out, "handoff 11111111 (claude -> agy)? [y/N]") {
		t.Errorf("prompt = %q, want claude -> agy confirmation", out)
	}
	if got := calls(t, handoffLog); got != "handoff --launch 11111111-2222-3333-4444-555555555555\n" {
		t.Errorf("agent-session calls = %q, want handoff --launch without --mark-done", got)
	}

	// Confirming on an agy row (including tree-indented child rows) prints agy -> claude.
	os.Remove(handoffLog)
	out = runBind("aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "└─ [G] design task", "Y")
	if !strings.Contains(out, "handoff aaaaaaaa (agy -> claude)? [y/N]") {
		t.Errorf("prompt = %q, want agy -> claude confirmation", out)
	}
	if got := calls(t, handoffLog); got != "handoff --launch aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001\n" {
		t.Errorf("agent-session calls = %q, want handoff --launch for agy row", got)
	}

	// A Claude row whose title body happens to contain "[G]" must still show claude -> agy.
	os.Remove(handoffLog)
	out = runBind("11111111-2222-3333-4444-555555555555", "[C] Fix [G] tag display", "y")
	if !strings.Contains(out, "handoff 11111111 (claude -> agy)? [y/N]") {
		t.Errorf("prompt = %q, want claude -> agy despite [G] in title body", out)
	}

	// Declining ('n') or EOF leaves agent-session uncalled.
	for _, ans := range []string{"n", ""} {
		os.Remove(handoffLog)
		_ = runBind("11111111-2222-3333-4444-555555555555", "[C] work", ans)
		if got := calls(t, handoffLog); got != "" {
			t.Errorf("ans=%q: agent-session called unexpectedly: %q", ans, got)
		}
	}

	// Headers list ctrl-s (open) and note it is disabled (done).
	if !strings.Contains(keysHeader, "ctrl-s: handoff") {
		t.Errorf("keysHeader = %q, want ctrl-s: handoff", keysHeader)
	}
	if !strings.Contains(doneKeysHeader, "ctrl-s") {
		t.Errorf("doneKeysHeader = %q, want ctrl-s listed as off", doneKeysHeader)
	}

	// When sibling agent-session is absent, PATH lookup runs agent-session.
	os.Remove(agentSession)
	pathDir := t.TempDir()
	pathLog := filepath.Join(t.TempDir(), "path-handoff.log")
	pathStub := "#!/bin/sh\nprintf '%s\\n' \"$*\" >>" + shellQuote(pathLog) + "\nexit 0\n"
	if err := os.WriteFile(filepath.Join(pathDir, "agent-session"), []byte(pathStub), 0o755); err != nil {
		t.Fatal(err)
	}
	cmd := strings.ReplaceAll(execCmd, "{6}", shellQuote("11111111-2222-3333-4444-555555555555"))
	cmd = strings.ReplaceAll(cmd, "{2}", shellQuote("[C] path fallback"))
	c := exec.Command("sh", "-c", cmd)
	c.Stdin = strings.NewReader("y")
	c.Env = append(os.Environ(), "PATH="+pathDir+":/usr/bin:/bin")
	if out, err := c.CombinedOutput(); err != nil {
		t.Fatalf("PATH fallback failed: %v\nout: %s", err, out)
	}
	if got := calls(t, pathLog); got != "handoff --launch 11111111-2222-3333-4444-555555555555\n" {
		t.Errorf("PATH fallback calls = %q, want handoff --launch", got)
	}
}
