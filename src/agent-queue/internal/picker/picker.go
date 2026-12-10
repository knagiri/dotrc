package picker

import (
	"bytes"
	"database/sql"
	"flag"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/mattn/go-runewidth"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/label"
	"github.com/knagiri/dotrc/src/agent-queue/internal/multiplexer"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
	"github.com/knagiri/dotrc/src/agent-queue/internal/reconcile"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/sessionproc"
	"github.com/knagiri/dotrc/src/agent-queue/internal/summary"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

// iconMarked keys the icon of a row carrying the manual "waiting" mark
// (db.Row.Marked). It is not a state: the mark replaces the icon only, so it
// shares the icon tables rather than having its own column.
const iconMarked = "marked"

// iconMemo keys the prefix of a memo in the annotation column. Like iconMarked
// it is not a state.
const iconMemo = "memo"

// iconWatch keys the prefix of a watched PR in the annotation column. Like
// iconMarked it is not a state, and unlike the mark it does not replace the
// row's icon: a session watching a PR is not waiting on anything.
const iconWatch = "watch"

var emoji = map[string]string{
	iconMarked:          "📌",
	iconMemo:            "📝",
	iconWatch:           "👀",
	"awaiting_approval": "⏳",
	"idle_done":         "✅",
	"working":           "⚙️",
	db.StateGone:        "💤",
	db.StateDone:        "☑️",
}

var ascii = map[string]string{
	iconMarked:          "[P]",
	iconMemo:            "[M]",
	iconWatch:           "[W]",
	"awaiting_approval": "[!]",
	"idle_done":         "[.]",
	"working":           "[*]",
	db.StateGone:        "[~]",
	db.StateDone:        "[D]",
}

// Column positions in a rendered row, in the order FormatLine writes them.
// The first five are shown (see fzfArgs); the four after them ride along
// hidden because the pick needs them and the eye does not.
//
// The annotation column is shown too, after the summary, but sits behind the
// hidden ones so adding it left their positions alone. It is what makes memos,
// pin notes and watched PRs searchable: fzf can only search columns that are shown, and of
// those it searches the ones --nth lists (see searchColumns); the summary is
// shown but not searched. The raw memo and pin note after it are hidden, and
// are what the edit keys prefill from.
//
// The refs column -- the PRs and branches of the row's delegation tree -- is
// shown too, last, and sits behind everything for the same reason.
//
// FormatLine writes these positions and parseSelection reads them back off the
// line fzf returns, so the two have to agree: the hidden columns are addressed
// by index, and an off-by-one there hands the pick another session's id, pane,
// cwd or transcript path rather than failing.
const (
	colIcon = iota
	colTitle
	colWorktree
	colAge
	colSummary
	colSessionID
	colPane
	colCwd
	colTranscript
	colAnnotation
	colMemo
	colPinNote
	colRefs
	colCount
)

// The widths of the two padded columns, in terminal columns.
//
// The popup is 80% of the client width -- ~290 columns on the host these were
// measured on -- and the old layout spent barely a third of that, so there is
// room to make both scannable columns line up and still leave the summary the
// rest of the row.
//
// 44 for the title: 4 columns for the agent tag ("[C] " / "[G] ") plus 40
// columns for the conversation title (20 Japanese characters). 56 for the
// worktree because the longest session name measured across live tmux sessions
// was 53, and a name that fits uncut is the whole point of a fixed column.
const (
	titleWidth    = 44
	worktreeWidth = 56
)

// FormatLine renders one queue row as a tab-delimited line for fzf.
//
// Visible columns: icon, ai-title, worktree, age, summary. The title and the
// worktree are padded to fixed widths so both start at the same offset on
// every row; the summary is last and unpadded so it can run to the end of the
// row. Ordering them this way puts what a session is *about* (its title) ahead
// of what it is *blocked on* (its summary), which is the distinction the old
// layout lost: several sessions in one repo share a worktree name and all read
// "working", and the title is the only column that tells them apart.
//
// Then the annotation column (pin note, watched PRs and memo), shown after the
// summary.
//
// Then the refs column: refs is the row's delegation tree's PRs and branches
// (db.TreeRefs), dimmed when dimRefs is set (a row that has a delegation link,
// i.e. a delegate). Every row of a tree carries the same value; dimming keeps
// the repeat quiet.
//
// Hidden columns: session_id, tmux_pane, full cwd, transcript_path, and after
// the annotation the raw memo and pin note.
// The full cwd is carried separately from the worktree name because a background
// session is opened in a window that needs a real working directory; the
// transcript path rides along because the resume path must not run without
// confirming the conversation file is actually on disk.
//
// title and worktree are passed in rather than derived here: one needs the
// transcript off disk and the other needs git (see worktreeName), and keeping
// FormatLine pure is what lets the column contract be asserted without either.
func FormatLine(row db.Row, title, worktree, refs string, dimRefs bool, nowSec int64, asciiMode bool) string {
	icons := emoji
	if asciiMode {
		icons = ascii
	}
	icon := icons[row.EffectiveState]
	// The mark wins over every state: a parked session is one the user said
	// they would come back to, whatever it is doing now.
	if row.Marked {
		icon = icons[iconMarked]
	}

	sum := summary.Summarize(summary.Input{
		EffectiveState: row.EffectiveState,
		Payload:        row.Payload.String,
		PriorState:     row.PriorState.String,
	})

	age := formatAge(nowSec - row.CreatedAt)

	pane := ""
	if row.TmuxPane.Valid {
		pane = row.TmuxPane.String
	}

	fields := make([]string, colCount)
	fields[colIcon] = icon
	// A row whose transcript could not be titled still pads its column, so the
	// worktree beside it stays on the same offset as every other row.
	fields[colTitle] = padWidth(title, titleWidth)
	fields[colWorktree] = padWidth(worktree, worktreeWidth)
	fields[colAge] = age
	fields[colSummary] = sum
	fields[colSessionID] = row.SessionID
	fields[colPane] = pane
	fields[colCwd] = rowCwd(row)
	fields[colTranscript] = rowTranscript(row)
	fields[colAnnotation] = annotation(row, icons)
	fields[colMemo] = row.Memo.String
	if row.Marked {
		fields[colPinNote] = row.PinNote.String
	}
	fields[colRefs] = refs
	if dimRefs && refs != "" {
		fields[colRefs] = "\x1b[2m" + refs + "\x1b[0m"
	}
	return strings.Join(fields, "\t")
}

// annotation renders the pin note (on a pinned row that has one), each watched
// PR with its note (which carries the mark of a delivery that has stopped at
// some point; resuming does not clear it, so it is no sign of a current stop), and the
// memo, each behind its icon. The notes are flattened to one line when they are
// written (db.SetMemo, db.SetPRWatch), so none can carry a tab into the line.
func annotation(row db.Row, icons map[string]string) string {
	var parts []string
	if row.Marked && row.PinNote.String != "" {
		parts = append(parts, icons[iconMarked]+" "+row.PinNote.String)
	}
	for _, w := range row.Watches {
		part := icons[iconWatch] + " " + w.PR
		if w.Note != "" {
			part += " " + w.Note
		}
		parts = append(parts, part)
	}
	if row.Memo.String != "" {
		parts = append(parts, icons[iconMemo]+" "+row.Memo.String)
	}
	return strings.Join(parts, " ")
}

// padWidth trims s to cols terminal columns and pads it back out to exactly
// that many, so the column after it begins at the same offset on every row.
//
// Terminal width rather than bytes throughout: most titles here are Japanese,
// where every rune is three bytes and two columns, so fmt's "%-40s" would
// measure the wrong quantity twice over and leave the column ragged. The pad is
// measured after the cut rather than computed from cols because Truncate stops
// a column short rather than split a double-width rune in half.
func padWidth(s string, cols int) string {
	s = runewidth.Truncate(s, cols, "")
	if pad := cols - runewidth.StringWidth(s); pad > 0 {
		s += strings.Repeat(" ", pad)
	}
	return s
}

// selection is what a picked line is read for: the four hidden columns the
// routing needs, with the padding the visible columns carry stripped off.
type selection struct {
	SessionID  string
	Pane       string
	Cwd        string
	Transcript string
}

// parseSelection reads the hidden columns back off the line fzf printed, or
// reports false when the line is not one FormatLine rendered.
//
// Split out of Run so the indices can be asserted against a line FormatLine
// actually produced. They are positional and silent when wrong -- a shifted
// index yields another row's session id and cwd, both of which look perfectly
// valid to everything downstream -- so the round trip is the only thing that
// can catch a column inserted ahead of them.
func parseSelection(line string) (selection, bool) {
	fields := strings.Split(line, "\t")
	if len(fields) < colCount {
		return selection{}, false
	}
	return selection{
		SessionID:  strings.TrimSpace(fields[colSessionID]),
		Pane:       strings.TrimSpace(fields[colPane]),
		Cwd:        strings.TrimSpace(fields[colCwd]),
		Transcript: strings.TrimSpace(fields[colTranscript]),
	}, true
}

// rowCwd unwraps the nullable cwd column into the "" that the rest of the
// picker treats as "no working directory recorded".
func rowCwd(row db.Row) string {
	if row.Cwd.Valid {
		return row.Cwd.String
	}
	return ""
}

// rowTranscript unwraps transcript_path the same way; "" means the ledger never
// recorded one. It is the recorded path only: the transcript package
// resolves "" (and a path that is not on disk) to the transcript found under
// the config dir, if there is one.
func rowTranscript(row db.Row) string {
	if row.TranscriptPath.Valid {
		return row.TranscriptPath.String
	}
	return ""
}

func formatAge(sec int64) string {
	switch {
	case sec < 0:
		return "0s"
	case sec < 120:
		return fmt.Sprintf("%ds", sec)
	case sec < 3600:
		return fmt.Sprintf("%dm", sec/60)
	case sec < 86400:
		return fmt.Sprintf("%dh", sec/3600)
	default:
		return fmt.Sprintf("%dd", sec/86400)
	}
}

// Target is everything DecideAction needs to know about a picked row: what the
// ledger recorded, what the live roster says about the session's process, and
// whether the two files a resume depends on are actually there.
//
// Gathering it costs subprocesses and stat calls, all of which stay in Run;
// this struct is the seam that keeps the routing rule -- the part with branches
// worth testing -- free of them.
type Target struct {
	SessionID      string // full UUID as the ledger holds it
	Agent          string // 'claude' | 'agy' (empty normalizes to claude)
	Pane           string // pane confirmed reachable on this server, or ""
	Cwd            string
	TranscriptPath string // after resolve: the recorded path or the one found
	ResumePath     string // file proving resumability (claude: .jsonl, agy: conversations/<id>.db)

	// RosterOK distinguishes "the roster says this session is not running"
	// from "the roster could not be read", which is the same distinction
	// reconcile.Sweep turns on. Only the former is evidence the process ended,
	// and resuming a session whose process is still alive puts two of them on
	// one transcript.
	RosterOK bool
	InRoster bool
	Kind     string // roster kind: roster.KindInteractive | roster.KindBackground
	PID      int
	Origin   serverOrigin

	// RosterMatches is how many roster entries carry SessionID. `claude agents
	// --json` has been observed to list the same session id under two pids
	// (a resume that raced a still-running process onto the same transcript,
	// which is exactly the state this package must not create). >1 means
	// identity is ambiguous: acting on "the" pid would pick one of the two
	// arbitrarily, so DecideAction refuses instead of guessing.
	RosterMatches int
	// DuplicatePIDs holds every pid RosterMatches counted, for the "none"
	// message when RosterMatches > 1.
	DuplicatePIDs []int

	TranscriptExists bool
	// TranscriptForeign: the resolved transcript is outside the config dir the
	// launched claude reads, so a resume would not find it.
	TranscriptForeign bool
	CwdExists         bool

	// TranscriptCandidates lists every match when the transcript was found in
	// several project dirs (TranscriptPath is then the recorded path, which is
	// not on disk). TranscriptLookupErr is a lookup failure that is not
	// "not there"; the transcript may exist.
	TranscriptCandidates []string
	TranscriptLookupErr  error
}

// Action is what selecting a picker row should do.
type Action struct {
	Kind    string // "switch" | "attach" | "resume" | "none"
	Pane    string // switch: tmux pane id
	Short   string // attach: 8-char session id, the only form `claude attach` takes
	Cwd     string // attach / resume: working directory for the new window
	Resume  string // resume: full UUID, the form `claude --resume` needs
	KillPID int    // resume: pid to SIGTERM first; 0 when no process is left
	Reason  string // none: message for stderr
}

// DecideAction routes a selected row, in the order the four reachable states
// were measured in:
//
//  1. A pane we can reach is always the answer -- the session is right there.
//  2. A background session has no pane (it does not inherit $TMUX_PANE), so it
//     is opened with `claude attach` in a fresh window. This is also the only
//     way a background session blocked on a permission prompt gets answered.
//  3. An interactive session with no reachable pane cannot be attached at all:
//     `claude attach` serves background jobs only and answers "No job matching
//     <id>", and because `tmux new-window` reports the status of creating the
//     window rather than of the command inside it, the window opens, the
//     command fails, the window closes, and the pick looks like a no-op. The
//     conversation is recoverable by resuming its transcript instead -- but
//     `claude --resume` does not take over the running process, it starts a
//     second one on the same transcript. So the process has to end first, and
//     that is only safe when its tmux server is provably not ours: anything
//     else may be a session a human is using in another terminal.
//  4. A session the roster does not list has no process to displace, so it
//     resumes directly.
//
// Resuming needs the transcript and the working directory to exist, which is
// checked last so it covers both paths that reach it. `claude --resume` with an
// id it cannot find does not fail -- it silently starts an empty session under
// that id -- so an unverified resume would look like success and lose the row.
func DecideAction(t Target) Action {
	if t.Pane != "" {
		return Action{Kind: "switch", Pane: t.Pane}
	}
	if t.SessionID == "" {
		return Action{Kind: "none", Reason: "no tmux pane and no session id recorded"}
	}
	if !t.RosterOK {
		return Action{Kind: "none", Reason: "the `claude agents` listing is unreadable, so the session may still be running: not resuming"}
	}
	if t.RosterMatches > 1 {
		// The roster already has two processes on this session id -- the
		// duplicate-transcript state a resume must not create. There is no
		// single pid a kill or an attach can target without guessing which
		// entry is the "real" one, so the conservative answer is to leave
		// both alone and report what was seen.
		return Action{Kind: "none", Reason: fmt.Sprintf(
			"session %s appears %d times in the `claude agents` listing (pids %v): not touching it",
			shortID(t.SessionID), t.RosterMatches, t.DuplicatePIDs)}
	}
	if t.InRoster {
		if t.Kind == roster.KindBackground && db.NormalizeAgent(t.Agent) != provider.Agy {
			return Action{Kind: "attach", Short: shortID(t.SessionID), Cwd: t.Cwd}
		}
		if t.Origin != originOrphan {
			return Action{Kind: "none", Reason: fmt.Sprintf(
				"session %s is running (pid %d, %s) and may be in use in another terminal: not resuming",
				shortID(t.SessionID), t.PID, t.Origin)}
		}
		if t.PID <= 0 {
			return Action{Kind: "none", Reason: "session runs on another tmux server but the `claude agents` listing gave no pid to end it with"}
		}
	}
	if reason := resumeBlocked(t); reason != "" {
		return Action{Kind: "none", Reason: reason}
	}
	act := Action{Kind: "resume", Resume: t.SessionID, Cwd: t.Cwd}
	if t.InRoster {
		act.KillPID = t.PID
	}
	return act
}

// resumeBlocked names the missing precondition for a resume, or "" when there
// is none. Both are on disk rather than in the ledger, so the ledger having
// recorded a path is only half the check.
func resumeBlocked(t Target) string {
	switch {
	case len(t.TranscriptCandidates) > 1:
		return "cannot resume: transcript found in several project dirs: " + projectDirNames(t.TranscriptCandidates)
	case t.TranscriptLookupErr != nil:
		return "cannot resume: transcript lookup failed: " + t.TranscriptLookupErr.Error()
	case db.NormalizeAgent(t.Agent) == provider.Agy && !t.TranscriptExists:
		if t.ResumePath != "" {
			return "cannot resume: conversation " + t.ResumePath + " is not on disk"
		}
		return "cannot resume: agy conversation database is not on disk"
	case db.NormalizeAgent(t.Agent) != provider.Agy && t.TranscriptPath == "":
		return "cannot resume: the queue DB recorded no transcript path for this session and none was found under the config dir"
	case !t.TranscriptExists:
		return "cannot resume: transcript " + t.TranscriptPath + " is not on disk (the session may have ended before writing one)"
	case t.TranscriptForeign:
		return "cannot resume: transcript " + t.TranscriptPath + " is outside the current config dir"
	case t.Cwd == "":
		return "cannot resume: the queue DB recorded no working directory for this session"
	case !t.CwdExists:
		return "cannot resume: working directory " + t.Cwd + " no longer exists (its worktree was reaped)"
	}
	return ""
}

// projectDirNames lists the project dir each transcript path sits in.
func projectDirNames(paths []string) string {
	names := make([]string, len(paths))
	for i, p := range paths {
		names[i] = filepath.Base(filepath.Dir(p))
	}
	return strings.Join(names, ", ")
}

// windowNameFor names the window a pick opens after what the session is
// actually about, falling back to "<kind>-<short id>" when its transcript
// cannot say (a session that ended before being titled, a transcript that has
// since been removed).
//
// The fallback keeps the old machine name's one virtue -- it is unique per
// session, so `new-window -S` still collapses repeat picks of the same row --
// while dropping the argv noise that made every window read the same.
func windowNameFor(transcript, sessionID, kind string) string {
	if name := label.Resolve(transcript, sessionID); name != "" {
		return name
	}
	return kind + "-" + shortID(sessionID)
}

// shortID truncates a session id to the 8 chars `claude attach` takes, and the
// form every message about a session uses.
func shortID(sessionID string) string {
	if len(sessionID) > 8 {
		return sessionID[:8]
	}
	return sessionID
}

// reachablePane returns a pane of the current server the picked row can be
// switched to. "" means none is reachable.
//
// The ledger's pane column is never trusted on its own. `PaneExists` is only a
// membership test against the current server's pane table -- it does not
// confirm the pane belongs to *this* session -- and tmux pane ids are a
// per-server counter that a fresh server restarts from %0. A stale id
// recorded under a since-replaced server therefore collides with an unrelated
// live pane on the current one almost certainly, and PaneExists reports that
// collision as true. So whenever the roster can identify the session's actual
// process, its pane is re-derived by walking that process's ancestry
// (sessionproc.PaneForSession) instead -- an identity check the ledger id cannot offer.
//
// The ledger pane is used as-is only when the roster could not be consulted
// at all (rosterOK is false): there is nothing better to fall back to, and an
// unreadable roster is not evidence the session ended. It is deliberately
// NOT used when the roster was read successfully but simply has no entry for
// sessionID -- that absence is itself evidence the process ended (the same
// signal reconcile.Sweep acts on), so a ledger pane surviving under a
// since-replaced server is never that session's pane and trusting it would
// switch to an unrelated live pane that happens to share the stale id.
// Returning "" here instead routes DecideAction to the resume path, which is
// the correct outcome for a session the roster no longer lists.
func reachablePane(mux multiplexer.Multiplexer, agents []roster.Agent, sessionID, ledgerPane string, rosterOK bool) string {
	if len(sessionproc.AgentsFor(agents, sessionID)) > 0 {
		return sessionproc.PaneForSession(agents, sessionID, mux.FindPane)
	}
	if !rosterOK && ledgerPane != "" && mux.PaneExists(ledgerPane) {
		return ledgerPane
	}
	return ""
}

// pickerFlags are the listing flags, kept together because they are parsed
// once and then both drive the listing and are handed back to the reload
// command the Tab and done binds run (see listArgs).
type pickerFlags struct {
	ShowWorking bool
	RepoScope   bool
	// Done selects the done list (ctrl-r) in place of the open one. Only the
	// reload passes it: the picker always opens on the open list.
	Done bool
	// CurrentPane is the pane the popup was opened over, whose row gets the
	// current-session mark. The interactive picker reads it once and hands it
	// to the reload, so the first listing and every Tab redraw mark the same
	// row from the same reading.
	CurrentPane string
}

// listArgs is the argv after the binary that makes `picker --list` print the
// same listing these flags select. The Tab and done binds reload through it, so
// a flag left out here would make the list change shape the first key press.
func (f pickerFlags) listArgs() []string {
	args := []string{"picker", "--list"}
	for _, fl := range []struct {
		on   bool
		name string
	}{
		{f.ShowWorking, "--show-working"},
		{f.RepoScope, "--repo-scope"},
		{f.Done, "--done"},
	} {
		if fl.on {
			args = append(args, fl.name)
		}
	}
	if f.CurrentPane != "" {
		args = append(args, "--current-pane", f.CurrentPane)
	}
	return args
}

// Run is the CLI entrypoint for `claude-queue picker`.
func Run(args []string) {
	run(args, os.Stdout, reconcileSweep, runFzf, time.Now().Unix())
}

// reconcileSweep is the pre-listing reconcile, with its reporting. Best-effort
// -- an unreadable roster is no reason to refuse to display the queue.
func reconcileSweep(conn *sql.DB) {
	res, err := reconcile.Sweep(conn)
	// The transcript step runs before the roster is read, so its outcome is
	// reported even when the roster could not be.
	if res.NoTranscriptErr != nil {
		fmt.Fprintln(os.Stderr, "reconcile: marking sessions with no transcript done failed:", res.NoTranscriptErr)
	}
	if res.NoTranscript > 0 {
		fmt.Fprintf(os.Stderr, "done %d session(s) with no transcript\n", res.NoTranscript)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "reconcile close/stop/revive skipped:", err)
		return
	}
	for _, name := range res.SortedProviderErrorNames() {
		fmt.Fprintf(os.Stderr, "reconcile (%s) close/stop/revive skipped: %v\n", name, res.ProviderErrors[name])
	}
	for _, e := range res.StopErrors {
		fmt.Fprintln(os.Stderr, "reconcile: stop failed:", e)
	}
	for _, e := range res.ReviveErrors {
		fmt.Fprintln(os.Stderr, "reconcile: revive failed:", e)
	}
	if res.Closed > 0 {
		fmt.Fprintf(os.Stderr, "reconciled %d ended session(s)\n", res.Closed)
	}
	if res.Stopped > 0 {
		fmt.Fprintf(os.Stderr, "stopped %d done background session(s)\n", res.Stopped)
	}
	if s := res.RevivedSummary(); s != "" {
		fmt.Fprintln(os.Stderr, s)
	}
}

// run is Run with its side doors injected -- the reconcile sweep and fzf --
// so a test can drive both the interactive path and --list over one database
// and compare what each would show. nowSec is the clock the rows' ages are
// measured against, taken as an argument like FormatLine's: two renders that
// read the clock themselves straddle a second boundary now and then, and their
// ages then differ by one.
func run(args []string, stdout io.Writer, sweep func(*sql.DB), fzf func(input string, args []string) (string, error), nowSec int64) {
	fs := flag.NewFlagSet("picker", flag.ExitOnError)
	var f pickerFlags
	fs.BoolVar(&f.ShowWorking, "show-working", false, "include working sessions")
	// Accepted and ignored: gone sessions -- what this used to add -- are in the
	// default listing now. Kept so an old tmux bind that still passes it opens
	// the picker rather than failing on an unknown flag.
	_ = fs.Bool("show-resumable", false, "no-op: gone sessions are always listed")
	// Accepted and ignored for the same reason: the time-threshold state it
	// added back to the listing no longer exists.
	_ = fs.Bool("show-stale", false, "no-op: there is no stale state")
	fs.BoolVar(&f.RepoScope, "repo-scope", false, "only sessions whose cwd is in the same git repo as the picker's cwd")
	fs.StringVar(&f.CurrentPane, "current-pane", "", "internal: the pane whose row is marked current, passed to the Tab bind's reload")
	fs.BoolVar(&f.Done, "done", false, "internal: with --list, print the done list (the ctrl-r bind's reload)")
	listOnly := fs.Bool("list", false, "print the rows fzf would be given and exit (the Tab bind's reload)")
	_ = fs.Parse(args)
	if !*listOnly {
		f.Done = false
	}

	conn, err := db.Open(db.DefaultPath())
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		return
	}
	defer conn.Close()

	// Reconcile before reading the rows, so the list never offers a session
	// that has already vanished. This is the cheapest place to put it: the
	// picker is user-driven (so it runs rarely) and it is the one caller that
	// would otherwise show the stale rows.
	//
	// Not on --list: that is the reload behind every Tab press, it runs inside
	// a picker that reconciled moments ago, and a sweep costs a roster
	// subprocess.
	if !*listOnly {
		sweep(conn)
	}

	mux := detectMux()

	// Read the origin pane before anything below can move the client: the
	// window openers below end with a switch-client of their own, and a pane
	// read after that would name the window we just opened instead of the pane
	// the user came from. Reading it here also keeps it out of the popup's own
	// lifetime question -- the value is captured while the popup is still up,
	// and only spliced into a command that runs after it is gone.
	//
	// The same value marks the current row. --list does not ask: it runs
	// inside fzf and is handed the pane by the bind instead (see listArgs).
	if !*listOnly && f.CurrentPane == "" {
		f.CurrentPane = mux.CurrentPane()
	}
	originPane := f.CurrentPane

	asciiMode := db.ASCIIEnabled()
	input, names, ok := listing(conn, f, asciiMode, nowSec)
	if !ok {
		return
	}
	if *listOnly {
		io.WriteString(stdout, input)
		return
	}
	// An empty open list still opens the popup when there is something done
	// to reopen: a done pressed by mistake on the last open session would
	// otherwise leave the picker no way back to it.
	if input == "" {
		doneFlags := f
		doneFlags.Done = true
		if done, _, ok := listing(conn, doneFlags, asciiMode, nowSec); !ok || done == "" {
			fmt.Fprintln(os.Stderr, emptyMessage(f))
			return
		}
	}

	self := selfPath()
	selected, err := fzf(input, fzfArgs(tabBind(self, f), memoBind(self, f), pinNoteBind(self, f), handoffBind(self, f), doneBind(self, f), modeBind(self, f)))
	if err != nil || selected == "" {
		return
	}

	sel, ok := parseSelection(selected)
	if !ok {
		return
	}
	sessionID := sel.SessionID

	// The done list unbinds Enter (modeBind), but a pick can still arrive from
	// it some other way -- a double-click accepts too. Resuming a done session
	// would run it with its work still declared finished, out of every list.
	if isDone(conn, sessionID) {
		refuse(mux, fmt.Sprintf("session %s is done: reopen it from the done list (ctrl-r, then ctrl-x) first", shortID(sessionID)))
		return
	}

	reg := defaultRegistry()
	agentName, _, _ := db.SessionAgent(conn, sessionID)
	prov, ok := reg.Get(agentName)
	if !ok {
		refuse(mux, fmt.Sprintf("unknown agent provider %q for session %s", agentName, shortID(sessionID)))
		return
	}
	provList := prov.List
	if prov.Name() == provider.Claude {
		provList = listRoster
	}
	idx := prov.NewIndex()
	target := describeTargetFor(mux, sel, prov, idx, provList)
	switch act := DecideAction(target); act.Kind {
	case "switch":
		// A failed switch does not terminate the row. Every pane that reaches
		// here was confirmed present in this server's pane table moments ago
		// (see reachablePane), so a failure is about the switch itself -- no
		// client attached, a pane closed in between -- and not evidence that
		// the session died. Closing rows is reconcile.Sweep's job, and it
		// decides from the authoritative roster instead of from a guess.
		if err := mux.Switch(act.Pane); err != nil {
			refuse(mux, fmt.Sprintf("switch to %s failed: %v", act.Pane, err))
			return
		}
		recordJump(conn, originPane, sessionID)
	case "attach":
		// Open the session belonging to the row's worktree, not whichever
		// session the popup happened to be invoked from -- that is what keeps
		// "1 worktree = 1 tmux session" (the gts / claude-worktree convention)
		// intact. The cache lookup is a hit: the name was already resolved to
		// render this row.
		//
		// Do NOT terminate the session on failure the way the pane path does:
		// a failed window open says nothing about whether the session is alive,
		// and the manual command still works.
		argv, canAttach := prov.AttachArgs(act.Short)
		if !canAttach {
			refuse(mux, fmt.Sprintf("agent %s does not support attach", prov.Name()))
			return
		}
		winName := windowNameForIndex(idx, sel.Transcript, sessionID, "attach")
		if err := mux.OpenSession(names.name(act.Cwd), act.Cwd, winName, originPane, argv); err != nil {
			refuse(mux, fmt.Sprintf("open session failed: %v; run: %s", err, strings.Join(argv, " ")))
			return
		}
		recordJump(conn, originPane, sessionID)
	case "resume":
		// Reopen the conversation from its backing store, keeping the session
		// id so the ledger row survives the restart.
		if act.KillPID != 0 {
			if err := sessionproc.EndWithList(act.KillPID, act.Resume, provList); err != nil {
				refuse(mux, fmt.Sprintf("not resuming: %v", err))
				return
			}
		}
		argv, err := prov.ResumeArgs(act.Resume, db.KindInteractive, "")
		if err != nil {
			refuse(mux, fmt.Sprintf("cannot resume: %v", err))
			return
		}
		winName := windowNameForIndex(idx, sel.Transcript, sessionID, "resume")
		if err := mux.OpenSession(names.name(act.Cwd), act.Cwd, winName, originPane, argv); err != nil {
			refuse(mux, fmt.Sprintf("open session failed: %v; run: cd %s && %s", err, act.Cwd, strings.Join(argv, " ")))
			return
		}
		recordJump(conn, originPane, sessionID)
	default:
		refuse(mux, act.Reason)
	}
}

func windowNameForIndex(idx provider.Index, recordedTranscript, sessionID, kind string) string {
	if name := idx.WindowLabel(recordedTranscript, sessionID); name != "" {
		return name
	}
	return kind + "-" + shortID(sessionID)
}

// refuse reports why a pick did nothing (a refused action or a failed one), on
// stderr and in the multiplexer's message line. stderr alone is not enough: the picker runs in a popup that
// closes as soon as run returns, taking what was written there with it, so the
// pick would look like a no-op.
func refuse(mux multiplexer.Multiplexer, reason string) {
	fmt.Fprintln(os.Stderr, reason)
	mux.DisplayMessage("agent-queue: " + reason)
}

// detectMux, listRoster and defaultRegistry are package variables so tests can
// drive run without tmux or external CLIs.
var (
	detectMux       = multiplexer.Detect
	listRoster      = roster.List
	defaultRegistry = provider.DefaultRegistry
)

// listing renders the rows fzf is given, one FormatLine per line, along with
// the worktree-name cache the pick reuses. ok is false when the listing could
// not be built; the reason has already been printed to stderr. A list with no
// rows is "" with ok true -- the caller decides what to say (emptyMessage).
// nowSec is the clock the ages are measured against (see run).
//
// It is the one place the listing is built: the interactive picker feeds it to
// fzf, and --list prints it for the Tab bind's reload. Two builders would let
// the reloaded list drift from the one it replaces.
func listing(conn *sql.DB, f pickerFlags, asciiMode bool, nowSec int64) (string, worktreeCache, bool) {
	names := worktreeCache{}
	inScope, ok := repoScope(f)
	if !ok {
		return "", names, false
	}
	if f.Done {
		return doneListing(conn, inScope, names, asciiMode, nowSec)
	}
	// Every live row is read, whatever the flags say: the state filter picks
	// the rows to show, but buildForest still needs their filtered-out
	// ancestors to hang them from.
	rows, err := db.ListRows(conn, db.ListOpts{ShowWorking: true})
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		return "", names, false
	}
	filter := db.ListOpts{ShowWorking: f.ShowWorking}
	reg := defaultRegistry()
	indices := map[string]provider.Index{}
	indexFor := func(agent string) (provider.Provider, provider.Index) {
		p, ok := reg.Get(agent)
		if !ok {
			p = provider.NewClaude()
		}
		idx, ok := indices[p.Name()]
		if !ok {
			idx = p.NewIndex()
			indices[p.Name()] = idx
		}
		return p, idx
	}
	lookups := make(map[string]provider.ResumeLookup, len(rows))
	var lookupErr error
	for _, r := range rows {
		_, idx := indexFor(r.Agent)
		l := idx.ResolveResume(rowTranscript(r), r.SessionID)
		lookups[r.SessionID] = l
		if l.Err != nil && lookupErr == nil {
			lookupErr = l.Err
		}
	}
	if lookupErr != nil {
		reportLookupError(lookupErr)
	}
	opts := forestOpts{
		Keep: func(r db.Row) bool {
			return filter.Includes(r.EffectiveState) && !unpickableLookup(r, lookups[r.SessionID])
		},
		ParentOpen: openSessions(conn),
		ASCII:      asciiMode,
		InScope:    inScope,
	}

	refs := treeRefs(conn)
	var buf bytes.Buffer
	for _, l := range buildForest(rows, opts) {
		// The title is read here rather than inside FormatLine for the same
		// reason the worktree name is -- it needs the filesystem / CLI.
		prov, idx := indexFor(l.Row.Agent)
		prefix := l.Prefix
		if isCurrentRow(l.Row, f.CurrentPane) {
			prefix = currentMark(asciiMode) + prefix
		}
		// Place the agent tag right after the tree/current prefix so tree
		// rails stay aligned while [C]/[G] remains searchable in colTitle.
		prefix += prov.Tag() + " "
		title := prefixedTitle(prefix, func(cols int) string {
			return idx.DisplayTitle(rowTranscript(l.Row), l.Row.SessionID, cols)
		})
		buf.WriteString(FormatLine(l.Row, title, names.name(rowCwd(l.Row)),
			refs[shortSessionID(l.Row.SessionID)], l.Row.ParentSessionID.Valid, nowSec, asciiMode))
		buf.WriteByte('\n')
	}
	return buf.String(), names, true
}

func unpickableLookup(r db.Row, l provider.ResumeLookup) bool {
	return r.EffectiveState == db.StateGone && l.Status == transcript.Missing
}

// unpickable reports a row the open list leaves out: a gone session whose
// transcript is transcript.Missing. These are the rows reconcile.Sweep marks
// done (see its doneWithoutTranscript for why), plus the rows it does not
// judge, which stay open but hidden: one recorded under another config dir or
// with no path, and any row of a listing whose sweep did not run or failed
// (--list and the Tab reload skip it on purpose). A row whose lookup was
// ambiguous or failed is kept, as it is by the sweep: a transcript may exist,
// and only a lookup that established absence may hide a row.
//
// It acts through forestOpts.Keep, so such a row is still listed when a kept
// delegate needs it as an ancestor.
func unpickable(r db.Row, l transcript.Lookup) bool {
	return r.EffectiveState == db.StateGone && l.Status == transcript.Missing
}

// doneListing is listing for the done list (ctrl-r): the sessions done within
// the GC's retention, most recently done first, with their age counted from
// the done. It is flat -- a reopen does not cascade, so the delegation tree
// says nothing about what a pick here does -- and ignores the state filters,
// which are about open sessions.
func doneListing(conn *sql.DB, inScope func(db.Row) bool, names worktreeCache, asciiMode bool, nowSec int64) (string, worktreeCache, bool) {
	rows, err := db.ListDoneRows(conn, db.DoneRetentionSec)
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		return "", names, false
	}
	refs := treeRefs(conn)
	reg := defaultRegistry()
	indices := map[string]provider.Index{}
	indexFor := func(agent string) (provider.Provider, provider.Index) {
		p, ok := reg.Get(agent)
		if !ok {
			p = provider.NewClaude()
		}
		idx, ok := indices[p.Name()]
		if !ok {
			idx = p.NewIndex()
			indices[p.Name()] = idx
		}
		return p, idx
	}
	var buf bytes.Buffer
	for _, r := range rows {
		if inScope != nil && !inScope(r) {
			continue
		}
		prov, idx := indexFor(r.Agent)
		title := prefixedTitle(prov.Tag()+" ", func(cols int) string {
			return idx.DisplayTitle(rowTranscript(r), r.SessionID, cols)
		})
		buf.WriteString(FormatLine(r, title, names.name(rowCwd(r)), refs[shortSessionID(r.SessionID)], false, nowSec, asciiMode))
		buf.WriteByte('\n')
	}
	return buf.String(), names, true
}

// treeRefs is db.TreeRefs for a listing. A failure costs the refs column, not
// the listing: it is reported on stderr and every row gets an empty one.
func treeRefs(conn *sql.DB) map[string]string {
	refs, err := db.TreeRefs(conn)
	if err != nil {
		fmt.Fprintln(os.Stderr, "error:", err)
		return map[string]string{}
	}
	return refs
}

// shortSessionID is the 8-char prefix TreeRefs is keyed by.
func shortSessionID(id string) string {
	if len(id) > 8 {
		return id[:8]
	}
	return id
}

// repoScope is --repo-scope (prefix q) as a row filter: keep only rows in the
// same repo as the pane the popup was opened from. The popup's cwd is that
// pane's cwd (tmux.conf passes -d "#{pane_current_path}"), and every working
// tree of a repo shares one --git-common-dir, so main checkout + all its
// .worktrees/* collapse to one group. nil keeps every row.
//
// A picker cwd outside any repo cannot scope, so it says so and reports false
// rather than silently listing everything.
func repoScope(f pickerFlags) (func(db.Row) bool, bool) {
	if !f.RepoScope {
		return nil, true
	}
	wd, _ := os.Getwd()
	wantKey := repoKey(wd)
	if wantKey == "" {
		fmt.Fprintln(os.Stderr, "not in a git repo; use prefix Q for all sessions")
		return nil, false
	}
	keys := repoKeyCache{}
	return func(r db.Row) bool { return keys.key(rowCwd(r)) == wantKey }, true
}

// emptyMessage is what the picker says instead of opening on nothing.
func emptyMessage(f pickerFlags) string {
	if f.RepoScope {
		return "no open sessions in this repo (prefix Q lists all)"
	}
	return "no open sessions"
}

// isDone reports whether the ledger has sessionID's work done. A failed read
// answers false: the guard it backs is a second line behind the unbound
// Enter, and refusing every pick on a read error would cost more than it saves.
func isDone(conn *sql.DB, sessionID string) bool {
	var done bool
	err := conn.QueryRow("SELECT done_at IS NOT NULL FROM sessions WHERE session_id = ?", sessionID).Scan(&done)
	return err == nil && done
}

// describeTarget gathers the state DecideAction routes on: the reachable pane,
// the live roster's view of the session, and whether the resume preconditions
// hold on disk. TranscriptPath is the recorded path after resolveTranscript, so
// a transcript the ledger names wrongly but that is on disk elsewhere is found.
//
// The roster is read once here for both the pane lookup and the routing, since
// each read costs a subprocess. It is read for the single picked row only: the
// panes of rows the user did not select are never needed.
//
// list is injected -- Run passes roster.List -- for the same reason findPane
// and sessionproc.WaitGone take their dependency as an argument: so the routing
// can be asserted without a claude binary in the loop.
func describeTarget(mux multiplexer.Multiplexer, sel selection, list func() ([]roster.Agent, error)) Target {
	p := provider.NewClaude()
	return describeTargetFor(mux, sel, p, p.NewIndex(), list)
}

func describeTargetFor(mux multiplexer.Multiplexer, sel selection, prov provider.Provider, idx provider.Index, list func() ([]roster.Agent, error)) Target {
	sessionID, ledgerPane, cwd := sel.SessionID, sel.Pane, sel.Cwd
	lookup := idx.ResolveResume(sel.Transcript, sessionID)
	tpath := lookup.TranscriptPath
	if lookup.Err != nil {
		reportLookupError(lookup.Err)
	}
	agents, err := list()
	if err != nil {
		fmt.Fprintf(os.Stderr, "%s roster lookup skipped: %v\n", prov.Name(), err)
	}
	pane := reachablePane(mux, agents, sessionID, ledgerPane, err == nil)

	t := Target{
		SessionID:      sessionID,
		Agent:          prov.Name(),
		Pane:           pane,
		Cwd:            cwd,
		TranscriptPath: tpath,
		ResumePath:     lookup.ResumePath,
		RosterOK:       err == nil,

		TranscriptExists:  lookup.Status == transcript.Found,
		TranscriptForeign: lookup.Foreign,
		CwdExists:         isDir(cwd),

		TranscriptCandidates: lookup.Candidates,
		TranscriptLookupErr:  lookup.Err,
	}
	matches := sessionproc.AgentsFor(agents, sessionID)
	t.RosterMatches = len(matches)
	if t.RosterMatches > 1 {
		for _, a := range matches {
			t.DuplicatePIDs = append(t.DuplicatePIDs, a.PID)
		}
	}
	if len(matches) > 0 {
		a := matches[0]
		t.InRoster, t.Kind, t.PID = true, a.Kind, a.PID
		if pane == "" {
			// Only asked when the pane is unreachable: that is the one case
			// where the process's tmux server changes what we may do to it.
			serverPID, _ := mux.ServerPID()
			t.Origin = originOf(a.PID, serverPID)
		}
	}
	return t
}

// openSessions returns the ledger's view of which sessions' work is still
// open, for telling an orphan from a delegate whose parent is merely not
// listed. A parent that is only gone is not an orphaning one -- resuming it
// brings the delegation back -- so this asks about done_at, not about the
// process. A lookup that fails counts every parent as open: the orphan mark is
// then withheld rather than shown on a session that may still have its
// delegator.
func openSessions(conn *sql.DB) func(string) bool {
	ids, err := db.OpenSessionIDs(conn)
	if err != nil {
		fmt.Fprintln(os.Stderr, "parent lookup skipped:", err)
		return func(string) bool { return true }
	}
	open := make(map[string]bool, len(ids))
	for _, id := range ids {
		open[id] = true
	}
	return func(id string) bool { return open[id] }
}

func isFile(path string) bool {
	if path == "" {
		return false
	}
	fi, err := os.Stat(path)
	return err == nil && fi.Mode().IsRegular()
}

func isDir(path string) bool {
	if path == "" {
		return false
	}
	fi, err := os.Stat(path)
	return err == nil && fi.IsDir()
}

// keysHeader is the one-line key list fzf shows above the open list, and
// doneKeysHeader the one above the done list (modeBind swaps them).
const (
	keysHeader     = "tab: pin  ctrl-t: pin note  ctrl-e: memo  ctrl-s: handoff  ctrl-x: done  ctrl-r: done list"
	doneKeysHeader = "ctrl-x: reopen  ctrl-r: open list  (done list: enter, tab, ctrl-t, ctrl-e, ctrl-s are off)"
)

// The prompts of the two lists. The prompt is also the picker's record of
// which list is showing: fzf exports it to every command a bind runs as
// $FZF_PROMPT, which is how ctrl-x and ctrl-r tell the lists apart (see
// inDoneList). Set explicitly rather than left to FZF_DEFAULT_OPTS, so the
// open list's prompt is a known value too.
const (
	promptOpen = "> "
	promptDone = "done> "
)

// doneListOff are the keys the done list unbinds: what they do -- pin, the
// two edits, resume -- does not apply to a done session, and an unbound key
// does nothing rather than act on a session the list says is finished.
const doneListOff = "tab,ctrl-t,ctrl-e,ctrl-s,enter"

// fzfArgs is the fzf invocation, split out of runFzf so the visible-column
// list and the key binds can be asserted without running fzf.
//
// fzf reads FZF_DEFAULT_OPTS before these arguments and the last occurrence
// of an option wins. --no-select-1 and --no-exit-0 cancel a --select-1 or
// --exit-0 set there, which would otherwise accept a one-entry list or quit
// on an empty one before the popup is ever shown.
func fzfArgs(binds ...string) []string {
	args := []string{
		"--no-select-1",
		"--no-exit-0",
		"--delimiter=\t",
		"--with-nth=" + visibleColumns(),
		"--nth=" + searchColumns(),
		"--ansi",
		"--no-sort",
		"--reverse",
		"--height=100%",
		"--header=" + keysHeader,
		"--prompt=" + promptOpen,
	}
	for _, b := range binds {
		args = append(args, "--bind", b)
	}
	return args
}

// tabBind is the --bind value that makes Tab toggle the cursor row's mark and
// redraw the list in place, the popup staying open.
//
// The row is named by its hidden session id column, {N} with N derived from
// the layout constants for the same reason visibleColumns is. fzf field
// placeholders address the original line, not the --with-nth view, so a
// hidden column is reachable; fzf also quotes the value it substitutes. reload
// keeps the cursor where it was, and the mark changes no row's position, so
// the cursor stays on the row just toggled.
//
// self is the binary's own path rather than "claude-queue" so the bind does
// not depend on the popup's PATH. stderr of both commands is dropped: anything
// written there lands on top of fzf's screen, and a failed toggle shows up as
// the icon not changing anyway.
func tabBind(self string, f pickerFlags) string {
	return rowBind("tab", "mark", self, f)
}

// doneBind is the --bind value for ctrl-x. On the open list it marks the
// cursor row's work done (`claude-queue done`, delegates included); on the
// done list it reopens it (`claude-queue reopen`, the session alone) -- the
// key that set the done is the one that takes it back. Either way the list
// shown is redrawn, and no longer carries the row.
//
// done asks first (doneScript), because it hides the session and its
// delegates from the list -- reopen brings back only the one -- and ctrl-x
// sits next to keys typed into the query. reopen does not ask: it is undone by
// the same key. It runs under execute rather than execute-silent so the
// question and a failure can be shown: fzf hands the terminal to the command,
// as stdin too.
func doneBind(self string, f pickerFlags) string {
	script := inDoneList(reopenScript(self), doneScript(self))
	reload := "bash -c " + shellQuote(inDoneList(reloadCmd(self, f.withDone(true)), reloadCmd(self, f)))
	return scriptBind("ctrl-x", script, reload, colSessionID)
}

// reopenScript is the bash script behind ctrl-x on the done list, run with the
// session id as $1.
func reopenScript(self string) string {
	return failOut(shellQuote(self) + ` reopen "$1"`)
}

// modeBind is the --bind value that makes ctrl-r switch between the open list
// and the done list: it swaps the prompt (the record of which list shows, see
// promptOpen), the header and the keys the done list turns off, and reloads.
//
// transform runs the script and performs the actions it prints, which is what
// lets one key go both ways. The script carries no fzf placeholder, so fzf
// substitutes nothing into the actions it prints.
func modeBind(self string, f pickerFlags) string {
	toDone := fzfAction("change-prompt", promptDone) + "+" +
		fzfAction("change-header", doneKeysHeader) + "+" +
		fzfAction("unbind", doneListOff) + "+" +
		fzfAction("reload", reloadCmd(self, f.withDone(true)))
	toOpen := fzfAction("change-prompt", promptOpen) + "+" +
		fzfAction("change-header", keysHeader) + "+" +
		fzfAction("rebind", doneListOff) + "+" +
		fzfAction("reload", reloadCmd(self, f.withDone(false)))
	script := inDoneList(`printf '%s' `+shellQuote(toOpen), `printf '%s' `+shellQuote(toDone))
	return "ctrl-r:" + fzfAction("transform", "bash -c "+shellQuote(script))
}

// inDoneList is a bash if that runs inDone while the done list is showing and
// inOpen otherwise, telling them apart by the prompt fzf exports.
func inDoneList(inDone, inOpen string) string {
	return `if [ "$FZF_PROMPT" = ` + shellQuote(promptDone) + ` ]; then ` + inDone + `; else ` + inOpen + `; fi`
}

// withDone is f with the list it selects set to the done list or not.
func (f pickerFlags) withDone(done bool) pickerFlags {
	f.Done = done
	return f
}

// doneScript is the bash script behind ctrl-x, run with the session id as $1.
// Anything but y leaves the session alone. A failed done shows its stderr and
// waits for a key, so it is not wiped by the redraw.
func doneScript(self string) string {
	exe := shellQuote(self)
	return `printf '%s' 'done にしますか? [y/N] '; IFS= read -r -n 1 ans || exit 0; echo; ` +
		`case $ans in y|Y) ;; *) exit 0 ;; esac; ` + failOut(exe+` done "$1"`)
}

// memoBind is the --bind value that makes ctrl-e edit the cursor row's memo on
// one line, prefilled with the current one, and redraw the list.
func memoBind(self string, f pickerFlags) string {
	return scriptBind("ctrl-e", editScript(self, "memo> ", `memo --session "$1" -- "$line"`), reloadCmd(self, f), colSessionID, colMemo)
}

// pinNoteBind is ctrl-e's twin for the pin note on ctrl-t. Saving pins the
// session if it was not pinned (db.SetPin).
func pinNoteBind(self string, f pickerFlags) string {
	return scriptBind("ctrl-t", editScript(self, "pin note> ", `pin --session "$1" --note "$line"`), reloadCmd(self, f), colSessionID, colPinNote)
}

// handoffBind is the --bind value for ctrl-s on the open list: asks to confirm,
// then runs `agent-session handoff --launch <session-id>` to start a fresh
// session of the opposite agent with a structured summary. Turned off on the
// done list (doneListOff).
func handoffBind(self string, f pickerFlags) string {
	return scriptBind("ctrl-s", handoffScript(self), reloadCmd(self, f), colSessionID, colTitle)
}

// handoffScript is the bash script behind ctrl-s, run with the session id as
// $1 and the title column (carrying the "[C]" / "[G]" agent tag) as $2.
// Anything but y/Y leaves the session alone. Runs without --mark-done so the
// source session stays open until the user verifies the handoff and marks it
// done with ctrl-x. Both stderr warnings (e.g. fallback diagnostics) and stdout
// handoff summary lines are preserved and displayed, waiting for a key on
// /dev/tty whenever handoff fails or emits output so fzf does not redraw over them.
func handoffScript(self string) string {
	cmdInit := `cmd=agent-session; `
	if filepath.IsAbs(self) {
		sibling := shellQuote(filepath.Join(filepath.Dir(self), "agent-session"))
		cmdInit = `cmd=agent-session; [ -x ` + sibling + ` ] && cmd=` + sibling + `; `
	}
	return `t="$2"; t="${t#'▶ '}"; t="${t#'> '}"; ` +
		`while :; do case "$t" in ` +
		`'│  '*) t="${t#'│  '}" ;; '   '*) t="${t#'   '}" ;; '|  '*) t="${t#'|  '}" ;; ` +
		`'├─ '*) t="${t#'├─ '}" ;; '└─ '*) t="${t#'└─ '}" ;; '|- '*) t="${t#'|- '}" ;; ` +
		"'`- '*) t=${t#'`- '} ;; " +
		`'↑ '*) t="${t#'↑ '}" ;; '✂ '*) t="${t#'✂ '}" ;; '^ '*) t="${t#'^ '}" ;; 'x '*) t="${t#'x '}" ;; ` +
		`*) break ;; esac; done; ` +
		`case "$t" in '[G] '*) dir="agy -> claude" ;; *) dir="claude -> agy" ;; esac; ` +
		`printf '%s' "handoff ${1:0:8} ($dir)? [y/N] "; IFS= read -r -n 1 ans || exit 0; echo; ` +
		`case $ans in y|Y) ;; *) exit 0 ;; esac; ` +
		cmdInit +
		`d=$(mktemp -d) || exit 1; trap 'rm -rf "$d"' EXIT; rc=0; ` +
		`"$cmd" handoff --launch "$1" >"$d/out" 2>"$d/err" || rc=$?; ` +
		`[ ! -s "$d/err" ] || cat "$d/err" >&2; ` +
		`[ ! -s "$d/out" ] || cat "$d/out"; ` +
		`if [ "$rc" -ne 0 ] || [ -s "$d/err" ] || [ -s "$d/out" ]; then ` +
		`IFS= read -r -n 1 -s -p 'press any key' _ </dev/tty || true; fi`
}

// editScript is the bash script behind the edit keys, run with the session id
// as $1 and the current text as $2. It reads one line from the terminal with
// readline, prefilled with $2, and saves it with `<self> <save>`; an empty line
// clears the text. Ctrl-D cancels only on an empty line (readline's delete-char otherwise), so clear a prefilled line with Ctrl-U first.
func editScript(self, prompt, save string) string {
	exe := shellQuote(self)
	return `IFS= read -r -e -i "$2" -p ` + shellQuote(prompt) + ` line </dev/tty || exit 0; ` + failOut(exe+" "+save)
}

// failOut runs cmd with its stdout dropped, and on failure shows its stderr
// and waits for a key before the bind's reload redraws the list over it.
func failOut(cmd string) string {
	return `if ! err=$(` + cmd + ` 2>&1 >/dev/null); then printf '%s\n' "$err"; ` +
		`IFS= read -r -n 1 -s -p 'press any key' _ </dev/tty; fi`
}

// scriptBind runs script under `bash -c` with the cursor row's columns cols as
// $1, $2, ... and then reload, the command that redraws the listing in place.
// fzf quotes each {N} it substitutes, so the values reach the script as
// arguments and are never parsed as shell. The scripts are kept on one line
// because they travel inside a --bind value.
func scriptBind(key, script, reload string, cols ...int) string {
	cmd := "bash -c " + shellQuote(script) + " _"
	for _, c := range cols {
		cmd += " {" + strconv.Itoa(c+1) + "}"
	}
	return key + ":" + fzfAction("execute", cmd) + "+" + fzfAction("reload", reload)
}

// rowBind runs `<self> <sub> <session id of the cursor row>` and reloads the
// listing in place -- the shape both row binds share.
func rowBind(key, sub, self string, f pickerFlags) string {
	exe := shellQuote(self)
	cmd := exe + " " + sub + " {" + strconv.Itoa(colSessionID+1) + "} >/dev/null 2>&1"
	return key + ":" + fzfAction("execute-silent", cmd) + "+" + fzfAction("reload", reloadCmd(self, f))
}

// reloadCmd re-renders the listing with the picker's own flags, for a bind's
// reload.
func reloadCmd(self string, f pickerFlags) string {
	list := shellQuote(self)
	for _, a := range f.listArgs() {
		list += " " + shellQuote(a)
	}
	return list + " 2>/dev/null"
}

// fzfAction renders name(arg) with the first bracket pair fzf accepts whose
// closing character arg does not contain. fzf ends an action argument at the
// first closing delimiter, so a ')' in the binary's path would otherwise cut
// the command short.
func fzfAction(name, arg string) string {
	for _, p := range []string{"()", "[]", "<>", "~~", "!!", "@@", "##", "%%", "^^", "&&", "**", ";;", "//", "||"} {
		if !strings.ContainsRune(arg, rune(p[1])) {
			return name + string(p[0]) + arg + string(p[1])
		}
	}
	return name + "(" + arg + ")"
}

// shellQuote single-quotes s for the POSIX shell fzf runs bind commands in.
func shellQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// selfPath is this binary's absolute path, falling back to the bare name (and
// so to PATH) only when the OS cannot say.
func selfPath() string {
	if p, err := os.Executable(); err == nil {
		return p
	}
	return "agent-queue"
}

// visibleColumns renders the 1-based positions --with-nth takes, derived from
// the layout constants rather than written out. --with-nth addresses columns by
// position, so a column inserted ahead of the hidden ones has to move it too;
// deriving the list is what keeps that from being a separate thing to remember.
func visibleColumns() string {
	parts := make([]string, 0, colSummary+2)
	for i := colIcon; i <= colSummary; i++ {
		parts = append(parts, strconv.Itoa(i+1))
	}
	parts = append(parts, strconv.Itoa(colAnnotation+1), strconv.Itoa(colRefs+1))
	return strings.Join(parts, ",")
}

// searchColumns renders the --nth fzf matches the query against: title,
// worktree, annotation and refs -- not the icon, the age or the summary, which
// is a status line that matched far more than it was ever searched for.
//
// With --with-nth, fzf 0.74 numbers --nth over the columns --with-nth leaves,
// not the original line, so these are positions in visibleColumns. Getting
// them wrong does not fail: another column is silently searched instead.
func searchColumns() string {
	vis := strings.Split(visibleColumns(), ",")
	var parts []string
	for _, col := range []int{colTitle, colWorktree, colAnnotation, colRefs} {
		parts = append(parts, strconv.Itoa(slices.Index(vis, strconv.Itoa(col+1))+1))
	}
	return strings.Join(parts, ",")
}

func runFzf(input string, args []string) (string, error) {
	cmd := exec.Command("fzf", args...)
	cmd.Stdin = strings.NewReader(input)
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		return "", err
	}
	return strings.TrimRight(string(out), "\n"), nil
}
