package picker

import (
	"errors"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strings"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
)

// repoKey identifies the repository a cwd belongs to by an id its main checkout
// and every one of its linked worktrees share: the absolute --git-common-dir,
// which is "<repo>/.git" for all of them. When cwd does not exist on disk
// (os.Stat reports fs.ErrNotExist, e.g. a reaped worktree), repoKey walks up to
// the nearest existing ancestor before running git, so "<repo>/.worktrees/<name>"
// resolves through "<repo>/.worktrees" to the same "<repo>/.git". Other stat
// errors (such as permission failures) do not walk up and are left to git. ""
// means cwd (or its nearest existing ancestor) is not inside a git repo, or git
// failed -- the caller treats that as "cannot scope by repo".
//
// Because existingAncestor does not verify whether the reached ancestor belongs
// to the same repository as the deleted cwd, ancestor traversal can cross
// repository boundaries: a deleted nested repository or sibling worktree
// located inside another git repository's tree resolves to that outer
// repository's key.
func repoKey(cwd string) string {
	if cwd == "" {
		return ""
	}
	dir := existingAncestor(cwd)
	out, err := exec.Command("git", "-C", dir, "rev-parse", "--path-format=absolute", "--git-common-dir").Output()
	if err != nil {
		return ""
	}
	key := strings.TrimSpace(string(out))
	if key == "" {
		return ""
	}
	return filepath.Clean(key)
}

// existingAncestor returns path unchanged when os.Stat succeeds or fails for a
// reason other than fs.ErrNotExist. When path does not exist, it walks up
// parent directories until it reaches an existing entry, a non-ErrNotExist
// error, or the root of the path. path is expected to be absolute; if a
// non-existent relative path is passed, filepath.Dir walks up to "." (the
// process's working directory) and stops there.
func existingAncestor(path string) string {
	if _, err := os.Stat(path); !errors.Is(err, fs.ErrNotExist) {
		return path
	}
	dir := filepath.Clean(path)
	if dir == path {
		dir = filepath.Dir(dir)
	}
	for {
		if _, err := os.Stat(dir); !errors.Is(err, fs.ErrNotExist) {
			return dir
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return dir
		}
		dir = parent
	}
}

// repoKeyCache memoizes repoKey per cwd. The picker resolves a key for every
// listed row and rows cluster onto a handful of worktrees, so this collapses
// tens of git invocations into one per distinct cwd (mirrors worktreeCache).
type repoKeyCache map[string]string

func (c repoKeyCache) key(cwd string) string {
	if k, ok := c[cwd]; ok {
		return k
	}
	k := repoKey(cwd)
	c[cwd] = k
	return k
}

// filterSameRepo keeps the rows whose cwd resolves to wantKey. keyOf is injected
// so the rule is testable without a filesystem; Run passes repoKeyCache{}.key.
func filterSameRepo(rows []db.Row, wantKey string, keyOf func(string) string) []db.Row {
	var out []db.Row
	for _, r := range rows {
		if keyOf(rowCwd(r)) == wantKey {
			out = append(out, r)
		}
	}
	return out
}
