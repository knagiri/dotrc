//go:build !linux

package notify

import "errors"

func newPlatformWatcher(string) (Watcher, error) {
	return nil, errors.New("notify: no change notification on this platform")
}
