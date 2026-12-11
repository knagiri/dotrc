package picker

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"syscall"
	"testing"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
)

// TestHandoffBind_ConfirmAndCancel verifies that ctrl-s asks before handing
// off, shows the expected direction derived from the row's agent tag across
// all current-row and tree prefixes (Unicode and ASCII), calls the sibling
// `agent-session handoff --launch <id>` (without --mark-done) on y/Y, reloads
// the listing, surfaces stdout results and stderr warnings/failures across
// both exit 0 and non-zero exits, and does nothing on 'n' or EOF.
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
	if !strings.HasPrefix(bind, "ctrl-s:execute") || !strings.Contains(bind, "+reload(") {
		t.Fatalf("handoffBind = %q, want ctrl-s:execute...+reload(...)", bind)
	}
	if !slices.Contains(fzfArgs(bind), bind) {
		t.Errorf("fzfArgs does not carry the ctrl-s bind")
	}

	// Verify placeholders align with FormatLine's actual colSessionID and colTitle columns.
	sidPH := "{" + strconv.Itoa(colSessionID+1) + "}"
	titlePH := "{" + strconv.Itoa(colTitle+1) + "}"
	row := db.Row{SessionID: "sid-123", EffectiveState: "idle_done", CreatedAt: nowMinus(60)}
	fields := strings.Split(FormatLine(row, "[G] demo", "w", "", false, nowUnix(), false), "\t")
	if fields[colSessionID] != "sid-123" || !strings.Contains(fields[colTitle], "[G] demo") {
		t.Fatalf("column constants drifted: colSessionID=%q colTitle=%q", fields[colSessionID], fields[colTitle])
	}

	execCmd := actionArg(t, bind, "execute")
	if !strings.Contains(execCmd, " "+sidPH+" "+titlePH) {
		t.Fatalf("execute cmd %q does not pass %s %s", execCmd, sidPH, titlePH)
	}
	reload := actionArg(t, bind, "reload")
	if !strings.Contains(reload, "--list") {
		t.Errorf("reload cmd = %q, want --list", reload)
	}

	runBind := func(sid, title, stdin string) string {
		t.Helper()
		cmd := strings.ReplaceAll(execCmd, sidPH, shellQuote(sid))
		cmd = strings.ReplaceAll(cmd, titlePH, shellQuote(title))
		c := exec.Command("sh", "-c", cmd)
		c.Stdin = strings.NewReader(stdin)
		c.Env = append(os.Environ(), "PATH="+filepath.Dir(self)+":/usr/bin:/bin")
		out, err := c.CombinedOutput()
		if err != nil {
			t.Fatalf("%s: %v\nout: %s", cmd, err, out)
		}
		return string(out)
	}

	// Direction detection across all current-row and tree prefixes (Unicode & ASCII).
	cases := []struct {
		name    string
		sid     string
		title   string
		ans     string
		wantDir string
	}{
		{"claude plain", "11111111-2222-3333-4444-555555555555", "[C] work on feature", "y", "claude -> agy"},
		{"claude with [G] in body", "11111111-2222-3333-4444-555555555555", "[C] Fix [G] tag display", "y", "claude -> agy"},
		{"claude current with x [G] in body", "11111111-2222-3333-4444-555555555555", "▶ [C] x [G] tag", "y", "claude -> agy"},
		{"agy plain", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "[G] design task", "Y", "agy -> claude"},
		{"agy current unicode", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "▶ [G] active agy session", "y", "agy -> claude"},
		{"agy current ascii", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "> [G] active ascii", "y", "agy -> claude"},
		{"agy child last unicode", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "└─ [G] design task", "Y", "agy -> claude"},
		{"agy current nested branch", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "▶ │  ├─ [G] nested", "y", "agy -> claude"},
		{"agy nested ascii with backtick", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "> |  `- [G] ascii nested", "y", "agy -> claude"},
		{"agy detached unicode", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "↑ [G] detached agy", "y", "agy -> claude"},
		{"agy orphan unicode", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "✂ [G] orphan agy", "y", "agy -> claude"},
		{"agy detached ascii", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "^ [G] detached ascii", "y", "agy -> claude"},
		{"agy orphan ascii", "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeee0001", "x [G] orphan ascii", "y", "agy -> claude"},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			os.Remove(handoffLog)
			out := runBind(tc.sid, tc.title, tc.ans)
			wantPrompt := "handoff " + tc.sid[:8] + " (" + tc.wantDir + ")? [y/N]"
			if !strings.Contains(out, wantPrompt) {
				t.Errorf("prompt = %q, want %q", out, wantPrompt)
			}
			wantCall := "handoff --launch " + tc.sid + "\n"
			if got := calls(t, handoffLog); got != wantCall {
				t.Errorf("agent-session calls = %q, want %q", got, wantCall)
			}
		})
	}

	// Declining ('n') or EOF leaves agent-session uncalled.
	for _, ans := range []string{"n", ""} {
		os.Remove(handoffLog)
		_ = runBind("11111111-2222-3333-4444-555555555555", "[C] work", ans)
		if got := calls(t, handoffLog); got != "" {
			t.Errorf("ans=%q: agent-session called unexpectedly: %q", ans, got)
		}
	}

	// Exit-0 warning + stdout output: stderr fallback warnings and stdout
	// summary lines must both remain visible (hitting /dev/tty key-wait).
	warnStub := "#!/bin/sh\necho 'agent-session: warning: falling back to deterministic summary' >&2\n" +
		"echo 'handoff  : /tmp/handoff.md'\necho 'summary  : deterministic'\nexit 0\n"
	if err := os.WriteFile(agentSession, []byte(warnStub), 0o755); err != nil {
		t.Fatal(err)
	}
	warnCmd := strings.ReplaceAll(execCmd, sidPH, shellQuote("11111111-2222-3333-4444-555555555555"))
	warnCmd = strings.ReplaceAll(warnCmd, titlePH, shellQuote("[C] warn handoff"))
	wc := exec.Command("sh", "-c", warnCmd)
	wc.Stdin = strings.NewReader("y")
	wc.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	wc.Env = append(os.Environ(), "PATH="+filepath.Dir(self)+":/usr/bin:/bin")
	warnOutBytes, warnErr := wc.CombinedOutput()
	if warnErr != nil {
		t.Fatalf("exit-0 warning handoff failed: %v\nout: %s", warnErr, warnOutBytes)
	}
	if !strings.Contains(string(warnOutBytes), "falling back to deterministic summary") {
		t.Errorf("exit-0 stderr warning not surfaced: %q", string(warnOutBytes))
	}
	if !strings.Contains(string(warnOutBytes), "handoff  : /tmp/handoff.md") || !strings.Contains(string(warnOutBytes), "summary  : deterministic") {
		t.Errorf("exit-0 stdout summary not surfaced: %q", string(warnOutBytes))
	}

	// Exit-0 stdout-only output: launch summary lines must remain visible (hitting /dev/tty key-wait).
	okOutStub := "#!/bin/sh\necho 'handoff  : /tmp/ok-handoff.md'\necho 'attach   : tmux switch-client -t %42'\nexit 0\n"
	if err := os.WriteFile(agentSession, []byte(okOutStub), 0o755); err != nil {
		t.Fatal(err)
	}
	okOutCmd := strings.ReplaceAll(execCmd, sidPH, shellQuote("11111111-2222-3333-4444-555555555555"))
	okOutCmd = strings.ReplaceAll(okOutCmd, titlePH, shellQuote("[C] ok handoff"))
	oc := exec.Command("sh", "-c", okOutCmd)
	oc.Stdin = strings.NewReader("y")
	oc.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	oc.Env = append(os.Environ(), "PATH="+filepath.Dir(self)+":/usr/bin:/bin")
	okOutBytes, okErr := oc.CombinedOutput()
	if okErr != nil {
		t.Fatalf("exit-0 stdout handoff failed: %v\nout: %s", okErr, okOutBytes)
	}
	if !strings.Contains(string(okOutBytes), "handoff  : /tmp/ok-handoff.md") || !strings.Contains(string(okOutBytes), "attach   : tmux switch-client -t %42") {
		t.Errorf("exit-0 stdout launch info not surfaced: %q", string(okOutBytes))
	}

	// Failure propagation: non-zero exit from agent-session surfaces stderr and any stdout.
	failStub := "#!/bin/sh\necho 'handoff boom: missing cwd' >&2\necho 'partial stdout info'\nexit 1\n"
	if err := os.WriteFile(agentSession, []byte(failStub), 0o755); err != nil {
		t.Fatal(err)
	}
	failCmd := strings.ReplaceAll(execCmd, sidPH, shellQuote("11111111-2222-3333-4444-555555555555"))
	failCmd = strings.ReplaceAll(failCmd, titlePH, shellQuote("[C] failing handoff"))
	fc := exec.Command("sh", "-c", failCmd)
	fc.Stdin = strings.NewReader("y")
	fc.SysProcAttr = &syscall.SysProcAttr{Setsid: true}
	fc.Env = append(os.Environ(), "PATH="+filepath.Dir(self)+":/usr/bin:/bin")
	failOutBytes, _ := fc.CombinedOutput()
	if !strings.Contains(string(failOutBytes), "handoff boom: missing cwd") {
		t.Errorf("failure stderr not surfaced: %q", string(failOutBytes))
	}
	if !strings.Contains(string(failOutBytes), "partial stdout info") {
		t.Errorf("failure stdout not surfaced: %q", string(failOutBytes))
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
	cmd := strings.ReplaceAll(execCmd, sidPH, shellQuote("11111111-2222-3333-4444-555555555555"))
	cmd = strings.ReplaceAll(cmd, titlePH, shellQuote("[C] path fallback"))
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
