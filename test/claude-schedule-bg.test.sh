#!/usr/bin/env bash
# Functional tests for claude-schedule-bg. PATH stubs stand in for systemd-run
# (records its argv and the unit it "registered"), systemctl (records every
# call; `show` answers LoadState from a fixture list of loaded units and the
# post-registration ActiveState/SubState for the registered timer only;
# `list-timers` lists the registered timer) and claude (records its argv when
# the generated script runs it), so no real unit is created.
# Env knobs for the stubs: STUB_LOAD_FAIL, STUB_STATE_FAIL, STUB_ACTIVESTATE,
# STUB_RUN_FAIL (exit code), STUB_REGISTER_AS.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src="${CLAUDE_SCHEDULE_BG_SRC:-$here/../bin/claude-schedule-bg}"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

stubbin="$tmp/stubbin"
mkdir -p "$stubbin"
cat >"$stubbin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$STUB_RUNLOG"
[ -z "${STUB_RUN_FAIL:-}" ] || exit "$STUB_RUN_FAIL"
if [ -n "${STUB_REGISTER_AS:-}" ]; then echo "$STUB_REGISTER_AS" >"$STUB_REGISTERED"
else grep -m1 -- '^--unit=' "$STUB_RUNLOG" | sed 's/^--unit=//' >"$STUB_REGISTERED"; fi
EOF
cat >"$stubbin/systemctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$STUB_CTLLOG"
unit="${!#}"
registered=""
[ ! -s "$STUB_REGISTERED" ] || registered="$(cat "$STUB_REGISTERED").timer"
case "$2" in
  show)
    case "$*" in
      *ActiveState,SubState*)
        [ -z "${STUB_STATE_FAIL:-}" ] || exit 1
        if [ "$unit" = "$registered" ]; then
          echo "ActiveState=${STUB_ACTIVESTATE:-active}"; echo "SubState=waiting"
        else echo "ActiveState=inactive"; echo "SubState=dead"; fi ;;
      *ActiveState*) echo failed ;;
      *LoadState*)
        [ -z "${STUB_LOAD_FAIL:-}" ] || exit 1
        if grep -qxF "$unit" "$STUB_LOADED"; then echo loaded; else echo not-found; fi ;;
    esac ;;
  list-timers)
    echo "NEXT LEFT LAST PASSED UNIT ACTIVATES"
    [ -z "$registered" ] || echo "Thu 2099-01-01 10:00:00 JST 1min - - $registered ${registered%.timer}.service" ;;
  *) exit 1 ;;
esac
EOF
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\0' "$@" >"$STUB_CLAUDE_ARGV"
EOF
chmod +x "$stubbin"/*

runlog="$tmp/run.log"; loaded="$tmp/loaded"; ctllog="$tmp/ctl.log"
registered="$tmp/registered"; claude_argv="$tmp/claude.argv"
prompt="$tmp/prompt.md"
echo 'do nothing and exit' >"$prompt"
work="$tmp/work"; mkdir -p "$work"
export STUB_RUNLOG="$runlog" STUB_LOADED="$loaded" STUB_CTLLOG="$ctllog" \
  STUB_REGISTERED="$registered" STUB_CLAUDE_ARGV="$claude_argv"
state="$HOME/.local/share/claude-scheduled"

# Every case starts from an explicit state: no artifacts, nothing loaded, no
# recorded calls.
fresh() { rm -rf "$state"; : >"$loaded"; : >"$runlog"; : >"$ctllog"; : >"$registered"; rm -f "$claude_argv"; }
run() { PATH="$stubbin:$PATH" "$src" "$@"; }
has_arg() { grep -qxF -- "$1" "$runlog"; }
files_in_state() { [ -d "$state" ] && ls -A "$state" | wc -l || echo 0; }
ok() { echo "ok: $1"; }
bad() { echo "FAIL: $1"; fail=1; }
base=(--name job-1 --at now+5min --cwd "$work" --prompt-file "$prompt")

# --- registration shape: now+ -> --on-active, fixed properties, ordering -----
fresh
out="$(run "${base[@]}" 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && has_arg --on-active=5min && ! grep -q -- '--on-calendar' "$runlog" \
   && has_arg --unit=job-1 && has_arg '--description=job-1 (claude --bg)' \
   && has_arg --timer-property=RemainAfterElapse=no \
   && has_arg "--working-directory=$(cd "$work" && pwd -P)" && has_arg "--setenv=HOME=$HOME" \
   && grep -qx -- "--setenv=PATH=$stubbin:.*" "$runlog" && grep -qF 'job-1.timer' <<<"$out"; then
  ok "now+<duration> registers an --on-active timer"
else bad "now+ rc=$rc out=$out argv=$(tr '\n' ' ' <"$runlog")"; fi
mapfile -t argv <"$runlog"
last="${argv[${#argv[@]}-1]}"
kmi=-1; for i in "${!argv[@]}"; do [ "${argv[$i]}" = KillMode=process ] && kmi=$i; done
if [ "$kmi" -gt 0 ] && [ "${argv[$((kmi-1))]}" = -p ] && [[ "$last" == "$state"/job-1.run.* ]] \
   && [ "$(grep -c "^$state/" "$runlog")" -eq 1 ]; then
  ok "-p KillMode=process, and the generated script is the last argv"
else bad "argv order: $(tr '\n' ' ' <"$runlog")"; fi

# --- the generated script, executed -----------------------------------------
fresh
spacehome="$tmp/home dir"; mkdir -p "$spacehome"
p2="$tmp/p2.md"
printf 'line one  with  spaces\n"quoted" $(touch %s/injected) `touch %s/injected2` $HOME\nlast' "$tmp" "$tmp" >"$p2"
HOME="$spacehome" run --name job-sp --at now+1min --cwd "$work" --prompt-file "$p2" >/dev/null 2>&1; rc=$?
rm -f "$p2"
gen="$(tail -n1 "$runlog")"
if [ "$rc" -eq 0 ] && [ -x "$gen" ]; then
  PATH="$stubbin:$PATH" "$gen"; grc=$?
  mapfile -d '' got <"$claude_argv"
  want=$'line one  with  spaces\n"quoted" $(touch '"$tmp"$'/injected) `touch '"$tmp"$'/injected2` $HOME\nlast'
  if [ "$grc" -eq 0 ] && [ "${#got[@]}" -eq 6 ] && [ "${got[0]}" = --bg ] && [ "${got[1]}" = -n ] \
     && [ "${got[2]}" = job-sp ] && [ "${got[3]}" = --model ] && [ "${got[4]}" = opus ] \
     && [ "${got[5]}" = "$want" ] && [ ! -e "$tmp/injected" ] && [ ! -e "$tmp/injected2" ]; then
    ok "the script runs after the original prompt is gone: one intact argument, in order"
  else bad "script argv n=${#got[@]} first=${got[*]:0:5} rc=$grc"; fi
else bad "space-HOME registration rc=$rc"; fi

# --- --model is honoured ------------------------------------------------------
fresh
run "${base[@]}" --model sonnet >/dev/null 2>&1; rc=$?
gen="$(tail -n1 "$runlog")"
PATH="$stubbin:$PATH" "$gen"; mapfile -d '' got <"$claude_argv"
if [ "$rc" -eq 0 ] && [ "${got[4]}" = sonnet ]; then ok "--model reaches claude"
else bad "model rc=$rc argv=${got[*]}"; fi

# --- --at: a single absolute moment only ------------------------------------
fresh
run --name job-2 --at '2099-01-01 10:00' --cwd "$work" --prompt-file "$prompt" >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && has_arg '--on-calendar=2099-01-01 10:00' && ! grep -q -- '--on-active' "$runlog"; then
  ok "an absolute future moment becomes --on-calendar"
else bad "on-calendar rc=$rc argv=$(tr '\n' ' ' <"$runlog")"; fi
fresh
run --name job-2 --at '2099-01-01 10:00:30' --cwd "$work" --prompt-file "$prompt" >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && has_arg '--on-calendar=2099-01-01 10:00:30'; then ok "seconds are accepted"
else bad "seconds rc=$rc"; fi

# --- the --env knob: CLAUDE_CONFIG_DIR only when set -------------------------
fresh
CLAUDE_CONFIG_DIR=/cfg/dir run "${base[@]}" >/dev/null 2>&1
if has_arg --setenv=CLAUDE_CONFIG_DIR=/cfg/dir; then ok "CLAUDE_CONFIG_DIR is passed when set"
else bad "CLAUDE_CONFIG_DIR missing: $(tr '\n' ' ' <"$runlog")"; fi
fresh
run "${base[@]}" >/dev/null 2>&1
if ! grep -q CLAUDE_CONFIG_DIR "$runlog"; then ok "CLAUDE_CONFIG_DIR is not passed when unset"
else bad "CLAUDE_CONFIG_DIR leaked"; fi
fresh
CLAUDE_CONFIG_DIR='' run "${base[@]}" >/dev/null 2>&1
if ! grep -q CLAUDE_CONFIG_DIR "$runlog"; then ok "an empty CLAUDE_CONFIG_DIR is not passed"
else bad "empty CLAUDE_CONFIG_DIR passed"; fi

# --- --cwd: relative and symlinked paths become the real absolute path -------
fresh
ln -s work "$tmp/lnk"
real="$(cd "$work" && pwd -P)"
(cd "$tmp" && run --name job-5 --at now+1min --cwd work --prompt-file "$prompt" >/dev/null 2>&1)
has_arg "--working-directory=$real" && ok "a relative --cwd is made absolute" || bad "relative cwd: $(tr '\n' ' ' <"$runlog")"
fresh
run --name job-5 --at now+1min --cwd "$tmp/lnk" --prompt-file "$prompt" >/dev/null 2>&1
has_arg "--working-directory=$real" && ok "a symlinked --cwd resolves to the real path" || bad "symlink cwd: $(tr '\n' ' ' <"$runlog")"

# --- refusals: exit 1, no systemd-run, no files ------------------------------
refused() { # <label> <expected stderr fragment> <args...>
  local label="$1" frag="$2"; shift 2
  local err rc
  err="$(run "$@" 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" -eq 1 ] && [ ! -s "$runlog" ] && [ "$(files_in_state)" = 0 ] && grep -qF -- "$frag" <<<"$err"; then
    ok "$label is refused"
  else bad "$label rc=$rc files=$(files_in_state) err=$err"; fi
}
b() { fresh; }  # readability
b; refused "a name with a dot" "--name" --name 'a.b' --at now+1min --cwd "$work" --prompt-file "$prompt"
b; refused "a name with a slash" "--name" --name 'a/b' --at now+1min --cwd "$work" --prompt-file "$prompt"
b; refused "a name with a space" "--name" --name 'a b' --at now+1min --cwd "$work" --prompt-file "$prompt"
b; refused "a leading-hyphen name" "--name" --name '-job' --at now+1min --cwd "$work" --prompt-file "$prompt"
b; refused "now+ without a duration" "duration" --name job-3 --at now+ --cwd "$work" --prompt-file "$prompt"
b; refused "a recurring time of day" "recurring" --name job-3 --at '10:00' --cwd "$work" --prompt-file "$prompt"
b; refused "daily" "recurring" --name job-3 --at daily --cwd "$work" --prompt-file "$prompt"
b; refused "a weekday expression" "recurring" --name job-3 --at 'Mon 10:00' --cwd "$work" --prompt-file "$prompt"
b; refused "a past moment" "future" --name job-3 --at '2000-01-01 00:00' --cwd "$work" --prompt-file "$prompt"
b; refused "an impossible date" "valid date" --name job-3 --at '2099-13-45 10:00' --cwd "$work" --prompt-file "$prompt"
b; refused "a missing --cwd dir" "--cwd" --name job-3 --at now+1min --cwd "$tmp/nope" --prompt-file "$prompt"
b; refused "a missing prompt file" "--prompt-file" --name job-3 --at now+1min --cwd "$work" --prompt-file "$tmp/nope"
b; refused "a missing --at (named)" "--at is required" --name job-3 --cwd "$work" --prompt-file "$prompt"
b; refused "a missing --name (named)" "--name is required" --at now+1min --cwd "$work" --prompt-file "$prompt"
b; : >"$tmp/empty"; refused "an empty prompt" "empty" --name job-3 --at now+1min --cwd "$work" --prompt-file "$tmp/empty"
b; refused "a model with ';'" "--model" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt" --model 'x;y'
b; refused "a model with a space" "--model" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt" --model 'a b'
b; refused "an unknown argument" "unknown argument" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt" --bogus
b; refused "a trailing option without a value" "needs a value" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt" --model
printf -- '---\nname: x\n---\nbody\n' >"$tmp/dash.md"
b; refused "a prompt starting with '-'" "'-'" --name job-3 --at now+1min --cwd "$work" --prompt-file "$tmp/dash.md"
printf '%*s' 100001 '' | tr ' ' a >"$tmp/big.md"
b; refused "an oversized prompt" "100001 bytes" --name job-3 --at now+1min --cwd "$work" --prompt-file "$tmp/big.md"
printf '%*s' 100000 '' | tr ' ' a >"$tmp/edge.md"
fresh; run --name job-3 --at now+1min --cwd "$work" --prompt-file "$tmp/edge.md" >/dev/null 2>&1 \
  && ok "a prompt at the size limit is accepted" || bad "limit-sized prompt refused"
fresh; echo job-3.timer >"$loaded"
refused "an already loaded timer" "already loaded" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt"
fresh; echo job-3.service >"$loaded"
err="$(run --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt" 2>&1 >/dev/null)"
if grep -q 'ActiveState=failed' <<<"$err" && grep -q 'reset-failed job-3.service' <<<"$err"; then
  ok "an already loaded service names its ActiveState and the reset-failed way out"
else bad "loaded service message: $err"; fi
refused "an already loaded service" "already loaded" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt"

# --- no claude on PATH ----------------------------------------------------------
fresh
noclaude="$tmp/noclaude"; mkdir -p "$noclaude"
for t in systemd-run systemctl date wc mktemp cp mkdir chmod cat rm tr grep awk; do
  ln -s "$(command -v "$t")" "$noclaude/$t" 2>/dev/null
done
ln -sf "$stubbin/systemd-run" "$noclaude/systemd-run"; ln -sf "$stubbin/systemctl" "$noclaude/systemctl"
err="$(PATH="$noclaude" "$BASH" "$src" "${base[@]}" 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'claude CLI is not on PATH' <<<"$err" && [ ! -s "$runlog" ] && [ "$(files_in_state)" = 0 ]; then
  ok "a PATH without claude is refused"
else bad "no-claude rc=$rc err=$err"; fi

# --- failure ordering ------------------------------------------------------------
fresh
STUB_LOAD_FAIL=1 run "${base[@]}" >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 1 ] && [ ! -s "$runlog" ] && [ "$(files_in_state)" = 0 ]; then
  ok "a failed state query refuses with exit 1 and no files"
else bad "load-fail rc=$rc files=$(files_in_state)"; fi

fresh
err="$(STUB_RUN_FAIL=7 run "${base[@]}" 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 3 ] && [ "$(files_in_state)" = 0 ] && ! grep -q 'ActiveState,SubState' "$ctllog" \
   && grep -q 'systemd-run failed (exit 7)' <<<"$err"; then
  ok "a systemd-run failure exits 3, skips confirmation and removes the generated files"
else bad "run-fail rc=$rc files=$(files_in_state) ctl=$(tr '\n' ';' <"$ctllog") err=$err"; fi

# --- confirmation ----------------------------------------------------------------
fresh
err="$(STUB_ACTIVESTATE=inactive run "${base[@]}" 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 2 ] && grep -q 'journalctl --user -u job-1.service' <<<"$err" && [ "$(files_in_state)" -gt 0 ]; then
  ok "an inactive timer exits 2 with the check-before-retry guidance, keeping the files"
else bad "inactive rc=$rc err=$err"; fi
fresh
err="$(STUB_STATE_FAIL=1 run "${base[@]}" 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 2 ] && grep -q 'could not query job-1.timer' <<<"$err" && grep -q 'may or may not' <<<"$err"; then
  ok "a failed confirmation query exits 2 with its own message"
else bad "state-fail rc=$rc err=$err"; fi
fresh
STUB_REGISTER_AS=job-40 run --name job-4 --at now+1min --cwd "$work" --prompt-file "$prompt" >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ]; then ok "a similarly named timer (job-40) does not confirm job-4"
else bad "similar name rc=$rc"; fi

# --- per-registration files (no overwrite by a later same-name call) -------------
fresh
run "${base[@]}" >/dev/null 2>&1
before="$(cd "$state" && sha256sum -- * | sort)"; n1="$(files_in_state)"
p3="$tmp/p3.md"; echo 'a different prompt' >"$p3"
echo job-1.timer >"$loaded"
run --name job-1 --at now+9min --cwd "$work" --prompt-file "$p3" >/dev/null 2>&1; rc=$?
after="$(cd "$state" && sha256sum -- * | sort)"
if [ "$rc" -eq 1 ] && [ "$before" = "$after" ] && [ "$n1" -eq 2 ]; then
  ok "a refused same-name call leaves the existing registration's files unchanged"
else bad "refused overwrite rc=$rc"; fi
fresh
run "${base[@]}" >/dev/null 2>&1; first_script="$(tail -n1 "$runlog")"; h1="$(sha256sum <"$first_script")"
run --name job-1 --at now+9min --cwd "$work" --prompt-file "$p3" >/dev/null 2>&1; second_script="$(tail -n1 "$runlog")"
if [ "$first_script" != "$second_script" ] && [ -x "$first_script" ] && [ "$h1" = "$(sha256sum <"$first_script")" ] \
   && [ "$(files_in_state)" -eq 4 ]; then
  ok "two same-name registrations get distinct files; the first is untouched"
else bad "unique files: $first_script vs $second_script"; fi

# --- file modes (umask 077) -------------------------------------------------------
fresh
(umask 022; run "${base[@]}" >/dev/null 2>&1)
if [ -z "$(find "$state" -perm /077)" ] && [ "$(files_in_state)" -eq 2 ]; then
  ok "the state dir and generated files are not group/other accessible under a permissive umask"
else bad "modes: $(ls -l "$state")"; fi

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
