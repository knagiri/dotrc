package picker

import (
	"database/sql"
	"os"
	"os/exec"
	"path/filepath"
	"testing"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
)

func TestFilterSameRepo(t *testing.T) {
	rows := []db.Row{
		{SessionID: "a", Cwd: sql.NullString{String: "/repo/.worktrees/x", Valid: true}},
		{SessionID: "b", Cwd: sql.NullString{String: "/other", Valid: true}},
		{SessionID: "c", Cwd: sql.NullString{String: "/repo", Valid: true}},
		{SessionID: "d"}, // no cwd recorded
	}
	keyOf := func(cwd string) string {
		switch cwd {
		case "/repo", "/repo/.worktrees/x":
			return "/repo/.git"
		case "/other":
			return "/other/.git"
		default:
			return "" // "" cwd, or a cwd git cannot resolve
		}
	}
	got := filterSameRepo(rows, "/repo/.git", keyOf)
	if len(got) != 2 || got[0].SessionID != "a" || got[1].SessionID != "c" {
		t.Fatalf("filterSameRepo kept %v, want [a c]", ids(got))
	}
}

// A wantKey of "" (picker cwd not in a repo) must not sweep in the rows whose
// cwd also fails to resolve -- Run handles that case before calling the filter,
// but this pins the filter's raw behavior so a future caller change is noticed.
func TestFilterSameRepo_EmptyWantKeyMatchesNothingUseful(t *testing.T) {
	rows := []db.Row{
		{SessionID: "a", Cwd: sql.NullString{String: "/x", Valid: true}},
		{SessionID: "d"},
	}
	keyOf := func(string) string { return "" }
	got := filterSameRepo(rows, "", keyOf)
	// Every row resolves to "" here, so an empty wantKey would technically match
	// all of them. Run guards against ever calling with wantKey=="" -- this test
	// pins the filter's raw behavior so a future caller change is noticed.
	if len(got) != 2 {
		t.Fatalf("filterSameRepo with empty wantKey kept %d rows, want 2 (raw match)", len(got))
	}
}

func ids(rows []db.Row) []string {
	out := make([]string, len(rows))
	for i, r := range rows {
		out[i] = r.SessionID
	}
	return out
}

func TestRepoKey_ReapedCwd(t *testing.T) {
	if _, err := exec.LookPath("git"); err != nil {
		t.Skip("git not available")
	}

	base, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	repo := filepath.Join(base, "example-repo")
	if err := os.MkdirAll(repo, 0o755); err != nil {
		t.Fatal(err)
	}
	if out, err := exec.Command("git", "-C", repo, "init", "-q").CombinedOutput(); err != nil {
		t.Fatalf("git init: %v: %s", err, out)
	}
	worktreesDir := filepath.Join(repo, ".worktrees")
	if err := os.MkdirAll(worktreesDir, 0o755); err != nil {
		t.Fatal(err)
	}

	want := filepath.Join(repo, ".git")
	if got := repoKey(repo); got != want {
		t.Fatalf("repoKey(repo) = %q, want %q", got, want)
	}

	t.Run("reaped worktree under existing .worktrees dir", func(t *testing.T) {
		gone := filepath.Join(worktreesDir, "gone")
		if got := repoKey(gone); got != want {
			t.Errorf("repoKey(%q) = %q, want %q", gone, got, want)
		}
	})

	t.Run("deep subdir of reaped worktree", func(t *testing.T) {
		goneDeep := filepath.Join(worktreesDir, "gone", "src", "sub")
		if got := repoKey(goneDeep); got != want {
			t.Errorf("repoKey(%q) = %q, want %q", goneDeep, got, want)
		}
	})

	t.Run("trailing slash on reaped worktree", func(t *testing.T) {
		goneSlash := filepath.Join(worktreesDir, "gone") + string(filepath.Separator)
		if got := repoKey(goneSlash); got != want {
			t.Errorf("repoKey(%q) = %q, want %q", goneSlash, got, want)
		}
	})

	t.Run("non-existent path outside git repo", func(t *testing.T) {
		if repoKey(base) != "" {
			t.Skipf("temp dir %q is itself inside a git repo", base)
		}
		outsideGone := filepath.Join(base, "outside", "gone")
		if got := repoKey(outsideGone); got != "" {
			t.Errorf("repoKey(%q) = %q, want empty", outsideGone, got)
		}
	})

	t.Run("non-not-exist error (not a directory) does not climb", func(t *testing.T) {
		file := filepath.Join(repo, "not-a-dir")
		if err := os.WriteFile(file, []byte("x"), 0o644); err != nil {
			t.Fatal(err)
		}
		underFile := filepath.Join(file, "gone")
		if got := repoKey(underFile); got != "" {
			t.Errorf("repoKey(%q) = %q, want empty", underFile, got)
		}
		if got := existingAncestor(underFile); got != underFile {
			t.Errorf("existingAncestor(%q) = %q, want unchanged %q", underFile, got, underFile)
		}
	})

	t.Run("non-not-exist error (permission denied) does not climb", func(t *testing.T) {
		if os.Geteuid() == 0 {
			t.Skip("running as root; chmod 0000 does not deny stat")
		}
		locked := filepath.Join(repo, "locked")
		if err := os.MkdirAll(locked, 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(locked, 0o000); err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.Chmod(locked, 0o755) })

		underLocked := filepath.Join(locked, "gone")
		if got := repoKey(underLocked); got != "" {
			t.Errorf("repoKey(%q) = %q, want empty", underLocked, got)
		}
		if got := existingAncestor(underLocked); got != underLocked {
			t.Errorf("existingAncestor(%q) = %q, want unchanged %q", underLocked, got, underLocked)
		}
	})

	t.Run("non-not-exist error (symlink loop) does not climb", func(t *testing.T) {
		loop := filepath.Join(repo, "loop")
		if err := os.Symlink(loop, loop); err != nil {
			t.Fatal(err)
		}
		if got := repoKey(loop); got != "" {
			t.Errorf("repoKey(%q) = %q, want empty", loop, got)
		}
	})

	t.Run("deleted nested repo resolves to outer repo key", func(t *testing.T) {
		inner := filepath.Join(repo, "nested-repo")
		if err := os.MkdirAll(inner, 0o755); err != nil {
			t.Fatal(err)
		}
		if out, err := exec.Command("git", "-C", inner, "init", "-q").CombinedOutput(); err != nil {
			t.Fatalf("git init nested: %v: %s", err, out)
		}
		innerWant := filepath.Join(inner, ".git")
		if got := repoKey(inner); got != innerWant {
			t.Fatalf("repoKey(%q) before removal = %q, want %q", inner, got, innerWant)
		}
		if err := os.RemoveAll(inner); err != nil {
			t.Fatal(err)
		}
		// Intentional consequence of resolving missing paths via the nearest
		// existing ancestor without repository-boundary tracking.
		if got := repoKey(inner); got != want {
			t.Errorf("repoKey(%q) = %q, want outer %q", inner, got, want)
		}
	})
}
