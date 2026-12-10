//go:build linux

package notify

import (
	"context"
	"errors"
	"fmt"
	"sync"
	"time"

	"golang.org/x/sys/unix"
)

// inotifyWatcher watches the trigger directory with inotify. A pipe beside the
// inotify fd lets a done ctx end a Wait that is blocked in poll.
type inotifyWatcher struct {
	fd       int
	wakeR    int
	wakeW    int
	closeOne sync.Once
}

func newPlatformWatcher(dir string) (Watcher, error) {
	fd, err := unix.InotifyInit1(unix.IN_NONBLOCK | unix.IN_CLOEXEC)
	if err != nil {
		return nil, fmt.Errorf("notify: inotify init: %w", err)
	}
	if _, err := unix.InotifyAddWatch(fd, dir, unix.IN_CLOSE_WRITE|unix.IN_ATTRIB|unix.IN_MOVED_TO|unix.IN_CREATE); err != nil {
		unix.Close(fd)
		return nil, fmt.Errorf("notify: inotify watch %s: %w", dir, err)
	}
	var p [2]int
	if err := unix.Pipe2(p[:], unix.O_NONBLOCK|unix.O_CLOEXEC); err != nil {
		unix.Close(fd)
		return nil, fmt.Errorf("notify: pipe: %w", err)
	}
	return &inotifyWatcher{fd: fd, wakeR: p[0], wakeW: p[1]}, nil
}

func (w *inotifyWatcher) Wait(ctx context.Context, d time.Duration) error {
	if ctx.Err() != nil {
		return nil
	}
	stop := make(chan struct{})
	defer close(stop)
	go func() {
		select {
		case <-ctx.Done():
			_, _ = unix.Write(w.wakeW, []byte{0})
		case <-stop:
		}
	}()
	deadline := time.Now().Add(d)
	for {
		ms := int(time.Until(deadline) / time.Millisecond)
		if ms < 0 {
			ms = 0
		}
		fds := []unix.PollFd{{Fd: int32(w.fd), Events: unix.POLLIN}, {Fd: int32(w.wakeR), Events: unix.POLLIN}}
		n, err := unix.Poll(fds, ms)
		if errors.Is(err, unix.EINTR) {
			if ctx.Err() != nil {
				return nil
			}
			continue
		}
		if err != nil {
			return fmt.Errorf("notify: poll: %w", err)
		}
		if n > 0 {
			drain(w.fd)
			drain(w.wakeR)
		}
		return nil
	}
}

// drain reads fd until it would block, so the next poll waits for new events.
func drain(fd int) {
	buf := make([]byte, 4096)
	for {
		n, err := unix.Read(fd, buf)
		if n <= 0 || err != nil {
			return
		}
	}
}

func (w *inotifyWatcher) Close() error {
	w.closeOne.Do(func() {
		unix.Close(w.fd)
		unix.Close(w.wakeR)
		unix.Close(w.wakeW)
	})
	return nil
}
