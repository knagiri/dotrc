package picker

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/knagiri/dotrc/src/claude-queue/internal/db"
	"github.com/knagiri/dotrc/src/claude-queue/internal/roster"
)

// transcriptStatus is the outcome of looking for a session's transcript.
type transcriptStatus int

const (
	// transcriptFound: Path is a transcript on disk, the recorded one or the
	// single <configDir>/projects/*/<id>.jsonl.
	transcriptFound transcriptStatus = iota
	// transcriptMissing: no transcript was found, and every place that could
	// hold one was checked (a missing projects dir counts as checked).
	transcriptMissing
	// transcriptAmbiguous: several project dirs hold <id>.jsonl, so none can be
	// picked. A transcript exists, which is what separates it from missing.
	transcriptAmbiguous
	// transcriptUnknown: a lookup failed for a reason other than "not there"
	// (permissions, I/O), so absence was not established.
	transcriptUnknown
)

// transcriptLookup is what resolving a session's transcript found. Path is the
// recorded path unless the lookup found the transcript elsewhere.
type transcriptLookup struct {
	Path       string
	Status     transcriptStatus
	Candidates []string // transcriptAmbiguous: every match
	Err        error    // transcriptUnknown: the first error that was not "not there"
}

// transcriptIndex finds a session's transcript under <configDir>/projects.
// The directory scan runs at most once, on the first lookup that needs it, so a
// listing pays for one scan however many of its rows have a recorded path that
// is missing. It is meant for one listing or one pick, not to be kept: it never
// refreshes.
//
// The lookup is by file name, never by glob, so a session id is not read as a
// pattern.
type transcriptIndex struct {
	configDir string
	cfgErr    error // roster.ConfigDir failed: configDir is unusable

	built   bool
	byName  map[string][]string // "<id>.jsonl" -> paths, unchecked
	walkErr error               // first scan error that was not "not there"
}

// newTranscriptIndex indexes the config dir this process's claude resolves
// (roster.ConfigDir), the same one the foreign check in describeTarget measures
// against: a transcript under another config dir would not be resumable anyway.
func newTranscriptIndex() *transcriptIndex {
	dir, err := roster.ConfigDir()
	return &transcriptIndex{configDir: dir, cfgErr: err}
}

// notThere reports an error that means "the file is not there" rather than "it
// could not be checked". ENOTDIR is a path through a file, e.g. a stray file in
// projects/.
func notThere(err error) bool {
	return errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR)
}

// statFile stats path (following symlinks). ok is true for a regular file; a
// path that is absent or not a regular file is (false, nil), and any other
// failure is returned.
func statFile(path string) (fs.FileInfo, bool, error) {
	if path == "" {
		return nil, false, nil
	}
	fi, err := os.Stat(path)
	if err != nil {
		if notThere(err) {
			return nil, false, nil
		}
		return nil, false, err
	}
	return fi, fi.Mode().IsRegular(), nil
}

func (x *transcriptIndex) build() {
	if x.built {
		return
	}
	x.built = true
	x.byName = map[string][]string{}
	projects := filepath.Join(x.configDir, "projects")
	dirs, err := os.ReadDir(projects)
	if err != nil {
		if !notThere(err) {
			x.walkErr = err
		}
		return
	}
	for _, d := range dirs {
		// Not filtered by d.IsDir: a project dir that is a symlink to a
		// directory is not a directory in the entry's own type. ReadDir
		// follows the link, and a regular file fails with ENOTDIR (skipped).
		dir := filepath.Join(projects, d.Name())
		files, err := os.ReadDir(dir)
		if err != nil {
			if !notThere(err) && x.walkErr == nil {
				x.walkErr = err
			}
			continue
		}
		for _, f := range files {
			if strings.HasSuffix(f.Name(), ".jsonl") {
				x.byName[f.Name()] = append(x.byName[f.Name()], filepath.Join(dir, f.Name()))
			}
		}
	}
}

// resolve returns the transcript of sessionID: recorded when it is on disk,
// otherwise the one <configDir>/projects/*/<sessionID>.jsonl when exactly one
// project dir holds it. Several is transcriptAmbiguous and none is
// transcriptMissing, with Path left at recorded for both.
//
// The ledger's transcript_path is whatever the latest hook event reported, and
// that can name a file that does not exist: a session started in a repo root
// and resumed from a subdirectory is reported under the subdirectory's project
// dir, while its transcript stays in the one it was started in.
//
// Only "not there" counts as missing. Any other failure is transcriptUnknown,
// so a read error is never taken for absence. Two paths to the same file (a
// symlinked project dir) count as one match.
func (x *transcriptIndex) resolve(recorded, sessionID string) transcriptLookup {
	res := transcriptLookup{Path: recorded, Status: transcriptMissing}
	if _, ok, err := statFile(recorded); ok {
		res.Status = transcriptFound
		return res
	} else if err != nil {
		res.Status, res.Err = transcriptUnknown, err
		return res
	}
	name := sessionID + ".jsonl"
	if sessionID == "" || filepath.Base(name) != name {
		return res
	}
	if x.cfgErr != nil {
		res.Status, res.Err = transcriptUnknown, x.cfgErr
		return res
	}
	if x.configDir == "" {
		return res
	}
	x.build()

	var infos []fs.FileInfo
	var firstErr error
	for _, p := range x.byName[name] {
		fi, ok, err := statFile(p)
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		if !ok || sameAsAny(infos, fi) {
			continue
		}
		infos = append(infos, fi)
		res.Candidates = append(res.Candidates, p)
	}
	switch len(res.Candidates) {
	case 1:
		res.Path, res.Status = res.Candidates[0], transcriptFound
		res.Candidates = nil
	case 0:
		if firstErr == nil {
			firstErr = x.walkErr
		}
		if firstErr != nil {
			res.Status, res.Err = transcriptUnknown, firstErr
		}
	default:
		res.Status = transcriptAmbiguous
	}
	return res
}

func sameAsAny(infos []fs.FileInfo, fi fs.FileInfo) bool {
	for _, o := range infos {
		if os.SameFile(o, fi) {
			return true
		}
	}
	return false
}

// resolveRow is resolve for a ledger row.
func (x *transcriptIndex) resolveRow(row db.Row) transcriptLookup {
	return x.resolve(rowTranscript(row), row.SessionID)
}

// resolveTranscript is the one-shot form for a single session: it builds its
// own index.
func resolveTranscript(recorded, sessionID string) transcriptLookup {
	return newTranscriptIndex().resolve(recorded, sessionID)
}

// reportLookupError notes on stderr that a transcript lookup could not be
// completed, once per caller. The rows it affects are kept rather than judged.
func reportLookupError(err error) {
	fmt.Fprintf(os.Stderr, "claude-queue: transcript lookup failed: %v\n", err)
}
