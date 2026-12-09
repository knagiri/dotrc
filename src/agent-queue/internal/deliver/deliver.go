// Package deliver hands a message to a session by resuming it with the message
// as its first input. It is the delivery both the PR watch (package prwatch)
// and the inbox watch (package inboxwatch) use; what may hold a delivery back
// besides the session's own state -- its running delegates -- is the caller's
// policy (see Policy).
package deliver

import (
	"errors"
	"fmt"
	"os"
	"strings"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/hibernate"
	"github.com/knagiri/dotrc/src/agent-queue/internal/multiplexer"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

// ConfirmWindow is how long a delivery waits for the resumed session's prompt
// event (UserPromptSubmit / PreInvocation, db.PromptSince) before it is taken
// as failed: two ticks of the 3-minute timer. Launching the resume only says
// that tmux opened a window or that `claude --bg` accepted it; the resume can
// still fail inside the window, and then the message never reached the session.
const ConfirmWindow = 6 * time.Minute

// MaxFailures is how many deliveries in a row may go unconfirmed before
// delivery stops. A resume that fails every time -- a transcript claude cannot
// load, a config dir it cannot log in with -- would otherwise open a new tmux
// window every ConfirmWindow and a tick for as long as there is something to
// deliver.
const MaxFailures = 3

// Target is the session a delivery resumes, as the ledger has it.
type Target struct {
	SessionID      string
	Agent          string
	Cwd            string
	TranscriptPath string
	// Kind is sessions.kind; "" is unknown and reads as interactive.
	Kind string
	// Gone is the process axis: the ledger has the session's process as ended.
	Gone bool
}

// Policy is what the caller adds to the checks Deliver makes on its own. A
// non-nil error from either hook is returned as it is (a hibernate.SkipError
// leaves the delivery to a later pass), and nothing has been stopped or
// launched by then. The exception is a hibernate.SkipError from BeforeStop for
// a session the ledger has as gone but the listing has: its reason is
// prefixed by goneListed.
type Policy struct {
	// Precheck runs first, before anything is looked up.
	Precheck func() error
	// BeforeStop runs only when the session takes the running path -- the
	// ledger has it as running, or the listing has it -- and so would be
	// stopped before it is resumed. It runs after the listing is read and
	// before the session is stopped. A session resumed directly (gone and not
	// listed) is not stopped, and this is not asked.
	BeforeStop func() error
}

// Deps is every effect a delivery has. Like hibernate.Deps, nothing here is
// ever filled in when missing, so a test that leaves a field nil fails on the
// nil call instead of reaching a real claude or tmux.
type Deps struct {
	// Hibernate is how a running session is stopped before it is resumed:
	// the hibernation stop, with all of its re-checks (still idle, still the
	// same idle_done event, its window not on screen). Its List (the
	// `claude agents` listing) is also what Deliver reads, whatever the ledger
	// says, to tell whether a session is alive.
	Hibernate hibernate.Deps
	// Transcript resolves a session's transcript (transcript.Resolve): the
	// recorded path, or the one found under the config dir when the recorded
	// one is not on disk.
	Transcript func(recorded, sessionID string) transcript.Lookup
	// InConfigDir reports whether a transcript path is under the config dir
	// this process's claude resumes from (roster.TranscriptInConfigDir).
	InConfigDir func(path string) bool
	IsDir       func(path string) bool
	// SessionName and WindowName place an interactive session's window the
	// way the picker's resume does (picker.SessionName, ResumeWindowName).
	SessionName func(cwd string) string
	WindowName  func(transcript, sessionID string) string
	// SessionExists reports whether the tmux session is already there.
	SessionExists func(name string) bool
	// LastAttachedSession names the session a client was attached to most
	// recently (multiplexer.LastAttachedSession), where the window goes when
	// the repo's own session is not there.
	LastAttachedSession func() (string, error)
	// TmuxServerRunning reports whether a tmux server is up.
	TmuxServerRunning func() bool
	// DaemonRunning reports whether the claude daemon is up.
	DaemonRunning func() (bool, error)
	// Registry selects the provider (claude / agy) for the target's Agent.
	// When nil, the legacy Claude-only fields above (Transcript, InConfigDir,
	// WindowName) are used.
	Registry *provider.Registry
	// Run starts argv in dir with env (the full environment) and waits for it
	// to return: tmux and `claude --bg` both return once the long-lived part
	// is running.
	Run func(argv, env []string, dir string) error
}

// Deliver hands msg to the session p by resuming it with msg as its first
// input: `claude --resume <id> <msg>` in a new tmux window for an interactive
// session, `claude --bg --resume <id> <msg>` for a background one (or the
// provider's equivalent). The window goes into the repo's own tmux session (the
// picker's SessionName) when it is there, and otherwise into the session a
// client was attached to last. No session is created: one made from the
// service would carry its environment (see multiplexer.DetachedOpenArgs).
// It returns a hibernate.SkipError (see hibernate.IsSkip) when it decided not
// to act now, which leaves the message to the next pass.
//
// A running session is not typed into. Whether its input line is empty cannot
// be told from outside: a pane can show a suggested next prompt that nobody
// typed, which capture-pane cannot tell from half-typed text. So a running
// session is first stopped the way hibernation stops it, and then resumed like
// a gone one. The stop is not attempted, and the delivery is skipped, when
//   - the caller's policy refuses it (Policy.Precheck, Policy.BeforeStop);
//   - the session is not idle at an idle_done event (it is in a turn, or
//     waiting for an approval);
//   - its window is on screen in an attached client: the person is there.
//
// The session counts as running when either the ledger or the `claude agents`
// listing says so. The ledger's gone is not evidence that no process is left:
// a running session can be recorded as gone, and resuming a session that is
// still running makes claude fork it into a new session id that the delivery
// never reaches, so the watch would deliver again and fork again. So a
// session the listing has goes through the stop even when the ledger has it
// as gone, and when the listing cannot be read nothing is launched. Only a
// session the ledger has as gone and the listing lacks is resumed directly;
// for one that is listed, the listing's kind decides between a tmux window and
// `claude --bg`. A session that takes the running path (the ledger has it as
// running, or the listing has it) but is not listed exactly once is skipped by
// candidate, not resumed.
//
// The stop conditions are the same for a gone-but-listed session as for a
// running one. Every way the ledger writes gone leaves an event whose state is
// "ended" as the latest one: reconcile's db.TerminateSession inserts a
// ForcedEnd event, the hook's forcedEndSiblings does the same for a sibling
// when a new session starts in the same pane, and the SessionEnd hook records
// its own event (hook's upsertSession clears terminated_at on every event, and
// Dispatch sets it again for SessionEnd). So the latest event of such a session
// is normally "ended", not idle_done: it is skipped as not idle and not resumed
// (which would fork it). The ledger comes back from gone through the session's
// own later hook event other than SessionEnd, such as idle_done, or -- for a
// row gone through a ForcedEnd -- through the next reconcile sweep, which
// revives a row the listing has (and that is open, whose transcript is under
// the reconcile config dir, and which has an event other than ForcedEnd);
// either way it then goes through the ordinary running path on that pass or a
// later one. A row gone through SessionEnd waits for the session's own hook
// event. The skip reason says the ledger has the session as gone while the
// listing has it, because the caller's "skipped" log line is the only clue.
//
// The transcript must also be under the config dir the launched claude reads
// (a resume elsewhere opens an empty session under the same id). The cwd and
// the transcript are checked before anything is stopped, because a resume
// needs both (the picker's resume does the same check) and a session stopped
// only to fail its resume would be left gone for nothing.
//
// The launch only ever goes into a tmux server or a claude daemon that is
// already running, and is skipped when there is none. Either one, started by
// this pass, would carry the systemd service's environment (no SSH agent, the
// unit's fixed PATH) and hand it on: a claude daemon gives every background
// session it later runs -- every delegate claude-worktree starts while it
// lives -- the environment of whoever started it, and a tmux server gives its
// windows its global environment. So an interactive session waits for a tmux
// server, and a background one for the claude daemon, which `claude
// --bg` starts on demand and which exits a few seconds after its last client.
// That also leaves the launch nothing long-lived to start inside the
// service's cgroup, which systemd kills when the pass exits.
//
// For a running session the check is made before it is stopped, and again right
// before the resume: stopping it may have been what let the daemon (background)
// or the tmux server (interactive, if its pane was the last window) exit.
func Deliver(p Target, msg string, deps Deps, policy Policy) error {
	if policy.Precheck != nil {
		if err := policy.Precheck(); err != nil {
			return err
		}
	}
	agent := db.NormalizeAgent(p.Agent)
	var prov provider.Provider
	var idx provider.Index
	if deps.Registry != nil {
		var err error
		prov, err = deps.Registry.Lookup(agent)
		if err != nil {
			return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: %v", err)}
		}
		idx = prov.NewIndex()
		switch l := idx.ResolveResume(p.TranscriptPath, p.SessionID); l.Status {
		case transcript.Found:
			p.TranscriptPath = l.TranscriptPath
			if l.Foreign {
				return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: transcript %q is outside the current config dir", l.ResumePath)}
			}
		case transcript.Ambiguous:
			return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: transcript is in several project dirs (%s)", strings.Join(l.Candidates, ", "))}
		case transcript.Unknown:
			return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: conversation lookup failed: %v", l.Err)}
		default:
			if l.ResumePath != "" {
				return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: conversation %q is not on disk", l.ResumePath)}
			}
			return &hibernate.SkipError{Reason: "cannot resume: no conversation recorded and none found"}
		}
	} else {
		// A transcript the ledger names wrongly but that is on disk elsewhere is
		// used from there. A missing or ambiguous one, or a failed lookup, skips.
		switch l := deps.Transcript(p.TranscriptPath, p.SessionID); l.Status {
		case transcript.Found:
			p.TranscriptPath = l.Path
		case transcript.Ambiguous:
			return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: transcript is in several project dirs (%s)", strings.Join(l.Candidates, ", "))}
		case transcript.Unknown:
			return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: transcript lookup failed: %v", l.Err)}
		default:
			if p.TranscriptPath == "" {
				return &hibernate.SkipError{Reason: "cannot resume: no transcript recorded and none found under the config dir"}
			}
			return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: transcript %q is not on disk", p.TranscriptPath)}
		}
		if !deps.InConfigDir(p.TranscriptPath) {
			return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: transcript %q is outside the current config dir", p.TranscriptPath)}
		}
	}
	if p.Cwd == "" || !deps.IsDir(p.Cwd) {
		return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: working directory %q no longer exists", p.Cwd)}
	}

	var agents []roster.Agent
	var err error
	if deps.Hibernate.ListFor != nil {
		agents, err = deps.Hibernate.ListFor(agent)
	} else if prov != nil {
		agents, err = prov.List()
	} else {
		agents, err = deps.Hibernate.List()
	}
	if err != nil {
		return &hibernate.SkipError{Reason: fmt.Sprintf("cannot read the listing: %v", err)}
	}
	// A session the ledger has as running, or that the listing has, takes the
	// candidate-then-stop path. Candidate skips it, and nothing is stopped,
	// unless the listing has it exactly once.
	running := !p.Gone || listed(agents, p.SessionID)
	background := p.Kind == db.KindBackground
	var c hibernate.Candidate
	if running {
		if policy.BeforeStop != nil {
			if err := policy.BeforeStop(); err != nil {
				return goneListed(p, err)
			}
		}
		c, err = candidate(p, agents, deps.Hibernate)
		if err != nil {
			return goneListed(p, err)
		}
		background = c.Kind == roster.KindBackground
	}
	if prov != nil && !prov.NeedsDaemon(db.KindBackground) {
		background = false
	}
	if err := hostUp(background, deps); err != nil {
		// Only a session the listing has disagrees with the ledger's gone.
		if running {
			return goneListed(p, err)
		}
		return err
	}
	if running {
		if err := hibernate.Hibernate(c, deps.Hibernate); err != nil {
			if hibernate.IsSkip(err) {
				return goneListed(p, err)
			}
			return fmt.Errorf("stop before resume: %w", err)
		}
		// Re-check for both kinds: closing an interactive session's pane may
		// have been the last window, which makes tmux exit its server
		// (exit-empty). new-window does not start a server, it just fails
		// when none is there, so skip and leave it to the next pass rather
		// than recreate the server.
		if err := hostUp(background, deps); err != nil {
			return &hibernate.SkipError{Reason: "stopped, but not resumed: " + err.Error()}
		}
	}

	kind := db.KindInteractive
	if background {
		kind = db.KindBackground
	}
	var launch []string
	if prov != nil {
		launch, err = prov.ResumeArgs(p.SessionID, kind, msg)
		if err != nil {
			return &hibernate.SkipError{Reason: fmt.Sprintf("cannot resume: %v", err)}
		}
	} else if background {
		launch = []string{"claude", "--bg", "--resume", p.SessionID, msg}
	} else {
		launch = []string{"claude", "--resume", p.SessionID, msg}
	}

	if background {
		return deps.Run(launch, os.Environ(), p.Cwd)
	}
	name := deps.SessionName(p.Cwd)
	if name == "" || !deps.SessionExists(name) {
		last, err := deps.LastAttachedSession()
		if err != nil {
			return &hibernate.SkipError{Reason: fmt.Sprintf("no tmux session to open the window in: %v", err)}
		}
		name = last
	}
	winName := ""
	if idx != nil {
		winName = idx.WindowLabel(p.TranscriptPath, p.SessionID)
		if winName == "" {
			winName = "resume-" + Short(p.SessionID)
		}
	} else {
		winName = deps.WindowName(p.TranscriptPath, p.SessionID)
	}
	tmux := append([]string{"tmux"}, multiplexer.DetachedOpenArgs(name, winName, p.Cwd, launch)...)
	return deps.Run(tmux, os.Environ(), p.Cwd)
}

// goneListed prefixes a skip of a session the ledger has as gone but the
// listing has with that disagreement. Any other error, and any skip of a
// session the ledger has as running, comes back as it is.
func goneListed(p Target, err error) error {
	var s *hibernate.SkipError
	if !p.Gone || !errors.As(err, &s) {
		return err
	}
	return &hibernate.SkipError{Reason: "the queue DB has it as gone but the `claude agents` listing has it: " + s.Reason}
}

// hostUp returns a SkipError unless what the launch goes into -- the tmux
// server, or the claude daemon -- is already running.
func hostUp(background bool, deps Deps) error {
	if !background {
		if !deps.TmuxServerRunning() {
			return &hibernate.SkipError{Reason: "no tmux server is running (starting one here would give it the service's environment)"}
		}
		return nil
	}
	up, err := deps.DaemonRunning()
	if err != nil {
		return &hibernate.SkipError{Reason: fmt.Sprintf("cannot tell whether the claude daemon is running: %v", err)}
	}
	if !up {
		return &hibernate.SkipError{Reason: "no claude daemon is running (starting one here would give later delegates the service's environment)"}
	}
	return nil
}

// listed reports whether the `claude agents` listing has sessionID.
func listed(agents []roster.Agent, sessionID string) bool {
	for _, a := range agents {
		if a.SessionID == sessionID {
			return true
		}
	}
	return false
}

// candidate is the hibernate.Candidate that stops the running session p: its
// process from agents (the `claude agents` listing), and its latest idle_done
// event, which hibernation re-checks before it stops anything.
func candidate(p Target, agents []roster.Agent, hd hibernate.Deps) (hibernate.Candidate, error) {
	var found []roster.Agent
	for _, a := range agents {
		if a.SessionID == p.SessionID {
			found = append(found, a)
		}
	}
	if len(found) != 1 {
		return hibernate.Candidate{}, &hibernate.SkipError{Reason: fmt.Sprintf("running, but listed %d times", len(found))}
	}
	state, at, ok, err := hd.LatestEvent(p.SessionID)
	if err != nil {
		return hibernate.Candidate{}, &hibernate.SkipError{Reason: fmt.Sprintf("cannot read its latest event: %v", err)}
	}
	if !ok || state != "idle_done" {
		return hibernate.Candidate{}, &hibernate.SkipError{Reason: fmt.Sprintf("running and not idle (latest event %q)", state)}
	}
	return hibernate.Candidate{
		SessionID:      p.SessionID,
		Agent:          db.NormalizeAgent(p.Agent),
		Kind:           found[0].Kind,
		Cwd:            p.Cwd,
		TranscriptPath: p.TranscriptPath,
		PID:            found[0].PID,
		IdleSince:      at,
	}, nil
}

// Short is the 8-char short id the logs and window labels use.
func Short(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}
