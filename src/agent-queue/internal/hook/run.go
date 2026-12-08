package hook

import (
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/multiplexer"
	"github.com/knagiri/dotrc/src/agent-queue/internal/provider"
)

// Run is the legacy entrypoint for `agent-queue hook <event>` (defaults to
// --agent claude). Prefer RunArgs.
func Run(event string) {
	RunArgs([]string{event})
}

// RunArgs is the CLI entrypoint for `agent-queue hook [--agent claude|agy] <event>`.
// It NEVER returns a non-zero exit — callers should os.Exit(0) after.
// Errors go to the debug log when AGENT_QUEUE_DEBUG=1 (or CLAUDE_QUEUE_DEBUG=1).
func RunArgs(args []string) {
	runArgs(args, os.Stdin, os.Stdout, provider.DefaultRegistry(), os.Getenv, db.DefaultPath, multiplexer.Detect)
}

func runArgs(
	args []string,
	stdin io.Reader,
	stdout io.Writer,
	reg *provider.Registry,
	getenv func(string) string,
	dbPath func() string,
	detectMux func() multiplexer.Multiplexer,
) {
	agentName, event, ok := parseHookArgs(args)
	if !ok {
		return
	}
	prov, err := reg.Lookup(agentName)
	if err != nil {
		logDebug("hook: %v", err)
		return
	}
	// Always emit the provider's stdout contract (e.g. "{}" for agy) even on
	// ignored / errored paths so a hook never causes the host CLI to complain.
	defer prov.EmitHookOutput(stdout)

	if getenv("AGENT_QUEUE_IGNORE") == "1" {
		return
	}

	hin, ignore, err := prov.ParseHook(event, stdin)
	if err != nil {
		logDebug("read input (%s): %v", prov.Name(), err)
		return
	}
	if ignore || hin == nil {
		return
	}
	in := fromProviderInput(hin)

	// Cross-check argv vs stdin; argv wins.
	if in.HookEventName != "" && in.HookEventName != event {
		logDebug("event mismatch: argv=%s stdin=%s (argv wins)", event, in.HookEventName)
	}

	path := dbPath()
	conn, err := db.Open(path)
	if err != nil {
		logDebug("db.Open(%s): %v", path, err)
		return
	}
	defer conn.Close()

	mux := detectMux()
	pane := mux.PaneID()
	d := &Deps{
		DB:    conn,
		Pane:  pane,
		Kind:  prov.KindFromEnv(getenv),
		Agent: prov.Name(),
	}
	if err := Dispatch(d, event, in); err != nil {
		logDebug("dispatch %s: %v", event, err)
		// Falls through rather than returning: applyWindowName touches only
		// the terminal, never d.DB, so a Dispatch failure (SQLITE_BUSY is a
		// real one) has nothing to do with whether the window can still be
		// renamed.
	}
	// Auto-link delegated child sessions (e.g. `agent-worktree --agent agy`
	// passing AGENT_DELEGATOR_SESSION_ID into the child environment). Guard
	// against self-linking when a parent's env is inherited.
	if event == "SessionStart" && len(in.SessionID) >= 8 {
		childShort := in.SessionID[:8]
		if parent := getenv("AGENT_DELEGATOR_SESSION_ID"); parent != "" && parent != in.SessionID && parent != childShort {
			if err := db.LinkSessionIfMissing(conn, childShort, parent, getenv("AGENT_DELEGATE_REPO"), getenv("AGENT_DELEGATE_BRANCH")); err != nil {
				logDebug("auto-link %s -> %s: %v", childShort, parent, err)
			}
		}
	}
	// Deliberately outside Dispatch: the ledger transition is this hook's job,
	// the window name is a side effect on the terminal, and a failure of one
	// must not cost the other. It also runs after the commit so a slow tmux
	// never holds the write transaction open.
	applyWindowNameFor(mux, prov, event, pane, in.TranscriptPath, in.SessionID)
	mux.RefreshStatus()
}

// parseHookArgs extracts optional --agent and the required event name.
// Supports both `hook --agent agy Stop` and `hook Stop` (legacy form).
// Trailing arguments (such as misplaced `hook Stop --agent agy`) are rejected
// rather than silently dropping the flag.
func parseHookArgs(args []string) (agentName, event string, ok bool) {
	fs := flag.NewFlagSet("hook", flag.ContinueOnError)
	fs.SetOutput(io.Discard)
	agent := fs.String("agent", provider.Claude, "agent provider")
	if err := fs.Parse(args); err != nil {
		logDebug("parse hook flags: %v", err)
		return "", "", false
	}
	if fs.NArg() != 1 || fs.Arg(0) == "" {
		logDebug("parse hook args: want 1 event arg, got %v", fs.Args())
		return "", "", false
	}
	return *agent, fs.Arg(0), true
}

func fromProviderInput(hin *provider.HookInput) *Input {
	return &Input{
		SessionID:            hin.SessionID,
		TranscriptPath:       hin.TranscriptPath,
		Cwd:                  hin.Cwd,
		HookEventName:        hin.HookEventName,
		PermissionMode:       hin.PermissionMode,
		ToolName:             hin.ToolName,
		ToolInput:            hin.ToolInput,
		Source:               hin.Source,
		LastAssistantMessage: hin.LastAssistantMessage,
		Reason:               hin.Reason,
		Error:                hin.Error,
	}
}

func logDebug(format string, args ...interface{}) {
	if !db.DebugEnabled() {
		return
	}
	path := db.DebugLogPath()
	_ = os.MkdirAll(filepath.Dir(path), 0o700)
	f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0600)
	if err != nil {
		return
	}
	defer f.Close()
	fmt.Fprintf(f, format+"\n", args...)
}
