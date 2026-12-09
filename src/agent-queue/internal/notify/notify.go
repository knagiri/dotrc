// Package notify is the inbox's wake-up channel: one trigger file per
// recipient session in a directory beside the queue DB. A sender touches the
// recipient's file after storing a message (Touch); a waiter watches the
// directory (NewWatcher) and re-reads the DB whenever it changes. The file
// carries no content: the DB is the only record of what was sent, and the
// trigger only says "look again".
package notify

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"
)

// Dir is the trigger directory of the queue DB at dbPath: "notify" beside it.
// It is "" (no triggers) for an in-memory or URI database, which has no
// directory of its own.
func Dir(dbPath string) string {
	if dbPath == "" || dbPath == ":memory:" || strings.HasPrefix(dbPath, "file:") {
		return ""
	}
	abs, err := filepath.Abs(dbPath)
	if err != nil {
		return ""
	}
	return filepath.Join(filepath.Dir(abs), "notify")
}

// validID refuses a session id that would name a file outside the directory.
func validID(sessionID string) error {
	if sessionID == "" || sessionID == "." || strings.Contains(sessionID, "..") ||
		strings.ContainsAny(sessionID, "/\\\x00") {
		return fmt.Errorf("notify: session id %q cannot name a trigger file", sessionID)
	}
	return nil
}

// Touch creates or updates the trigger file of sessionID in dir, creating dir
// when it is missing. A watcher sees the write's close (or the creation, or the
// mtime change).
func Touch(dir, sessionID string) error {
	if dir == "" {
		return errors.New("notify: no trigger directory")
	}
	if err := validID(sessionID); err != nil {
		return err
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("notify: %w", err)
	}
	path := filepath.Join(dir, sessionID)
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY, 0o600)
	if err != nil {
		return fmt.Errorf("notify: %w", err)
	}
	if err := f.Close(); err != nil {
		return fmt.Errorf("notify: %w", err)
	}
	now := time.Now()
	if err := os.Chtimes(path, now, now); err != nil {
		return fmt.Errorf("notify: %w", err)
	}
	return nil
}

// Watcher waits for a change in the trigger directory.
type Watcher interface {
	// Wait returns once the directory may have changed, d has passed, or ctx
	// is done, whichever is first. Returning says only "look again": a caller
	// re-reads the DB after every return.
	Wait(ctx context.Context, d time.Duration) error
	Close() error
}

// FallbackInterval is how often a PollWatcher returns, at the longest.
const FallbackInterval = 2 * time.Second

// PollWatcher is the Watcher with no change notification: it returns every
// FallbackInterval (or sooner, at d).
type PollWatcher struct{}

func (PollWatcher) Wait(ctx context.Context, d time.Duration) error {
	t := time.NewTimer(min(d, FallbackInterval))
	defer t.Stop()
	select {
	case <-ctx.Done():
	case <-t.C:
	}
	return nil
}

func (PollWatcher) Close() error { return nil }

// NewWatcher watches dir, creating it when it is missing. Where the platform
// has no change notification, or it cannot be set up, it returns a PollWatcher
// along with the reason it fell back (nil when it did not).
func NewWatcher(dir string) (Watcher, error) {
	if dir == "" {
		return PollWatcher{}, errors.New("notify: no trigger directory")
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return PollWatcher{}, fmt.Errorf("notify: %w", err)
	}
	w, err := newPlatformWatcher(dir)
	if err != nil {
		return PollWatcher{}, err
	}
	return w, nil
}
