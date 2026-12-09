// Package inbox implements `agent-queue send`, `inbox` and `wait`: a message
// one session leaves for another, read by the recipient on its own (inbox),
// or waited for by a live recipient as a background task that ends -- and so
// wakes the recipient -- when one arrives (wait). A recipient that is not
// waiting is reached by the watch pass instead (package inboxwatch).
//
// The session ids default, like annotate's, to $ANTIGRAVITY_CONVERSATION_ID
// and then $CLAUDE_CODE_SESSION_ID: the id the agent CLI puts in the
// environment of its tool calls.
package inbox

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"os/signal"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/notify"
)

// Session env vars checked in order when --session / --from is omitted
// (the same as annotate's).
const (
	agySessionEnv    = "ANTIGRAVITY_CONVERSATION_ID"
	claudeSessionEnv = "CLAUDE_CODE_SESSION_ID"
)

// Exit codes besides 0 (done) and 1 (failed).
const (
	ExitUsage       = 2
	ExitTimeout     = 124
	ExitInterrupted = 130
)

// SafetyPoll is the longest a wait goes without re-reading the DB, whatever
// the trigger directory says: a trigger missed (a sender whose Touch failed,
// a watch set on a directory since replaced) costs at most this much.
var SafetyPoll = 30 * time.Second

var usages = map[string]string{
	"send":  "usage: agent-queue send --to <session-id-or-prefix> [--from <id>] [--kind " + strings.Join(db.InboxKinds, "|") + "] [--report <path>] [--] <summary>...",
	"inbox": "usage: agent-queue inbox [--session <id>] [--mark-read] [--json]",
	"wait":  "usage: agent-queue wait [--session <id>] [--from <id-or-prefix>] [--timeout <duration>] [--mark-read] [--json]",
}

var errUsage = errors.New("bad usage")

// Env is what a command reads besides its arguments.
type Env struct {
	Getenv     func(string) string
	Now        func() time.Time
	NotifyDir  string
	NewWatcher func(dir string) (notify.Watcher, error)
	Out        io.Writer
	Err        io.Writer
}

// Run is the CLI entrypoint for cmd (send, inbox or wait). It exits 0 on
// success, 1 on a failure, 2 on a bad command line, 124 when wait timed out
// and 130 when wait was interrupted.
func Run(cmd string, args []string) {
	path := db.DefaultPath()
	conn, err := db.Open(path)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", cmd, err)
		os.Exit(1)
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	code := run(ctx, conn, cmd, args, Env{
		Getenv:     os.Getenv,
		Now:        time.Now,
		NotifyDir:  notify.Dir(path),
		NewWatcher: notify.NewWatcher,
		Out:        os.Stdout,
		Err:        os.Stderr,
	})
	stop()
	conn.Close()
	os.Exit(code)
}

// run is Run against an open database with its environment injected, and
// returns the exit code instead of exiting.
func run(ctx context.Context, conn *sql.DB, cmd string, args []string, env Env) int {
	var err error
	switch cmd {
	case "send":
		err = send(conn, args, env)
	case "inbox":
		err = list(conn, args, env)
	case "wait":
		err = wait(ctx, conn, args, env)
	default:
		fmt.Fprintf(env.Err, "unknown command %q\n", cmd)
		return ExitUsage
	}
	switch {
	case err == nil:
		return 0
	case errors.Is(err, errUsage):
		fmt.Fprintln(env.Err, usages[cmd])
		return ExitUsage
	case errors.Is(err, errTimeout):
		return ExitTimeout
	case errors.Is(err, errInterrupted):
		return ExitInterrupted
	default:
		fmt.Fprintf(env.Err, "%s: %v\n", cmd, err)
		return 1
	}
}

var (
	errTimeout     = errors.New("timed out")
	errInterrupted = errors.New("interrupted")
)

func envSession(getenv func(string) string) string {
	if s := getenv(agySessionEnv); s != "" {
		return s
	}
	return getenv(claudeSessionEnv)
}

// ownSession is the session a command acts for: --session resolved against
// the ledger, or the env id. An env id the ledger does not know is used as it
// is: it is a full id the agent CLI gave, usable although its ledger row is
// not there yet or was garbage-collected. A --session that does not resolve is
// an error.
func ownSession(conn *sql.DB, cmd, flagValue string, env Env) (string, error) {
	if flagValue != "" {
		return db.ResolveSessionID(conn, flagValue)
	}
	id := envSession(env.Getenv)
	if id == "" {
		fmt.Fprintf(env.Err, "%s: no --session and neither $%s nor $%s is set\n", cmd, agySessionEnv, claudeSessionEnv)
		return "", errUsage
	}
	if full, err := db.ResolveSessionID(conn, id); err == nil {
		return full, nil
	}
	return id, nil
}

func newFlags(cmd string, env Env) *flag.FlagSet {
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	fs.SetOutput(env.Err)
	return fs
}

func send(conn *sql.DB, args []string, env Env) error {
	fs := newFlags("send", env)
	to := fs.String("to", "", "recipient session id or 8+ char prefix (required)")
	from := fs.String("from", "", "sender session id (default $"+agySessionEnv+" or $"+claudeSessionEnv+")")
	kind := fs.String("kind", db.InboxReport, "one of "+strings.Join(db.InboxKinds, ", "))
	report := fs.String("report", "", "path of a report file the recipient should read")
	if err := fs.Parse(args); err != nil {
		return errUsage
	}
	summary := strings.TrimSpace(strings.Join(fs.Args(), " "))
	if *to == "" || summary == "" {
		return errUsage
	}
	if !db.ValidInboxKind(*kind) {
		fmt.Fprintf(env.Err, "send: --kind must be one of %s\n", strings.Join(db.InboxKinds, ", "))
		return errUsage
	}
	toID, err := db.ResolveSessionID(conn, *to)
	if err != nil {
		return err
	}
	// A done recipient would never read it: say so rather than store it.
	if err := db.RequireOpen(conn, "send", toID); err != nil {
		return err
	}
	fromID := *from
	if fromID == "" {
		fromID = envSession(env.Getenv)
	} else {
		fromID, err = explicitFrom(conn, fromID, env)
		if err != nil {
			return err
		}
	}
	reportPath := strings.TrimSpace(*report)
	if reportPath != "" {
		// The recipient runs in another cwd, so a path relative to this one
		// would name a different file (or none) there.
		if reportPath, err = filepath.Abs(reportPath); err != nil {
			return fmt.Errorf("--report: %w", err)
		}
	}
	id, err := db.SendInbox(conn, toID, fromID, *kind, summary, reportPath)
	if err != nil {
		return err
	}
	// The message is stored; a trigger that cannot be written only delays a
	// waiter until its safety poll, and the watch pass does not read it.
	if env.NotifyDir != "" {
		if err := notify.Touch(env.NotifyDir, toID); err != nil {
			fmt.Fprintf(env.Err, "send: stored, but could not wake a waiting recipient: %v\n", err)
		}
	}
	fmt.Fprintln(env.Out, id)
	return nil
}

// explicitFrom validates a --from given on the command line, which is stored
// and later shown to the recipient and matched as a prefix against delegates:
// at least 8 chars (as wait --from and ResolveSessionID require) and only the
// characters a session id has. A session the ledger knows is stored as its
// full id; one it does not know is kept as given; an ambiguous prefix or a DB
// error fails the send.
func explicitFrom(conn *sql.DB, from string, env Env) (string, error) {
	if len(from) < 8 || strings.Trim(from, idChars) != "" {
		fmt.Fprintln(env.Err, "send: --from needs at least 8 chars of a session id (letters, digits, - and _)")
		return "", errUsage
	}
	full, err := db.ResolveSessionID(conn, from)
	switch {
	case err == nil:
		return full, nil
	case db.IsNoSession(err):
		return from, nil
	}
	return "", err
}

// idChars are the characters a session id may have.
const idChars = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_"

func list(conn *sql.DB, args []string, env Env) error {
	fs := newFlags("inbox", env)
	session := fs.String("session", "", "session id or 8+ char prefix (default $"+agySessionEnv+" or $"+claudeSessionEnv+")")
	markRead := fs.Bool("mark-read", false, "mark the listed messages read")
	asJSON := fs.Bool("json", false, "print a JSON array")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 {
		return errUsage
	}
	id, err := ownSession(conn, "inbox", *session, env)
	if err != nil {
		return err
	}
	msgs, err := db.UnreadInbox(conn, id)
	if err != nil {
		return err
	}
	return emit(conn, msgs, *markRead, *asJSON, env)
}

func wait(ctx context.Context, conn *sql.DB, args []string, env Env) error {
	fs := newFlags("wait", env)
	session := fs.String("session", "", "session id or 8+ char prefix (default $"+agySessionEnv+" or $"+claudeSessionEnv+")")
	from := fs.String("from", "", "wait only for messages from this session id or 8+ char prefix")
	timeout := fs.Duration("timeout", 0, "give up after this long, exit 124 (0: wait forever)")
	markRead := fs.Bool("mark-read", false, "mark the printed messages read")
	asJSON := fs.Bool("json", false, "print a JSON array")
	if err := fs.Parse(args); err != nil || fs.NArg() > 0 || *timeout < 0 {
		return errUsage
	}
	if *from != "" && len(*from) < 8 {
		fmt.Fprintln(env.Err, "wait: --from needs at least 8 chars of the session id")
		return errUsage
	}
	id, err := ownSession(conn, "wait", *session, env)
	if err != nil {
		return err
	}

	// The watch is set before the first read, so a message stored between the
	// read and the wait still wakes it.
	w, werr := env.NewWatcher(env.NotifyDir)
	if werr != nil {
		fmt.Fprintf(env.Err, "wait: polling every %s: %v\n", notify.FallbackInterval, werr)
	}
	defer w.Close()

	var deadline time.Time
	if *timeout > 0 {
		deadline = env.Now().Add(*timeout)
	}
	for {
		msgs, err := db.UnreadInbox(conn, id)
		if err != nil {
			return err
		}
		if *from != "" {
			msgs = fromSender(msgs, *from)
		}
		if len(msgs) > 0 {
			return emit(conn, msgs, *markRead, *asJSON, env)
		}
		if ctx.Err() != nil {
			return errInterrupted
		}
		d := SafetyPoll
		if !deadline.IsZero() {
			left := deadline.Sub(env.Now())
			if left <= 0 {
				return errTimeout
			}
			d = min(d, left)
		}
		if err := w.Wait(ctx, d); err != nil {
			return err
		}
		if ctx.Err() != nil {
			return errInterrupted
		}
	}
}

// fromSender keeps the messages whose sender is from, or whose recorded
// sender is a prefix of from (a sender may have recorded only its short id).
// A recorded sender counts as a prefix only at 8 chars or more: a shorter one
// would match any session.
func fromSender(msgs []db.InboxMessage, from string) []db.InboxMessage {
	out := msgs[:0:0]
	for _, m := range msgs {
		f := m.FromSessionID
		if f == "" {
			continue
		}
		if strings.HasPrefix(f, from) || (len(f) >= 8 && strings.HasPrefix(from, f)) {
			out = append(out, m)
		}
	}
	return out
}

// jsonMessage is a message as --json prints it.
type jsonMessage struct {
	ID            int64   `json:"id"`
	ToSessionID   string  `json:"to_session_id"`
	FromSessionID *string `json:"from_session_id"`
	Kind          string  `json:"kind"`
	Summary       string  `json:"summary"`
	ReportPath    *string `json:"report_path"`
	CreatedAt     int64   `json:"created_at"`
}

func nullable(s string) *string {
	if s == "" {
		return nil
	}
	return &s
}

// errWriter keeps the first error of the writes through it.
type errWriter struct {
	w   io.Writer
	err error
}

func (e *errWriter) Write(p []byte) (int, error) {
	n, err := e.w.Write(p)
	if err != nil && e.err == nil {
		e.err = err
	}
	return n, err
}

// emit prints msgs, then marks exactly those read when asked: a message that
// arrived after they were read stays unread. Messages whose output could not
// be written are not marked: the recipient has not seen them.
func emit(conn *sql.DB, msgs []db.InboxMessage, markRead, asJSON bool, env Env) error {
	out := &errWriter{w: env.Out}
	if asJSON {
		list := make([]jsonMessage, 0, len(msgs))
		for _, m := range msgs {
			list = append(list, jsonMessage{m.ID, m.ToSessionID, nullable(m.FromSessionID), m.Kind, m.Summary, nullable(m.ReportPath), m.CreatedAt})
		}
		b, err := json.Marshal(list)
		if err != nil {
			return err
		}
		fmt.Fprintln(out, string(b))
	} else {
		for _, m := range msgs {
			from := m.FromSessionID
			if from == "" {
				from = "-"
			}
			fmt.Fprintf(out, "#%d %s from %s at %s\n", m.ID, m.Kind, from, time.Unix(m.CreatedAt, 0).Format("2006-01-02 15:04:05"))
			fmt.Fprintf(out, "  %s\n", m.Summary)
			if m.ReportPath != "" {
				fmt.Fprintf(out, "  report: %s\n", m.ReportPath)
			}
		}
	}
	if out.err != nil {
		return fmt.Errorf("write messages: %w", out.err)
	}
	if !markRead || len(msgs) == 0 {
		return nil
	}
	ids := make([]int64, 0, len(msgs))
	for _, m := range msgs {
		ids = append(ids, m.ID)
	}
	return db.MarkInboxRead(conn, ids, env.Now().Unix())
}
