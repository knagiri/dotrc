#!/usr/bin/env bash
# Functional tests for claude-schedule-bg. PATH stubs stand in for systemd-run
# (records its argv), systemctl (`show` answers LoadState from a fixture list of
# loaded units; `list-timers` lists the timer only when systemd-run was
# reached) and claude (only resolved, never run), so no real unit is created.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src="$here/../bin/claude-schedule-bg"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

stubbin="$tmp/stubbin"
mkdir -p "$stubbin"
cat >"$stubbin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$STUB_RUNLOG"
EOF
cat >"$stubbin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$2" in
  show)
    unit="${!#}"
    if grep -qxF "$unit" "$STUB_LOADED"; then echo loaded; else echo not-found; fi ;;
  list-timers)
    echo "NEXT LEFT LAST PASSED UNIT ACTIVATES"
    if [ -s "$STUB_RUNLOG" ] && [ -z "${STUB_NOT_LISTED:-}" ]; then
      echo "Thu 2026-12-03 10:00:00 JST 1min - - $3 ${3%.timer}.service"
    fi ;;
  *) exit 1 ;;
esac
EOF
printf '#!/usr/bin/env bash\nexit 0\n' >"$stubbin/claude"
chmod +x "$stubbin"/*

runlog="$tmp/run.log"
loaded="$tmp/loaded"
prompt="$tmp/prompt.md"
echo 'do nothing and exit' >"$prompt"
work="$tmp/work"; mkdir -p "$work"
export STUB_RUNLOG="$runlog" STUB_LOADED="$loaded"

run() { : >"$runlog"; PATH="$stubbin:$PATH" "$src" "$@"; }
has_arg() { grep -qxF -- "$1" "$runlog"; }

# A delay: now+<duration> becomes --on-active, with every fixed property.
: >"$loaded"
out="$(run --name job-1 --at now+5min --cwd "$work" --prompt-file "$prompt" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && has_arg --on-active=5min && ! grep -q -- '--on-calendar' "$runlog" \
   && has_arg --unit=job-1 && has_arg '--description=job-1 (claude --bg)' \
   && has_arg --timer-property=RemainAfterElapse=no && has_arg KillMode=process \
   && has_arg "--working-directory=$(cd "$work" && pwd -P)" && has_arg "--setenv=HOME=$HOME" \
   && grep -qx -- "--setenv=PATH=$stubbin:.*" "$runlog" \
   && has_arg "$HOME/.local/share/claude-scheduled/job-1.sh" && grep -qF 'job-1.timer' <<<"$out"; then
  echo "ok: now+<duration> registers an --on-active timer with KillMode=process"
else echo "FAIL: now+ rc=$rc out=$out argv=$(tr '\n' ' ' <"$runlog")"; fail=1; fi

# The generated script reads the copied prompt and execs the resolved claude.
gen="$HOME/.local/share/claude-scheduled/job-1.sh"
if [ -x "$gen" ] && cmp -s "$prompt" "$HOME/.local/share/claude-scheduled/job-1.prompt.md" \
   && grep -qF "exec $stubbin/claude --bg -n job-1 --model opus \"\$prompt\"" "$gen" \
   && grep -qF "cat $HOME/.local/share/claude-scheduled/job-1.prompt.md" "$gen"; then
  echo "ok: prompt is copied and the script execs claude by absolute path"
else echo "FAIL: generated script: $(cat "$gen" 2>&1)"; fail=1; fi

# Anything else is an OnCalendar expression, passed through whole; --model is honoured.
: >"$loaded"
run --name job-2 --at '2026-12-03 10:00' --cwd "$work" --prompt-file "$prompt" --model sonnet >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && has_arg '--on-calendar=2026-12-03 10:00' && ! grep -q -- '--on-active' "$runlog" \
   && grep -qF -- '--model sonnet' "$HOME/.local/share/claude-scheduled/job-2.sh"; then
  echo "ok: a calendar expression becomes --on-calendar"
else echo "FAIL: on-calendar rc=$rc argv=$(tr '\n' ' ' <"$runlog")"; fail=1; fi

# Refusals: none may reach systemd-run.
refused() { # <label> <args...>
  local label="$1"; shift
  run "$@" >/dev/null 2>&1; local rc=$?
  if [ "$rc" -eq 1 ] && [ ! -s "$runlog" ]; then echo "ok: $label is refused"
  else echo "FAIL: $label rc=$rc argv=$(tr '\n' ' ' <"$runlog")"; fail=1; fi
}
: >"$loaded"
refused "a name with a dot" --name 'a.b' --at now+1min --cwd "$work" --prompt-file "$prompt"
refused "a name with a slash" --name 'a/b' --at now+1min --cwd "$work" --prompt-file "$prompt"
refused "a name with a space" --name 'a b' --at now+1min --cwd "$work" --prompt-file "$prompt"
refused "now+ without a duration" --name job-3 --at now+ --cwd "$work" --prompt-file "$prompt"
refused "a missing --cwd dir" --name job-3 --at now+1min --cwd "$tmp/nope" --prompt-file "$prompt"
refused "a missing prompt file" --name job-3 --at now+1min --cwd "$work" --prompt-file "$tmp/nope"
refused "a missing --at" --name job-3 --cwd "$work" --prompt-file "$prompt"
echo job-3.timer >"$loaded"
refused "an already loaded timer" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt"
echo job-3.service >"$loaded"
refused "an already loaded service" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt"

# systemd-run returned but the timer is not listed -> exit 2.
: >"$loaded"
STUB_NOT_LISTED=1 run --name job-4 --at now+1min --cwd "$work" --prompt-file "$prompt" >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then echo "ok: an unlisted timer fails with exit 2"
else echo "FAIL: unlisted timer rc=$rc"; fail=1; fi

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
