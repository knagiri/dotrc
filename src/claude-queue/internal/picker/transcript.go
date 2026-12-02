package picker

import (
	"os"
	"path/filepath"

	"github.com/knagiri/dotrc/src/claude-queue/internal/db"
	"github.com/knagiri/dotrc/src/claude-queue/internal/roster"
)

// resolveTranscript returns the transcript file of sessionID: recorded when it
// is on disk, otherwise the one <configDir>/projects/*/<sessionID>.jsonl when
// exactly one project dir holds it. Zero or several matches return recorded
// unchanged, so the callers' own checks (missing, foreign) decide about it.
//
// The ledger's transcript_path is whatever the latest hook event reported, and
// that can name a file that does not exist: a session started in a repo root
// and resumed from a subdirectory is reported under the subdirectory's project
// dir, while its transcript stays in the one it was started in. The lookup is
// by file name rather than by glob so a session id is never read as a pattern.
func resolveTranscript(recorded, configDir, sessionID string) string {
	if isFile(recorded) || configDir == "" || sessionID == "" {
		return recorded
	}
	name := sessionID + ".jsonl"
	if filepath.Base(name) != name {
		return recorded
	}
	projects := filepath.Join(configDir, "projects")
	dirs, err := os.ReadDir(projects)
	if err != nil {
		return recorded
	}
	found := ""
	for _, d := range dirs {
		if !d.IsDir() {
			continue
		}
		p := filepath.Join(projects, d.Name(), name)
		if !isFile(p) {
			continue
		}
		if found != "" {
			return recorded
		}
		found = p
	}
	if found == "" {
		return recorded
	}
	return found
}

// sessionTranscript is resolveTranscript against the config dir this process's
// claude resolves (roster.ConfigDir), the same one the foreign check in
// describeTarget measures against: a transcript found under another config dir
// would not be resumable anyway. When the config dir cannot be resolved the
// recorded path is returned as it is.
func sessionTranscript(recorded, sessionID string) string {
	dir, err := roster.ConfigDir()
	if err != nil {
		return recorded
	}
	return resolveTranscript(recorded, dir, sessionID)
}

// rowTranscriptResolved is sessionTranscript for a ledger row.
func rowTranscriptResolved(row db.Row) string {
	return sessionTranscript(rowTranscript(row), row.SessionID)
}
