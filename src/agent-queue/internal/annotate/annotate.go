// Package annotate implements `claude-queue memo`, `pin`, `unpin`, `follow` and
// `unfollow`, which write a session's free-text memo, its pin (waiting on
// something outside it, with an optional note) and the PRs it watches (woken on
// their new reviews and comments and on a merge or close, while the session
// goes on working). The picker binds some of them to keys; an agent calls them
// on its own session, which is why the session id defaults to
// CLAUDE_CODE_SESSION_ID -- the id Claude Code puts in the environment of every
// hook and Bash tool call.
package annotate

import (
	"database/sql"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
)

// Session env vars checked in order when --session is omitted.
// Matches bin/lib/agent-role.sh: ANTIGRAVITY_CONVERSATION_ID first, then
// CLAUDE_CODE_SESSION_ID.
const (
	agySessionEnv    = "ANTIGRAVITY_CONVERSATION_ID"
	claudeSessionEnv = "CLAUDE_CODE_SESSION_ID"
	// sessionEnv kept for test compatibility.
	sessionEnv = claudeSessionEnv
)

var usages = map[string]string{
	"memo":     "usage: agent-queue memo [--session <id>] [--] [<text>]",
	"pin":      "usage: agent-queue pin [--session <id>] [--note <text>]",
	"unpin":    "usage: agent-queue unpin [--session <id>]",
	"follow":   "usage: agent-queue follow [--session <id>] [--note <text>] --pr <owner/repo#N | PR URL>",
	"unfollow": "usage: agent-queue unfollow [--session <id>] [--pr <owner/repo#N | PR URL>]",
}

// errUsage is a malformed command line; Run prints the usage for it.
var errUsage = errors.New("bad usage")

// Run is the CLI entrypoint for cmd (memo, pin, unpin, follow or unfollow). It
// exits 1 on a bad command line, no session id, an id that does not resolve to
// exactly one session, a done session or a failed write, with the reason on
// stderr.
func Run(cmd string, args []string) {
	conn, err := db.Open(db.DefaultPath())
	if err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", cmd, err)
		os.Exit(1)
	}
	err = run(conn, cmd, args, os.Getenv, time.Now, os.Stdout, os.Stderr)
	conn.Close()
	if errors.Is(err, errUsage) {
		fmt.Fprintln(os.Stderr, usages[cmd])
		os.Exit(1)
	}
	if err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", cmd, err)
		os.Exit(1)
	}
}

// run is Run against an open database, with the environment and the output
// injected so it can be driven from a test without an os.Exit.
func run(conn *sql.DB, cmd string, args []string, getenv func(string) string, now func() time.Time, out, errOut io.Writer) error {
	if _, ok := usages[cmd]; !ok {
		return fmt.Errorf("unknown command %q", cmd)
	}
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	fs.SetOutput(errOut)
	session := fs.String("session", "", "session id or 8+ char prefix (default $"+agySessionEnv+" or $"+claudeSessionEnv+")")
	var note *string
	var pr string
	if cmd == "pin" || cmd == "follow" {
		fs.Func("note", "what the session is waiting on (pin) or for (follow)", func(v string) error { note = &v; return nil })
	}
	if cmd == "follow" || cmd == "unfollow" {
		fs.Func("pr", "the PR: follow wakes the session on its new reviews and comments, and when it is merged or closed", func(v string) error {
			ref, err := db.ParsePRRef(v)
			pr = ref
			return err
		})
	}
	if err := fs.Parse(args); err != nil {
		return errUsage
	}
	rest := fs.Args()
	if (cmd == "memo" && len(rest) > 1) || (cmd != "memo" && len(rest) > 0) {
		return errUsage
	}
	if cmd == "follow" && pr == "" {
		fmt.Fprintf(errOut, "%s: --pr is required\n", cmd)
		return errUsage
	}

	prefix := *session
	if prefix == "" {
		prefix = getenv(agySessionEnv)
	}
	if prefix == "" {
		prefix = getenv(claudeSessionEnv)
	}
	if prefix == "" {
		fmt.Fprintf(errOut, "%s: no --session and neither $%s nor $%s is set\n", cmd, agySessionEnv, claudeSessionEnv)
		return errUsage
	}
	id, err := db.ResolveSessionID(conn, prefix)
	if err != nil {
		return err
	}

	switch cmd {
	case "memo":
		if len(rest) == 0 {
			m, err := db.Memo(conn, id)
			if err != nil {
				return err
			}
			if m != "" {
				fmt.Fprintln(out, m)
			}
			return nil
		}
		return db.SetMemo(conn, id, rest[0])
	case "pin":
		return db.SetPin(conn, id, note)
	case "follow":
		return db.SetPRWatch(conn, id, pr, note, now())
	case "unfollow":
		return unfollow(conn, id, pr, errOut)
	default:
		return db.ClearPin(conn, id)
	}
}

// unfollow removes the watch on pr, or every watch of the session when pr is
// empty. Finding nothing to remove is not a failure -- the end state is the one
// asked for -- but it is said, because a mistyped PR looks the same.
func unfollow(conn *sql.DB, id, pr string, errOut io.Writer) error {
	// A done session keeps its watches: Reopen brings the work back, and the
	// watches with it.
	if err := db.RequireOpen(conn, "unfollow", id); err != nil {
		return err
	}
	var n int64
	var err error
	if pr == "" {
		n, err = db.ClearPRWatches(conn, id)
	} else {
		n, err = db.ClearPRWatch(conn, id, pr)
	}
	if err != nil {
		return err
	}
	if n == 0 {
		fmt.Fprintln(errOut, "unfollow: nothing to remove")
	}
	return nil
}
