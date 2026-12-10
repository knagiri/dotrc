package notify

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"testing"
	"time"
)

func TestDir(t *testing.T) {
	if got := Dir("/x/y/q.db"); got != "/x/y/notify" {
		t.Errorf("Dir = %q", got)
	}
	for _, p := range []string{"", ":memory:", "file:q.db?mode=memory"} {
		if got := Dir(p); got != "" {
			t.Errorf("Dir(%q) = %q, want none", p, got)
		}
	}
}

func TestTouch_CreatesAndRefusesEscapes(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "notify")
	if err := Touch(dir, "aaaaaaaa-1"); err != nil {
		t.Fatalf("Touch: %v", err)
	}
	if _, err := os.Stat(filepath.Join(dir, "aaaaaaaa-1")); err != nil {
		t.Fatalf("trigger not created: %v", err)
	}
	if di, _ := os.Stat(dir); di.Mode().Perm() != 0o700 {
		t.Errorf("dir mode = %v", di.Mode().Perm())
	}
	for _, id := range []string{"", ".", "..", "../x", "a/b", "a\\b", "a..b"} {
		if err := Touch(dir, id); err == nil {
			t.Errorf("Touch(%q) accepted", id)
		}
	}
	entries, _ := os.ReadDir(filepath.Dir(dir))
	if len(entries) != 1 {
		t.Errorf("files outside the trigger dir: %v", entries)
	}
}

// A touch wakes a waiting watcher long before its timeout.
func TestWatcher_WakesOnTouch(t *testing.T) {
	if runtime.GOOS != "linux" {
		t.Skip("inotify only")
	}
	dir := filepath.Join(t.TempDir(), "notify")
	w, err := NewWatcher(dir)
	if err != nil {
		t.Fatalf("NewWatcher fell back: %v", err)
	}
	defer w.Close()
	go func() {
		time.Sleep(100 * time.Millisecond)
		_ = Touch(dir, "aaaaaaaa-1")
	}()
	start := time.Now()
	if err := w.Wait(context.Background(), 20*time.Second); err != nil {
		t.Fatal(err)
	}
	if el := time.Since(start); el > 5*time.Second {
		t.Errorf("woke after %s, not on the touch", el)
	}
}

func TestWatcher_TimesOutAndCancels(t *testing.T) {
	w, _ := NewWatcher(filepath.Join(t.TempDir(), "notify"))
	defer w.Close()
	start := time.Now()
	if err := w.Wait(context.Background(), 50*time.Millisecond); err != nil {
		t.Fatal(err)
	}
	if el := time.Since(start); el > 2*time.Second {
		t.Errorf("timeout took %s", el)
	}
	ctx, cancel := context.WithCancel(context.Background())
	go func() { time.Sleep(50 * time.Millisecond); cancel() }()
	start = time.Now()
	_ = w.Wait(ctx, 20*time.Second)
	if el := time.Since(start); el > 5*time.Second {
		t.Errorf("cancel took %s", el)
	}
}

func TestPollWatcher_CapsAtInterval(t *testing.T) {
	start := time.Now()
	_ = PollWatcher{}.Wait(context.Background(), time.Hour)
	if el := time.Since(start); el > FallbackInterval+time.Second {
		t.Errorf("poll waited %s", el)
	}
}
