#!/usr/bin/env bash
# Functional tests for bin/agent-review (and bin/claude-review compat symlink).
# A tmux stub records its argv (one element per line, bracketed) so we can
# assert the launch command without a real tmux server.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# The wrapper derives the repo name (origin URL, else --show-toplevel) and the
# branch from cwd's git repo, so pin cwd to this checkout instead of wherever
# the test was launched from.
cd "$here/.." || exit 1
script="$here/../bin/claude-review"
agentscript="$here/../bin/agent-review"
fail=0

stubdir="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$stubdir"' EXIT
cat >"$stubdir/tmux" <<'STUB'
#!/usr/bin/env bash
: >"$TMUX_ARGS_FILE"
printf '[%s]\n' "$@" >>"$TMUX_ARGS_FILE"
STUB
chmod +x "$stubdir/tmux"

# Case 1: a numeric PR launches bash -c with positional args ($1=prompt, $2=logfile)
# piping `claude -p ...` into `tee -- "$2"`, and creates XDG_STATE_HOME/agent-review.
state="$stubdir/state"
out="$(TMUX_ARGS_FILE="$stubdir/args" TMUX="fake" XDG_STATE_HOME="$state" \
  PATH="$stubdir:$PATH" "$script" 42 2>&1)"; rc=$?
launchcmd="$(sed -n '/^\[-c\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args" | tail -n1)"
promptarg="$(sed -n 's/^\[\(.*\)\]$/\1/p' "$stubdir/args" | tail -n2 | head -n1)"
logarg="$(sed -n 's/^\[\(.*\)\]$/\1/p' "$stubdir/args" | tail -n1)"
if [ "$rc" -eq 0 ] \
  && grep -qxF '[new-window]' "$stubdir/args" \
  && grep -qxF '[review-pr42]' "$stubdir/args" \
  && grep -qxF '[bash]' "$stubdir/args" \
  && grep -qxF '[-c]' "$stubdir/args" \
  && [ "$launchcmd" = 'claude -p --permission-mode acceptEdits "$1" | tee -- "$2"' ] \
  && printf '%s' "$promptarg" | grep -qF '/pr-review-loop 42 ' \
  && printf '%s' "$promptarg" | grep -qF '/pr-automerge 42 ' \
  && [[ "$promptarg" != /* ]] \
  && printf '%s' "$logarg" | grep -qE '/agent-review/[^/]+/pr42_[^/]*_[0-9]{8}-[0-9]{6}\.log$' \
  && [ -d "$state/agent-review" ]; then
  echo "ok: numeric PR launches bash -c piping claude into tee via positional args, log dir created"
else
  echo "FAIL: case 1; rc=$rc out=$out cmd=$launchcmd prompt=$promptarg log=$logarg"; fail=1
fi

# Case 2: missing argument exits non-zero.
TMUX="fake" PATH="$stubdir:$PATH" "$script" >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: missing arg fails" || { echo "FAIL: missing arg should exit non-zero"; fail=1; }

# Case 3: non-numeric argument exits non-zero.
TMUX="fake" PATH="$stubdir:$PATH" "$script" abc >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: non-numeric arg fails" || { echo "FAIL: non-numeric should exit non-zero"; fail=1; }

# Case 4: run outside tmux ($TMUX unset) exits non-zero.
PATH="$stubdir:$PATH" env -u TMUX "$script" 42 >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: outside tmux fails" || { echo "FAIL: outside tmux should exit non-zero"; fail=1; }

# --- multi-agent (agent-review / --agent agy / opposite role / quote safety) --

# Case 5: explicit --agent agy isolates TMUX_PANE and AGENT_QUEUE_IGNORE=1.
out="$(TMUX_ARGS_FILE="$stubdir/args-agy" TMUX="fake" XDG_STATE_HOME="$state" \
  PATH="$stubdir:$PATH" "$agentscript" --agent agy 77 2>&1)"; rc=$?
launchcmd="$(sed -n '/^\[-c\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args-agy" | tail -n1)"
logarg="$(sed -n 's/^\[\(.*\)\]$/\1/p' "$stubdir/args-agy" | tail -n1)"
if [ "$rc" -eq 0 ] \
  && grep -qxF '[review-pr77]' "$stubdir/args-agy" \
  && [ "$launchcmd" = 'env -u TMUX_PANE AGENT_QUEUE_IGNORE=1 agy --mode accept-edits -p "$1" | tee -- "$2"' ] \
  && printf '%s' "$logarg" | grep -qE '/agent-review/[^/]+/pr77_'; then
  echo "ok: --agent agy launches isolated agy -p with accept-edits"
else
  echo "FAIL: case 5 agy; rc=$rc out=$out cmd=$launchcmd log=$logarg"; fail=1
fi

# Case 6: default AGENT_ROLE_REVIEW=opposite picks agy when called from claude.
out="$(TMUX_ARGS_FILE="$stubdir/args-opp-c" TMUX="fake" CLAUDE_CODE_SESSION_ID="11111111-2222-3333-4444-555555555555" \
  XDG_STATE_HOME="$state" PATH="$stubdir:$PATH" "$agentscript" 88 2>&1)"; rc=$?
launchcmd="$(sed -n '/^\[-c\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args-opp-c" | tail -n1)"
if [ "$rc" -eq 0 ] && printf '%s' "$launchcmd" | grep -qF 'AGENT_QUEUE_IGNORE=1 agy --mode accept-edits -p'; then
  echo "ok: opposite review from claude selects agy"
else
  echo "FAIL: case 6 opposite from claude; rc=$rc out=$out cmd=$launchcmd"; fail=1
fi

# Case 7: default AGENT_ROLE_REVIEW=opposite picks claude when called from agy.
out="$(TMUX_ARGS_FILE="$stubdir/args-opp-g" TMUX="fake" ANTIGRAVITY_CONVERSATION_ID="aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001" \
  XDG_STATE_HOME="$state" PATH="$stubdir:$PATH" "$agentscript" 89 2>&1)"; rc=$?
launchcmd="$(sed -n '/^\[-c\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args-opp-g" | tail -n1)"
if [ "$rc" -eq 0 ] && printf '%s' "$launchcmd" | grep -qF 'claude -p --permission-mode acceptEdits'; then
  echo "ok: opposite review from agy selects claude"
else
  echo "FAIL: case 7 opposite from agy; rc=$rc out=$out cmd=$launchcmd"; fail=1
fi

# Case 8: single quote in XDG_STATE_HOME stays isolated as positional $2 (no shell injection).
qstate="$stubdir/quote'dir"
out="$(TMUX_ARGS_FILE="$stubdir/args-quote" TMUX="fake" XDG_STATE_HOME="$qstate" \
  PATH="$stubdir:$PATH" "$agentscript" --agent agy 91 2>&1)"; rc=$?
launchcmd="$(sed -n '/^\[-c\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args-quote" | tail -n1)"
logarg="$(sed -n 's/^\[\(.*\)\]$/\1/p' "$stubdir/args-quote" | tail -n1)"
if [ "$rc" -eq 0 ] \
  && ! printf '%s' "$launchcmd" | grep -qF "quote'dir" \
  && printf '%s' "$logarg" | grep -qF "quote'dir/agent-review/"; then
  echo "ok: single quote in XDG_STATE_HOME rides safely in positional arg \$2"
else
  echo "FAIL: case 8 quote safety; rc=$rc cmd=$launchcmd log=$logarg"; fail=1
fi

# Case 9: invalid --agent fails.
TMUX="fake" PATH="$stubdir:$PATH" "$agentscript" --agent bogus 42 >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: invalid --agent fails" || { echo "FAIL: invalid --agent should exit non-zero"; fail=1; }

exit "$fail"
