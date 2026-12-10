package prwatch

import (
	"fmt"
	"os/exec"
	"strings"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/deliver"
	"github.com/knagiri/dotrc/src/agent-queue/internal/hibernate"
	"github.com/knagiri/dotrc/src/agent-queue/internal/multiplexer"
	"github.com/knagiri/dotrc/src/agent-queue/internal/picker"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

// Deps is every effect a PR watch delivery has: polling the PR, the PR watch's
// delegate policy, and the delivery itself (see deliver.Deps, whose fields the
// rest are). Like hibernate.Deps, nothing here is ever filled in when missing,
// so a test that leaves a field nil fails on the nil call instead of reaching
// a real claude or tmux; RealDeps is the only place the real ones are wired.
type Deps struct {
	// Poll reads a PR (Poll with GhRunner).
	Poll func(pr, dir string) (Activity, error)
	// Hibernate is how a running session is stopped before it is resumed
	// (deliver.Deps.Hibernate).
	Hibernate hibernate.Deps
	// RunningDelegates maps a session to its delegates still running with
	// open work (db.RunningDelegateCounts).
	RunningDelegates func() (map[string]int, error)
	// The rest are deliver.Deps's fields of the same name.
	Transcript          func(recorded, sessionID string) transcript.Lookup
	InConfigDir         func(path string) bool
	IsDir               func(path string) bool
	SessionName         func(cwd string) string
	WindowName          func(transcript, sessionID string) string
	SessionExists       func(name string) bool
	LastAttachedSession func() (string, error)
	TmuxServerRunning   func() bool
	// DaemonRunning reports whether the claude daemon is up (DaemonRunning).
	DaemonRunning func() (bool, error)
	Registry      *provider.Registry
	Run           func(argv, env []string, dir string) error
}

// DeliverDeps is the delivery half of d.
func (d Deps) DeliverDeps() deliver.Deps {
	return deliver.Deps{
		Hibernate:           d.Hibernate,
		Transcript:          d.Transcript,
		InConfigDir:         d.InConfigDir,
		IsDir:               d.IsDir,
		SessionName:         d.SessionName,
		WindowName:          d.WindowName,
		SessionExists:       d.SessionExists,
		LastAttachedSession: d.LastAttachedSession,
		TmuxServerRunning:   d.TmuxServerRunning,
		DaemonRunning:       d.DaemonRunning,
		Registry:            d.Registry,
		Run:                 d.Run,
	}
}

// RealDeps wires Deps to gh, the ledger behind hd's LatestEvent, tmux and
// the registered providers.
func RealDeps(hd hibernate.Deps, runningDelegates func() (map[string]int, error)) Deps {
	return RealDepsWithRegistry(hd, runningDelegates, provider.DefaultRegistry())
}

// RealDepsWithRegistry wires Deps against reg.
func RealDepsWithRegistry(hd hibernate.Deps, runningDelegates func() (map[string]int, error), reg *provider.Registry) Deps {
	return Deps{
		Poll:                func(pr, dir string) (Activity, error) { return Poll(pr, dir, GhRunner) },
		Hibernate:           hd,
		RunningDelegates:    runningDelegates,
		Transcript:          transcript.Resolve,
		InConfigDir:         roster.TranscriptInConfigDir,
		IsDir:               isDir,
		SessionName:         picker.SessionName,
		WindowName:          picker.ResumeWindowName,
		SessionExists:       multiplexer.SessionExists,
		LastAttachedSession: multiplexer.LastAttachedSession,
		TmuxServerRunning: func() bool {
			_, ok := multiplexer.Tmux().ServerPID()
			return ok
		},
		DaemonRunning: DaemonRunning,
		Registry:      reg,
		Run: func(argv, env []string, dir string) error {
			cmd := exec.Command(argv[0], argv[1:]...)
			cmd.Env, cmd.Dir = env, dir
			if out, err := cmd.CombinedOutput(); err != nil {
				return fmt.Errorf("%s: %w: %s", argv[0], err, strings.TrimSpace(string(out)))
			}
			return nil
		},
	}
}

// Deliver hands msg to the session of watch p (see deliver.Deliver for how,
// and for every check that may skip it).
//
// The PR watch's own policy is checked before anything else: a session with
// delegates still running with open work is skipped, whether it is running or
// gone: stopping the delegator would leave their reports without a recipient.
// A skip (hibernate.SkipError) is not counted as a failure by Pass, so it never
// reaches MaxFailures, and nothing but the pr-watch "skipped" log line shows it.
func Deliver(p db.PRWatch, msg string, deps Deps) error {
	policy := deliver.Policy{
		Precheck: func() error {
			delegates, err := deps.RunningDelegates()
			if err != nil {
				return &hibernate.SkipError{Reason: fmt.Sprintf("cannot read its delegates: %v", err)}
			}
			if n := delegates[p.SessionID]; n > 0 {
				return &hibernate.SkipError{Reason: fmt.Sprintf("%d delegate(s) still running with open work", n)}
			}
			return nil
		},
	}
	return deliver.Deliver(Target(p), msg, deps.DeliverDeps(), policy)
}

// Target is the session of watch p, as a delivery resumes it.
func Target(p db.PRWatch) deliver.Target {
	return deliver.Target{
		SessionID:      p.SessionID,
		Agent:          p.Agent,
		Cwd:            p.Cwd,
		TranscriptPath: p.TranscriptPath,
		Kind:           p.Kind,
		Gone:           p.Gone,
	}
}
