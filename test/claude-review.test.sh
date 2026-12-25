#!/usr/bin/env bash
# Functional tests for bin/agent-review (and bin/claude-review compat symlink).
# A tmux stub records its argv (one element per line, bracketed) and outer env
# so we can assert the launch command and env stripping without a real tmux server.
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
[ -z "${TMUX_ENV_FILE:-}" ] || env | sort >"$TMUX_ENV_FILE"
STUB
chmod +x "$stubdir/tmux"

cat >"$stubdir/mise" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
chmod +x "$stubdir/mise"

# unknown_skills <prompt> -- print the /<name> skill calls in the prompt that
# have no dot/claude/skills/<name>/SKILL.md, so a deleted or renamed skill that
# the prompt still calls is caught. Paths such as origin/<base> or /tmp/<name> do
# not count: the slash must not follow an ASCII letter, digit, _, >, ., /, : or -,
# and the name must not be followed by more of a path or name.
unknown_skills() {
  local n
  for n in $(printf '%s' "$1" | grep -oP '(?<![\w>./:-])/\K[a-z][a-z0-9-]*(?![a-zA-Z0-9_/:.-])' | sort -u); do
    [ -f "$here/../dot/claude/skills/$n/SKILL.md" ] || printf '%s\n' "$n"
  done
}
if [ "$(unknown_skills '1) origin/main を見て /no-such-skill 42 と /local-review-loop --pr 42 を実行する（/no-such-a）/no-such-b、/no-such-cへ <base>/foo /tmp/foo 最後に /no-such-d')" \
  = $'no-such-a\nno-such-b\nno-such-c\nno-such-d\nno-such-skill' ]; then
  echo "ok: unknown_skills reports a skill that does not exist and nothing else"
else echo "FAIL: unknown_skills control"; fail=1; fi

# Case 1: a numeric PR launches bash -c with pipefail + 2>&1 | tee, strips
# caller markers & MISE_ENV inside the pane, wraps with mise exec -C, and
# creates XDG_STATE_HOME/agent-review.
state="$stubdir/state"
out="$(TMUX_ARGS_FILE="$stubdir/args" TMUX_ENV_FILE="$stubdir/outer.env" \
  TMUX="fake" XDG_STATE_HOME="$state" MISE_ENV="gh" \
  CLAUDE_CODE_SESSION_ID="" ANTIGRAVITY_CONVERSATION_ID="" \
  PATH="$stubdir:$PATH" "$script" 42 2>&1)"; rc=$?
launchcmd="$(sed -n '/^\[-c\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args" | tail -n1)"
case1_launchcmd="$launchcmd"
logarg="$(sed -n '/^\[bash\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args" | tail -n1)"
promptarg="$(sed -n 's/^\[\(.*\)\]$/\1/p' "$stubdir/args" | tail -n1)"
if [ "$rc" -eq 0 ] \
  && grep -qxF '[new-window]' "$stubdir/args" \
  && grep -qxF '[review-pr42]' "$stubdir/args" \
  && grep -qxF '[bash]' "$stubdir/args" \
  && grep -qxF '[-c]' "$stubdir/args" \
  && [ "$launchcmd" = 'set -o pipefail; log="$1"; shift; rc=0; "$@" 2>&1 | tee -- "$log" || rc=$?; if [ "$rc" -ne 0 ]; then printf "[agent-review] exited with status %s\n" "$rc" >>"$log" 2>/dev/null || true; fi; exit "$rc"' ] \
  && grep -qxF '[env]' "$stubdir/args" \
  && grep -qxF '[MISE_ENV]' "$stubdir/args" \
  && grep -qxF '[TMUX_PANE]' "$stubdir/args" \
  && grep -qxF '[AGENT_QUEUE_IGNORE=1]' "$stubdir/args" \
  && grep -qxF '[ANTIGRAVITY_CONVERSATION_ID]' "$stubdir/args" \
  && grep -qxF '[CLAUDE_CODE_SESSION_ID]' "$stubdir/args" \
  && grep -qxF '[mise]' "$stubdir/args" \
  && grep -qxF '[exec]' "$stubdir/args" \
  && grep -qxF '[claude]' "$stubdir/args" \
  && grep -qxF '[--permission-mode]' "$stubdir/args" \
  && grep -qxF '[acceptEdits]' "$stubdir/args" \
  && printf '%s' "$promptarg" | grep -qF 'review-specialist --base origin/<base>' \
  && ! printf '%s' "$promptarg" | grep -qF -- '--since' \
  && printf '%s' "$promptarg" | grep -qF 'type-design-analyzer の severity_label は優先度（1 が最上位）で書かせる' \
  && printf '%s' "$promptarg" | grep -qF '/local-review-loop --base origin/<base> --pr 42' \
  && printf '%s' "$promptarg" | grep -qF 'review-pr-state pushed 42' \
  && printf '%s' "$promptarg" | grep -qF '/pr-bot-review 42' \
  && printf '%s' "$promptarg" | grep -qF '/pr-automerge 42' \
  && [ -z "$(unknown_skills "$promptarg")" ] \
  && [[ "$promptarg" != /* ]] \
  && printf '%s' "$logarg" | grep -qE '/agent-review/[^/]+/pr42_[^/]*_[0-9]{8}-[0-9]{6}\.log$' \
  && [ -d "$state/agent-review" ]; then
  echo "ok: numeric PR launches bash -c with pipefail, 2>&1|tee, inner env strip, MISE_ENV strip, mise exec -C"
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

# Case 5: explicit --agent agy isolates TMUX_PANE, MISE_ENV, caller markers and AGENT_QUEUE_IGNORE=1.
out="$(TMUX_ARGS_FILE="$stubdir/args-agy" TMUX="fake" XDG_STATE_HOME="$state" \
  PATH="$stubdir:$PATH" "$agentscript" --agent agy 77 2>&1)"; rc=$?
logarg="$(sed -n '/^\[bash\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args-agy" | tail -n1)"
if [ "$rc" -eq 0 ] \
  && grep -qxF '[review-pr77]' "$stubdir/args-agy" \
  && grep -qxF '[AGENT_QUEUE_IGNORE=1]' "$stubdir/args-agy" \
  && grep -qxF '[agy]' "$stubdir/args-agy" \
  && grep -qxF '[--mode]' "$stubdir/args-agy" \
  && grep -qxF '[accept-edits]' "$stubdir/args-agy" \
  && grep -qxF '[-p]' "$stubdir/args-agy" \
  && printf '%s' "$logarg" | grep -qE '/agent-review/[^/]+/pr77_'; then
  echo "ok: --agent agy launches isolated agy -p with accept-edits"
else
  echo "FAIL: case 5 agy; rc=$rc out=$out log=$logarg"; fail=1
fi

# Case 6: default AGENT_ROLE_REVIEW=opposite picks agy when called from claude,
# and strips caller CLAUDE_CODE_SESSION_ID on both outer tmux and inner pane cmd.
out="$(TMUX_ARGS_FILE="$stubdir/args-opp-c" TMUX_ENV_FILE="$stubdir/outer-c.env" \
  TMUX="fake" CLAUDE_CODE_SESSION_ID="11111111-2222-3333-4444-555555555555" \
  XDG_STATE_HOME="$state" PATH="$stubdir:$PATH" "$agentscript" 88 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
  && grep -qxF '[agy]' "$stubdir/args-opp-c" \
  && ! grep -q '^CLAUDE_CODE_SESSION_ID=' "$stubdir/outer-c.env" \
  && grep -qxF '[CLAUDE_CODE_SESSION_ID]' "$stubdir/args-opp-c"; then
  echo "ok: opposite review from claude selects agy and strips CLAUDE_CODE_SESSION_ID"
else
  echo "FAIL: case 6 opposite from claude; rc=$rc out=$out"; fail=1
fi

# Case 7: default AGENT_ROLE_REVIEW=opposite picks claude when called from agy,
# and strips caller ANTIGRAVITY_CONVERSATION_ID so claude does not misidentify as agy.
out="$(TMUX_ARGS_FILE="$stubdir/args-opp-g" TMUX_ENV_FILE="$stubdir/outer-g.env" \
  TMUX="fake" ANTIGRAVITY_CONVERSATION_ID="aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001" \
  XDG_STATE_HOME="$state" PATH="$stubdir:$PATH" "$agentscript" 89 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
  && grep -qxF '[claude]' "$stubdir/args-opp-g" \
  && ! grep -q '^ANTIGRAVITY_CONVERSATION_ID=' "$stubdir/outer-g.env" \
  && grep -qxF '[ANTIGRAVITY_CONVERSATION_ID]' "$stubdir/args-opp-g"; then
  echo "ok: opposite review from agy selects claude and strips ANTIGRAVITY_CONVERSATION_ID"
else
  echo "FAIL: case 7 opposite from agy; rc=$rc out=$out"; fail=1
fi

# Case 8: single quote in XDG_STATE_HOME stays isolated as positional $1 (no shell injection).
qstate="$stubdir/quote'dir"
out="$(TMUX_ARGS_FILE="$stubdir/args-quote" TMUX="fake" XDG_STATE_HOME="$qstate" \
  PATH="$stubdir:$PATH" "$agentscript" --agent agy 91 2>&1)"; rc=$?
launchcmd="$(sed -n '/^\[-c\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args-quote" | tail -n1)"
logarg="$(sed -n '/^\[bash\]$/{n;s/^\[\(.*\)\]$/\1/p;}' "$stubdir/args-quote" | tail -n1)"
if [ "$rc" -eq 0 ] \
  && ! printf '%s' "$launchcmd" | grep -qF "quote'dir" \
  && printf '%s' "$logarg" | grep -qF "quote'dir/agent-review/"; then
  echo "ok: single quote in XDG_STATE_HOME rides safely in positional arg \$1"
else
  echo "FAIL: case 8 quote safety; rc=$rc cmd=$launchcmd log=$logarg"; fail=1
fi

# Case 9: invalid --agent fails.
TMUX="fake" PATH="$stubdir:$PATH" "$agentscript" --agent bogus 42 >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: invalid --agent fails" || { echo "FAIL: invalid --agent should exit non-zero"; fail=1; }

# Case 10: actual inner bash -c captured from Case 1 propagates non-zero exit
# code via pipefail, tees stderr to log, and appends the exit status line.
test_log="$stubdir/pipefail.log"
if [ -n "$case1_launchcmd" ]; then
  bash -c "$case1_launchcmd" \
    bash "$test_log" bash -c 'echo "boom stderr" >&2; exit 7' >/dev/null; pf_rc=$?
else
  pf_rc=0
fi
if [ "$pf_rc" -eq 7 ] && grep -qF 'boom stderr' "$test_log" && grep -qF '[agent-review] exited with status 7' "$test_log"; then
  echo "ok: inner bash -c preserves non-zero exit status, captures stderr, and logs exit status"
else
  echo "FAIL: case 10 pipefail; rc=$pf_rc log=$(cat "$test_log" 2>/dev/null)"; fail=1
fi

# Case 11: --since passes the commit to review-specialist in the prompt; invalid --since fails.
since_sha="0123456789abcdef0123456789abcdef01234567"
out="$(TMUX_ARGS_FILE="$stubdir/args-since" TMUX="fake" XDG_STATE_HOME="$state" \
  PATH="$stubdir:$PATH" "$agentscript" --since "$since_sha" 42 2>&1)"; rc=$?
prompt_since="$(sed -n 's/^\[\(.*\)\]$/\1/p' "$stubdir/args-since" | tail -n1)"
if [ "$rc" -eq 0 ] \
  && printf '%s' "$prompt_since" | grep -qF "review-specialist --base origin/<base> --since ${since_sha}"; then
  echo "ok: --since passes commit id to review-specialist in prompt"
else
  echo "FAIL: case 11 --since; rc=$rc out=$out prompt=$prompt_since"; fail=1
fi

TMUX="fake" PATH="$stubdir:$PATH" "$agentscript" --since not-a-sha 42 >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: invalid --since fails" || { echo "FAIL: invalid --since should exit non-zero"; fail=1; }
TMUX="fake" PATH="$stubdir:$PATH" "$agentscript" --since >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: missing --since value fails" || { echo "FAIL: missing --since value should exit non-zero"; fail=1; }

exit "$fail"
