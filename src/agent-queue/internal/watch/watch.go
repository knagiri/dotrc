// Package watch is `claude-queue watch`: one pass of the unattended upkeep a
// systemd-user timer runs every few minutes. It is not a daemon -- each run
// does its pass and exits.
//
// A pass reconciles the ledger against the live rosters, wakes the sessions
// whose watched PR has news (see package prwatch) and those with unread inbox
// messages (see package inboxwatch; a session that waits for them normally
// has read them before the pass), records the PR numbers of delegated
// branches (see package prref), then hibernates the sessions that have sat
// idle past the threshold (see package hibernate). Hibernation
// goes last so that a session woken in this pass is not stopped by it.
package watch

import (
	"database/sql"
	"flag"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/deliver"
	"github.com/knagiri/dotrc/src/agent-queue/internal/hibernate"
	"github.com/knagiri/dotrc/src/agent-queue/internal/inboxwatch"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/prref"
	"github.com/knagiri/dotrc/src/agent-queue/internal/prwatch"
	"github.com/knagiri/dotrc/src/agent-queue/internal/reconcile"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
)

// Options are the knobs of one pass.
type Options struct {
	Idle time.Duration
	// PRDebounce is how long new PR activity is held before it is delivered
	// (prwatch.DefaultDebounce).
	PRDebounce time.Duration
	// DryRun reports what would be hibernated without the pass's own effects:
	// no reconcile (it writes the ledger and stops done background sessions),
	// no PR watch (it resumes sessions and moves their cursors), no inbox
	// watch (it resumes sessions and marks messages read), no PR number
	// lookup (it writes them into the ledger), no stop. It
	// does not keep the database untouched: opening it (db.Open) still
	// recreates the queue view and applies pending migrations.
	DryRun bool
}

// Deps is every effect a pass has, injected so a test reaches neither a
// claude binary nor tmux.
type Deps struct {
	Sweep                func(*sql.DB) (reconcile.Result, error)
	List                 func() ([]roster.Agent, error)
	LastTurnSendsMessage func(transcriptPath string) (bool, error)
	// Candidates overrides hibernate.Candidates when set (used by RealDeps for
	// multi-provider hibernation).
	Candidates func(conn *sql.DB, now int64, idle time.Duration) ([]hibernate.Candidate, []hibernate.Skip, error)
	Hibernate  func(hibernate.Candidate) error
	// Check is Hibernate's read-only half, which a dry run asks instead.
	Check func(hibernate.Candidate) error
	// PRWatch is prwatch.Pass: it returns the sessions it resumed.
	PRWatch func(conn *sql.DB, now time.Time, debounce time.Duration, out io.Writer) map[string]bool
	// InboxWatch is inboxwatch.Pass: it adds the sessions it resumed to
	// resumed (those the PR watch resumed in this pass).
	InboxWatch func(conn *sql.DB, now time.Time, resumed map[string]bool, out io.Writer)
	// PRRefs is prref.Pass: it records the PR numbers of delegated branches.
	PRRefs func(conn *sql.DB, out io.Writer)
	Now    func() time.Time
}

// RealDeps wires Deps to the real reconcile, providers, transcripts and stops.
func RealDeps(conn *sql.DB) Deps {
	reg := provider.DefaultRegistry()
	hd := hibernate.RealDepsWithRegistry(conn, reg)
	pd := prwatch.RealDepsWithRegistry(hd, func() (map[string]int, error) { return db.RunningDelegateCounts(conn) }, reg)
	dd := pd.DeliverDeps()
	return Deps{
		Sweep:                func(c *sql.DB) (reconcile.Result, error) { return reconcile.SweepWithRegistry(c, reg) },
		List:                 roster.List,
		LastTurnSendsMessage: hibernate.LastTurnSendsMessage,
		Candidates: func(c *sql.DB, now int64, idle time.Duration) ([]hibernate.Candidate, []hibernate.Skip, error) {
			return hibernate.CandidatesWithRegistry(c, now, idle, reg)
		},
		Hibernate: func(c hibernate.Candidate) error { return hibernate.Hibernate(c, hd) },
		Check:     func(c hibernate.Candidate) error { return hibernate.Check(c, hd) },
		PRWatch: func(conn *sql.DB, now time.Time, debounce time.Duration, out io.Writer) map[string]bool {
			return prwatch.Pass(conn, now, debounce, pd, out)
		},
		InboxWatch: func(conn *sql.DB, now time.Time, resumed map[string]bool, out io.Writer) {
			inboxwatch.Pass(conn, now, resumed, inboxwatch.Deps{
				Deliver: func(t deliver.Target, msg string, p deliver.Policy) error { return deliver.Deliver(t, msg, dd, p) },
			}, out)
		},
		PRRefs: func(c *sql.DB, out io.Writer) { prref.Pass(c, prwatch.GhRunner, out) },
		Now:    time.Now,
	}
}

// Pass runs one pass and writes one line per thing it did or declined to do.
// Failures are reported in those lines rather than returned: the pass is
// best-effort, and the next one tries again.
func Pass(conn *sql.DB, opts Options, deps Deps, out io.Writer) {
	if opts.DryRun {
		fmt.Fprintln(out, "reconcile: skipped (dry run)")
	} else {
		res, err := deps.Sweep(conn)
		// The transcript step runs before the roster is read, so its outcome is
		// reported even when the roster could not be.
		if res.NoTranscriptErr != nil {
			fmt.Fprintln(out, "reconcile: marking sessions with no transcript done failed:", res.NoTranscriptErr)
		}
		if res.NoTranscript > 0 {
			fmt.Fprintf(out, "reconcile: done %d session(s) with no transcript\n", res.NoTranscript)
		}
		if err != nil {
			fmt.Fprintln(out, "reconcile: close/stop/revive failed:", err)
		} else {
			for _, name := range res.SortedProviderErrorNames() {
				fmt.Fprintf(out, "reconcile (%s): close/stop/revive failed: %v\n", name, res.ProviderErrors[name])
			}
			for _, e := range res.StopErrors {
				fmt.Fprintln(out, "reconcile: stop failed:", e)
			}
			fmt.Fprintf(out, "reconcile: closed %d, stopped %d done background session(s)\n", res.Closed, res.Stopped)
			for _, e := range res.ReviveErrors {
				fmt.Fprintln(out, "reconcile: revive failed:", e)
			}
			if s := res.RevivedSummary(); s != "" {
				fmt.Fprintln(out, "reconcile:", s)
			}
		}
	}

	resumed := map[string]bool{}
	if opts.DryRun {
		fmt.Fprintln(out, "pr-watch: skipped (dry run)")
	} else {
		resumed = deps.PRWatch(conn, deps.Now(), opts.PRDebounce, out)
	}

	byPR := make(map[string]bool, len(resumed))
	for id := range resumed {
		byPR[id] = true
	}
	if opts.DryRun {
		fmt.Fprintln(out, "inbox-watch: skipped (dry run)")
	} else {
		if resumed == nil {
			resumed = map[string]bool{}
		}
		deps.InboxWatch(conn, deps.Now(), resumed, out)
	}

	if opts.DryRun {
		fmt.Fprintln(out, "pr-refs: skipped (dry run)")
	} else {
		deps.PRRefs(conn, out)
	}

	now := deps.Now()
	var (
		cands []hibernate.Candidate
		skips []hibernate.Skip
		err   error
	)
	if deps.Candidates != nil {
		cands, skips, err = deps.Candidates(conn, now.Unix(), opts.Idle)
	} else {
		cands, skips, err = hibernate.Candidates(conn, now.Unix(), opts.Idle, deps.List, deps.LastTurnSendsMessage)
	}
	if err != nil {
		fmt.Fprintln(out, "hibernate: failed:", err)
		return
	}
	for _, s := range skips {
		fmt.Fprintf(out, "skipped %s: %s\n", short(s.SessionID), s.Reason)
	}
	for _, c := range cands {
		if byPR[c.SessionID] {
			fmt.Fprintf(out, "skipped %s: woken by the PR watch in this pass\n", short(c.SessionID))
			continue
		}
		if resumed[c.SessionID] {
			fmt.Fprintf(out, "skipped %s: woken by the inbox watch in this pass\n", short(c.SessionID))
			continue
		}
		act, done := deps.Hibernate, "hibernated"
		if opts.DryRun {
			act, done = deps.Check, "would hibernate"
		}
		switch err := act(c); {
		case err == nil:
			fmt.Fprintf(out, "%s %s (%s)\n", done, short(c.SessionID), describe(c, now))
		case hibernate.IsSkip(err):
			fmt.Fprintf(out, "skipped %s: %v\n", short(c.SessionID), err)
		default:
			fmt.Fprintf(out, "failed %s: %v\n", short(c.SessionID), err)
		}
	}
}

func describe(c hibernate.Candidate, now time.Time) string {
	s := fmt.Sprintf("%s, idle %s", c.Kind, hibernate.Minutes(now.Sub(time.Unix(c.IdleSince, 0))))
	if c.Orphan {
		s += ", orphan"
	}
	return s
}

func short(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

// Run is the CLI entrypoint for `claude-queue watch`. It exits 0 even when
// parts of the pass failed, so the unit's failed state is not flooded with
// what the next pass will retry; only a ledger that cannot be opened -- a pass
// that could do nothing at all -- exits 1.
func Run(args []string) {
	fs := flag.NewFlagSet("watch", flag.ExitOnError)
	idleMinutes := fs.Int("idle-minutes", int(hibernate.DefaultIdle/time.Minute),
		"hibernate sessions idle at least this many minutes since their idle_done event")
	debounceMinutes := fs.Int("pr-debounce-minutes", int(prwatch.DefaultDebounce/time.Minute),
		"deliver new PR activity once it has been pending at least this many minutes")
	dryRun := fs.Bool("dry-run", false, "report what would be hibernated; skip reconcile, PR watch, PR number lookup and stop (opening the DB may still write)")
	_ = fs.Parse(args)
	if *idleMinutes < 0 || *debounceMinutes < 0 {
		fmt.Fprintln(os.Stderr, "watch: --idle-minutes and --pr-debounce-minutes must not be negative")
		os.Exit(2)
	}

	conn, err := db.Open(db.DefaultPath())
	if err != nil {
		fmt.Fprintln(os.Stderr, "watch: open queue DB:", err)
		os.Exit(1)
	}
	defer conn.Close()

	opts := Options{
		Idle:       time.Duration(*idleMinutes) * time.Minute,
		PRDebounce: time.Duration(*debounceMinutes) * time.Minute,
		DryRun:     *dryRun,
	}
	Pass(conn, opts, RealDeps(conn), os.Stdout)
}
