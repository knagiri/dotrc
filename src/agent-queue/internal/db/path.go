package db

import (
	"os"
	"path/filepath"
)

// DefaultPath is where the queue database lives.
//
// Resolution order:
//  1. AGENT_QUEUE_DB (when non-empty)
//  2. CLAUDE_QUEUE_DB (legacy override, when non-empty)
//  3. ${XDG_STATE_HOME:-$HOME/.local/state}/agent-queue/session-queue.db when
//     it already exists
//  4. $HOME/.claude/session-queue.db when the new path does not exist yet but
//     the legacy database does (seamless takeover on upgraded hosts)
//  5. ${XDG_STATE_HOME:-$HOME/.local/state}/agent-queue/session-queue.db on a
//     fresh install
func DefaultPath() string {
	return resolveDefaultPath(os.Getenv, os.UserHomeDir, fileExists)
}

func resolveDefaultPath(getenv func(string) string, userHome func() (string, error), exists func(string) bool) string {
	if p := getenv("AGENT_QUEUE_DB"); p != "" {
		return p
	}
	if p := getenv("CLAUDE_QUEUE_DB"); p != "" {
		return p
	}
	home, err := userHome()
	if err != nil {
		return "session-queue.db"
	}
	stateHome := getenv("XDG_STATE_HOME")
	if stateHome == "" {
		stateHome = filepath.Join(home, ".local", "state")
	}
	newPath := filepath.Join(stateHome, "agent-queue", "session-queue.db")
	if exists(newPath) {
		return newPath
	}
	oldPath := filepath.Join(home, ".claude", "session-queue.db")
	if exists(oldPath) {
		return oldPath
	}
	return newPath
}

func fileExists(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && !fi.IsDir()
}

// DebugLogPath returns the debug log file sitting beside the active queue DB.
func DebugLogPath() string {
	return filepath.Join(filepath.Dir(DefaultPath()), "session-queue.log")
}

// ASCIIEnabled reports whether ASCII icon fallback is active
// (AGENT_QUEUE_ASCII takes precedence over legacy CLAUDE_QUEUE_ASCII).
func ASCIIEnabled() bool {
	return lookupBoolEnv(os.LookupEnv, "AGENT_QUEUE_ASCII", "CLAUDE_QUEUE_ASCII")
}

// DebugEnabled reports whether debug logging is active
// (AGENT_QUEUE_DEBUG takes precedence over legacy CLAUDE_QUEUE_DEBUG).
func DebugEnabled() bool {
	return lookupBoolEnv(os.LookupEnv, "AGENT_QUEUE_DEBUG", "CLAUDE_QUEUE_DEBUG")
}

// lookupBoolEnv checks primary first; when primary is set (even to "0" or ""),
// it wins over fallback so a caller can explicitly disable a legacy flag.
func lookupBoolEnv(lookup func(string) (string, bool), primary, fallback string) bool {
	if v, ok := lookup(primary); ok {
		return v == "1"
	}
	if v, ok := lookup(fallback); ok {
		return v == "1"
	}
	return false
}
