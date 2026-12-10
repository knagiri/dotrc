package main

import (
	"fmt"
	"os"

	"github.com/knagiri/dotrc/src/agent-queue/internal/annotate"
	"github.com/knagiri/dotrc/src/agent-queue/internal/daemonrunning"
	"github.com/knagiri/dotrc/src/agent-queue/internal/done"
	"github.com/knagiri/dotrc/src/agent-queue/internal/hook"
	"github.com/knagiri/dotrc/src/agent-queue/internal/inbox"
	"github.com/knagiri/dotrc/src/agent-queue/internal/link"
	"github.com/knagiri/dotrc/src/agent-queue/internal/mark"
	"github.com/knagiri/dotrc/src/agent-queue/internal/picker"
	"github.com/knagiri/dotrc/src/agent-queue/internal/reconcile"
	"github.com/knagiri/dotrc/src/agent-queue/internal/reopen"
	"github.com/knagiri/dotrc/src/agent-queue/internal/reset"
	"github.com/knagiri/dotrc/src/agent-queue/internal/status"
	"github.com/knagiri/dotrc/src/agent-queue/internal/watch"
)

// version is set via -ldflags "-X main.version=..." at build time.
var version = "dev"

func usage() {
	fmt.Fprintln(os.Stderr, "usage: agent-queue {hook [--agent claude|agy] <event>|status|picker|reconcile|watch|reset} [flags]")
	fmt.Fprintln(os.Stderr, "       agent-queue link --parent <session-id> --child <short-id> [--repo <owner/repo>] [--branch <name>]")
	fmt.Fprintln(os.Stderr, "       agent-queue daemon-running  (exit 0 running, 1 not, 2 cannot tell)")
	fmt.Fprintln(os.Stderr, "       agent-queue mark <session-id>")
	fmt.Fprintln(os.Stderr, "       agent-queue done <session-id-or-prefix>")
	fmt.Fprintln(os.Stderr, "       agent-queue reopen <session-id-or-prefix>")
	fmt.Fprintln(os.Stderr, "       agent-queue memo [--session <id>] [--] [<text>]")
	fmt.Fprintln(os.Stderr, "       agent-queue pin [--session <id>] [--note <text>]")
	fmt.Fprintln(os.Stderr, "       agent-queue unpin [--session <id>]")
	fmt.Fprintln(os.Stderr, "       agent-queue follow [--session <id>] [--note <text>] --pr <owner/repo#N | PR URL>")
	fmt.Fprintln(os.Stderr, "       agent-queue unfollow [--session <id>] [--pr <owner/repo#N | PR URL>]")
	fmt.Fprintln(os.Stderr, "       agent-queue nav {back|forward} [--client <name>] [--pane <id>]")
	fmt.Fprintln(os.Stderr, "       agent-queue send --to <session-id-or-prefix> [--from <id>] [--kind report|question|blocked|note] [--report <path>] [--] <summary>")
	fmt.Fprintln(os.Stderr, "       agent-queue inbox [--session <id>] [--mark-read] [--json]")
	fmt.Fprintln(os.Stderr, "       agent-queue wait [--session <id>] [--from <id-or-prefix>] [--timeout <duration>] [--mark-read] [--json]  (exit 124 on timeout)")
	fmt.Fprintln(os.Stderr, "       agent-queue --version")
}

func main() {
	if len(os.Args) < 2 {
		usage()
		os.Exit(2)
	}

	switch os.Args[1] {
	case "--version", "-v":
		fmt.Println(version)
	case "hook":
		// Hooks must NEVER block the host agent CLI: always exit 0.
		if len(os.Args) < 3 {
			os.Exit(0)
		}
		hook.RunArgs(os.Args[2:])
		os.Exit(0)
	case "status":
		status.Run()
	case "picker":
		picker.Run(os.Args[2:])
	case "reconcile":
		reconcile.Run(os.Args[2:])
	case "watch":
		watch.Run(os.Args[2:])
	case "daemon-running":
		os.Exit(daemonrunning.Run(os.Args[2:]))
	case "reset":
		reset.Run(os.Args[2:])
	case "link":
		link.Run(os.Args[2:])
	case "mark":
		mark.Run(os.Args[2:])
	case "done":
		done.Run(os.Args[2:])
	case "reopen":
		reopen.Run(os.Args[2:])
	case "nav":
		picker.RunNav(os.Args[2:])
	case "memo", "pin", "unpin", "follow", "unfollow":
		annotate.Run(os.Args[1], os.Args[2:])
	case "send", "inbox", "wait":
		inbox.Run(os.Args[1], os.Args[2:])
	default:
		fmt.Fprintf(os.Stderr, "unknown subcommand: %s\n", os.Args[1])
		usage()
		os.Exit(2)
	}
}
