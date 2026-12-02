package transcript

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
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
func TestResolve(t *testing.T) {
	const id = "11111111-2222-3333-4444-555555555555"
	cases := []struct {
		name   string
		files  []string // relative to the config dir
		rec    string   // relative to the config dir
		want   string   // relative to the config dir
		status Status
		cands  int
	}{
		{"recorded on disk", []string{"projects/-repo/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl", Found, 0},
		{"recorded missing, one elsewhere", []string{"projects/-repo/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo/" + id + ".jsonl", Found, 0},
		{"recorded missing, none", []string{"projects/-repo/other.jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl", Missing, 0},
		{"recorded missing, several", []string{"projects/-a/" + id + ".jsonl", "projects/-b/" + id + ".jsonl"}, "projects/-repo-sub/" + id + ".jsonl", "projects/-repo-sub/" + id + ".jsonl", Ambiguous, 2},
		{"no projects dir", nil, "projects/-repo/" + id + ".jsonl", "projects/-repo/" + id + ".jsonl", Missing, 0},
		{"stray file in projects", []string{"projects/stray"}, "projects/-repo/" + id + ".jsonl", "projects/-repo/" + id + ".jsonl", Missing, 0},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			cfg := t.TempDir()
			for _, f := range c.files {
				touch(t, filepath.Join(cfg, f))
			}
			got := (&Index{configDir: cfg}).Resolve(filepath.Join(cfg, c.rec), id)
			if want := filepath.Join(cfg, c.want); got.Path != want || got.Status != c.status || len(got.Candidates) != c.cands {
				t.Errorf("resolve = %+v, want path %q, status %d, %d candidates", got, want, c.status, c.cands)
			}
		})
	}
	// No recorded path at all is resolved the same way.
	cfg := t.TempDir()
	touch(t, filepath.Join(cfg, "projects", "-repo", id+".jsonl"))
	if got, want := (&Index{configDir: cfg}).Resolve("", id).Path, filepath.Join(cfg, "projects", "-repo", id+".jsonl"); got != want {
		t.Errorf("resolve(no recorded) = %q, want %q", got, want)
	}
}

// A project dir that is a symlink to a directory is searched, and one file
// reached through two such links is one match, not several.
func TestResolve_Symlinks(t *testing.T) {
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
	got := (&Index{configDir: cfg}).Resolve(rec, id)
	if want := filepath.Join(cfg, "projects", "-link", id+".jsonl"); got.Status != Found || got.Path != want {
		t.Fatalf("resolve = %+v, want %q through the symlinked project dir", got, want)
	}
	if err := os.Symlink(elsewhere, filepath.Join(cfg, "projects", "-link2")); err != nil {
		t.Fatal(err)
	}
	if got := (&Index{configDir: cfg}).Resolve(rec, id); got.Status != Found {
		t.Errorf("one file via two links = %+v, want a single match", got)
	}
}

// The guards: a session id that is not a plain file name, an empty id and an
// empty config dir leave the recorded path unchanged and are unknown, not
// missing: nothing was searched, so absence was not established.
func TestResolve_Guards(t *testing.T) {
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
			got := (&Index{configDir: c.dir}).Resolve(rec, c.id)
			if got.Path != rec || got.Status != Unknown || got.Err == nil {
				t.Errorf("resolve = %+v, want the recorded path, unknown with an error", got)
			}
		})
	}
}

// A lookup that fails for a reason other than "not there" is unknown, never
// missing: the config dir cannot be resolved, or the projects dir is unreadable.
func TestResolve_Errors(t *testing.T) {
	const id = "11111111-2222-3333-4444-555555555555"
	if got := (&Index{cfgErr: errors.New("no home")}).Resolve("/nowhere/x.jsonl", id); got.Status != Unknown || got.Err == nil {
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
	if got := (&Index{configDir: cfg}).Resolve("/nowhere/x.jsonl", id); got.Status != Unknown || got.Err == nil {
		t.Errorf("unreadable projects dir: %+v, want unknown", got)
	}
}
