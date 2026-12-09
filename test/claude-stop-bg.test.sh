#!/usr/bin/env bash
# Functional tests for claude-stop-bg. PATH stubs stand in for the `claude` CLI
# (`agents --json` prints a fixture roster, `stop` records its argv) and for
# `claude-queue` (`done` records its argv), and CLAUDE_QUEUE_DB points at a
# temp path, so no real session is stopped and the real ledger is never read
# or written. The guard can be exercised exhaustively.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src="$here/../bin/claude-stop-bg"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

stubbin="$tmp/stubbin"
mkdir -p "$stubbin"
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
# Both calls record the CLAUDE_CONFIG_DIR they saw, so a case can assert what
# environment reached claude.
[ -n "${CLAUDE_STUB_ENVLOG:-}" ] && printf '%s %s\n' "$1" "${CLAUDE_CONFIG_DIR:-UNSET}" >>"$CLAUDE_STUB_ENVLOG"
case "$1" in
  agents) cat "$CLAUDE_STUB_ROSTER" ;;
  stop)   printf '%s\n' "$2" >"$CLAUDE_STUB_STOPLOG"
          if [ -n "${CLAUDE_STUB_ORDERLOG:-}" ]; then echo stop >>"$CLAUDE_STUB_ORDERLOG"; fi ;;
  *)      exit 1 ;;
esac
EOF
chmod +x "$stubbin/claude"

# claude-queue stub: records `done <id>`, so a case can assert whether the work
# was marked done and in what order relative to the stop.
cat >"$stubbin/claude-queue" <<'EOF'
#!/usr/bin/env bash
[ "$1" = done ] || exit 2
printf '%s\n' "$2" >>"$CLAUDE_STUB_DONELOG"
if [ -n "${CLAUDE_STUB_ORDERLOG:-}" ]; then echo done >>"$CLAUDE_STUB_ORDERLOG"; fi
EOF
chmod +x "$stubbin/claude-queue"
donelog="$tmp/done.log"
: >"$donelog"
export CLAUDE_STUB_DONELOG="$donelog"
# Every run reads this ledger path, which does not exist unless a case creates
# it, so the real ~/.claude/session-queue.db is never consulted.
export CLAUDE_QUEUE_DB="$tmp/none.db"

roster="$tmp/roster.json"
cat >"$roster" <<'EOF'
[
  {"pid":111,"cwd":"/w/a","kind":"background","sessionId":"aaaaaaaa-1111-2222-3333-444444444444","status":"idle"},
  {"pid":222,"cwd":"/w/b","kind":"interactive","sessionId":"bbbbbbbb-1111-2222-3333-444444444444","name":"dotrc-32","status":"busy"}
]
EOF

stoplog="$tmp/stop.log"
run() { PATH="$stubbin:$PATH" CLAUDE_STUB_ROSTER="$roster" CLAUDE_STUB_STOPLOG="$stoplog" "$src" "$@"; }

# background session -> marked done, then stopped, and the SHORT id is what
# reaches both. Done comes first: the stop's SessionEnd (reason "other") is the
# one a reboot sends too, so the ledger keeps the session open unless the done
# mark is already there.
orderlog="$tmp/order.log"
: >"$stoplog"; : >"$donelog"; : >"$orderlog"
CLAUDE_STUB_ORDERLOG="$orderlog" run aaaaaaaa >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$stoplog")" = "aaaaaaaa" ] && [ "$(cat "$donelog")" = "aaaaaaaa" ] \
   && [ "$(tr '\n' ' ' <"$orderlog")" = "done stop " ]; then
  echo "ok: background session is marked done, then stopped, by short id"
else echo "FAIL: background stop rc=$rc stoplog=$(cat "$stoplog") donelog=$(cat "$donelog") order=$(cat "$orderlog")"; fail=1; fi

# A failing done mark: the running path still stops the session but ends
# non-zero and says it was not marked; the not-running path has only the mark to
# do, so it ends non-zero and never claims "marked done".
failbin="$tmp/failbin"; mkdir -p "$failbin"
printf '#!/usr/bin/env bash\nexit 1\n' >"$failbin/claude-queue"; chmod +x "$failbin/claude-queue"
: >"$stoplog"
out="$(PATH="$failbin:$stubbin:$PATH" CLAUDE_STUB_ROSTER="$roster" CLAUDE_STUB_STOPLOG="$stoplog" "$src" aaaaaaaa 2>&1)"; rc=$?
if [ "$rc" -eq 3 ] && [ "$(cat "$stoplog")" = "aaaaaaaa" ] && grep -qF 'NOT marked done' <<<"$out"; then
  echo "ok: a failed done mark still stops the session but exits non-zero"
else echo "FAIL: failed mark on running session rc=$rc out=$out"; fail=1; fi

# interactive session -> refused. This is the whole reason the wrapper exists:
# a broad `claude stop *` grant would let an agent kill the user's own session.
# A refusal writes no done mark either.
: >"$stoplog"; : >"$donelog"
out="$(run bbbbbbbb 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ] && [ ! -s "$donelog" ] \
   && grep -qF 'refusing to stop a interactive session' <<<"$out"; then
  echo "ok: interactive session is refused, reaching neither claude stop nor the done mark"
else echo "FAIL: interactive not refused rc=$rc out=$out donelog=$(cat "$donelog")"; fail=1; fi

# Not running, and no ledger to check its kind against -> refused: an
# unreadable ledger is no evidence the session is a background one.
: >"$stoplog"; : >"$donelog"
run cccccccc >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ] && [ ! -s "$donelog" ]; then
  echo "ok: an id not running and not checkable against the ledger is refused"
else echo "FAIL: unchecked id accepted rc=$rc"; fail=1; fi

# Malformed ids must be rejected before any roster lookup: a full UUID is the
# realistic mistake (claude attach/stop only accept the 8-char form).
: >"$stoplog"
run aaaaaaaa-1111-2222-3333-444444444444 >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ]; then
  echo "ok: full UUID is rejected as not a short id"
else echo "FAIL: full UUID accepted rc=$rc"; fail=1; fi

# No argument -> usage error. Same shape as the other refusal cases (reset the
# stoplog, assert it stays empty) so this case proves `claude stop` was never
# reached, not just that the exit code is nonzero.
: >"$stoplog"
run >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ]; then
  echo "ok: missing argument is rejected"
else echo "FAIL: missing argument accepted rc=$rc"; fail=1; fi

# Too many arguments -> usage error. [ $# -eq 1 ] is what stops a caller from
# smuggling extra flags (e.g. --force) past this wrapper into `claude stop`.
: >"$stoplog"
run aaaaaaaa --force >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ]; then
  echo "ok: extra arguments are rejected"
else echo "FAIL: extra arguments accepted rc=$rc stoplog=$(cat "$stoplog")"; fail=1; fi

# Missing `claude` CLI -> refused with a diagnostic message, not a silent
# non-zero exit. PATH here has jq but no claude (real or stub), so the
# roster-fetch step must fail loudly.
noclaude="$tmp/noclaude"
mkdir -p "$noclaude"
ln -s "$(command -v bash)" "$noclaude/bash"
ln -s "$(command -v jq)" "$noclaude/jq"
out="$(PATH="$noclaude" "$src" aaaaaaaa 2>&1)"; rc=$?
# Pinned to the exact guard message rather than a loose 'claude' substring: every
# diagnostic this script prints is prefixed "claude-stop-bg:", so a loose match
# would also pass if a *different* guard (e.g. the jq one) fired instead.
if [ "$rc" -ne 0 ] && [ -n "$out" ] && grep -qF 'the claude CLI is required' <<<"$out"; then
  echo "ok: missing claude CLI is refused with a diagnostic message"
else echo "FAIL: missing claude CLI rc=$rc out=$out"; fail=1; fi

# Missing `jq` -> refused with a diagnostic message. PATH here has claude (the
# stub, so the claude-CLI guard passes) but no jq, so the jq guard must be the
# one that fires. The stub claude script itself uses `cat` to print the
# fixture roster, so `cat` is symlinked in too even though this guard fires
# before `claude agents` is ever invoked -- keeping the stub runnable if that
# ordering ever changes is cheap insurance.
nojq="$tmp/nojq"
mkdir -p "$nojq"
ln -s "$(command -v bash)" "$nojq/bash"
ln -s "$(command -v cat)" "$nojq/cat"
cp "$stubbin/claude" "$nojq/claude"
chmod +x "$nojq/claude"
: >"$stoplog"
out="$(PATH="$nojq" CLAUDE_STUB_ROSTER="$roster" CLAUDE_STUB_STOPLOG="$stoplog" "$src" aaaaaaaa 2>&1)"; rc=$?
# Pinned to the exact guard message (not a loose 'jq' substring) for the same
# reason as the missing-claude case: a loose match would also pass if a
# *different* guard fired instead, losing the discriminating power.
if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ] && grep -qF 'jq is required to verify the session kind' <<<"$out"; then
  echo "ok: missing jq is refused with a diagnostic message"
else echo "FAIL: missing jq rc=$rc out=$out"; fail=1; fi

# Two roster entries sharing the prefix are ambiguous -> refuse rather than
# guess, since stopping the wrong session is unrecoverable.
cat >"$tmp/dup.json" <<'EOF'
[
  {"pid":111,"cwd":"/w/a","kind":"background","sessionId":"dddddddd-1111-2222-3333-444444444444","status":"idle"},
  {"pid":333,"cwd":"/w/c","kind":"background","sessionId":"dddddddd-9999-2222-3333-444444444444","status":"idle"}
]
EOF
: >"$stoplog"
PATH="$stubbin:$PATH" CLAUDE_STUB_ROSTER="$tmp/dup.json" CLAUDE_STUB_STOPLOG="$stoplog" \
  "$src" dddddddd >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ]; then
  echo "ok: ambiguous short id is refused"
else echo "FAIL: ambiguous id accepted rc=$rc"; fail=1; fi

# --- inherited config dir ----------------------------------------------------
#
# The roster read and the stop run with the caller's environment as is:
# CLAUDE_CONFIG_DIR, set or not, reaches claude unchanged, even when the ledger
# holds a row for the session.

envlog="$tmp/env.log"
runenv() {
  PATH="$stubbin:$PATH" CLAUDE_STUB_ROSTER="$roster" CLAUDE_STUB_STOPLOG="$stoplog" \
    CLAUDE_STUB_ENVLOG="$envlog" HOME="$tmp" "$src" "$@"
}

: >"$stoplog"; : >"$envlog"
CLAUDE_CONFIG_DIR="$tmp/.claude" runenv aaaaaaaa >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$stoplog")" = "aaaaaaaa" ] \
   && [ "$(cat "$envlog")" = "agents $tmp/.claude"$'\n'"stop $tmp/.claude" ]; then
  echo "ok: an inherited CLAUDE_CONFIG_DIR reaches both claude calls unchanged"
else echo "FAIL: inherited CLAUDE_CONFIG_DIR not passed through rc=$rc envlog=$(cat "$envlog")"; fail=1; fi

if command -v sqlite3 >/dev/null 2>&1; then
  cqdb="$tmp/queue.db"
  sqlite3 "$cqdb" "
    CREATE TABLE sessions (session_id TEXT PRIMARY KEY, config_dir TEXT);
    INSERT INTO sessions VALUES ('aaaaaaaa-1111-2222-3333-444444444444', '$tmp/.claude-other');
  "
  : >"$stoplog"; : >"$envlog"
  CLAUDE_CONFIG_DIR="$tmp/.claude-inherited" CLAUDE_QUEUE_DB="$cqdb" runenv aaaaaaaa >/dev/null 2>&1; rc=$?
  if [ "$rc" -eq 0 ] && [ "$(cat "$stoplog")" = "aaaaaaaa" ] \
     && [ "$(cat "$envlog")" = "agents $tmp/.claude-inherited"$'\n'"stop $tmp/.claude-inherited" ]; then
    echo "ok: a config_dir recorded in the ledger does not redirect the claude calls"
  else echo "FAIL: ledger config_dir applied rc=$rc envlog=$(cat "$envlog")"; fail=1; fi
fi

: >"$stoplog"; : >"$envlog"
(unset CLAUDE_CONFIG_DIR; runenv aaaaaaaa >/dev/null 2>&1)
if [ "$(cat "$envlog")" = "agents UNSET"$'\n'"stop UNSET" ]; then
  echo "ok: an unset CLAUDE_CONFIG_DIR stays unset"
else echo "FAIL: CLAUDE_CONFIG_DIR was set: $(cat "$envlog")"; fail=1; fi

# --- sessions that are no longer running --------------------------------------
#
# A delegate whose process already ended (it timed out, the host went down) is
# not in the roster, but its work is still open in the ledger. Whether it may be
# closed is decided by the kind the ledger recorded, since the roster has none.

if command -v sqlite3 >/dev/null 2>&1; then
  kdb="$tmp/kind.db"
  sqlite3 "$kdb" "
    CREATE TABLE sessions (session_id TEXT PRIMARY KEY, config_dir TEXT, kind TEXT, transcript_path TEXT);
    INSERT INTO sessions VALUES ('11111111-1111-2222-3333-444444444444', NULL, 'background', '$HOME/.claude/projects/-w-a/11.jsonl');
    INSERT INTO sessions VALUES ('22222222-1111-2222-3333-444444444444', NULL, 'interactive', NULL);
    INSERT INTO sessions VALUES ('33333333-1111-2222-3333-444444444444', NULL, NULL, NULL);
    INSERT INTO sessions VALUES ('55555555-1111-2222-3333-444444444444', NULL, 'background', '$tmp/.claude-other/projects/-w-a/55.jsonl');
    INSERT INTO sessions VALUES ('66666666-1111-2222-3333-444444444444', NULL, 'background', NULL);
  "
  runk() { CLAUDE_QUEUE_DB="$kdb" run "$@"; }

  : >"$stoplog"; : >"$donelog"
  out="$(runk 11111111 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && [ ! -s "$stoplog" ] && [ "$(cat "$donelog")" = "11111111" ]; then
    echo "ok: a background session no longer running is marked done without a stop"
  else echo "FAIL: gone background rc=$rc out=$out donelog=$(cat "$donelog")"; fail=1; fi

  # A background row whose transcript is under another config dir may be
  # running there, out of this roster's sight: marking it done would leave the
  # process with nothing to stop it. Refused, nothing written.
  : >"$stoplog"; : >"$donelog"
  out="$(runk 55555555 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ] && [ ! -s "$donelog" ] \
     && grep -qF 'recorded under another config dir; not marking it done' <<<"$out"; then
    echo "ok: a background row recorded under another config dir is refused, done not written"
  else echo "FAIL: foreign-dir background rc=$rc out=$out donelog=$(cat "$donelog")"; fail=1; fi

  # No transcript recorded: no evidence of another dir, so the mark proceeds.
  : >"$stoplog"; : >"$donelog"
  out="$(runk 66666666 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && [ "$(cat "$donelog")" = "66666666" ]; then
    echo "ok: a background row with no transcript path is marked done"
  else echo "FAIL: no-transcript background rc=$rc out=$out"; fail=1; fi

  # The done mark fails (claude-queue exits 1): the mark is this path's only
  # effect, so it must end non-zero and must not claim "marked done".
  : >"$stoplog"
  out="$(PATH="$failbin:$stubbin:$PATH" CLAUDE_STUB_ROSTER="$roster" CLAUDE_STUB_STOPLOG="$stoplog" CLAUDE_QUEUE_DB="$kdb" "$src" 11111111 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && ! grep -qF 'is not running; marked done' <<<"$out"; then
    echo "ok: a gone session whose done mark fails exits non-zero without claiming it was marked"
  else echo "FAIL: failed mark on gone session rc=$rc out=$out"; fail=1; fi

  # The case the wrapper's grant must not cover: the user's own interactive
  # session, gone after a reboot. Closing it would drop their WIP from the list.
  # A row with no kind recorded is read as interactive.
  for sid in 22222222 33333333; do
    : >"$stoplog"; : >"$donelog"
    out="$(runk "$sid" 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] && [ ! -s "$stoplog" ] && [ ! -s "$donelog" ] \
       && grep -qF 'refusing to stop a interactive session' <<<"$out"; then
      echo "ok: a gone session the ledger records as interactive ($sid) is refused, done not written"
    else echo "FAIL: gone interactive $sid rc=$rc out=$out donelog=$(cat "$donelog")"; fail=1; fi
  done

  : >"$stoplog"; : >"$donelog"
  out="$(runk 44444444 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && [ ! -s "$stoplog" ] && [ ! -s "$donelog" ] && grep -qF 'nothing to do' <<<"$out"; then
    echo "ok: an id neither running nor in the ledger is a reported no-op"
  else echo "FAIL: unknown id rc=$rc out=$out"; fail=1; fi

  # --- multi-agent: delegated agy sessions ------------------------------------
  agydb="$tmp/agy.db"
  agyapp="$tmp/agy-app"
  mkdir -p "$agyapp/presence"
  sqlite3 "$agydb" "
    CREATE TABLE sessions (
      session_id TEXT PRIMARY KEY,
      agent TEXT NOT NULL DEFAULT 'claude',
      config_dir TEXT,
      kind TEXT,
      transcript_path TEXT
    );
    CREATE TABLE session_links (
      child_short TEXT PRIMARY KEY,
      parent_session_id TEXT NOT NULL,
      repo TEXT,
      branch TEXT,
      pr INTEGER,
      created_at INTEGER NOT NULL DEFAULT 0
    );
    INSERT INTO sessions VALUES ('aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001', 'agy', NULL, 'interactive', NULL);
    INSERT INTO sessions VALUES ('bbbb2222-cccc-4ddd-8eee-ffffffff0002', 'agy', NULL, 'interactive', NULL);
    INSERT INTO sessions VALUES ('cccc3333-dddd-4eee-8fff-aaaaaaaa0003', 'agy', NULL, 'interactive', NULL);
    INSERT INTO sessions VALUES ('dddd4444-eeee-4fff-8000-bbbbbbbb0004', 'claude', NULL, 'background', NULL);
    INSERT INTO sessions VALUES ('dddd4444-ffff-4000-8111-cccccccc0005', 'agy', NULL, 'interactive', NULL);
    INSERT INTO session_links(child_short, parent_session_id) VALUES ('aaaa1111', 'parent-0001');
    INSERT INTO session_links(child_short, parent_session_id) VALUES ('bbbb2222', 'parent-0001');
  "
  # 1. Running delegated agy session: marked done and terminated via SIGTERM,
  #    even on a host without the `claude` CLI on PATH.
  fakeproc="$tmp/fakeproc"
  sleep 60 &
  agy_live_pid=$!
  mkdir -p "$fakeproc/$agy_live_pid/fd"
  printf 'agy\n' >"$fakeproc/$agy_live_pid/comm"
  ln -s "$agyapp/presence/aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001.lock" "$fakeproc/$agy_live_pid/fd/3"
  agyonlybin="$tmp/agyonlybin"
  mkdir -p "$agyonlybin"
  for c in bash sqlite3 readlink dirname grep sleep; do ln -sf "$(command -v "$c")" "$agyonlybin/$c"; done
  cp "$stubbin/claude-queue" "$agyonlybin/agent-queue"
  chmod +x "$agyonlybin/agent-queue"
  : >"$donelog"
  out="$(PATH="$agyonlybin" AGENT_QUEUE_DB="$agydb" ANTIGRAVITY_APP_DATA_DIR="$agyapp" \
    AGENT_STOP_BG_PROC_ROOT="$fakeproc" AGENT_STOP_BG_STOP_TIMEOUT=3 \
    "$here/../bin/agent-stop-bg" aaaa1111 2>&1)"; rc=$?
  wait "$agy_live_pid" 2>/dev/null || true
  if [ "$rc" -eq 0 ] && [ "$(cat "$donelog")" = "aaaa1111" ] && ! kill -0 "$agy_live_pid" 2>/dev/null; then
    echo "ok: delegated running agy session is marked done and stopped via SIGTERM without claude CLI"
  else
    kill -9 "$agy_live_pid" 2>/dev/null || true
    echo "FAIL: running delegated agy rc=$rc out=$out donelog=$(cat "$donelog")"; fail=1
  fi

  # 2. Gone delegated agy session (no live process): marked done and exit 0.
  : >"$donelog"
  out="$(PATH="$agyonlybin" AGENT_QUEUE_DB="$agydb" ANTIGRAVITY_APP_DATA_DIR="$agyapp" \
    AGENT_STOP_BG_PROC_ROOT="$fakeproc" \
    "$here/../bin/agent-stop-bg" bbbb2222 2>&1)"; rc=$?
  if [ "$rc" -eq 0 ] && [ "$(cat "$donelog")" = "bbbb2222" ] && grep -qF 'is not running; marked done' <<<"$out"; then
    echo "ok: delegated gone agy session is marked done"
  else echo "FAIL: gone delegated agy rc=$rc out=$out donelog=$(cat "$donelog")"; fail=1; fi

  # 3. Non-delegated (human) interactive agy session: MUST be refused, leaving
  #    both the live process and queue DB untouched.
  sleep 60 &
  agy_human_pid=$!
  mkdir -p "$fakeproc/$agy_human_pid/fd"
  printf 'agy\n' >"$fakeproc/$agy_human_pid/comm"
  ln -s "$agyapp/presence/cccc3333-dddd-4eee-8fff-aaaaaaaa0003.lock" "$fakeproc/$agy_human_pid/fd/3"
  : >"$donelog"
  out="$(PATH="$agyonlybin" AGENT_QUEUE_DB="$agydb" ANTIGRAVITY_APP_DATA_DIR="$agyapp" \
    AGENT_STOP_BG_PROC_ROOT="$fakeproc" \
    "$here/../bin/agent-stop-bg" cccc3333 2>&1)"; rc=$?
  still_alive=0
  kill -0 "$agy_human_pid" 2>/dev/null && still_alive=1
  kill -9 "$agy_human_pid" 2>/dev/null || true
  wait "$agy_human_pid" 2>/dev/null || true
  if [ "$rc" -ne 0 ] && [ ! -s "$donelog" ] && [ "$still_alive" -eq 1 ] \
     && grep -qF 'refusing to stop a non-delegated agy session' <<<"$out"; then
    echo "ok: non-delegated human agy session is refused without killing or marking done"
  else echo "FAIL: non-delegated agy rc=$rc alive=$still_alive out=$out donelog=$(cat "$donelog")"; fail=1; fi

  # 4. Prefix matching both claude and agy rows: refused as ambiguous.
  : >"$donelog"
  out="$(PATH="$agyonlybin" AGENT_QUEUE_DB="$agydb" "$here/../bin/agent-stop-bg" dddd4444 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ] && [ ! -s "$donelog" ] && grep -qF 'more than one agent' <<<"$out"; then
    echo "ok: prefix matching both claude and agy is refused as ambiguous"
  else echo "FAIL: ambiguous agent prefix rc=$rc out=$out"; fail=1; fi

  # 5. Running delegated agy whose /proc fd target is symlink-resolved and has
  #    Linux's ` (deleted)` suffix is still found and terminated.
  agyapp_link="$tmp/agy-app-symlink"
  ln -s "$agyapp" "$agyapp_link"
  real_agyapp="$(readlink -f "$agyapp")"
  sleep 60 &
  agy_del_pid=$!
  mkdir -p "$fakeproc/$agy_del_pid/fd"
  printf 'agy\n' >"$fakeproc/$agy_del_pid/comm"
  ln -s "${real_agyapp}/presence/aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001.lock (deleted)" "$fakeproc/$agy_del_pid/fd/3"
  : >"$donelog"
  out="$(PATH="$agyonlybin" AGENT_QUEUE_DB="$agydb" ANTIGRAVITY_APP_DATA_DIR="$agyapp_link" \
    AGENT_STOP_BG_PROC_ROOT="$fakeproc" AGENT_STOP_BG_STOP_TIMEOUT=3 \
    "$here/../bin/agent-stop-bg" aaaa1111 2>&1)"; rc=$?
  wait "$agy_del_pid" 2>/dev/null || true
  if [ "$rc" -eq 0 ] && [ "$(cat "$donelog")" = "aaaa1111" ] && ! kill -0 "$agy_del_pid" 2>/dev/null; then
    echo "ok: delegated agy matched across symlinked app dir and ' (deleted)' fd suffix"
  else
    kill -9 "$agy_del_pid" 2>/dev/null || true
    echo "FAIL: symlink/deleted agy match rc=$rc out=$out"; fail=1
  fi
else
  echo "skip: sqlite3 not available; ledger kind checks not exercised"
fi

exit "$fail"
