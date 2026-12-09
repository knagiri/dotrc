// Package reconcile matches the ledger against the live roster in both
// directions: it closes ledger rows whose sessions are no longer running and
// revives rows it closed whose sessions turn out to be running. It also stops
// the background sessions whose work is done but whose process is still up,
// and marks done the gone sessions whose transcript is missing.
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
//
// The other direction undoes an end that was wrong. A close rests on one
// roster snapshot, and a snapshot that does not match the sessions actually
// running (a session briefly missing from the listing, say) closes one that is
// running. A ForcedEnd also comes from the hook, when a new session starts in
// the same pane or after /clear. Left alone such a row stays gone until the
// session's own next hook event, which an idle session nobody touches never
// fires, and meanwhile the PR watch skips it. So a row the ledger has as gone
// through a ForcedEnd -- whichever of the two wrote it -- that is still open,
// whose transcript lies under this config dir and which the roster lists is
// revived (db.Revive): the trailing ForcedEnd events are deleted and
// terminated_at is cleared, so the row is what it was before the ForcedEnd. A
// row that ended through SessionEnd is not revived: a session that has just
// ended can still be on the roster for a moment, and its own end is better
// evidence than that. A done row is not revived either: the schema
// cannot tell the two writers apart, the hook's /clear end marks the row done,
// and a revived done row would be stopped by the stop step below while its
// process is still there (see db.ForcedGone). An open sibling the roster still
// lists is revived: the roster saying its process is there outweighs the
// ForcedEnd. The rule for rows of other config dirs or with no transcript path
// is the same as for closing: they are left alone.
package reconcile

import (
	"database/sql"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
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
// running background sessions it stopped, which wrongly closed rows it revived,
// and how many gone sessions with no transcript it marked done.
type Result struct {
	Closed  int
	Stopped int
	// Revived are the session ids revived (see the package doc), in
	// session_id order.
	Revived []string
	// ReviveErrors are the failures of the revive step, one message each: the
	// candidate query failing (nothing is revived then) or a single revive
	// failing (the other rows are still tried). They do not fail the sweep: the
	// closes and stops of the same sweep still stand, and the next sweep tries
	// again.
	ReviveErrors []string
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
	// ProviderErrors records per-provider roster failures during a multi-agent
	// sweep so a failing provider never takes down another provider's reconcile.
	ProviderErrors map[string]error
}

// SortedProviderErrorNames returns the keys of ProviderErrors in sorted order
// for deterministic logging.
func (r Result) SortedProviderErrorNames() []string {
	if len(r.ProviderErrors) == 0 {
		return nil
	}
	names := make([]string, 0, len(r.ProviderErrors))
	for name := range r.ProviderErrors {
		names = append(names, name)
	}
	slices.Sort(names)
	return names
}

// RevivedShort returns the 8-char prefixes of Result.Revived.
func (r Result) RevivedShort() []string {
	out := make([]string, len(r.Revived))
	for i, id := range r.Revived {
		out[i] = shortID(id)
	}
	return out
}

// RevivedSummary returns "revived N session(s) the `claude agents` listing has: <short ids>",
// or "" when nothing was revived.
func (r Result) RevivedSummary() string {
	if len(r.Revived) == 0 {
		return ""
	}
	return fmt.Sprintf("revived %d session(s) the `claude agents` listing has: %s", len(r.Revived), strings.Join(r.RevivedShort(), " "))
}

// shortID is the 8-char prefix of a session id.
func shortID(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

// Sweep marks done the gone sessions whose transcript is missing
// (doneWithoutTranscript), matches the ledger against the live roster in both
// directions -- terminating every tracked session the roster does not list,
// and reviving every row gone through a ForcedEnd that the roster does list --
// and returns what it did. All three judge only the rows whose transcript lies
// under this config dir (roster.TranscriptInConfigDir); a row recorded under
// another config dir, or with no transcript path, is neither marked done,
// closed nor revived here (see the package doc).
//
// The transcript step comes first and reads no roster, so it runs when the
// roster cannot be read or nothing is tracked. It judges only the sessions that
// were already gone when the sweep started: one this sweep closes below is not
// marked done in the same sweep. A close can be undone (the session's next hook
// event makes it running again, or the next sweep's revive does) and a done
// cannot, so a close that rests on the roster is not promoted to done by the
// same sweep. Its failure is Result.NoTranscriptErr, not an error.
//
// A roster that cannot be read is returned as an error, never as an empty
// roster: "claude agents failed" is not evidence that anything died, and
// treating it as one would terminate every tracked session at once. Nothing is
// closed, stopped or revived then, and the Result carries only what the
// transcript step did. Callers skip the rest of the pass on error. The roster
// is read once, and closing, stopping and reviving are all decided against that
// snapshot.
//
// It then stops every background session whose work is done while its process
// is still running (db.DoneButRunning) -- what a cascade leaves behind when it
// marks a running delegate done. Only a session the roster lists is stopped. A
// row it does not list is either one just closed above, or one this roster
// cannot rule on and so left open (a row of another config dir, which `claude
// stop` from here cannot reach, or a row with no transcript path).
//
// Last, it revives the rows the ledger has as gone because of a ForcedEnd
// (db.ForcedGone) whose transcript lies under this config dir and which the
// roster lists (db.Revive). The candidates are read before the roster, like
// the tracked rows, so a row this sweep closes is not among them -- and the
// roster does not list it anyway. A row whose latest event is not a ForcedEnd
// (it ended through SessionEnd), and a done row, is not revived. A failure here
// (the candidate query or one revive) is recorded in Result.ReviveErrors and
// does not stop the other steps or the other rows.
func Sweep(conn *sql.DB) (Result, error) {
	return SweepWithRegistry(conn, provider.DefaultRegistry())
}

// SweepWithRegistry reconciles every registered provider independently so a
// roster failure in one provider (e.g. `claude agents --json` failing) never
// blocks closing, reviving or pruning sessions of another provider (e.g. agy).
//
// It returns a non-nil error only when a shared ledger query fails, or when
// every provider that had work to judge failed its roster read. Partial
// provider failures are surfaced in Result.ProviderErrors.
func SweepWithRegistry(conn *sql.DB, reg *provider.Registry) (Result, error) {
	var res Result
	res.NoTranscript, res.NoTranscriptErr = doneWithoutTranscriptWithRegistry(conn, reg, time.Now().Unix())

	tracked, err := db.LiveTranscripts(conn)
	if err != nil {
		return res, err
	}
	forced, err := db.ForcedGone(conn)
	if err != nil {
		res.ReviveErrors = append(res.ReviveErrors, err.Error())
		forced = nil
	}

	providers := reg.All()
	attempted := 0
	succeeded := 0
	var provErrs []error

	for _, prov := range providers {
		name := prov.Name()
		var provTracked []string
		for _, r := range tracked {
			if r.Agent == name && prov.OwnsRow(r.TranscriptPath) {
				provTracked = append(provTracked, r.SessionID)
			}
		}
		var provCandidates []db.GoneSession
		for _, g := range forced {
			if g.Agent == name && prov.OwnsRow(g.TranscriptPath) {
				provCandidates = append(provCandidates, g)
			}
		}
		if len(provTracked) == 0 && len(provCandidates) == 0 {
			continue
		}
		attempted++
		agents, err := prov.List()
		if err != nil {
			if res.ProviderErrors == nil {
				res.ProviderErrors = map[string]error{}
			}
			res.ProviderErrors[name] = err
			provErrs = append(provErrs, fmt.Errorf("%s: %w", name, err))
			continue
		}
		succeeded++
		live := sessionIDs(agents)
		for _, id := range ToClose(provTracked, live) {
			if err := db.TerminateSession(conn, id); err != nil {
				return res, err
			}
			res.Closed++
		}

		leftovers, err := db.DoneButRunningForAgent(conn, name)
		if err != nil {
			return res, err
		}
		for _, id := range leftovers {
			if !slices.Contains(live, id) {
				continue
			}
			if err := prov.StopBackground(id); err != nil {
				res.StopErrors = append(res.StopErrors, err.Error())
				continue
			}
			res.Stopped++
		}

		for _, g := range provCandidates {
			if !slices.Contains(live, g.SessionID) {
				continue
			}
			ok, err := db.Revive(conn, g.SessionID)
			if err != nil {
				res.ReviveErrors = append(res.ReviveErrors, err.Error())
				continue
			}
			if ok {
				res.Revived = append(res.Revived, g.SessionID)
			}
		}
	}

	if attempted > 0 && succeeded == 0 {
		return res, errors.Join(provErrs...)
	}
	return res, nil
}

// Stop stops one background session with `claude stop <short id>`, under the
// inherited environment like roster.List. It moves the process axis only: the
// stop ends in SessionEnd(reason=other), which the hook records as gone, so
// hibernation uses it too without marking any work done.
func Stop(sessionID string) error {
	return provider.NewClaude().StopBackground(sessionID)
}

// forcedInConfigDir returns the rows of forced whose transcript lies under this
// config dir, in order.
func forcedInConfigDir(forced []db.GoneSession) []db.GoneSession {
	var out []db.GoneSession
	for _, g := range forced {
		if roster.TranscriptInConfigDir(g.TranscriptPath) {
			out = append(out, g)
		}
	}
	return out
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
	// A failing candidate query stops the revive step only: close and stop do
	// not depend on it. The candidates are narrowed to this config dir before
	// deciding whether the roster is worth reading: an open ForcedEnd-gone row
	// of another config dir, or with no transcript path, cannot be revived from
	// here and stays in the ledger, so without the narrowing every sweep would
	// read the roster for it.
	forced, err := db.ForcedGone(conn)
	if err != nil {
		res.ReviveErrors = append(res.ReviveErrors, err.Error())
		forced = nil
	}
	candidates := forcedInConfigDir(forced)
	// Every DoneButRunning row has terminated_at IS NULL, so it is in tracked:
	// with nothing tracked and nothing to revive there is nothing to do, and
	// reading the roster would only cost a subprocess (and a skip message
	// where claude is not installed).
	if len(tracked) == 0 && len(candidates) == 0 {
		return res, nil
	}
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

	// A row closed above is not on the roster, so it is not revived here.
	for _, g := range candidates {
		if !slices.Contains(live, g.SessionID) {
			continue
		}
		ok, err := db.Revive(conn, g.SessionID)
		if err != nil {
			res.ReviveErrors = append(res.ReviveErrors, err.Error())
			continue
		}
		if ok {
			res.Revived = append(res.Revived, g.SessionID)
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
func doneWithoutTranscriptWithRegistry(conn *sql.DB, reg *provider.Registry, now int64) (int, error) {
	gone, err := db.GoneOpen(conn)
	if err != nil {
		return 0, err
	}
	if len(gone) == 0 {
		return 0, nil
	}
	n := 0
	for _, prov := range reg.All() {
		if !prov.StoreHealthy() {
			continue
		}
		name := prov.Name()
		var idx provider.Index
		for _, g := range gone {
			if g.Agent != name || !prov.OwnsRow(g.TranscriptPath) {
				continue
			}
			if idx == nil {
				idx = prov.NewIndex()
			}
			if idx.ResolveResume(g.TranscriptPath, g.SessionID).Status != transcript.Missing {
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
	}
	return n, nil
}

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
		fmt.Fprintln(os.Stderr, "reconcile: close/stop/revive skipped:", err)
		return
	}
	for _, name := range res.SortedProviderErrorNames() {
		fmt.Fprintf(os.Stderr, "reconcile (%s): close/stop/revive skipped: %v\n", name, res.ProviderErrors[name])
	}
	for _, e := range res.StopErrors {
		fmt.Fprintln(os.Stderr, "reconcile: stop failed:", e)
	}
	for _, e := range res.ReviveErrors {
		fmt.Fprintln(os.Stderr, "reconcile: revive failed:", e)
	}
	if s := res.RevivedSummary(); s != "" {
		fmt.Fprintln(os.Stderr, "reconcile:", s)
	}
	fmt.Fprintf(os.Stderr, "reconcile: closed %d session(s) missing from the `claude agents` listing, stopped %d done background session(s)\n", res.Closed, res.Stopped)
}
