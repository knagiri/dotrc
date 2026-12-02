// Package reconcile closes ledger rows whose sessions are no longer running,
// stops the background sessions whose work is done but whose process is still
// up, and marks done the gone sessions whose transcript is missing.
//
// Closing a row here moves the process axis only (db.TerminateSession): the
// session becomes gone and stays listed, because a process vanishing says
// nothing about whether its work is finished. The only rows it marks done are
// gone sessions whose transcript is missing (doneWithoutTranscript): with
// neither a process nor a conversation left, nothing can pick their work up.
//
// A background session does not end when its turn ends: it sits at `idle`
// waiting for further input and, roughly an hour later, disappears WITHOUT
// firing the SessionEnd hook. Nothing then writes terminated_at, so the row
// stays live forever and the picker keeps offering a session that is not there.
// (Closing a session with `claude stop` does fire SessionEnd, which is why the
// primary path -- the delegator running claude-stop-bg -- needs no sweeping.)
//
// The match itself is pure bookkeeping: `claude agents --json` is the
// authoritative roster of live sessions, so a tracked id the roster does not
// list is gone. There is no heuristic and no threshold, which is what makes it
// safe to run unattended on every picker invocation.
//
// The roster holds only the sessions of the config dir the caller's inherited
// environment points at, while the ledger holds the sessions of every config
// dir. So the roster can rule only on the rows whose transcript lies under its
// own config dir (roster.TranscriptInConfigDir): those it does not list are
// gone. A row recorded under another config dir is left alone, because this
// roster is no evidence about it either way; the sweep run from that config
// dir is the one that can close it. A row with no transcript path names no
// config dir, so no sweep closes it: it ends through SessionEnd, ForcedEnd or
// hibernation instead.
package reconcile

import (
	"database/sql"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"time"

	"github.com/knagiri/dotrc/src/claude-queue/internal/db"
	"github.com/knagiri/dotrc/src/claude-queue/internal/roster"
	"github.com/knagiri/dotrc/src/claude-queue/internal/transcript"
)

// ToClose returns the tracked session ids that the live roster does not list,
// preserving the order of tracked. Split out from the exec and SQL around it
// because this set difference is the entire decision, and it is the part worth
// testing directly.
func ToClose(tracked, live []string) []string {
	liveSet := make(map[string]struct{}, len(live))
	for _, id := range live {
		liveSet[id] = struct{}{}
	}
	var out []string
	for _, id := range tracked {
		if _, ok := liveSet[id]; ok {
			continue
		}
		out = append(out, id)
	}
	return out
}

// liveIDs returns the session ids of the live agent roster. The error from
// roster.List is passed through untouched: Sweep's contract turns on being able
// to tell "the roster is empty" from "the roster could not be read".
func liveIDs() ([]string, error) {
	agents, err := roster.List()
	if err != nil {
		return nil, err
	}
	return sessionIDs(agents), nil
}

// sessionIDs projects the roster onto its session ids, dropping entries that
// carry none -- an id-less agent can never match a tracked row, and letting ""
// through would make it match every row whose id failed to be recorded.
func sessionIDs(agents []roster.Agent) []string {
	ids := make([]string, 0, len(agents))
	for _, a := range agents {
		if a.SessionID != "" {
			ids = append(ids, a.SessionID)
		}
	}
	return ids
}

// Result is what one sweep did: how many rows it closed, how many done-but-
// running background sessions it stopped, and how many gone sessions with no
// transcript it marked done.
type Result struct {
	Closed  int
	Stopped int
	// NoTranscript counts the gone sessions marked done because their
	// transcript is missing (see doneWithoutTranscript).
	NoTranscript int
	// NoTranscriptErr is why that step failed (before judging any row, or
	// part-way). It does not fail the sweep: the closes and stops of the same
	// sweep still stand and are reported, and the next sweep tries again.
	NoTranscriptErr error
	// StopErrors are the stops that failed, one message each. They do not fail
	// the sweep: the session stays done, and the next sweep tries again.
	StopErrors []string
}

// Sweep marks done the gone sessions whose transcript is missing
// (doneWithoutTranscript), matches the ledger against the live roster and
// terminates every tracked session the roster does not list, returning what it
// did. Both steps judge only the rows whose transcript lies under this config
// dir (roster.TranscriptInConfigDir); a row recorded under another config dir,
// or with no transcript path, is neither marked done nor closed here (see the
// package doc).
//
// The transcript step comes first and reads no roster, so it runs when the
// roster cannot be read or nothing is tracked. It judges only the sessions that
// were already gone when the sweep started: one this sweep closes below is not
// marked done in the same sweep. A close can be undone (the session's next hook
// event makes it running again) and a done cannot, so a close that rests on the
// roster is not promoted to done by the same sweep. Its failure is
// Result.NoTranscriptErr, not an error.
//
// A roster that cannot be read is returned as an error, never as an empty
// roster: "claude agents failed" is not evidence that anything died, and
// treating it as one would terminate every tracked session at once. Nothing is
// closed or stopped then, and the Result carries only what the transcript step
// did. Callers skip the rest of the pass on error.
//
// It then stops every background session whose work is done while its process
// is still running (db.DoneButRunning) -- what a cascade leaves behind when it
// marks a running delegate done. Only a session the roster lists is stopped. A
// row it does not list is either one just closed above, or one this roster
// cannot rule on and so left open (a row of another config dir, which `claude
// stop` from here cannot reach, or a row with no transcript path).
func Sweep(conn *sql.DB) (Result, error) {
	return sweep(conn, liveIDs, Stop)
}

// Stop stops one background session with `claude stop <short id>`, under the
// inherited environment like roster.List. It moves the process axis only: the
// stop ends in SessionEnd(reason=other), which the hook records as gone, so
// hibernation uses it too without marking any work done.
func Stop(sessionID string) error {
	short := sessionID
	if len(short) > 8 {
		short = short[:8]
	}
	if out, err := exec.Command("claude", "stop", short).CombinedOutput(); err != nil {
		return fmt.Errorf("claude stop %s: %w: %s", short, err, out)
	}
	return nil
}

// inConfigDir returns the ids of the rows this config dir's roster can rule
// on: those whose transcript lies under it (roster.TranscriptInConfigDir, false
// for an empty path), in the order of rows.
func inConfigDir(rows []db.LiveTranscript) []string {
	var out []string
	for _, r := range rows {
		if roster.TranscriptInConfigDir(r.TranscriptPath) {
			out = append(out, r.SessionID)
		}
	}
	return out
}

// sweep is Sweep with the roster read and the stop injected, so the decisions
// can be tested without a claude binary.
func sweep(conn *sql.DB, list func() ([]string, error), stop func(sessionID string) error) (Result, error) {
	var res Result
	// First, and before anything is closed: only a session already gone when
	// the sweep started is judged, and the step needs no roster.
	res.NoTranscript, res.NoTranscriptErr = doneWithoutTranscript(conn, time.Now().Unix())

	// The ledger is read before the roster, so every tracked row predates the
	// roster snapshot it is judged against. The roster is read once: every
	// decision below is made against that one snapshot.
	tracked, err := db.LiveTranscripts(conn)
	if err != nil {
		return res, err
	}
	// Every DoneButRunning row has terminated_at IS NULL, so it is in tracked:
	// with nothing tracked there is nothing to close and nothing to stop, and
	// reading the roster would only cost a subprocess (and a skip message
	// where claude is not installed).
	if len(tracked) > 0 {
		live, err := list()
		if err != nil {
			return res, err
		}
		for _, id := range ToClose(inConfigDir(tracked), live) {
			if err := db.TerminateSession(conn, id); err != nil {
				return res, err
			}
			res.Closed++
		}

		leftovers, err := db.DoneButRunning(conn)
		if err != nil {
			return res, err
		}
		for _, id := range leftovers {
			if !slices.Contains(live, id) {
				continue
			}
			if err := stop(id); err != nil {
				res.StopErrors = append(res.StopErrors, err.Error())
				continue
			}
			res.Stopped++
		}
	}

	return res, nil
}

// doneWithoutTranscript marks done every gone session whose transcript is
// missing (transcript.Missing), and reports how many it marked. Such a session
// can be neither resumed (no conversation) nor switched to (no process), so
// left open it would sit in the ledger for good: the GC only collects done
// rows. Done, it joins the done list and is aged out like any other done
// session. A reopen does not bring it back for good: db.Reopen clears only
// done_at, so while the transcript stays missing the next sweep marks it done
// again.
//
// Only the rows whose recorded transcript path lies under this config dir
// (roster.TranscriptInConfigDir) are judged. The ledger is one file for every
// config dir, but the lookup searches only this one: a row recorded under
// another config dir, or with no path at all, cannot be told from a session
// whose transcript lives where this lookup does not look, and is left alone.
//
// It runs before the sweep closes anything, so it judges only the sessions
// that were gone when the sweep started.
//
// The step is skipped when <config dir>/projects is not a directory. A recorded
// path under it with the directory itself gone is an environment fault (moved,
// unmounted, mid-restore), not the absence of each session's transcript, and a
// done is a persisted verdict: judging then would mark every gone session of
// this config dir done at once.
//
// Only a lookup that established absence acts. An ambiguous lookup (a
// transcript exists) or a failed one (absence unknown) leaves the row open, and
// a session that is not gone is left whatever its transcript says: its process
// is still there to reach. Only the session itself is marked: its delegates
// keep their own state (db.MarkGoneDone does not cascade).
func doneWithoutTranscript(conn *sql.DB, now int64) (int, error) {
	gone, err := db.GoneOpen(conn)
	if err != nil {
		return 0, err
	}
	if len(gone) == 0 || !projectsDirExists() {
		return 0, nil
	}
	idx := transcript.NewIndex()
	n := 0
	for _, g := range gone {
		if !roster.TranscriptInConfigDir(g.TranscriptPath) {
			continue
		}
		if idx.Resolve(g.TranscriptPath, g.SessionID).Status != transcript.Missing {
			continue
		}
		ok, err := db.MarkGoneDone(conn, g.SessionID, now)
		if err != nil {
			return n, err
		}
		if ok {
			n++
		}
	}
	return n, nil
}

// projectsDirExists reports whether <config dir>/projects is a directory. It is
// false when the config dir cannot be resolved.
func projectsDirExists() bool {
	dir, err := roster.ConfigDir()
	if err != nil {
		return false
	}
	fi, err := os.Stat(filepath.Join(dir, "projects"))
	return err == nil && fi.IsDir()
}

// Run is the CLI entrypoint for `claude-queue reconcile`.
func Run(args []string) {
	fs := flag.NewFlagSet("reconcile", flag.ExitOnError)
	_ = fs.Parse(args)

	conn, err := db.Open(db.DefaultPath())
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		return
	}
	defer conn.Close()

	res, err := Sweep(conn)
	// The transcript step runs before the roster is read, so its outcome is
	// reported even when the roster could not be.
	if res.NoTranscriptErr != nil {
		fmt.Fprintln(os.Stderr, "reconcile: marking sessions with no transcript done failed:", res.NoTranscriptErr)
	}
	if res.NoTranscript > 0 {
		fmt.Fprintf(os.Stderr, "reconcile: done %d session(s) with no transcript\n", res.NoTranscript)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "reconcile: close/stop skipped:", err)
		return
	}
	for _, e := range res.StopErrors {
		fmt.Fprintln(os.Stderr, "reconcile: stop failed:", e)
	}
	fmt.Fprintf(os.Stderr, "reconcile: closed %d session(s) missing from the roster, stopped %d done background session(s)\n", res.Closed, res.Stopped)
}
