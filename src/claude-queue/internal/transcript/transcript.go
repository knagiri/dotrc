// Package transcript finds a session's transcript on disk.
//
// The ledger's transcript_path is whatever the latest hook event reported, and
// that can name a file that does not exist: a session started in a repo root
// and resumed from a subdirectory is reported under the subdirectory's project
// dir, while its transcript stays in the one it was started in. Resolution
// falls back to <configDir>/projects/*/<id>.jsonl, under the config dir this
// process's claude resolves (roster.ConfigDir): a transcript under another
// config dir would not be resumable anyway.
package transcript

import (
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"strings"
	"syscall"

	"github.com/knagiri/dotrc/src/claude-queue/internal/roster"
)

// Status is the outcome of looking for a session's transcript.
type Status int

const (
	// Found: Path is a transcript on disk, the recorded one or the single
	// <configDir>/projects/*/<id>.jsonl.
	Found Status = iota
	// Missing: no transcript was found, and every place that could hold one
	// was checked (a missing projects dir counts as checked).
	Missing
	// Ambiguous: several project dirs hold <id>.jsonl, so none can be picked.
	// A transcript exists, which is what separates it from Missing.
	Ambiguous
	// Unknown: a lookup failed for a reason other than "not there"
	// (permissions, I/O), so absence was not established.
	Unknown
)

// Lookup is what resolving a session's transcript found. Path is the recorded
// path unless the lookup found the transcript elsewhere.
type Lookup struct {
	Path       string
	Status     Status
	Candidates []string // Ambiguous: every match
	Err        error    // Unknown: the first error that was not "not there"
}

// Index finds transcripts under <configDir>/projects. The directory scan runs
// at most once, on the first lookup that needs it, so resolving many sessions
// pays for one scan however many of them have a recorded path that is missing.
// It is meant for one pass over the ledger, not to be kept: it never refreshes.
//
// The lookup is by file name, never by glob, so a session id is not read as a
// pattern.
type Index struct {
	configDir string
	cfgErr    error // roster.ConfigDir failed: configDir is unusable

	built   bool
	byName  map[string][]string // "<id>.jsonl" -> paths, unchecked
	walkErr error               // first scan error that was not "not there"
}

// NewIndex indexes the config dir this process's claude resolves
// (roster.ConfigDir).
func NewIndex() *Index {
	dir, err := roster.ConfigDir()
	return &Index{configDir: dir, cfgErr: err}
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

func (x *Index) build() {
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

// Resolve returns the transcript of sessionID: recorded when it is on disk,
// otherwise the one <configDir>/projects/*/<sessionID>.jsonl when exactly one
// project dir holds it. Several is Ambiguous and none is Missing, with Path
// left at recorded for both.
//
// Only "not there" counts as missing, and only after every place was searched.
// Any other failure, and a lookup that could not search at all (an id that is
// not a plain file name, an empty config dir), is Unknown, so neither a read
// error nor a skipped search is taken for absence. Two paths to the same file (a symlinked
// project dir) count as one match.
func (x *Index) Resolve(recorded, sessionID string) Lookup {
	res := Lookup{Path: recorded, Status: Missing}
	if _, ok, err := statFile(recorded); ok {
		res.Status = Found
		return res
	} else if err != nil {
		res.Status, res.Err = Unknown, err
		return res
	}
	name := sessionID + ".jsonl"
	if sessionID == "" || filepath.Base(name) != name {
		// Nothing was searched, so absence was not established.
		res.Status, res.Err = Unknown, fmt.Errorf("session id %q cannot name a transcript file", sessionID)
		return res
	}
	if x.cfgErr != nil {
		res.Status, res.Err = Unknown, x.cfgErr
		return res
	}
	if x.configDir == "" {
		res.Status, res.Err = Unknown, errors.New("config dir is empty")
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
		res.Path, res.Status = res.Candidates[0], Found
		res.Candidates = nil
	case 0:
		if firstErr == nil {
			firstErr = x.walkErr
		}
		if firstErr != nil {
			res.Status, res.Err = Unknown, firstErr
		}
	default:
		res.Status = Ambiguous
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

// Resolve is the one-shot form for a single session: it builds its own index.
func Resolve(recorded, sessionID string) Lookup {
	return NewIndex().Resolve(recorded, sessionID)
}
