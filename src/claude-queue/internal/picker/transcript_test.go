package picker

import (
	"bytes"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/knagiri/dotrc/src/claude-queue/internal/db"
	"github.com/knagiri/dotrc/src/claude-queue/internal/multiplexer"
	"github.com/knagiri/dotrc/src/claude-queue/internal/roster"
)

func touch(t *testing.T, path string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, nil, 0o644); err != nil {
		t.Fatal(err)
	}
}

// The recorded path wins when it is on disk; otherwise the one project dir
// holding <id>.jsonl is found. None is missing, several is ambiguous; both
// leave the recorded path for the callers.
func TestResolveTranscript(t *testing.T) {
	const id = "11111111-2222-3333-4444-555555555555"
	cases := []struct {
		name   string
		files  []string // relative to the config dir
		rec    string   // relative to the config dir
		want   string   // relative to the config dir
		status transcriptStatus
		cands  int
	}{
		{"recorded on disk", []string{"projects/-repo/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl", transcriptFound, 0},
		{"recorded missing, one elsewhere", []string{"projects/-repo/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo/" + id + ".jsonl", transcriptFound, 0},
		{"recorded missing, none", []string{"projects/-repo/other.jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl", transcriptMissing, 0},
		{"recorded missing, several", []string{"projects/-a/" + id + ".jsonl", "projects/-b/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl", transcriptAmbiguous, 2},
		{"no projects dir", nil, "projects/-repo/" + id + ".jsonl", "projects/-repo/" + id + ".jsonl", transcriptMissing, 0},
		{"stray file in projects", []string{"projects/stray"}, "projects/-repo/" + id + ".jsonl", "projects/-repo/" + id + ".jsonl", transcriptMissing, 0},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			cfg := t.TempDir()
			for _, f := range c.files {
				touch(t, filepath.Join(cfg, f))
			}
			got := (&transcriptIndex{configDir: cfg}).resolve(filepath.Join(cfg, c.rec), id)
			if want := filepath.Join(cfg, c.want); got.Path != want || got.Status != c.status || len(got.Candidates) != c.cands {
				t.Errorf("resolve = %+v, want path %q, status %d, %d candidates", got, want, c.status, c.cands)
			}
		})
	}
	// No recorded path at all is resolved the same way.
	cfg := t.TempDir()
	touch(t, filepath.Join(cfg, "projects", "-repo", id+".jsonl"))
	if got, want := (&transcriptIndex{configDir: cfg}).resolve("", id).Path, filepath.Join(cfg, "projects", "-repo", id+".jsonl"); got != want {
		t.Errorf("resolve(no recorded) = %q, want %q", got, want)
	}
}

// A project dir that is a symlink to a directory is searched, and one file
// reached through two such links is one match, not several.
func TestResolveTranscript_Symlinks(t *testing.T) {
	const id = "11111111-2222-3333-4444-555555555555"
	cfg, elsewhere := t.TempDir(), t.TempDir()
	touch(t, filepath.Join(elsewhere, id+".jsonl"))
	if err := os.MkdirAll(filepath.Join(cfg, "projects"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(elsewhere, filepath.Join(cfg, "projects", "-link")); err != nil {
		t.Fatal(err)
	}
	rec := filepath.Join(cfg, "projects", "-gone", id+".jsonl")
	got := (&transcriptIndex{configDir: cfg}).resolve(rec, id)
	if want := filepath.Join(cfg, "projects", "-link", id+".jsonl"); got.Status != transcriptFound || got.Path != want {
		t.Fatalf("resolve = %+v, want %q through the symlinked project dir", got, want)
	}
	if err := os.Symlink(elsewhere, filepath.Join(cfg, "projects", "-link2")); err != nil {
		t.Fatal(err)
	}
	if got := (&transcriptIndex{configDir: cfg}).resolve(rec, id); got.Status != transcriptFound {
		t.Errorf("one file via two links = %+v, want a single match", got)
	}
}

// The guards: a session id that is not a plain file name, an empty id and an
// empty config dir all leave the recorded path unchanged.
func TestResolveTranscript_Guards(t *testing.T) {
	cfg := t.TempDir()
	touch(t, filepath.Join(cfg, "projects", "-a", "x.jsonl"))
	touch(t, filepath.Join(cfg, "projects", "-a", ".jsonl"))
	touch(t, filepath.Join(cfg, "x.jsonl"))
	for _, c := range []struct{ name, dir, id string }{
		{"dotdot", cfg, "../x"},
		{"slash", cfg, "a/b"},
		{"empty id", cfg, ""},
		{"empty config dir", "", "x"},
	} {
		t.Run(c.name, func(t *testing.T) {
			rec := "/nowhere/rec.jsonl"
			got := (&transcriptIndex{configDir: c.dir}).resolve(rec, c.id)
			if got.Path != rec || got.Status != transcriptMissing {
				t.Errorf("resolve = %+v, want the recorded path, missing", got)
			}
		})
	}
}

// A lookup that fails for a reason other than "not there" is unknown, never
// missing: the config dir cannot be resolved, or the projects dir is unreadable.
func TestResolveTranscript_Errors(t *testing.T) {
	const id = "11111111-2222-3333-4444-555555555555"
	if got := (&transcriptIndex{cfgErr: errors.New("no home")}).resolve("/nowhere/x.jsonl", id); got.Status != transcriptUnknown || got.Err == nil {
		t.Errorf("config dir failure: %+v, want unknown", got)
	}
	cfg := t.TempDir()
	projects := filepath.Join(cfg, "projects")
	touch(t, filepath.Join(projects, "-a", id+".jsonl"))
	if err := os.Chmod(projects, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(projects, 0o755) })
	if _, err := os.ReadDir(projects); err == nil {
		t.Skip("projects dir stays readable (running as root?)")
	}
	if got := (&transcriptIndex{configDir: cfg}).resolve("/nowhere/x.jsonl", id); got.Status != transcriptUnknown || got.Err == nil {
		t.Errorf("unreadable projects dir: %+v, want unknown", got)
	}
}

// captureStderr runs f and returns what it wrote to os.Stderr.
func captureStderr(t *testing.T, f func()) string {
	t.Helper()
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	orig := os.Stderr
	os.Stderr = w
	defer func() { os.Stderr = orig }()
	f()
	w.Close()
	var buf bytes.Buffer
	buf.ReadFrom(r)
	return buf.String()
}

// A gone row is dropped only when its transcript is known to be missing. A row
// whose transcript sits in several project dirs, or whose lookup failed, is
// kept, and the failure is reported once on stderr.
func TestListing_KeepsGoneRowsWhenLookupIsNotConclusive(t *testing.T) {
	seedDB(t,
		"INSERT INTO sessions(session_id, transcript_path, terminated_at) VALUES "+
			"('ambig-1', '/nowhere/ambig-1.jsonl', unixepoch() - 10)",
		"INSERT INTO events(session_id, event_type, state, created_at) VALUES ('ambig-1', 'SessionEnd', 'ended', unixepoch() - 10)",
	)
	cfg := os.Getenv("CLAUDE_CONFIG_DIR")
	touch(t, filepath.Join(cfg, "projects", "-a", "ambig-1.jsonl"))
	touch(t, filepath.Join(cfg, "projects", "-b", "ambig-1.jsonl"))
	if out := listOut(t, time.Now().Unix()); !strings.Contains(out, "ambig-1") {
		t.Errorf("gone row with several transcripts dropped:\n%s", out)
	}

	projects := filepath.Join(cfg, "projects")
	if err := os.Chmod(projects, 0); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { os.Chmod(projects, 0o755) })
	if _, err := os.ReadDir(projects); err == nil {
		t.Skip("projects dir stays readable (running as root?)")
	}
	var out string
	stderr := captureStderr(t, func() { out = listOut(t, time.Now().Unix()) })
	if !strings.Contains(out, "ambig-1") {
		t.Errorf("gone row dropped on a lookup error:\n%s", out)
	}
	if n := strings.Count(stderr, "transcript lookup failed"); n != 1 {
		t.Errorf("stderr reports the lookup failure %d times, want once:\n%s", n, stderr)
	}
}

// The done list titles a row from its resolved transcript too.
func TestDoneListing_TitlesFromResolvedTranscript(t *testing.T) {
	seedDB(t, "INSERT INTO sessions(session_id, transcript_path, done_at) VALUES ('done-moved', '/nowhere/done-moved.jsonl', unixepoch())")
	p := writeTranscript(t, "done-moved")
	if err := os.WriteFile(p, []byte(`{"type":"ai-title","aiTitle":"done moved title"}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if out := listOut(t, time.Now().Unix(), "--done"); !strings.Contains(out, "done moved title") {
		t.Errorf("done row not titled from its resolved transcript:\n%s", out)
	}
}

// The open list leaves out a gone row whose transcript is not found even after resolution, and
// keeps: a gone row whose transcript was found elsewhere (titled from it), a
// working row with no transcript, and a transcript-less gone delegator that a
// listed delegate hangs from.
func TestListing_DropsGoneRowsWithoutTranscript(t *testing.T) {
	seedDB(t,
		"INSERT INTO sessions(session_id, transcript_path, terminated_at) VALUES "+
			"('nofile-1', '/nowhere/nofile-1.jsonl', unixepoch() - 10), "+
			"('moved-1', '/nowhere/moved-1.jsonl', unixepoch() - 10), "+
			"('aaaaaaaa-0000', NULL, unixepoch() - 10), "+
			"('bbbbbbbb-0000', NULL, unixepoch() - 10)",
		"INSERT INTO sessions(session_id) VALUES ('live-1')",
		"INSERT INTO session_links(child_short, parent_session_id) VALUES ('bbbbbbbb', 'aaaaaaaa-0000')",
		"INSERT INTO events(session_id, event_type, state, created_at) VALUES "+
			"('nofile-1', 'SessionEnd', 'ended', unixepoch() - 10), "+
			"('moved-1', 'SessionEnd', 'ended', unixepoch() - 10), "+
			"('aaaaaaaa-0000', 'SessionEnd', 'ended', unixepoch() - 10), "+
			"('bbbbbbbb-0000', 'SessionEnd', 'ended', unixepoch() - 10), "+
			"('live-1', 'UserPromptSubmit', 'working', unixepoch() - 5)",
	)
	moved := writeTranscript(t, "moved-1")
	if err := os.WriteFile(moved, []byte(`{"type":"ai-title","aiTitle":"moved title"}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	writeTranscript(t, "bbbbbbbb-0000")

	out := listOut(t, time.Now().Unix(), "--show-working")
	if strings.Contains(out, "nofile-1") {
		t.Errorf("gone row without a transcript listed:\n%s", out)
	}
	for _, id := range []string{"moved-1", "live-1", "aaaaaaaa-0000", "bbbbbbbb-0000"} {
		if !strings.Contains(out, id) {
			t.Errorf("%s not listed:\n%s", id, out)
		}
	}
	for _, line := range strings.Split(out, "\n") {
		if strings.Contains(line, "moved-1") && !strings.Contains(line, "moved title") {
			t.Errorf("moved-1 not titled from its resolved transcript: %q", line)
		}
	}
}

// describeTarget routes on the resolved transcript: a recorded path that is
// not on disk, with the file in another project dir, resumes.
func TestDescribeTarget_ResolvesMovedTranscript(t *testing.T) {
	cfg := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", cfg)
	real := filepath.Join(cfg, "projects", "-repo", testUUID+".jsonl")
	touch(t, real)
	got := describeTarget(&fakeMux{}, selection{
		SessionID:  testUUID,
		Cwd:        cfg,
		Transcript: filepath.Join(cfg, "projects", "-repo-sub", testUUID+".jsonl"),
	}, func() ([]roster.Agent, error) { return nil, nil })
	if got.TranscriptPath != real || !got.TranscriptExists || got.TranscriptForeign {
		t.Fatalf("target = %+v, want the transcript resolved to %s", got, real)
	}
	if act := DecideAction(got); act.Kind != "resume" {
		t.Errorf("action = %+v, want resume", act)
	}
}

// withFakes points run at a fake multiplexer and roster for one test.
func withFakes(t *testing.T, mux *fakeMux, list func() ([]roster.Agent, error)) {
	t.Helper()
	origMux, origList := detectMux, listRoster
	detectMux = func() multiplexer.Multiplexer { return mux }
	listRoster = list
	t.Cleanup(func() { detectMux, listRoster = origMux, origList })
}

// A pick that does nothing says why in the multiplexer's message line (the
// closing popup takes stderr with it): both the DecideAction "none" path and the
// done guard. These cases check the message line only; stderr is checked in
// TestRun_PickedAncestorWithoutTranscriptIsRefused.
func TestRun_NoneIsDisplayed(t *testing.T) {
	t.Run("decide none", func(t *testing.T) {
		// Any open row, so the popup opens at all.
		seedDB(t, "INSERT INTO sessions(session_id) VALUES ('open-1')",
			"INSERT INTO events(session_id, event_type, state) VALUES ('open-1', 'Stop', 'idle_done')")
		mux := &fakeMux{}
		withFakes(t, mux, func() ([]roster.Agent, error) { return nil, errors.New("no roster") })
		line := FormatLine(db.Row{SessionID: testUUID, EffectiveState: db.StateGone}, "", "", "", false, 0, false)
		run(nil, &bytes.Buffer{}, func(*sql.DB) {}, func(string, []string) (string, error) { return line, nil }, 0)
		if len(mux.messages) != 1 || !strings.Contains(mux.messages[0], "roster unreadable") {
			t.Errorf("messages = %q, want the roster reason", mux.messages)
		}
	})
	t.Run("done guard", func(t *testing.T) {
		seedDB(t, "INSERT INTO sessions(session_id, done_at) VALUES ('done-pick', unixepoch())")
		mux := &fakeMux{}
		withFakes(t, mux, func() ([]roster.Agent, error) {
			t.Error("roster read past the done guard")
			return nil, nil
		})
		line := FormatLine(db.Row{SessionID: "done-pick", EffectiveState: db.StateDone}, "", "", "", false, 0, false)
		run(nil, &bytes.Buffer{}, func(*sql.DB) {}, func(string, []string) (string, error) { return line, nil }, 0)
		if len(mux.messages) != 1 || !strings.Contains(mux.messages[0], "is done: reopen it") {
			t.Errorf("messages = %q, want the reopen hint", mux.messages)
		}
	})
}

// A transcript in several project dirs is not "not on disk": the refusal names
// the dirs.
func TestDescribeTarget_AmbiguousTranscript(t *testing.T) {
	cfg := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", cfg)
	touch(t, filepath.Join(cfg, "projects", "-a", testUUID+".jsonl"))
	touch(t, filepath.Join(cfg, "projects", "-b", testUUID+".jsonl"))
	got := describeTarget(&fakeMux{}, selection{SessionID: testUUID, Cwd: cfg, Transcript: filepath.Join(cfg, "projects", "-c", testUUID+".jsonl")},
		func() ([]roster.Agent, error) { return nil, nil })
	act := DecideAction(got)
	if act.Kind != "none" || !strings.Contains(act.Reason, "several project dirs: -a, -b") || strings.Contains(act.Reason, "not on disk") {
		t.Errorf("action = %+v, want none naming both project dirs", act)
	}
}

// pickLine drives run with a single pick of line and an empty roster.
func pickLine(t *testing.T, mux *fakeMux, line string) {
	t.Helper()
	withFakes(t, mux, func() ([]roster.Agent, error) { return nil, nil })
	run(nil, &bytes.Buffer{}, func(*sql.DB) {}, func(string, []string) (string, error) { return line, nil }, 0)
}

// Picking a row whose transcript moved resumes the original session id, and the
// window is named from the resolved transcript, not the recorded path. A
// successful pick shows no notice.
func TestRun_ResumeUsesResolvedTranscript(t *testing.T) {
	seedDB(t, "INSERT INTO sessions(session_id) VALUES ('open-1')",
		"INSERT INTO events(session_id, event_type, state) VALUES ('open-1', 'Stop', 'idle_done')")
	real := filepath.Join(os.Getenv("CLAUDE_CONFIG_DIR"), "projects", "-repo", testUUID+".jsonl")
	touch(t, real)
	if err := os.WriteFile(real, []byte(`{"type":"ai-title","aiTitle":"moved title"}`+"\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	cwd := t.TempDir()
	mux := &fakeMux{}
	line := FormatLine(db.Row{
		SessionID: testUUID, EffectiveState: db.StateGone,
		Cwd:            sql.NullString{String: cwd, Valid: true},
		TranscriptPath: sql.NullString{String: "/nowhere/" + testUUID + ".jsonl", Valid: true},
	}, "", "", "", false, 0, false)
	pickLine(t, mux, line)

	if len(mux.opened) != 1 {
		t.Fatalf("opened = %+v, messages = %q, want one session", mux.opened, mux.messages)
	}
	got := mux.opened[0]
	if want := []string{"claude", "--resume", testUUID}; !slices.Equal(got.argv, want) {
		t.Errorf("argv = %q, want %q", got.argv, want)
	}
	want := windowNameFor(real, testUUID, "resume")
	if want == "resume-"+shortID(testUUID) {
		t.Fatalf("window name %q is the fallback; the resolved transcript has a title", want)
	}
	if got.window != want {
		t.Errorf("window = %q, want %q (from the resolved transcript)", got.window, want)
	}
	if len(mux.messages) != 0 {
		t.Errorf("messages = %q on a successful pick, want none", mux.messages)
	}
}

// A pick whose action fails says why in the message line: a failed switch and
// a failed session open both go through refuse, not stderr alone.
func TestRun_FailedActionIsDisplayed(t *testing.T) {
	t.Run("switch fails", func(t *testing.T) {
		seedDB(t, "INSERT INTO sessions(session_id) VALUES ('open-1')",
			"INSERT INTO events(session_id, event_type, state) VALUES ('open-1', 'Stop', 'idle_done')")
		// An unreadable roster plus a ledger pane the server still has is the
		// one way describeTarget yields a switch.
		mux := &fakeMux{panes: map[string]bool{"%9": true}, switchErr: errors.New("no client")}
		withFakes(t, mux, func() ([]roster.Agent, error) { return nil, errors.New("no roster") })
		line := FormatLine(db.Row{
			SessionID: testUUID, EffectiveState: "idle_done",
			TmuxPane: sql.NullString{String: "%9", Valid: true},
		}, "", "", "", false, 0, false)
		run(nil, &bytes.Buffer{}, func(*sql.DB) {}, func(string, []string) (string, error) { return line, nil }, 0)
		if len(mux.messages) != 1 || !strings.Contains(mux.messages[0], "switch to %9 failed") {
			t.Errorf("messages = %q, want the switch failure", mux.messages)
		}
	})
	t.Run("open session fails", func(t *testing.T) {
		seedDB(t, "INSERT INTO sessions(session_id) VALUES ('open-1')",
			"INSERT INTO events(session_id, event_type, state) VALUES ('open-1', 'Stop', 'idle_done')")
		touch(t, filepath.Join(os.Getenv("CLAUDE_CONFIG_DIR"), "projects", "-repo", testUUID+".jsonl"))
		mux := &fakeMux{openErr: errors.New("no server")}
		line := FormatLine(db.Row{
			SessionID: testUUID, EffectiveState: db.StateGone,
			Cwd: sql.NullString{String: t.TempDir(), Valid: true},
		}, "", "", "", false, 0, false)
		pickLine(t, mux, line)
		if len(mux.messages) != 1 || !strings.Contains(mux.messages[0], "open session failed: no server") {
			t.Errorf("messages = %q, want the open failure", mux.messages)
		}
	})
}

// Picking a listed gone ancestor that has no transcript opens nothing and says
// why, on stderr and in the message line.
func TestRun_PickedAncestorWithoutTranscriptIsRefused(t *testing.T) {
	seedDB(t,
		"INSERT INTO sessions(session_id, terminated_at) VALUES "+
			"('aaaaaaaa-0000', unixepoch() - 10), ('bbbbbbbb-0000', unixepoch() - 10)",
		"INSERT INTO session_links(child_short, parent_session_id) VALUES ('bbbbbbbb', 'aaaaaaaa-0000')",
		"INSERT INTO events(session_id, event_type, state, created_at) VALUES "+
			"('aaaaaaaa-0000', 'SessionEnd', 'ended', unixepoch() - 10), "+
			"('bbbbbbbb-0000', 'SessionEnd', 'ended', unixepoch() - 10)",
	)
	writeTranscript(t, "bbbbbbbb-0000")
	if out := listOut(t, time.Now().Unix()); !strings.Contains(out, "aaaaaaaa-0000") {
		t.Fatalf("ancestor not listed:\n%s", out)
	}
	mux := &fakeMux{}
	line := FormatLine(db.Row{SessionID: "aaaaaaaa-0000", EffectiveState: db.StateGone}, "", "", "", false, 0, false)
	stderr := captureStderr(t, func() { pickLine(t, mux, line) })
	if len(mux.opened) != 0 {
		t.Errorf("opened = %+v, want nothing", mux.opened)
	}
	const reason = "no transcript path"
	if len(mux.messages) != 1 || !strings.Contains(mux.messages[0], reason) {
		t.Errorf("messages = %q, want the transcript reason", mux.messages)
	}
	if !strings.Contains(stderr, reason) {
		t.Errorf("stderr = %q, want the transcript reason", stderr)
	}
}

// A recorded path that is not on disk, with no copy anywhere, is refused as
// "not on disk".
func TestDescribeTarget_MissingTranscript(t *testing.T) {
	cfg := t.TempDir()
	t.Setenv("CLAUDE_CONFIG_DIR", cfg)
	got := describeTarget(&fakeMux{}, selection{SessionID: testUUID, Cwd: cfg, Transcript: filepath.Join(cfg, "projects", "-c", testUUID+".jsonl")},
		func() ([]roster.Agent, error) { return nil, nil })
	if act := DecideAction(got); act.Kind != "none" || !strings.Contains(act.Reason, "is not on disk") {
		t.Errorf("action = %+v, want none: not on disk", act)
	}
}
