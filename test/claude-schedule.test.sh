#!/usr/bin/env bash
# Functional tests for claude-schedule. PATH stubs stand in for systemd-run
# (records its argv and the unit it "registered"), systemctl (records every
# call; `show` answers LoadState from a fixture list of loaded units and the
# post-registration ActiveState/SubState for the registered timer only;
# `list-timers` lists the registered timer), claude (`agents --json` prints the
# roster fixture), and claude-spinoff / claude-worktree (record which one ran
# and its argv when the generated script runs it), so no real unit, tmux window
# or worktree is created.
# systemd-analyze (`timespan` accepts a number followed by a unit) is stubbed too.
# `show -p ActiveState` on its own (the already-loaded refusal) always answers
# failed.
# Env knobs for the stubs: STUB_LOAD_FAIL, STUB_STATE_FAIL, STUB_ACTIVESTATE,
# STUB_RUN_FAIL (exit code), STUB_RUN_LEAVES_UNIT (a failing systemd-run still
# leaves its timer loaded), STUB_REGISTER_AS, STUB_ROSTER (file), STUB_AGENTS_FAIL.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src="${CLAUDE_SCHEDULE_SRC:-$here/../bin/claude-schedule}"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

stubbin="$tmp/stubbin"
mkdir -p "$stubbin"
cat >"$stubbin/systemd-run" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$STUB_RUNLOG"
if [ -n "${STUB_RUN_FAIL:-}" ]; then
  [ -z "${STUB_RUN_LEAVES_UNIT:-}" ] || { grep -m1 -- '^--unit=' "$STUB_RUNLOG" | sed 's/^--unit=//; s/$/.timer/' >>"$STUB_LOADED"; }
  exit "$STUB_RUN_FAIL"
fi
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
if [ "$1" = agents ]; then [ -z "${STUB_AGENTS_FAIL:-}" ] || { echo 'agents boom' >&2; exit 1; }; cat "${STUB_ROSTER:-/dev/null}"; exit 0; fi
exit 1
EOF
cat >"$stubbin/systemd-analyze" <<'EOF'
#!/usr/bin/env bash
[ "$1" = timespan ] && [[ "$2" =~ ^[0-9]+(us|ms|s|sec|m|min|h|d|w)$ ]]
EOF
for l in claude-spinoff claude-worktree; do
  cat >"$stubbin/$l" <<'EOF'
#!/usr/bin/env bash
printf '%s\0' "$(basename "$0")" "$@" >"$STUB_LAUNCH_ARGV"
EOF
done
chmod +x "$stubbin"/*

runlog="$tmp/run.log"; loaded="$tmp/loaded"; ctllog="$tmp/ctl.log"
registered="$tmp/registered"; launch_argv="$tmp/launch.argv"
prompt="$tmp/prompt.md"
echo 'do nothing and exit' >"$prompt"
work="$tmp/work"; mkdir -p "$work"; git -C "$work" init -q
export STUB_RUNLOG="$runlog" STUB_LOADED="$loaded" STUB_CTLLOG="$ctllog" \
  STUB_REGISTERED="$registered" STUB_LAUNCH_ARGV="$launch_argv"
state="$HOME/.local/share/claude-scheduled"

# Every case starts from an explicit state: no artifacts, nothing loaded, no
# recorded calls.
fresh() { rm -rf "$state"; : >"$loaded"; : >"$runlog"; : >"$ctllog"; : >"$registered"; rm -f "$launch_argv"; unset STUB_ROSTER; }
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
   && has_arg --unit=job-1 && has_arg '--description=job-1 (claude-spinoff)' \
   && has_arg --timer-property=RemainAfterElapse=no && has_arg --user \
   && has_arg --timer-property=AccuracySec=1s \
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

# --- the generated spin-off script, executed ---------------------------------
fresh
spacehome="$tmp/home dir"; mkdir -p "$spacehome"
p2="$tmp/p2.md"
printf 'line one  with  spaces\n"quoted" $(touch %s/injected) `touch %s/injected2` $HOME\nlast' "$tmp" "$tmp" >"$p2"
HOME="$spacehome" run --name job-sp --at now+1min --cwd "$work" --prompt-file "$p2" >/dev/null 2>&1; rc=$?
rm -f "$p2"
gen="$(tail -n1 "$runlog")"
if [ "$rc" -eq 0 ] && [ -x "$gen" ]; then
  PATH="$stubbin:$PATH" "$gen"; grc=$?
  mapfile -d '' got <"$launch_argv"
  want=$'line one  with  spaces\n"quoted" $(touch '"$tmp"$'/injected) `touch '"$tmp"$'/injected2` $HOME\nlast'
  if [ "$grc" -eq 0 ] && [ "${#got[@]}" -eq 5 ] && [ "${got[0]}" = claude-spinoff ] \
     && [ "${got[1]}" = --model ] && [ "${got[2]}" = opus ] && [ "${got[3]}" = -- ] \
     && [ "${got[4]}" = "$want" ] && [ ! -e "$tmp/injected" ] && [ ! -e "$tmp/injected2" ]; then
    ok "the spin-off script runs after the original prompt is gone: claude-spinoff, one intact argument, in order"
  else bad "script argv n=${#got[@]} got=${got[*]:0:4} rc=$grc"; fi
  if grep -qxF "exec $stubbin/claude-spinoff --model opus -- \"\$prompt\"" "$gen"; then
    ok "the spin-off script execs claude-spinoff by its absolute path"
  else bad "spin-off exec line: $(tail -n1 "$gen")"; fi
else bad "space-HOME registration rc=$rc"; fi

# --- --model is honoured ------------------------------------------------------
fresh
run "${base[@]}" --model sonnet >/dev/null 2>&1; rc=$?
gen="$(tail -n1 "$runlog")"
PATH="$stubbin:$PATH" "$gen"; mapfile -d '' got <"$launch_argv"
if [ "$rc" -eq 0 ] && [ "${got[2]}" = sonnet ]; then ok "--model reaches the launcher"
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

# --- CLAUDE_CONFIG_DIR is passed only when set -------------------------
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

# CDPATH must not redirect a relative --cwd to a same-named directory elsewhere.
fresh
mkdir -p "$tmp/cdp/work"; git -C "$tmp/cdp/work" init -q
(cd "$tmp" && CDPATH="$tmp/cdp" run --name job-6 --at now+1min --cwd work --prompt-file "$prompt" >/dev/null 2>&1)
has_arg "--working-directory=$real" && ok "CDPATH does not redirect a relative --cwd" || bad "CDPATH cwd: $(tr '\n' ' ' <"$runlog")"

# The future check ignores the caller's TZ (OnCalendar is read in the manager's
# timezone). A wall-clock time one hour ago in the system zone is in the past; read
# in a zone far behind it (UTC-11) the same wall-clock time would be in the future.
fresh
past_wall="$(env -u TZ date -d '1 hour ago' +'%Y-%m-%d %H:%M')"
err="$(TZ=Pacific/Pago_Pago run --name job-7 --at "$past_wall" --cwd "$work" --prompt-file "$prompt" 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'not in the future' <<<"$err"; then ok "the future check ignores the caller's TZ"
else bad "TZ check rc=$rc err=$err"; fi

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
b; refused "now+ with a bare number (seconds)" "no unit" --name job-3 --at now+30 --cwd "$work" --prompt-file "$prompt"
b; refused "now+ with a bad duration" "systemd duration" --name job-3 --at now+abc --cwd "$work" --prompt-file "$prompt"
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
mkdir -p "$tmp/nogit"
b; refused "a --cwd outside git" "git checkout" --name job-3 --at now+1min --cwd "$tmp/nogit" --prompt-file "$prompt"
b; refused "--branch without --delegate" "only used with --delegate" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt" --branch feat/x
b; refused "--delegate without --branch" "needs --branch" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt" --delegate
b; refused "an invalid --branch" "valid branch" --name job-3 --at now+1min --cwd "$work" --prompt-file "$prompt" --delegate --branch '-x'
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

# --- missing launcher / claude on PATH --------------------------------------------
noclaude="$tmp/noclaude"; mkdir -p "$noclaude"
for t in date wc mktemp cp mkdir chmod cat rm tr grep awk git; do
  ln -s "$(command -v "$t")" "$noclaude/$t" 2>/dev/null
done
ln -sf "$stubbin/systemd-analyze" "$noclaude/systemd-analyze"; ln -sf "$(command -v env)" "$noclaude/env"; ln -sf "$(command -v dirname)" "$noclaude/dirname"; ln -sf "$BASH" "$noclaude/bash"
ln -sf "$stubbin/systemd-run" "$noclaude/systemd-run"; ln -sf "$stubbin/systemctl" "$noclaude/systemctl"
fresh
err="$(PATH="$noclaude" "$BASH" "$src" "${base[@]}" 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'claude-spinoff is not on PATH' <<<"$err" && [ ! -s "$runlog" ] && [ "$(files_in_state)" = 0 ]; then
  ok "a PATH without claude-spinoff is refused"
else bad "no-spinoff rc=$rc err=$err"; fi
ln -sf "$stubbin/claude-spinoff" "$noclaude/claude-spinoff"
fresh
err="$(PATH="$noclaude" "$BASH" "$src" "${base[@]}" 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'claude CLI is not on PATH' <<<"$err" && [ ! -s "$runlog" ] && [ "$(files_in_state)" = 0 ]; then
  ok "a PATH without claude is refused"
else bad "no-claude rc=$rc err=$err"; fi
fresh
err="$(PATH="$noclaude" "$BASH" "$src" "${base[@]}" --delegate --branch feat/x 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q 'claude-worktree is not on PATH' <<<"$err" && [ ! -s "$runlog" ]; then
  ok "--delegate with a PATH without claude-worktree is refused"
else bad "no-worktree rc=$rc err=$err"; fi

# --- --delegate ----------------------------------------------------------------------
# The test shell stands in for the calling session: its pid is an ancestor of the
# script, so a roster entry for $$ is what resolution must find.
roster="$tmp/roster.json"
cat >"$roster" <<EOF
[{"pid":1,"name":"not-me","sessionId":"00000000-0000-0000-0000-000000000000"},
 {"pid":$$,"name":"parent-x","sessionId":"aaaaaaaa-1111-2222-3333-444444444444","kind":"interactive"}]
EOF
fresh
out="$(STUB_ROSTER="$roster" run --name job-d --at now+1min --cwd "$work" --prompt-file "$prompt" \
  --delegate --branch feat/foo --model sonnet 2>&1)"; rc=$?
gen="$(tail -n1 "$runlog")"
if [ "$rc" -eq 0 ] && has_arg '--description=job-d (claude-worktree)' && has_arg KillMode=process \
   && has_arg --timer-property=RemainAfterElapse=no && grep -qF 'delegate of parent-x' <<<"$out"; then
  ok "--delegate registers with the same fixed properties and names the resolved caller"
else bad "delegate rc=$rc out=$out argv=$(tr '\n' ' ' <"$runlog")"; fi
if [ -x "$gen" ]; then
  PATH="$stubbin:$PATH" "$gen"; grc=$?
  mapfile -d '' got <"$launch_argv"
  exp=(claude-worktree --model sonnet --delegator parent-x:aaaaaaaa-1111-2222-3333-444444444444 job-d -b feat/foo -- "do nothing and exit")
  if [ "$grc" -eq 0 ] && [ "${got[*]}" = "${exp[*]}" ] && [ "${#got[@]}" -eq "${#exp[@]}" ]; then
    ok "the delegate script runs claude-worktree with --delegator <name>:<sid>, the name, -b and the prompt"
  else bad "delegate argv: ${got[*]}"; fi
  grep -qF "exec $stubbin/claude-worktree " "$gen" && ok "the delegate script execs claude-worktree by its absolute path" \
    || bad "delegate exec line: $(tail -n1 "$gen")"
else bad "no delegate script"; fi

# The caller's name and the branch are free text to the shell: the generated script
# must pass each as one argument and never evaluate it.
fresh
evil_name="my sess \$(touch $tmp/PWNED) \`touch $tmp/PWNED2\` it's: x"
evil_branch='feat/$(x)`y`'
jq -n --arg n "$evil_name" --argjson p "$$" '[{pid:$p,name:$n,sessionId:"aaaa-1111"}]' >"$tmp/r-evil.json"
STUB_ROSTER="$tmp/r-evil.json" run --name job-q --at now+1min --cwd "$work" --prompt-file "$prompt" \
  --delegate --branch "$evil_branch" >/dev/null 2>&1; rc=$?
gen="$(tail -n1 "$runlog")"
if [ "$rc" -eq 0 ] && [ -x "$gen" ]; then
  PATH="$stubbin:$PATH" "$gen"; grc=$?
  mapfile -d '' got <"$launch_argv"
  if [ "$grc" -eq 0 ] && [ "${#got[@]}" -eq 10 ] && [ "${got[4]}" = "$evil_name:aaaa-1111" ] \
     && [ "${got[6]}" = -b ] && [ "${got[7]}" = "$evil_branch" ] \
     && [ ! -e "$tmp/PWNED" ] && [ ! -e "$tmp/PWNED2" ]; then
    ok "the delegate script passes the caller name and the branch as single, unevaluated arguments"
  else bad "quoting n=${#got[@]} got=${got[*]} rc=$grc"; fi
else bad "quoting registration rc=$rc"; fi

delegate_refused() { # <label> <roster file> <stderr fragment>
  local err rc
  fresh
  err="$(STUB_ROSTER="$2" run --name job-d --at now+1min --cwd "$work" --prompt-file "$prompt" \
    --delegate --branch feat/foo 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "$3" <<<"$err" && [ ! -s "$runlog" ] \
     && [ "$(files_in_state)" = 0 ]; then ok "--delegate with $1 is refused ($3)"
  else bad "--delegate with $1 rc=$rc err=$err"; fi
}
echo '[]' >"$tmp/r-empty.json"
printf '[{"pid":1,"name":"init-only","sessionId":"aaaa"}]' >"$tmp/r-other.json"
printf '[{"pid":%s,"sessionId":"aaaa"}]' "$$" >"$tmp/r-noname.json"
printf '[{"pid":%s,"name":"no-sid"}]' "$$" >"$tmp/r-nosid.json"
printf '[{"pid":%s,"name":"bad-sid","sessionId":"a:b"}]' "$$" >"$tmp/r-colonsid.json"
printf 'not json' >"$tmp/r-bad.json"
delegate_refused "an empty roster" "$tmp/r-empty.json" "no ancestor of this process"
delegate_refused "no ancestor in the roster" "$tmp/r-other.json" "no ancestor of this process"
delegate_refused "a nameless ancestor entry" "$tmp/r-noname.json" "no ancestor of this process"
delegate_refused "an ancestor entry without a sessionId" "$tmp/r-nosid.json" "has no sessionId"
delegate_refused "a sessionId holding ':'" "$tmp/r-colonsid.json" "unexpected session id"
delegate_refused "a non-JSON roster" "$tmp/r-bad.json" "could not parse"
delegate_refused "a roster that printed nothing" "/dev/null" "printed nothing"
fresh
err="$(STUB_AGENTS_FAIL=1 STUB_ROSTER="$roster" run --name job-d --at now+1min --cwd "$work" --prompt-file "$prompt" \
  --delegate --branch feat/foo 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q "'claude agents --json' failed: agents boom" <<<"$err" && [ ! -s "$runlog" ]; then
  ok "--delegate with a failing 'claude agents' reports the failure and its stderr"
else bad "agents-fail rc=$rc err=$err"; fi

# The worktree directory and the branch are checked at registration.
delegate_conflict() { # <label> <stderr fragment> <name> <branch>
  local err rc
  fresh
  err="$(STUB_ROSTER="$roster" run --name "$3" --at now+1min --cwd "$work" --prompt-file "$prompt" \
    --delegate --branch "$4" 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" -eq 1 ] && grep -qF -- "$2" <<<"$err" && [ ! -s "$runlog" ] && [ "$(files_in_state)" = 0 ]; then
    ok "--delegate with $1 is refused"
  else bad "--delegate with $1 rc=$rc err=$err"; fi
}
git -C "$work" -c user.email=t@example.com -c user.name=t commit -q --allow-empty -m init
git -C "$work" branch feat/taken
git -C "$work" worktree add -q "$tmp/other-wt" feat/taken
delegate_conflict "a branch checked out in another worktree" "already checked out" job-d feat/taken
mkdir -p "$work/.worktrees/job-e"
delegate_conflict "an existing .worktrees/<name>" "already exists" job-e feat/free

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
  ok "a systemd-run failure with no unit left exits 3, skips confirmation and removes the generated files"
else bad "run-fail rc=$rc files=$(files_in_state) ctl=$(tr '\n' ';' <"$ctllog") err=$err"; fi

fresh
err="$(STUB_RUN_FAIL=7 STUB_RUN_LEAVES_UNIT=1 run "${base[@]}" 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 2 ] && [ "$(files_in_state)" -eq 2 ] && grep -q 'systemd-run failed (exit 7)' <<<"$err" \
   && grep -q 'files generated by this call were kept' <<<"$err"; then
  ok "a systemd-run failure that left a unit loaded exits 2 and keeps the files the timer needs"
else bad "run-fail-loaded rc=$rc files=$(files_in_state) err=$err"; fi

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
