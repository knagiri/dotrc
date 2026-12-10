#!/usr/bin/env bash
# Functional tests for claude-spinoff. tmux, claude, mise and claude-queue are
# stubbed on PATH and never forward to the real commands, except for the
# real-server cases near the end, which run the real tmux on a private socket
# (-S) via a wrapper and never touch the default server. The tmux stub records
# its argv and then RUNS the pane command it was handed (in the -c dir), which
# reaches only the mise and claude stubs -- so the cases assert what the spun-off
# claude actually got (cwd, argv, env), not just how the tmux line was spelled.
# No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src="$here/../bin/claude-spinoff"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; [ -z "${sock:-}" ] || "$real_tmux" -S "$sock" kill-server 2>/dev/null; rm -rf "$tmp"' EXIT

commit() { git -C "$1" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init; }

# "script repo" holds a copy of claude-spinoff (stands in for dotrc, for --global).
scriptrepo="$tmp/scriptrepo"
mkdir -p "$scriptrepo/bin"
cp "$src" "$scriptrepo/bin/claude-spinoff"
cp -R "$here/../bin/lib" "$scriptrepo/bin/"
chmod +x "$scriptrepo/bin/claude-spinoff"
git -C "$scriptrepo" init -q && commit "$scriptrepo"
so="$scriptrepo/bin/claude-spinoff"

# The repo the caller works in, plus a linked worktree of it.
cwdrepo="$tmp/cwdrepo"
mkdir -p "$cwdrepo"
git -C "$cwdrepo" init -q && commit "$cwdrepo"
git -C "$cwdrepo" worktree add -q -b wt "$cwdrepo/.worktrees/wt" 2>/dev/null

dotrepo="$tmp/my.repo"
mkdir -p "$dotrepo"
git -C "$dotrepo" init -q && commit "$dotrepo"

stubbin="$tmp/stubbin"
mkdir -p "$stubbin"
# tmux: has-session answers from $TMUX_STUB_HAS (1 = session exists);
# new-session/new-window log argv (one element per line) to $TMUX_STUB_LOG, fail
# when $TMUX_STUB_FAIL=1, else print $TMUX_STUB_PRINT if -P was given and run the
# trailing command in the -c dir.
cat >"$stubbin/tmux" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  has-session) [ "${TMUX_STUB_HAS:-0}" = 1 ]; exit ;;
  new-session|new-window)
    printf '%s\n' "$@" >"$TMUX_STUB_LOG"
    env >"$TMUX_STUB_ENV"
    [ "${TMUX_STUB_FAIL:-0}" = 1 ] && exit 1
    shift; dir=.; print=0
    while [ $# -gt 0 ]; do
      case "$1" in -d) shift ;; -P) print=1; shift ;; -s|-t|-F) shift 2 ;; -c) dir="$2"; shift 2 ;; *) break ;; esac
    done
    [ "$print" = 0 ] || printf '%b\n' "${TMUX_STUB_PRINT-cwdrepo:3\t@7\t%9}"
    cd "$dir" && exec "$@" ;;
  *) exit 0 ;;
esac
EOF
# claude: `agents` lists the test shell as a named session (so a delegator
# lookup, if the script did one, WOULD find a parent); a launch records argv,
# cwd and the env it was given.
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = agents ]; then
  printf '[{"pid":%s,"name":"parent-session","sessionId":"parent-sid-0000","kind":"interactive"}]\n' "$CLAUDE_STUB_PARENT_PID"
  exit 0
fi
{ printf '%s\n' "$@"; } >"$CLAUDE_STUB_ARGV"
pwd -P >"$CLAUDE_STUB_CWD"
env >"$CLAUDE_STUB_ENV"
EOF
cat >"$stubbin/mise" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MISE_STUB_LOG"
[ "${1:-}" = exec ] || exit 0
shift; dir=.
while [ $# -gt 0 ]; do case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac; done
cd "$dir" && exec "$@"
EOF
cat >"$stubbin/claude-queue" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CQ_STUB_LOG"
EOF
chmod +x "$stubbin"/*

# The real tmux, for the isolated-socket cases near the end; resolved before the
# stubs shadow it.
real_tmux="$(command -v tmux || true)"
export PATH="$stubbin:$PATH"
export TMUX_STUB_LOG="$tmp/tmux.log" TMUX_STUB_ENV="$tmp/tmux.env" CLAUDE_STUB_ARGV="$tmp/claude.argv" \
  CLAUDE_STUB_CWD="$tmp/claude.cwd" CLAUDE_STUB_ENV="$tmp/claude.env" \
  MISE_STUB_LOG="$tmp/mise.log" CQ_STUB_LOG="$tmp/cq.log" CLAUDE_STUB_PARENT_PID=$$
unset TMUX TMUX_PANE

reset_logs() { rm -f "$TMUX_STUB_LOG" "$TMUX_STUB_ENV" "$CLAUDE_STUB_ARGV" "$CLAUDE_STUB_CWD" "$CLAUDE_STUB_ENV" "$MISE_STUB_LOG" "$CQ_STUB_LOG"; }
real() { (cd "$1" && pwd -P); }

prompt='look into "X" -- it'\''s out of scope here'

# --- main tree, no tmux session yet -> new-session in main toplevel ------------
reset_logs
out="$(cd "$cwdrepo" && TMUX_STUB_HAS=0 "$so" -- "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(sed -n 1p "$TMUX_STUB_LOG")" = new-session ] \
   && grep -qxF -- '-d' "$TMUX_STUB_LOG" \
   && [ "$(grep -A1 -xF -- '-s' "$TMUX_STUB_LOG" | tail -n1)" = cwdrepo ] \
   && [ "$(cat "$CLAUDE_STUB_CWD")" = "$(real "$cwdrepo")" ]; then
  echo "ok: main tree + no session -> new-session -d -s <repo> running in main toplevel"
else echo "FAIL: main tree new-session rc=$rc out=$out"; sed 's/^/  tmux| /' "$TMUX_STUB_LOG" 2>/dev/null; fail=1; fi

# The prompt arrives as ONE argv element, unchanged, with auto.
if [ "$(tail -n1 "$CLAUDE_STUB_ARGV")" = "$prompt" ] \
   && [ "$(head -n2 "$CLAUDE_STUB_ARGV" | paste -sd' ')" = "--permission-mode auto" ] \
   && [ "$(wc -l <"$CLAUDE_STUB_ARGV")" -eq 3 ]; then
  echo "ok: prompt is passed verbatim as one argv element, auto, no --model"
else echo "FAIL: claude argv"; sed 's/^/  argv| /' "$CLAUDE_STUB_ARGV"; fail=1; fi

# --- linked worktree, session exists -> new-window, still main toplevel --------
reset_logs
out="$(cd "$cwdrepo/.worktrees/wt" && TMUX_STUB_HAS=1 "$so" -- "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(sed -n 1p "$TMUX_STUB_LOG")" = new-window ] \
   && grep -qxF -- '-d' "$TMUX_STUB_LOG" \
   && [ "$(grep -A1 -xF -- '-t' "$TMUX_STUB_LOG" | tail -n1)" = "=cwdrepo:" ] \
   && [ "$(grep -A1 -xF -- '-c' "$TMUX_STUB_LOG" | tail -n1)" = "$cwdrepo" ] \
   && [ "$(cat "$CLAUDE_STUB_CWD")" = "$(real "$cwdrepo")" ] \
   && grep -qF 'new-window' <<<"$out"; then
  echo "ok: linked worktree + existing session -> new-window -d -t =<repo>: in main toplevel"
else echo "FAIL: worktree new-window rc=$rc out=$out"; sed 's/^/  tmux| /' "$TMUX_STUB_LOG" 2>/dev/null; fail=1; fi

# --- session name sanitizing --------------------------------------------------
reset_logs
(cd "$dotrepo" && "$so" -- "$prompt") >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -A1 -xF -- '-s' "$TMUX_STUB_LOG" | tail -n1)" = my_repo ]; then
  echo "ok: '.' in the repo basename becomes '_' in the session name"
else echo "FAIL: sanitize rc=$rc"; sed 's/^/  tmux| /' "$TMUX_STUB_LOG" 2>/dev/null; fail=1; fi

# --- no parent link, no caller markers, mise env from the main checkout ------
# Called as if from inside a claude session: the roster lists an ancestor, and
# the session markers are in the env.
reset_logs
(cd "$cwdrepo" && CLAUDE_CODE_SESSION_ID=parent-sid-0000 CLAUDE_CODE_CHILD_SESSION=1 \
   CLAUDECODE=1 CLAUDE_PID=1 CLAUDE_JOB_DIR=/x "$so" -- "$prompt") >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ -s "$CLAUDE_STUB_ARGV" ] && ! grep -q '委譲元' "$CLAUDE_STUB_ARGV" && [ -s "$TMUX_STUB_LOG" ] && [ ! -e "$CQ_STUB_LOG" ]; then
  echo "ok: no '## 委譲元' appended and no claude-queue link, even under a claude parent"
else echo "FAIL: parent link rc=$rc cq=$(cat "$CQ_STUB_LOG" 2>/dev/null)"; fail=1; fi
if [ "$rc" -eq 0 ] && [ -s "$CLAUDE_STUB_ENV" ] && ! grep -qE '^(CLAUDE_CODE_SESSION_ID|CLAUDE_CODE_CHILD_SESSION|CLAUDECODE|CLAUDE_PID|CLAUDE_JOB_DIR)=' "$CLAUDE_STUB_ENV"; then
  echo "ok: caller's session markers do not reach the new claude"
else echo "FAIL: env leaked: $(grep -E '^(CLAUDE_|CLAUDECODE)' "$CLAUDE_STUB_ENV" | paste -sd' ')"; fail=1; fi
# tmux itself must not carry them either: a server that tmux starts keeps its
# own env as the global environment for every later pane.
if [ "$rc" -eq 0 ] && [ -s "$TMUX_STUB_ENV" ] && ! grep -qE '^(CLAUDE_CODE_SESSION_ID|CLAUDE_CODE_CHILD_SESSION|CLAUDECODE|CLAUDE_PID|CLAUDE_JOB_DIR)=' "$TMUX_STUB_ENV"; then
  echo "ok: caller's session markers do not reach tmux (server global env)"
else echo "FAIL: env leaked into tmux: $(grep -E '^(CLAUDE_|CLAUDECODE)' "$TMUX_STUB_ENV" 2>/dev/null | paste -sd' ')"; fail=1; fi
if grep -qxF "exec -C $cwdrepo -- claude --permission-mode auto $prompt" "$MISE_STUB_LOG"; then
  echo "ok: claude is launched through mise exec -C <main toplevel>"
else echo "FAIL: mise exec"; sed 's/^/  mise| /' "$MISE_STUB_LOG" 2>/dev/null; fail=1; fi

# --- --model ------------------------------------------------------------------
reset_logs
out="$(cd "$cwdrepo" && "$so" --model opus -- "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(sed -n 3,4p "$CLAUDE_STUB_ARGV" | paste -sd' ')" = "--model opus" ] \
   && grep -qxF 'model    : opus' <<<"$out"; then
  echo "ok: --model is passed to claude and reported"
else echo "FAIL: --model rc=$rc"; sed 's/^/  argv| /' "$CLAUDE_STUB_ARGV" 2>/dev/null; fail=1; fi

for args in "--model|''|--|p" "nothing" "--" "--|''" "p"; do
  reset_logs
  case "$args" in
    "--model|''|--|p") set -- --model "" -- p ;;
    nothing) set -- ;;
    --) set -- -- ;;
    "--|''") set -- -- "" ;;
    p) set -- p ;;
  esac
  (cd "$cwdrepo" && "$so" "$@") >/dev/null 2>&1; rc=$?
  if [ "$rc" -ne 0 ] && [ ! -e "$TMUX_STUB_LOG" ]; then
    echo "ok: rejected without launching: $args"
  else echo "FAIL: accepted or launched: $args (rc=$rc)"; fail=1; fi
done
set --

# --- --global -----------------------------------------------------------------
reset_logs
out="$(cd "$cwdrepo" && "$so" --global -- "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$CLAUDE_STUB_CWD")" = "$(real "$scriptrepo")" ] \
   && [ "$(grep -A1 -xF -- '-s' "$TMUX_STUB_LOG" | tail -n1)" = scriptrepo ]; then
  echo "ok: --global anchors to the script's own repo, not cwd"
else echo "FAIL: --global rc=$rc out=$out"; fail=1; fi

# --- window line and attach hint (stubbed tmux) -------------------------------
out="$(cd "$cwdrepo" && "$so" -- p 2>/dev/null)"
out_in="$(cd "$cwdrepo" && TMUX=fake "$so" -- p 2>/dev/null)"
if grep -qxF 'window   : cwdrepo:3 (@7, %9)' <<<"$out" \
   && grep -qxF 'attach   : tmux attach -t %9' <<<"$out" \
   && grep -qxF 'attach   : tmux switch-client -t %9' <<<"$out_in"; then
  echo "ok: window line from tmux -P; attach targets the pane (switch-client inside tmux, attach outside)"
else echo "FAIL: window/attach: [$out] [$out_in]"; fail=1; fi

# tmux printing nothing usable still succeeds (the launch did), falls back to
# the session, and says so on stderr.
both="$(cd "$cwdrepo" && TMUX_STUB_PRINT='' "$so" -- p 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && ! grep -q '^window' <<<"$both" \
   && grep -qxF 'attach   : tmux attach -t =cwdrepo' <<<"$both" \
   && grep -q 'could not read the new window' <<<"$both"; then
  echo "ok: unreadable -P output falls back to the session with a warning"
else echo "FAIL: -P fallback rc=$rc [$both]"; fail=1; fi

# --- window line against a real tmux server (isolated socket) -----------------
# The stub only proves the line is formatted from whatever tmux prints. Here a
# real tmux runs on a private socket (`tmux` on PATH is a wrapper adding -S, so
# the default server is never touched), and the claude stub records $TMUX_PANE
# -- set by tmux in the pane -- so the reported pane is checked against the
# pane claude actually runs in.
if [ -z "$real_tmux" ]; then
  echo "FAIL: real tmux not found; the real-server cases cannot run"; fail=1
else
  sock="$tmp/tmux.sock"
  realbin="$tmp/realbin"
  mkdir -p "$realbin"
  printf '#!/usr/bin/env bash\nexec %q -S %q -f /dev/null "$@"\n' "$real_tmux" "$sock" >"$realbin/tmux"
  # Records the pane, then stays alive so the window still exists to inspect.
  printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\n" "$TMUX_PANE" >>"$CLAUDE_STUB_PANES"' 'exec sleep 300' >"$realbin/claude"
  chmod +x "$realbin/tmux" "$realbin/claude"
  export CLAUDE_STUB_PANES="$tmp/claude.panes"
  check_real() { # <expected how>
    local out line target wid pid
    rm -f "$CLAUDE_STUB_PANES"
    out="$(cd "$cwdrepo" && PATH="$realbin:$PATH" "$so" -- p 2>&1)" || { echo "FAIL: real tmux $1: rc!=0 [$out]"; fail=1; return; }
    line="$(sed -n 's/^window   : //p' <<<"$out")"
    target="${line%% *}"; wid="${line#*(}"; wid="${wid%%,*}"; pid="${line##*, }"; pid="${pid%)}"
    for _ in $(seq 50); do [ -s "$CLAUDE_STUB_PANES" ] && break; sleep 0.1; done
    if grep -qF "($1;" <<<"$out" && [ -n "$line" ] \
       && [ "$("$realbin/tmux" display-message -p -t "$pid" '#{session_name}:#{window_index} #{window_id}')" = "$target $wid" ] \
       && [ "$(cat "$CLAUDE_STUB_PANES" 2>/dev/null)" = "$pid" ] \
       && grep -qxF "attach   : tmux attach -t $pid" <<<"$out"; then
      echo "ok: real tmux $1: window line names the window/pane claude runs in"
    else
      echo "FAIL: real tmux $1: [$out] claude pane=[$(cat "$CLAUDE_STUB_PANES" 2>/dev/null)]"; fail=1
      "$realbin/tmux" list-panes -a -F '  #{session_name}:#{window_index} #{window_id} #{pane_id}' 2>/dev/null
    fi
  }
  check_real new-session
  # A second window in the now-existing session: reporting the session's first
  # window or pane would fail here.
  check_real new-window
fi

# --- tmux failures ------------------------------------------------------------
reset_logs
err="$(cd "$cwdrepo" && TMUX_STUB_FAIL=1 "$so" -- p 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -ne 0 ] && grep -q 'new-session' <<<"$err" && [ ! -e "$CLAUDE_STUB_ARGV" ]; then
  echo "ok: a failing tmux launch exits non-zero with the reason on stderr"
else echo "FAIL: tmux failure rc=$rc err=$err"; fail=1; fi

# No tmux on PATH at all: a PATH holding only what the script needs besides tmux.
notmux="$tmp/notmux"
mkdir -p "$notmux"
for c in bash env git dirname basename readlink awk grep; do ln -s "$(command -v "$c")" "$notmux/$c"; done
err="$(cd "$cwdrepo" && PATH="$notmux" "$notmux/bash" "$so" -- p 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -ne 0 ] && grep -q 'tmux not found' <<<"$err"; then
  echo "ok: missing tmux exits non-zero with the reason on stderr"
else echo "FAIL: missing tmux rc=$rc err=$err"; fail=1; fi

# --- multi-agent (agy) --------------------------------------------------------
cat >"$stubbin/agy" <<'EOF'
#!/usr/bin/env bash
{ printf '%s\n' "$@"; } >"$AGY_STUB_ARGV"
pwd -P >"$AGY_STUB_CWD"
env >"$AGY_STUB_ENV"
EOF
chmod +x "$stubbin/agy"
export AGY_STUB_ARGV="$tmp/agy.argv" AGY_STUB_CWD="$tmp/agy.cwd" AGY_STUB_ENV="$tmp/agy.env"

# Explicit --agent agy with --model launches `agy --mode auto --model <m> -i <prompt>`,
# strips ANTIGRAVITY_* session markers + AGENT_DELEGATOR_* on BOTH tmux and pane,
# while preserving ANTIGRAVITY_APP_DATA_DIR.
reset_logs
rm -f "$AGY_STUB_ARGV" "$AGY_STUB_CWD" "$AGY_STUB_ENV"
out="$(cd "$cwdrepo" && \
  ANTIGRAVITY_CONVERSATION_ID=aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001 \
  ANTIGRAVITY_TRAJECTORY_ID=traj-1 \
  ANTIGRAVITY_AGENT=1 \
  ANTIGRAVITY_APP_DATA_DIR="$tmp/custom-agy-app" \
  AGENT_DELEGATOR_SESSION_ID=parent-1 \
  TMUX_STUB_HAS=0 "$so" --agent agy --model gemini-pro -- "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && [ "$(cat "$AGY_STUB_CWD")" = "$(real "$cwdrepo")" ] \
   && [ "$(paste -sd'|' <"$AGY_STUB_ARGV")" = "--mode|auto|--model|gemini-pro|-i|$prompt" ] \
   && grep -qF 'agent    : agy' <<<"$out" \
   && grep -qF 'agy running with auto' <<<"$out"; then
  echo "ok: --agent agy launches agy --mode auto --model <m> -i <prompt>"
else
  echo "FAIL: spinoff agy rc=$rc out=$out argv=$(paste -sd'|' <"$AGY_STUB_ARGV" 2>/dev/null)"; fail=1
fi

if ! grep -qE '^(ANTIGRAVITY_CONVERSATION_ID|ANTIGRAVITY_TRAJECTORY_ID|ANTIGRAVITY_AGENT|AGENT_DELEGATOR_SESSION_ID)=' "$AGY_STUB_ENV" \
   && ! grep -qE '^(ANTIGRAVITY_CONVERSATION_ID|ANTIGRAVITY_TRAJECTORY_ID|ANTIGRAVITY_AGENT|AGENT_DELEGATOR_SESSION_ID)=' "$TMUX_STUB_ENV" \
   && grep -qxF "ANTIGRAVITY_APP_DATA_DIR=$tmp/custom-agy-app" "$AGY_STUB_ENV"; then
  echo "ok: spinoff strips ANTIGRAVITY_* session markers and preserves ANTIGRAVITY_APP_DATA_DIR"
else
  echo "FAIL: spinoff agy env isolation"; grep -E '^(ANTIGRAVITY|AGENT_DELEGAT)' "$AGY_STUB_ENV" "$TMUX_STUB_ENV" 2>/dev/null; fail=1
fi

# Inherit caller from ANTIGRAVITY_CONVERSATION_ID when --agent is omitted.
reset_logs
rm -f "$AGY_STUB_ARGV" "$AGY_STUB_CWD" "$AGY_STUB_ENV"
out="$(cd "$cwdrepo" && ANTIGRAVITY_CONVERSATION_ID=aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001 \
  TMUX_STUB_HAS=0 "$so" -- "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(paste -sd'|' <"$AGY_STUB_ARGV")" = "--mode|auto|-i|$prompt" ]; then
  echo "ok: spinoff inherits agy from ANTIGRAVITY_CONVERSATION_ID"
else
  echo "FAIL: spinoff inherit agy rc=$rc out=$out"; fail=1
fi

# Invalid --agent is rejected without launching.
reset_logs
rm -f "$AGY_STUB_ARGV"
if (cd "$cwdrepo" && "$so" --agent bogus -- p) >/dev/null 2>&1 || [ -e "$AGY_STUB_ARGV" ]; then
  echo "FAIL: spinoff accepted invalid --agent"; fail=1
else
  echo "ok: spinoff rejects invalid --agent"
fi

# Model tier resolution: --model heavy resolves per target agent.
reset_logs
rm -f "$CLAUDE_STUB_ARGV"
out="$(cd "$cwdrepo" && env -u AGENT_MODEL_CLAUDE_HEAVY TMUX_STUB_HAS=0 \
  "$so" --agent claude --model heavy -- "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(sed -n 3,4p "$CLAUDE_STUB_ARGV" | paste -sd' ')" = "--model opus" ] \
   && grep -q '^model    : opus$' <<<"$out"; then
  echo "ok: spinoff --agent claude --model heavy resolves to opus"
else
  echo "FAIL: spinoff claude tier rc=$rc out=$out"; fail=1
fi

reset_logs
rm -f "$AGY_STUB_ARGV"
out="$(cd "$cwdrepo" && env -u AGENT_MODEL_AGY_HEAVY TMUX_STUB_HAS=0 \
  "$so" --agent agy --model heavy -- "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && [ "$(paste -sd'|' <"$AGY_STUB_ARGV")" = "--mode|auto|--model|gemini-4-neon-high|-i|$prompt" ] \
   && grep -q '^model    : gemini-4-neon-high$' <<<"$out"; then
  echo "ok: spinoff --agent agy --model heavy resolves to gemini-4-neon-high"
else
  echo "FAIL: spinoff agy tier rc=$rc out=$out"; fail=1
fi

[ "$fail" -eq 0 ] && echo "ALL OK" || echo "SOME FAILED"
exit "$fail"
