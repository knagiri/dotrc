// Package hibernate stops the processes of sessions that have sat idle for a
// while, to give their memory back, while leaving their work open: a hibernated
// session is gone, stays listed, and resumes under the same id.
//
// Stopping is safe for the work because it ends in SessionEnd(reason=other),
// which the hook records as gone and never as done. What is NOT safe is
// stopping a session someone is waiting on -- a delegate that asked its
// delegator a question, or a session waiting for an approval -- because the
// answer then has no one to land on. The gates in Candidates exist for that.
package hibernate

import (
	"database/sql"
	"fmt"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
)

// DefaultIdle is how long a session must have sat at idle_done before it is
// hibernated. Long enough that a human stepping away for lunch comes back to
// the same process, short enough that a day's leftovers stop holding memory.
const DefaultIdle = 2 * time.Hour

// Minutes renders d to the minute ("2h", "1h3m", "7m"), for reports.
func Minutes(d time.Duration) string {
	m := int(d / time.Minute)
	switch h := m / 60; {
	case h == 0:
		return fmt.Sprintf("%dm", m)
	case m%60 == 0:
		return fmt.Sprintf("%dh", h)
	default:
		return fmt.Sprintf("%dh%dm", h, m%60)
	}
}

// Candidate is a session that passed every gate and may be stopped.
type Candidate struct {
	SessionID string
	// Agent is sessions.agent ('claude' or 'agy'); empty normalizes to claude.
	Agent string
	// Kind is the roster's kind (roster.KindInteractive / KindBackground): it
	// decides how the session is stopped.
	Kind string
	// Pane is the pane the ledger recorded. It is informational only: a
	// recorded pane id can belong to a since-replaced tmux server, so
	// Hibernate re-derives the pane from PID instead of trusting it.
	Pane           string
	Cwd            string
	TranscriptPath string
	PID            int
	// IdleSince is the unix time of the idle_done event the threshold was
	// measured from.
	IdleSince int64
	// Orphan is set when the session's delegator is done or no longer in the
	// ledger, which is why the SendMessage gate was not applied to it.
	Orphan bool
}

// Skip is a running session that was not hibernated, with the gate that held
// it back.
type Skip struct {
	SessionID string
	Reason    string
}

// Candidates returns the open, running sessions that may be hibernated now,
// and a Skip for each one that may not.
//
// A session passes only when all of these hold:
//
//   - its latest event is idle_done, at least idle old. The ledger is the only
//     record of WHEN the turn ended; the roster has no timestamp for it.
//
//   - the roster lists it once, with status idle. A roster that cannot be read
//     leaves every session alone: an unreadable roster is no evidence of
//     anything.
//
//   - the last assistant turn of its transcript sent no SendMessage. A delegate
//     that asked its delegator a question also sits at idle, and stopping it
//     leaves the reply with no one to land on. An orphan -- a session whose
//     delegator is done or no longer in the ledger -- is exempt: no reply is
//     coming. A transcript that cannot be read or parsed is a skip, since it
//     is indistinguishable from one holding a pending question.
//
//     The completion report a delegate sends is a SendMessage too, so a
//     delegate left unclosed is not hibernated while its delegator is open.
//     It is closed by the delegator's claude-stop-bg, or by the cascade when
//     the delegator is marked done.
//
//   - none of its delegates is still running with its work open. A delegator
//     sits at idle while it waits for their reports, and stopping it leaves
//     those reports with no one to land on -- the same reason as above, from
//     the other end.
//
// A pin does not hold a session back. A session waiting on something external
// is exactly the one whose process has nothing to do until that resolves.
func Candidates(conn *sql.DB, now int64, idle time.Duration, list func() ([]roster.Agent, error), lastTurnSendsMessage func(transcriptPath string) (bool, error)) ([]Candidate, []Skip, error) {
	return candidates(conn, now, idle,
		func(string) ([]roster.Agent, error) { return list() },
		func(string) bool { return true },
		func(_, path string) (bool, error) { return lastTurnSendsMessage(path) },
	)
}

// CandidatesWithRegistry is Candidates across every provider registered in reg.
// Each provider's live roster is read lazily and independently, so a failure
// in one provider only skips that provider's sessions.
func CandidatesWithRegistry(conn *sql.DB, now int64, idle time.Duration, reg *provider.Registry) ([]Candidate, []Skip, error) {
	return candidates(conn, now, idle,
		func(agent string) ([]roster.Agent, error) {
			p, err := reg.Lookup(agent)
			if err != nil {
				return nil, err
			}
			return p.List()
		},
		func(agent string) bool {
			p, ok := reg.Get(agent)
			return !ok || p.RequiresIdleStatus()
		},
		func(agent, path string) (bool, error) {
			p, err := reg.Lookup(agent)
			if err != nil {
				return false, err
			}
			return p.LastTurnSendsMessage(path)
		},
	)
}

func candidates(
	conn *sql.DB,
	now int64,
	idle time.Duration,
	listFor func(agent string) ([]roster.Agent, error),
	requiresIdleStatus func(agent string) bool,
	lastTurnSendsMessage func(agent, transcriptPath string) (bool, error),
) ([]Candidate, []Skip, error) {
	rows, err := db.ListRows(conn, db.ListOpts{ShowWorking: true})
	if err != nil {
		return nil, nil, err
	}
	openIDs, err := db.OpenSessionIDs(conn)
	if err != nil {
		return nil, nil, err
	}
	open := make(map[string]bool, len(openIDs))
	for _, id := range openIDs {
		open[id] = true
	}
	delegates, err := db.RunningDelegateCounts(conn)
	if err != nil {
		return nil, nil, err
	}

	// Each provider's roster is read at most once per call, and only when some
	// session of that provider gets as far as needing it.
	type rosterEntry struct {
		agents []roster.Agent
		err    error
	}
	rosters := map[string]rosterEntry{}
	read := func(agent string) ([]roster.Agent, error) {
		agent = db.NormalizeAgent(agent)
		if entry, ok := rosters[agent]; ok {
			return entry.agents, entry.err
		}
		agents, err := listFor(agent)
		rosters[agent] = rosterEntry{agents: agents, err: err}
		return agents, err
	}

	var cands []Candidate
	var skips []Skip
	skip := func(id, format string, a ...any) {
		skips = append(skips, Skip{SessionID: id, Reason: fmt.Sprintf(format, a...)})
	}
	for _, r := range rows {
		if r.EffectiveState == db.StateGone {
			continue
		}
		id := r.SessionID
		agent := db.NormalizeAgent(r.Agent)
		if r.RawState != "idle_done" {
			skip(id, "latest event is %s, not idle_done", r.RawState)
			continue
		}
		age := time.Duration(now-r.CreatedAt) * time.Second
		if age < idle {
			skip(id, "idle for %s, under the %s threshold", Minutes(age), Minutes(idle))
			continue
		}
		if n := delegates[id]; n > 0 {
			skip(id, "%d delegate(s) still running with open work (their reports would have no one to land on)", n)
			continue
		}
		agents, err := read(agent)
		if err != nil {
			skip(id, "the `claude agents` listing is unreadable: %v", err)
			continue
		}
		a, n := agentFor(agents, id)
		switch {
		case n == 0:
			// reconcile closes these; nothing is running to stop.
			skip(id, "not in the `claude agents` listing")
			continue
		case n > 1:
			// Which pid to stop would be a guess, and reconcile does not
			// close it: the session is running.
			skip(id, "listed %d times in the `claude agents` listing", n)
			continue
		}
		if requiresIdleStatus(agent) && a.Status != roster.StatusIdle {
			skip(id, "status in the `claude agents` listing is %q, not idle", a.Status)
			continue
		}
		if a.Kind != roster.KindInteractive && a.Kind != roster.KindBackground {
			skip(id, "unknown kind %q", a.Kind)
			continue
		}
		orphan := r.ParentSessionID.Valid && !open[r.ParentSessionID.String]
		if !orphan {
			if !r.TranscriptPath.Valid || r.TranscriptPath.String == "" {
				skip(id, "no transcript to check for a pending question")
				continue
			}
			sent, err := lastTurnSendsMessage(agent, r.TranscriptPath.String)
			if err != nil {
				skip(id, "transcript unreadable: %v", err)
				continue
			}
			if sent {
				skip(id, "last turn sent a SendMessage (likely awaiting a reply)")
				continue
			}
		}
		cands = append(cands, Candidate{
			SessionID:      id,
			Agent:          agent,
			Kind:           a.Kind,
			Pane:           r.TmuxPane.String,
			Cwd:            r.Cwd.String,
			TranscriptPath: r.TranscriptPath.String,
			PID:            a.PID,
			IdleSince:      r.CreatedAt,
			Orphan:         orphan,
		})
	}
	return cands, skips, nil
}

// agentFor returns the roster entry for id and how many entries matched. A
// session listed more than once (it has been observed) has no single entry to
// return: which pid to stop would be a guess, so callers act only on n == 1.
func agentFor(agents []roster.Agent, id string) (roster.Agent, int) {
	var found []roster.Agent
	for _, a := range agents {
		if a.SessionID == id {
			found = append(found, a)
		}
	}
	if len(found) != 1 {
		return roster.Agent{}, len(found)
	}
	return found[0], 1
}

// LastTurnSendsMessage reports whether the most recent assistant turn of the
// Claude Code transcript at path issued a SendMessage tool_use.
func LastTurnSendsMessage(path string) (bool, error) {
	return provider.ClaudeLastTurnSendsMessage(path)
}
