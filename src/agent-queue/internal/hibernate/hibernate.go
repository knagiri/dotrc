package hibernate

import (
	"database/sql"
	"errors"
	"fmt"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/multiplexer"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/reconcile"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/sessionproc"
)

// Deps is every effect Hibernate has on the world. Hibernate never fills in a
// missing one, so a test that leaves a field nil fails on the nil call rather
// than reaching a real process or a real tmux server; RealDeps is the only
// place the real ones are wired.
type Deps struct {
	// FindPane resolves the pane a pid runs in (multiplexer FindPane).
	FindPane func(pid int) (string, bool)
	// WindowOf returns the window id holding a pane.
	WindowOf func(pane string) (string, error)
	// VisibleWindows returns the window ids attached clients are showing.
	VisibleWindows func() (map[string]bool, error)
	// End SIGTERMs pid and waits for the roster to drop sessionID; an error
	// means it is still listed, or the signal failed.
	End func(pid int, sessionID string) error
	// PaneExists reports whether a pane is still there.
	PaneExists func(pane string) bool
	// KillPane closes a pane (and its window, when it is the last pane).
	KillPane func(pane string) error
	// Stop stops a background session (`claude stop`).
	Stop func(sessionID string) error
	// List reads the `claude agents` listing. check calls it again right
	// before acting, because Candidates' read can be minutes old.
	List func() ([]roster.Agent, error)
	// LatestEvent reads the session's latest ledger event (state, unix time;
	// found false when there is none). check compares it with the idle_done
	// Candidates saw, because a session that ran a whole turn since then is
	// idle again by status alone.
	LatestEvent func(sessionID string) (state string, createdAt int64, found bool, err error)

	// Optional multi-provider overrides. When nil, the single-provider fields
	// above are used (preserving compatibility with existing unit tests).
	ListFor            func(agent string) ([]roster.Agent, error)
	EndFor             func(agent string, pid int, sessionID string) error
	StopFor            func(agent, sessionID string) error
	RequiresIdleStatus func(agent string) bool
	HasSessionEnd      func(agent string) bool
	TerminateSession   func(sessionID string) error
}

// RealDeps wires Deps to tmux, signals, registered providers and the ledger
// behind conn.
func RealDeps(conn *sql.DB) Deps {
	return RealDepsWithRegistry(conn, provider.DefaultRegistry())
}

// RealDepsWithRegistry wires Deps against reg.
func RealDepsWithRegistry(conn *sql.DB, reg *provider.Registry) Deps {
	mux := multiplexer.Tmux()
	return Deps{
		FindPane:       mux.FindPane,
		WindowOf:       multiplexer.WindowOf,
		VisibleWindows: multiplexer.VisibleWindows,
		End:            sessionproc.End,
		PaneExists:     mux.PaneExists,
		KillPane:       multiplexer.KillPane,
		Stop:           reconcile.Stop,
		List:           roster.List,
		LatestEvent: func(id string) (string, int64, bool, error) {
			return db.LatestEvent(conn, id)
		},
		ListFor: func(agent string) ([]roster.Agent, error) {
			p, err := reg.Lookup(agent)
			if err != nil {
				return nil, err
			}
			return p.List()
		},
		EndFor: func(agent string, pid int, sessionID string) error {
			p, err := reg.Lookup(agent)
			if err != nil {
				return err
			}
			return sessionproc.EndWithList(pid, sessionID, p.List)
		},
		StopFor: func(agent, sessionID string) error {
			p, err := reg.Lookup(agent)
			if err != nil {
				return err
			}
			return p.StopBackground(sessionID)
		},
		RequiresIdleStatus: func(agent string) bool {
			p, ok := reg.Get(agent)
			return !ok || p.RequiresIdleStatus()
		},
		HasSessionEnd: func(agent string) bool {
			p, ok := reg.Get(agent)
			return !ok || p.HasSessionEnd()
		},
		TerminateSession: func(sessionID string) error {
			return db.TerminateSession(conn, sessionID)
		},
	}
}

// SkipError is a Hibernate that decided not to act. Nothing was stopped.
type SkipError struct{ Reason string }

func (e *SkipError) Error() string { return e.Reason }

// IsSkip reports whether err is a SkipError, i.e. Hibernate left the session
// alone on purpose rather than failing partway.
func IsSkip(err error) bool {
	var s *SkipError
	return errors.As(err, &s)
}

// Hibernate stops c's process, leaving its work open.
//
// A background session is stopped with `claude stop`. An interactive one is
// SIGTERM'd and, once the roster no longer lists it, its pane is
// closed: a resume opens a fresh window, so the shell the pane falls back to
// would only be clutter. The pane is resolved from the process, never from the
// ledger, whose recorded id can belong to a since-replaced tmux server.
//
// It is skipped, with nothing stopped, when
//   - no pane can be found for the process (started outside tmux, or under
//     another tmux server): closing it would leave nothing for the person to
//     find, and stopping it without the pane would leave an empty shell
//     behind in some unknown place;
//   - the session is no longer listed exactly once in the roster with status
//     idle. Candidates judged that some time ago, and each interactive
//     stop before this one can wait up to 10s, so the session may have started
//     a turn since; a listing that cannot be read is a skip too;
//   - the session's latest ledger event is no longer the idle_done Candidates
//     judged (a different state, or the same state at a later time): status
//     alone cannot tell, since a session that ran a whole turn in between is
//     idle again. An unreadable ledger is a skip too;
//   - the pane's window is on screen in an attached client. Someone is looking
//     at it, whatever the idle clock says.
//
// A session still listed 10s after the SIGTERM is reported as an error with
// its pane left open: it was not stopped, and closing the pane would kill it
// without the transcript flush the SIGTERM was meant to allow.
func Hibernate(c Candidate, deps Deps) error {
	pane, err := check(c, deps)
	if err != nil {
		return err
	}
	agent := db.NormalizeAgent(c.Agent)
	if c.Kind == roster.KindBackground {
		if deps.StopFor != nil {
			return deps.StopFor(agent, c.SessionID)
		}
		return deps.Stop(c.SessionID)
	}
	endErr := error(nil)
	if deps.EndFor != nil {
		endErr = deps.EndFor(agent, c.PID, c.SessionID)
	} else {
		endErr = deps.End(c.PID, c.SessionID)
	}
	if endErr != nil {
		return fmt.Errorf("%w; pane %s left open", endErr, pane)
	}
	if deps.PaneExists(pane) {
		if err := deps.KillPane(pane); err != nil {
			return fmt.Errorf("process stopped, but closing pane %s failed: %w", pane, err)
		}
	}
	// Providers without a SessionEnd hook (agy) would otherwise stay marked
	// running in the ledger until the next reconcile pass.
	if deps.HasSessionEnd != nil && !deps.HasSessionEnd(agent) && deps.TerminateSession != nil {
		if err := deps.TerminateSession(c.SessionID); err != nil {
			return fmt.Errorf("process stopped, but recording gone state failed: %w", err)
		}
	}
	return nil
}

// Check runs Hibernate's skip decisions without stopping anything, for a dry
// run: it reads the `claude agents` listing, the ledger and tmux, and changes
// nothing. A nil error means Hibernate would go on to stop c.
func Check(c Candidate, deps Deps) error {
	_, err := check(c, deps)
	return err
}

// check is the read-only half of Hibernate. It returns the pane an interactive
// session runs in ("" for a background one), or a SkipError.
func check(c Candidate, deps Deps) (string, error) {
	// Re-read the status: Candidates' read is older by every earlier stop in
	// the same pass. Applies to both kinds, ahead of the kind switch.
	agent := db.NormalizeAgent(c.Agent)
	var agents []roster.Agent
	var err error
	if deps.ListFor != nil {
		agents, err = deps.ListFor(agent)
	} else {
		agents, err = deps.List()
	}
	if err != nil {
		return "", &SkipError{Reason: fmt.Sprintf("cannot re-read the `claude agents` listing to confirm the session is idle: %v", err)}
	}
	a, n := agentFor(agents, c.SessionID)
	if n != 1 {
		return "", &SkipError{Reason: fmt.Sprintf("session is listed %d times in the `claude agents` listing on re-check, not once", n)}
	}
	needIdle := deps.RequiresIdleStatus == nil || deps.RequiresIdleStatus(agent)
	if needIdle && a.Status != roster.StatusIdle {
		return "", &SkipError{Reason: fmt.Sprintf("status is %q on re-check, not idle", a.Status)}
	}
	state, at, found, err := deps.LatestEvent(c.SessionID)
	if err != nil {
		return "", &SkipError{Reason: fmt.Sprintf("cannot re-read the queue DB to confirm the idle_done event: %v", err)}
	}
	if !found || state != "idle_done" || at != c.IdleSince {
		return "", &SkipError{Reason: fmt.Sprintf("latest event changed since the idle check (now %q at %d, was idle_done at %d)", state, at, c.IdleSince)}
	}
	switch c.Kind {
	case roster.KindBackground:
		return "", nil
	case roster.KindInteractive:
	default:
		return "", &SkipError{Reason: fmt.Sprintf("unknown kind %q", c.Kind)}
	}
	pane, ok := deps.FindPane(c.PID)
	if !ok {
		return "", &SkipError{Reason: fmt.Sprintf("no tmux pane for pid %d (started outside tmux, or under another server)", c.PID)}
	}
	window, err := deps.WindowOf(pane)
	if err != nil {
		return "", &SkipError{Reason: fmt.Sprintf("window of pane %s unknown: %v", pane, err)}
	}
	visible, err := deps.VisibleWindows()
	if err != nil {
		return "", &SkipError{Reason: fmt.Sprintf("cannot tell whether pane %s is on screen: %v", pane, err)}
	}
	if visible[window] {
		return "", &SkipError{Reason: fmt.Sprintf("pane %s is on screen in an attached client", pane)}
	}
	return pane, nil
}
