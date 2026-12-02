package picker

import (
	"bytes"
	"database/sql"
	"errors"
	"os"
	"path/filepath"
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
// holding <id>.jsonl is found; none or several leave the recorded path for the
// callers' own checks.
func TestResolveTranscript(t *testing.T) {
	const id = "11111111-2222-3333-4444-555555555555"
	cases := []struct {
		name  string
		files []string // relative to the config dir
		rec   string   // relative to the config dir
		want  string   // relative to the config dir
	}{
		{"recorded on disk", []string{"projects/-repo/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl"},
		{"recorded missing, one elsewhere", []string{"projects/-repo/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo/" + id + ".jsonl"},
		{"recorded missing, none", []string{"projects/-repo/other.jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl"},
		{"recorded missing, several", []string{"projects/-a/" + id + ".jsonl", "projects/-b/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			cfg := t.TempDir()
			for _, f := range c.files {
				touch(t, filepath.Join(cfg, f))
			}
			got := resolveTranscript(filepath.Join(cfg, c.rec), cfg, id)
			if want := filepath.Join(cfg, c.want); got != want {
				t.Errorf("resolveTranscript = %q, want %q", got, want)
			}
		})
	}
	// No recorded path at all is resolved the same way.
	cfg := t.TempDir()
	touch(t, filepath.Join(cfg, "projects", "-repo", id+".jsonl"))
	if got, want := resolveTranscript("", cfg, id), filepath.Join(cfg, "projects", "-repo", id+".jsonl"); got != want {
		t.Errorf("resolveTranscript(no recorded) = %q, want %q", got, want)
	}
}

// The open list leaves out a gone row whose transcript is nowhere on disk, and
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

// A pick that does nothing says why in the multiplexer's message line as well
// as on stderr, which the closing popup takes with it: both the DecideAction
// "none" path and the done guard.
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
