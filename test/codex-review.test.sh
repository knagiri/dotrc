#!/usr/bin/env bash
# Tests for bin/codex-review. gh, mise and codex are PATH stubs: the codex stub
# records its argv and stdin and writes CODEX_STUB_OUT to the -o file; it never
# forwards to the real codex, so no review is ever sent anywhere and ~/.codex is
# never touched. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
bin="$here/../bin/codex-review"
fail=0

work="$(mktemp -d -p /tmp)"  # under /tmp: the prohibitions roots are fixed paths
trap 'sandbox_cleanup; rm -rf "$work"' EXIT
stub="$work/stub"; mkdir -p "$stub"
nocodex="$work/nocodex"; mkdir -p "$nocodex"

# gh stub: `pr diff` prints a diff, `pr view` prints the PR metadata JSON.
# GH_FAIL=1 makes every call fail; GH_FAIL_DIFF=1 only `pr diff`; GH_VIEW_NOSHA=1
# makes `pr view` print metadata without headRefOid; GH_DIFF_FILE=<file> makes
# `pr diff` print that file; GH_VIEW_NULL=1 makes
# `pr view` print `null`; GH_HEAD_SHA=<sha> sets the headRefOid it reports (default
# abc). The three modes below take a state file: `pr diff`
# creates it, and every `pr view` after that sees the change, so only a view
# that follows the diff is affected (a view moved before or after the diff
# changes the outcome). GH_VIEW_MOVE=<file> reports headRefOid "moved",
# GH_BASE_MOVE=<file> reports baseRefName "other", GH_VIEW_FAIL_AFTER=<file>
# makes `pr view` fail. GH_VIEW_MOVE_2ND is described at its use in the stub.
cat >"$stub/gh" <<'STUB'
#!/usr/bin/env bash
[ "${GH_FAIL:-0}" = 1 ] && { echo "HTTP 500" >&2; exit 1; }
[ "${GH_FAIL_DIFF:-0}" = 1 ] && [ "$1 $2" = "pr diff" ] && { echo "HTTP 500" >&2; exit 1; }
[ "${GH_VIEW_NOSHA:-0}" = 1 ] && [ "$1 $2" = "pr view" ] && { echo '{"title":"T"}'; exit 0; }
[ "${GH_VIEW_NULL:-0}" = 1 ] && [ "$1 $2" = "pr view" ] && { echo null; exit 0; }
if [ "$1 $2" = "pr diff" ]; then
  for f in "${GH_VIEW_MOVE:-}" "${GH_BASE_MOVE:-}" "${GH_VIEW_FAIL_AFTER:-}"; do
    [ -n "$f" ] && : >"$f"
  done
fi
sha="${GH_HEAD_SHA:-abc}"; base=main
if [ "$1 $2" = "pr view" ]; then
  [ -n "${GH_VIEW_MOVE:-}" ] && [ -e "$GH_VIEW_MOVE" ] && sha=moved
  [ -n "${GH_BASE_MOVE:-}" ] && [ -e "$GH_BASE_MOVE" ] && base=other
  [ -n "${GH_VIEW_FAIL_AFTER:-}" ] && [ -e "$GH_VIEW_FAIL_AFTER" ] && { echo "HTTP 502" >&2; exit 1; }
  # GH_VIEW_MOVE_2ND=<file>: the first `pr view` creates it, every later one reports "moved".
  if [ -n "${GH_VIEW_MOVE_2ND:-}" ]; then
    if [ -e "$GH_VIEW_MOVE_2ND" ]; then sha=moved; else : >"$GH_VIEW_MOVE_2ND"; fi
  fi
fi
case "$1 $2" in
  "pr diff") if [ -n "${GH_DIFF_FILE:-}" ]; then cat "$GH_DIFF_FILE"
             else printf '%s\n' 'diff --git a/x.sh b/x.sh' '+echo DIFF_MARKER' 'END-DATA-0000000000000000'; fi ;;
  "pr view") printf '{"title":"T","body":"BODY_MARKER","baseRefName":"%s","headRefOid":"%s"}\n' "$base" "$sha" ;;
  *) echo "unexpected gh call: $*" >&2; exit 99 ;;
esac
STUB
# mise stub: run the command after `--` in the -C dir, as mise exec does.
cat >"$stub/mise" <<'STUB'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
cd "${dir:-.}" && exec "$@"
STUB
# codex stub. `login status` exits CODEX_STUB_LOGIN_RC. `exec` appends its argv
# (one `[arg]` per line) to $CODEX_ARGS, copies stdin to $CODEX_STDIN, writes
# $CODEX_STUB_OUT to the file after -o, copies the file after --output-schema to
# $CODEX_SCHEMA, appends its cwd to $CODEX_PWD, prints a turn.completed event (or,
# with CODEX_STUB_ERROR set, an error and a turn.failed event carrying that
# message, as codex-cli 0.172.0 does), sleeps CODEX_STUB_SLEEP seconds and exits
# CODEX_STUB_RC. CODEX_STUB_EVENTS, if set, is printed verbatim (one event per
# line) instead of the error / turn.completed events; CODEX_STUB_STDERR, if set,
# is printed to stderr.
cat >"$stub/codex" <<'STUB'
#!/usr/bin/env bash
if [ "$1 ${2:-}" = "login status" ]; then exit "${CODEX_STUB_LOGIN_RC:-0}"; fi
# `sandbox` (the preflight) appends its argv to $CODEX_SANDBOX_ARGS, its cwd to
# $CODEX_SANDBOX_PWD and a "[sandbox]" line to $CODEX_ARGS (so the order of the
# two calls shows), prints CODEX_STUB_SANDBOX_ERR to stderr and exits
# CODEX_STUB_SANDBOX_RC. It also records its CODEX_HOME (and whether that is an
# empty dir) in $CODEX_SANDBOX_HOME. It runs the command after `--` only with
# CODEX_STUB_SANDBOX_EXEC=1: then every path argument that matches the
# regex CODEX_STUB_SANDBOX_HIDE is replaced by that path under /nonexistent-hidden (a
# profile that hides it), and the command's own exit status is the stub's.
if [ "$1" = sandbox ]; then
  printf '[%s]\n' "$@" >>"${CODEX_SANDBOX_ARGS:-/dev/null}"
  pwd >>"${CODEX_SANDBOX_PWD:-/dev/null}"
  echo '[sandbox]' >>"$CODEX_ARGS"
  if [ -d "${CODEX_HOME:-}" ] && [ -z "$(ls -A "$CODEX_HOME")" ]; then e=empty; else e=other; fi
  printf '%s %s\n' "${CODEX_HOME-unset}" "$e" >>"${CODEX_SANDBOX_HOME:-/dev/null}"
  [ -n "${CODEX_STUB_SANDBOX_ERR:-}" ] && printf '%s\n' "$CODEX_STUB_SANDBOX_ERR" >&2
  if [ "${CODEX_STUB_SANDBOX_EXEC:-0}" = 1 ]; then
    while [ "$1" != -- ]; do shift; done
    shift
    cmd=()
    for a in "$@"; do
      if [ "${#cmd[@]}" -ge 4 ] && [ -n "${CODEX_STUB_SANDBOX_HIDE:-}" ] && [[ "$a" =~ $CODEX_STUB_SANDBOX_HIDE ]]; then a="/nonexistent-hidden$a"; fi
      cmd+=("$a")
    done
    "${cmd[@]}"; exit $?
  fi
  exit "${CODEX_STUB_SANDBOX_RC:-0}"
fi
[ "$1" = exec ] || { echo "unexpected codex call: $*" >&2; exit 99; }
printf '[%s]\n' "$@" >>"$CODEX_ARGS"
pwd >>"$CODEX_PWD"
out=""
prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  [ "$prev" = "--output-schema" ] && [ -n "${CODEX_SCHEMA:-}" ] && cp "$a" "$CODEX_SCHEMA"
  prev="$a"
done
cat >"$CODEX_STDIN"
[ -n "$out" ] && printf '%s' "${CODEX_STUB_OUT-}" >"$out"
echo '{"type":"thread.started"}'
[ -n "${CODEX_STUB_STDERR:-}" ] && printf '%s\n' "$CODEX_STUB_STDERR" >&2
if [ -n "${CODEX_STUB_EVENTS:-}" ]; then
  printf '%s\n' "$CODEX_STUB_EVENTS"
elif [ -n "${CODEX_STUB_ERROR:-}" ]; then
  jq -cn --arg m "$CODEX_STUB_ERROR" '{type: "error", message: $m}, {type: "turn.failed", error: {message: $m}}'
elif [ "${CODEX_STUB_NO_USAGE:-0}" != 1 ]; then
  echo '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":4,"output_tokens":2}}'
fi
sleep "${CODEX_STUB_SLEEP:-0}"
exit "${CODEX_STUB_RC:-0}"
STUB
chmod +x "$stub/gh" "$stub/mise" "$stub/codex"
cp "$stub/gh" "$stub/mise" "$nocodex/"

# Two versions of the toolkit plugin; sort -V must pick 1.0.10 over 1.0.9 (plain sort would not).
plugins="$work/plugins"
for v in 1.0.9 1.0.10; do
  mkdir -p "$plugins/$v/agents"
  printf '%s\n' '---' 'name: code-reviewer' 'description: FRONTMATTER_MARKER' '---' '' "BODY_OF_$v" \
    >"$plugins/$v/agents/code-reviewer.md"
  printf '%s\n' '---' 'name: silent-failure-hunter' '---' "SFH_BODY_OF_$v" >"$plugins/$v/agents/silent-failure-hunter.md"
done

good='{"findings":[{"perspective":"code-reviewer","title":"t1","detail":"d1","severity_label":"Important","file":"x.sh","line":3,"confidence":0.8}]}'

# run <args...>: runs the wrapper with fresh logs; sets rc, out (stdout file).
run() {
  : >"$work/args"; : >"$work/pwd"; : >"$work/sbargs"; : >"$work/sbpwd"; rm -f "$work/stdin" "$work/schema" "$work/sbhome"
  out="$work/stdout"
  env CODEX_ARGS="$work/args" CODEX_STDIN="$work/stdin" CODEX_PWD="$work/pwd" CODEX_SCHEMA="$work/schema" \
    CODEX_SANDBOX_ARGS="$work/sbargs" CODEX_SANDBOX_PWD="$work/sbpwd" CODEX_SANDBOX_HOME="$work/sbhome" \
    CODEX_REVIEW_PLUGIN_ROOT="$plugins" PATH="$stub:$PATH" \
    timeout 60 "$bin" "$@" >"$out" 2>"$work/stderr"  # a regression that blocks (e.g. on a FIFO) fails instead of hanging
  rc=$?
}
ok() { echo "ok: $1"; }
ng() { echo "FAIL: $1 (rc=$rc stdout=$(cat "$out") stderr=$(cat "$work/stderr"))"; fail=1; }
codex_ran() { grep -qxF '[exec]' "$work/args"; }
# kind_is <kind>: the last stderr line is the failure line with that kind.
kind_is() { tail -n 1 "$work/stderr" | grep -q "^codex-review: failure: $1: "; }

run 42 code-simplifier
[ "$rc" = 1 ] && ! codex_ran && ok "code-simplifier is rejected" || ng "code-simplifier"

run 42 nonexistent
[ "$rc" = 1 ] && ! codex_ran && ok "unknown perspective is rejected" || ng "unknown perspective"

run abc code-reviewer
[ "$rc" = 1 ] && kind_is usage && ok "non-numeric PR is rejected" || ng "non-numeric PR"

# Malformed perspective lists are refused before anything runs.
for bad in "code-reviewer,,silent-failure-hunter" "code-reviewer," ",code-reviewer" \
    "code-reviewer, silent-failure-hunter" "code-reviewer,code-reviewer" "code-reviewer,code-simplifier" \
    "code-reviewer pr-test-analyzer"; do
  CODEX_STUB_OUT="$good" run 42 "$bad"
  [ "$rc" = 1 ] && ! codex_ran && kind_is usage && ok "perspective list '$bad' is rejected" || ng "perspective list '$bad'"
done

# A readable file really named `--sandbox` sits in the cwd (under /tmp, so only
# the -* rule can reject it).
flagdir="$work/flagdir"; mkdir -p "$flagdir"; printf 'x\n' >"$flagdir/--sandbox"
pushd "$flagdir" >/dev/null || exit 1
CODEX_STUB_OUT="$good" run 42 code-reviewer --sandbox
popd >/dev/null || exit 1
[ "$rc" = 1 ] && ! codex_ran && grep -qF 'flags are not accepted' "$work/stderr" \
  && ok "a flag in the prohibitions slot is rejected" || ng "flag passthrough"

run 42 code-reviewer "$work/prohib-x" extra
[ "$rc" = 1 ] && ! codex_ran && ok "four arguments are rejected" || ng "four arguments"

run 42 code-reviewer "$work/missing-file"
[ "$rc" = 1 ] && ! codex_ran && ok "unreadable prohibitions file is rejected" || ng "missing prohibitions file"

# A readable file outside the temp dirs (this test file itself, in the checkout)
# must not be shipped to codex.
CODEX_STUB_OUT="$good" run 42 code-reviewer "$here/codex-review.test.sh"
[ "$rc" = 1 ] && ! codex_ran && ok "prohibitions file outside the temp dirs is rejected" || ng "outside temp dir"
# TMPDIR / CLAUDE_JOB_DIR pointed at the file's dir do not widen the accepted roots.
TMPDIR="$here" CLAUDE_JOB_DIR="$here" CODEX_STUB_OUT="$good" run 42 code-reviewer "$here/codex-review.test.sh"
[ "$rc" = 1 ] && ! codex_ran && ok "TMPDIR / CLAUDE_JOB_DIR do not widen the accepted roots" || ng "env-widened roots"
# ~/.claude/jobs is a root of its own: the HOME here sits outside /tmp (otherwise
# the /tmp root would accept the file and the jobs root would go untested).
outhome="$(mktemp -d -p /var/tmp)"
trap 'sandbox_cleanup; rm -rf "$work" "$outhome"' EXIT
mkdir -p "$outhome/.claude/jobs/j1/tmp" "$outhome/.claude/jobs-x"
printf 'JOB_PROHIBITION\n' >"$outhome/.claude/jobs/j1/tmp/p"
printf 'SIBLING_PROHIBITION\n' >"$outhome/.claude/jobs-x/p"
HOME="$outhome" CODEX_STUB_OUT="$good" run 42 code-reviewer "$outhome/.claude/jobs/j1/tmp/p"
[ "$rc" = 0 ] && grep -qF JOB_PROHIBITION "$work/stdin" && ok "prohibitions under ~/.claude/jobs are accepted" || ng "job dir"
# A sibling that merely shares the root's name as a prefix is not under it.
HOME="$outhome" CODEX_STUB_OUT="$good" run 42 code-reviewer "$outhome/.claude/jobs-x/p"
[ "$rc" = 1 ] && ! codex_ran && ok "a sibling sharing the jobs root as a name prefix is rejected" || ng "prefix sibling"

# The jobs root is $HOME/.claude/jobs and does not follow CLAUDE_CONFIG_DIR: a
# file under <config>/jobs is rejected, while one under $HOME/.claude/jobs is still accepted.
mkdir -p "$outhome/cfg/jobs/x"
printf 'CFG_JOB_PROHIBITION\n' >"$outhome/cfg/jobs/x/p"
HOME="$outhome" CLAUDE_CONFIG_DIR="$outhome/cfg" CODEX_STUB_OUT="$good" run 42 code-reviewer "$outhome/cfg/jobs/x/p"
[ "$rc" = 1 ] && ! codex_ran && ok "<CLAUDE_CONFIG_DIR>/jobs is not an accepted root" || ng "config-dir jobs root"
HOME="$outhome" CLAUDE_CONFIG_DIR="$outhome/cfg" CODEX_STUB_OUT="$good" run 42 code-reviewer "$outhome/.claude/jobs/j1/tmp/p"
[ "$rc" = 0 ] && grep -qF JOB_PROHIBITION "$work/stdin" \
  && ok "\$HOME/.claude/jobs stays accepted with CLAUDE_CONFIG_DIR set" || ng "home jobs root with config dir"

# A symlink inside the temp dir pointing outside it is resolved first.
ln -s "$here/codex-review.test.sh" "$work/link-out"
CODEX_STUB_OUT="$good" run 42 code-reviewer "$work/link-out"
[ "$rc" = 1 ] && ! codex_ran && ok "symlink escaping the temp dir is rejected" || ng "symlink escape"

GH_FAIL=1 CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 2 ] && ! codex_ran && [ ! -s "$out" ] && ok "gh failure exits 2 without running codex" || ng "gh failure"
GH_FAIL_DIFF=1 CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 2 ] && ! codex_ran && [ ! -s "$out" ] && ok "gh pr diff failure alone exits 2 without running codex" || ng "diff failure"
GH_VIEW_NULL=1 CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 2 ] && ! codex_ran && [ ! -s "$out" ] && ok "non-object gh pr view output exits 2 without running codex" || ng "view null"

CODEX_STUB_OUT="$good" run 42 pr-test-analyzer
[ "$rc" = 3 ] && ! codex_ran && grep -qF "$plugins/1.0.10/agents/pr-test-analyzer.md" "$work/stderr" \
  && ok "missing agent definition exits 3 and names the path it looked at" || ng "missing definition"

# PATH without any codex at all: drop every entry holding one, so the real codex
# on this machine is neither found nor run.
nocodex_path="$nocodex"
IFS=: read -ra path_entries <<<"$PATH"
for e in "${path_entries[@]}"; do
  [ -n "$e" ] && [ -x "$e/codex" ] && continue
  nocodex_path="$nocodex_path:$e"
done
out="$work/stdout"
env CODEX_ARGS="$work/args" CODEX_STDIN="$work/stdin" CODEX_REVIEW_PLUGIN_ROOT="$plugins" \
  PATH="$nocodex_path" "$bin" 42 code-reviewer >"$out" 2>"$work/stderr"
rc=$?
[ "$rc" = 4 ] && [ ! -s "$out" ] && grep -qF 'not installed' "$work/stderr" \
  && ok "absent codex exits 4" || ng "absent codex"

CODEX_STUB_LOGIN_RC=1 CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 4 ] && ! codex_ran && grep -qF 'not logged in' "$work/stderr" \
  && ok "logged-out codex exits 4" || ng "logged out"

# Happy path.
CODEX_STUB_OUT="$good" run 42 code-reviewer
if [ "$rc" = 0 ] \
  && jq -e '.perspectives == ["code-reviewer"]' "$out" >/dev/null \
  && jq -e --argjson g "$good" '.findings == $g.findings' "$out" >/dev/null \
  && jq -e '.usage == {"input_tokens":10,"cached_input_tokens":4,"output_tokens":2}' "$out" >/dev/null; then
  ok "success prints perspectives, findings and usage"
else ng "success output"; fi
[ "$(jq -r 'keys | join(",")' "$out")" = "findings,head_sha,perspectives,pr,since,trace,usage,variant" ] \
  && ok "success output has exactly the documented keys" || ng "output keys"

# Several perspectives go into one codex exec: one run, every definition under its
# own heading, the schema narrowed to the requested perspectives.
two='{"findings":[{"perspective":"code-reviewer","title":"a","detail":"d","severity_label":"Important","file":"x","line":1,"confidence":0.5},{"perspective":"silent-failure-hunter","title":"b","detail":"d","severity_label":"HIGH","file":"x","line":null,"confidence":0.5}]}'
CODEX_STUB_OUT="$two" run 42 silent-failure-hunter,code-reviewer
if [ "$rc" = 0 ] && [ "$(grep -cxF '[exec]' "$work/args")" = 1 ] \
  && jq -e '.perspectives == ["silent-failure-hunter", "code-reviewer"] and ([.findings[].perspective] == ["code-reviewer", "silent-failure-hunter"])' "$out" >/dev/null; then
  ok "several perspectives run in one codex exec and keep the requested order"
else ng "multi-perspective run"; fi
if grep -qxF '### Perspective: silent-failure-hunter' "$work/stdin" && grep -qxF '### Perspective: code-reviewer' "$work/stdin" \
  && grep -qxF 'SFH_BODY_OF_1.0.10' "$work/stdin" && grep -qxF 'BODY_OF_1.0.10' "$work/stdin" \
  && grep -qF 'from these perspectives: silent-failure-hunter, code-reviewer.' "$work/stdin" \
  && [ "$(grep -n -m1 -xF 'SFH_BODY_OF_1.0.10' "$work/stdin" | cut -d: -f1)" -lt "$(grep -n -m1 -xF '### Perspective: code-reviewer' "$work/stdin" | cut -d: -f1)" ]; then
  ok "the prompt holds each definition under its own heading"
else ng "multi-perspective prompt: $(cat "$work/stdin")"; fi
jq -e '.properties.findings.items.properties.perspective.enum == ["silent-failure-hunter", "code-reviewer"]
    and (.properties.findings.items.required | index("perspective"))' "$work/schema" >/dev/null 2>&1 \
  && ok "codex gets a schema whose perspective enum is the requested list" || ng "narrowed schema: $(cat "$work/schema")"
# A finding under a perspective that was not requested, or without one, is a schema failure.
CODEX_STUB_OUT="$two" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && kind_is schema && ok "a finding under an unrequested perspective exits 5 (schema)" || ng "unrequested perspective"
CODEX_STUB_OUT="$(jq -c '.findings[0] |= del(.perspective)' <<<"$good")" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && kind_is schema && ok "a finding without a perspective exits 5 (schema)" || ng "no perspective"
# One missing definition among several stops the run before codex.
CODEX_STUB_OUT="$good" run 42 code-reviewer,comment-analyzer
[ "$rc" = 3 ] && ! codex_ran && kind_is definition && grep -qF 'agents/comment-analyzer.md' "$work/stderr" \
  && ok "a missing definition among several exits 3 (definition)" || ng "missing one of several"

# Failure kinds. codex's error / turn.failed message decides auth / model / quota;
# an unmatched one is "other", with the message kept as the excerpt.
# kind_case <kind> <message>
kind_case() {
  CODEX_STUB_OUT='' CODEX_STUB_RC=1 CODEX_STUB_ERROR="$2" run 42 code-reviewer
  [ "$rc" = 5 ] && [ ! -s "$out" ] && kind_is "$1" && tail -n 1 "$work/stderr" | grep -qF -- "-- codex: $2" \
    && ok "codex error '$2' is kind $1 with the message as excerpt" || ng "kind $1 for '$2'"
}
kind_case quota "You've hit your usage limit. Upgrade to Pro or try again later."
kind_case quota "out of credits"
kind_case quota "unexpected status 429 Too Many Requests"
kind_case auth "unexpected status 401 Unauthorized: token expired"
kind_case model "The 'no-such-model' model is not supported when using Codex with a ChatGPT account."
kind_case model "The model \`gpt-5.1-codex\` does not exist or you do not have access to it."
kind_case other "stream disconnected before completion"
# Wording that only looks like a quota / auth / model failure stays other.
kind_case other "model stream failed: unknown error"
kind_case other "Model response unavailable, server overloaded (503)"
kind_case other "request id req_429ab failed"
kind_case other "request id 14290: stream disconnected"
kind_case other "bad authentication header in proxy"
kind_case quota "HTTP 429"
kind_case auth "authentication failed"
# A message matching two kinds is the first in the order quota, auth, model.
kind_case quota "429 Too Many Requests: please log in again"
kind_case auth "log in again: the model is not supported"
# ev_case <name> <kind> <events>: codex exits 1 and prints exactly these events.
ev_case() {
  CODEX_STUB_OUT='' CODEX_STUB_RC=1 CODEX_STUB_EVENTS="$3" run 42 code-reviewer
  [ "$rc" = 5 ] && [ ! -s "$out" ] && kind_is "$2" && ok "$1" || ng "$1"
}
ev_case "an error event alone decides the kind" quota '{"type":"error","message":"out of credits"}'
ev_case "a turn.failed event alone decides the kind" auth '{"type":"turn.failed","error":{"message":"unexpected status 401 Unauthorized"}}'
# The last event's message is the one taken (head -n 1 would read "stream disconnected").
ev_case "the last event's message decides the kind" quota \
  "$(printf '%s\n' '{"type":"error","message":"stream disconnected"}' '{"type":"turn.failed","error":{"message":"You hit your usage limit"}}')"
# An event of an unexpected shape neither stops the failure report nor hides an earlier message.
ev_case "a turn.failed whose error is a list is skipped" quota \
  "$(printf '%s\n' '{"type":"error","message":"usage limit"}' '{"type":"turn.failed","error":["x"]}')"
ev_case "a turn.failed whose error is null is skipped" quota \
  "$(printf '%s\n' '{"type":"error","message":"usage limit"}' '{"type":"turn.failed","error":null}')"
ev_case "a turn.failed whose error is a string is its message" quota \
  "$(printf '%s\n' '{"type":"error","message":"stream disconnected"}' '{"type":"turn.failed","error":"out of credits"}')"
ev_case "a non-JSON line among the events is skipped" quota \
  "$(printf '%s\n' 'not json' '{"type":"error","message":"usage limit"}')"
# An error event with exit 0 and no usable output still decides the kind.
CODEX_STUB_OUT='' CODEX_STUB_RC=0 CODEX_STUB_ERROR="out of credits" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && kind_is quota && ok "an error event with exit 0 and no output is kind quota" || ng "exit 0 with an error event"
# Exit statuses of a codex that could not be run, or that was killed at once.
for c in 125 126 127; do
  CODEX_STUB_OUT="$good" CODEX_STUB_RC=$c run 42 code-reviewer
  [ "$rc" = 5 ] && [ ! -s "$out" ] && kind_is other && ok "codex exit $c is kind other" || ng "exit $c"
done
CODEX_STUB_OUT="$good" CODEX_STUB_RC=137 run 42 code-reviewer
[ "$rc" = 5 ] && kind_is other && tail -n 1 "$work/stderr" | grep -qF 'external kill' \
  && ok "an immediate SIGKILL (137) is kind other, not timeout" || ng "exit 137"
# codex that prints its reason only on stderr: the reason is kept in the failure line and still passed through.
CODEX_STUB_OUT='' CODEX_STUB_RC=1 CODEX_STUB_STDERR="config load failed: bad key" run 42 code-reviewer
[ "$rc" = 5 ] && kind_is other && tail -n 1 "$work/stderr" | grep -qF -- '-- codex stderr: config load failed: bad key' \
  && [ "$(grep -cF 'config load failed: bad key' "$work/stderr")" = 2 ] \
  && ok "a stderr-only reason is kept in the failure line and passed through" || ng "stderr reason: $(cat "$work/stderr")"
# A message with a newline cannot split the failure line.
run $'4\n2' code-reviewer
[ "$rc" = 1 ] && kind_is usage && tail -n 1 "$work/stderr" | grep -qF 'got: 4 2' \
  && ok "a newline in the message stays on one failure line" || ng "newline in message: $(cat "$work/stderr")"
# A message with a newline is kept on the one failure line; a long one is cut to 300 characters.
CODEX_STUB_OUT='' CODEX_STUB_RC=1 CODEX_STUB_ERROR="$(printf 'first line\nsecond %0400d' 0)" run 42 code-reviewer
last="$(tail -n 1 "$work/stderr")"
[ "$rc" = 5 ] && kind_is other && [[ "$last" == *"-- codex: first line second 000"* ]] && [ "${#last}" -lt 400 ] \
  && ok "the excerpt is flattened to one line and cut short" || ng "excerpt shape: $last"
# Without an error event: a non-zero exit is other, an empty or bad output is schema.
CODEX_STUB_OUT="$good" CODEX_STUB_RC=3 run 42 code-reviewer
[ "$rc" = 5 ] && kind_is other && ok "a non-zero exit without an error event is kind other" || ng "plain non-zero kind"
CODEX_STUB_OUT='' run 42 code-reviewer
[ "$rc" = 5 ] && kind_is schema && ok "an empty output is kind schema" || ng "empty output kind"
CODEX_STUB_OUT='{"findings":"x"}' run 42 code-reviewer
[ "$rc" = 5 ] && kind_is schema && ok "a schema-violating output is kind schema" || ng "schema kind"
# The timeout's status decides, even when codex printed an error event first.
CODEX_STUB_OUT="$good" CODEX_STUB_SLEEP=5 CODEX_REVIEW_TIMEOUT=1 CODEX_STUB_ERROR="usage limit" run 42 code-reviewer
[ "$rc" = 5 ] && kind_is timeout && tail -n 1 "$work/stderr" | grep -qF -- '-- codex: usage limit' \
  && ok "a timeout is kind timeout whatever the events say, and keeps codex's message" || ng "timeout kind"
CODEX_STUB_LOGIN_RC=1 run 42 code-reviewer
[ "$rc" = 4 ] && kind_is auth && ok "a failed login status is kind auth" || ng "login kind"
# A sandbox that cannot be set up stops the run before codex exec: exec would
# exit 0 with every command refused and pass a diff-only review as a full one.
CODEX_STUB_OUT="$good" CODEX_STUB_SANDBOX_RC=1 \
  CODEX_STUB_SANDBOX_ERR="$(printf '%s\n' 'bwrap: setting up uid map: Permission denied' '')" run 42 code-reviewer
[ "$rc" = 5 ] && kind_is sandbox && [ ! -s "$out" ] && ! codex_ran && grep -qxF '[sandbox]' "$work/args" \
  && tail -n 1 "$work/stderr" | grep -qF -- '-- codex: bwrap: setting up uid map: Permission denied' \
  && ok "a failed sandbox preflight is kind sandbox, exit 5, and codex exec is not run" || ng "sandbox preflight failure"
# A hung preflight (timeout's status 124) is kind sandbox too, and exec is not run.
CODEX_STUB_OUT="$good" CODEX_STUB_SANDBOX_RC=124 run 42 code-reviewer
[ "$rc" = 5 ] && kind_is sandbox && ! codex_ran && tail -n 1 "$work/stderr" | grep -qF 'timed out after 60s (exit 124' \
  && ok "a preflight that exits 124 is kind sandbox and codex exec is not run" || ng "preflight 124"
# No output from the preflight: the failure line has no " -- codex:" suffix.
CODEX_STUB_OUT="$good" CODEX_STUB_SANDBOX_RC=1 run 42 code-reviewer
[ "$rc" = 5 ] && kind_is sandbox && tail -n 1 "$work/stderr" | grep -q 'was not run$' \
  && ! tail -n 1 "$work/stderr" | grep -qF -- ' -- codex:' \
  && ok "an empty preflight output leaves no codex excerpt" || ng "empty preflight output"
# A long last line is cut to 300 characters; the whole output goes to stderr first.
CODEX_STUB_OUT="$good" CODEX_STUB_SANDBOX_RC=1 \
  CODEX_STUB_SANDBOX_ERR="$(printf 'first-line\nsecond-line\n%0400d' 0)" run 42 code-reviewer
last="$(tail -n 1 "$work/stderr")"; excerpt="${last##* -- codex: }"
[ "$rc" = 5 ] && [ "${#excerpt}" = 300 ] && [[ "$excerpt" == 000* ]] \
  && grep -qxF 'first-line' "$work/stderr" && grep -qxF 'second-line' "$work/stderr" \
  && [ "$(grep -nxF 'second-line' "$work/stderr" | cut -d: -f1)" -lt "$(wc -l <"$work/stderr")" ] \
  && ok "the preflight excerpt is cut to 300 characters and its whole output is forwarded to stderr" || ng "preflight excerpt: $last"
# Exit 97 is the preflight command finding a file outside the profile readable.
CODEX_STUB_OUT="$good" CODEX_STUB_SANDBOX_RC=97 run 42 code-reviewer
[ "$rc" = 5 ] && kind_is sandbox && ! codex_ran && tail -n 1 "$work/stderr" | grep -qF 'profile is not in effect' \
  && ok "a readable canary (preflight exit 97) is kind sandbox, with its own message" || ng "preflight canary"
# `codex sandbox` has no --ignore-user-config: it runs with an empty scratch
# CODEX_HOME, never the user's, so the user's config.toml is not merged in.
mkdir -p "$work/userhome"; printf 'x\n' >"$work/userhome/config.toml"
CODEX_HOME="$work/userhome" CODEX_STUB_OUT="$good" run 42 code-reviewer
read -r sbh_path sbh_state <"$work/sbhome"
[ "$rc" = 0 ] && [[ "$sbh_path" == /* ]] && [ "$sbh_path" != "$work/userhome" ] && [ "$sbh_state" = empty ] \
  && ok "the preflight runs with an empty scratch CODEX_HOME, not the user's" || ng "preflight CODEX_HOME: $(cat "$work/sbhome")"
# The preflight command really runs (the stub executes it after `--`): a
# canary that is readable means the profile is not in effect ...
CODEX_STUB_SANDBOX_EXEC=1 CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 5 ] && kind_is sandbox && ! codex_ran && tail -n 1 "$work/stderr" | grep -qF 'profile is not in effect' \
  && ok "the preflight command exits 97 on a readable canary (kind sandbox, exec not run)" || ng "preflight command, canary readable"
# ... a canary the profile hides and readable inputs let the run go on ...
CODEX_STUB_SANDBOX_EXEC=1 CODEX_STUB_SANDBOX_HIDE='/canary$' CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && codex_ran \
  && ok "the preflight command passes when the canary is hidden and the inputs are readable" || ng "preflight command, canary hidden"
# ... and an input the sandbox cannot read (here the plugin dir) stops the run.
CODEX_STUB_SANDBOX_EXEC=1 CODEX_STUB_SANDBOX_HIDE='/canary$|/1\.0\.10$' CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 5 ] && kind_is sandbox && ! codex_ran && grep -qF "not readable in the sandbox: /nonexistent-hidden$(readlink -f "$plugins")/1.0.10" "$work/stderr" \
  && tail -n 1 "$work/stderr" | grep -qF 'exited 98' \
  && ok "an input the sandbox cannot read (preflight exit 98) is kind sandbox and names the path" || ng "preflight command, input hidden"
# The scratch dir (the canary's place) inside a readable root would make the
# canary readable under a working profile: refused before the preflight.
TMPDIR="$plugins/1.0.10" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 6 ] && kind_is setup && ! codex_ran && grep -qF 'is inside a readable root' "$work/stderr" \
  && ok "a scratch dir inside a readable root stops the run (exit 6)" || ng "tmp inside readable root"
# A readable root that is not absolute ("~" is the home to codex) stops the run.
# shellcheck disable=SC2088 # the literal "~" is the point
for cfgdir in '~' '~/.claude'; do
  CLAUDE_CONFIG_DIR="$cfgdir" CODEX_STUB_OUT="$good" run 42 code-reviewer
  [ "$rc" = 6 ] && kind_is setup && ! codex_ran && grep -qF 'is not an absolute path' "$work/stderr" \
    && ok "CLAUDE_CONFIG_DIR '$cfgdir' (not absolute) stops the run (exit 6)" || ng "non-absolute config dir $cfgdir"
done
# A HOME that cannot be resolved is a setup failure with a failure line.
HOME=/nonexistent-dir/a/b CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 6 ] && kind_is setup && grep -qF 'cannot resolve HOME' "$work/stderr" \
  && ok "an unresolvable HOME is kind setup" || ng "unresolvable HOME"
# A dir whose path only starts like the home's (/x/h vs /x/h2) is not the home or above.
HOME="$plugins/1.0.10x" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && codex_ran \
  && ok "a readable root sharing only a name prefix with the home is accepted" || ng "home prefix negative"
# The preflight's failure lines: a timeout (124 / 137) says so, a plain failure names the codex dir.
for trc in 124 137; do
  CODEX_STUB_OUT="$good" CODEX_STUB_SANDBOX_RC=$trc run 42 code-reviewer
  [ "$rc" = 5 ] && kind_is sandbox && ! codex_ran && tail -n 1 "$work/stderr" | grep -qF "timed out after 60s (exit $trc" \
    && ok "a preflight that exits $trc says it timed out" || ng "preflight timeout message $trc"
done
CODEX_STUB_OUT="$good" CODEX_STUB_SANDBOX_RC=1 run 42 code-reviewer
tail -n 1 "$work/stderr" | grep -qF "(codex dir $(readlink -f "$stub"))" \
  && ok "a failed preflight names the codex dir" || ng "preflight names codex dir"
# A carriage return in the preflight's last line does not reach the failure line.
CODEX_STUB_OUT="$good" CODEX_STUB_SANDBOX_RC=1 CODEX_STUB_SANDBOX_ERR="$(printf 'abc\r')" run 42 code-reviewer
[ "$rc" = 5 ] && kind_is sandbox && tail -n 1 "$work/stderr" | grep -qF -- '-- codex: abc' \
  && ! tail -n 1 "$work/stderr" | grep -q $'\r' \
  && ok "a carriage return in the preflight output stays out of the failure line" || ng "preflight CR"
# The preflight runs under `timeout -k 10 60` (a recording stand-in for timeout, which still runs the command).
tostub="$work/tostub"; mkdir -p "$tostub"
cat >"$tostub/timeout" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TIMEOUT_LOG"
exec "$TIMEOUT_REAL" "$@"
STUB
chmod +x "$tostub/timeout"
: >"$work/timeout.log"
TIMEOUT_LOG="$work/timeout.log" TIMEOUT_REAL="$(command -v timeout)" PATH="$tostub:$PATH" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -q '^-k 10 60 codex sandbox ' "$work/timeout.log" \
  && ok "the preflight runs under timeout -k 10 60" || ng "preflight timeout: $(cat "$work/timeout.log")"
# Outside a git checkout the git common dir is not added and the run goes on.
mkdir -p "$work/nogit"
pushd "$work/nogit" >/dev/null || exit 1
CODEX_STUB_OUT="$good" run 42 code-reviewer
popd >/dev/null || exit 1
[ "$rc" = 0 ] && codex_ran && ! grep -qF '.git"' "$work/args" && grep -qF "\"$work/nogit\"=\"read\"" "$work/args" \
  && ok "a cwd outside git runs without a git common dir" || ng "cwd outside git"
# In a main checkout and in a linked worktree of it, the main .git is a readable
# root as an absolute path (a relative one would be refused, or mean another dir).
mainrepo="$work/mainrepo"; git init -q "$mainrepo" 2>/dev/null
git -C "$mainrepo" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m init
git -C "$mainrepo" worktree add -q -b linked-b "$work/linked" 2>/dev/null
for wt in "$mainrepo" "$work/linked"; do
  pushd "$wt" >/dev/null || exit 1
  CODEX_STUB_OUT="$good" run 42 code-reviewer
  popd >/dev/null || exit 1
  [ "$rc" = 0 ] && grep -qF "\"$mainrepo/.git\"=\"read\"" "$work/args" \
    && ok "the main .git is an absolute readable root from $(basename "$wt")" || ng "git common dir from $wt"
done
# A readable root that is the home (or above) would open all of it: here the
# codex binary's dirs are the home, so the run stops before any codex call.
HOME="$stub" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 6 ] && kind_is setup && ! grep -qxF '[sandbox]' "$work/args" && ! codex_ran \
  && ok "a codex binary dir at the home stops the run (exit 6)" || ng "home as codex dir"
# ... and so does any other readable root at the home (here the plugin dir).
HOME="$plugins/1.0.10" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 6 ] && kind_is setup && ! grep -qxF '[sandbox]' "$work/args" && ! codex_ran \
  && ok "a plugin dir at the home stops the run (exit 6)" || ng "home as plugin dir"
# The two-levels-up dir is the release dir only with codex-package.json in it:
# without the marker (the stub sits in $work/stub) the binary's own dir is used.
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF "\"$(readlink -f "$stub")\"=\"read\"" "$work/args" \
  && ! grep -qF "\"$(readlink -f "$work")\"=\"read\"" "$work/args" \
  && ok "a binary without a release-dir marker readable only as its own dir" || ng "no marker, binary dir"
: >"$work/codex-package.json"
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF "\"$(readlink -f "$work")\"=\"read\"" "$work/args" \
  && ok "with the marker the release dir two levels up is readable" || ng "marker, release dir"
# The release dir (two levels up) at the home falls back to the binary's own dir.
HOME="$work" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF "\"$(readlink -f "$stub")\"=\"read\"" "$work/args" \
  && ! grep -qF "\"$(readlink -f "$work")\"=\"read\"" "$work/args" \
  && ok "a codex release dir at the home falls back to the binary's dir" || ng "codex dir fallback"
rm -f "$work/codex-package.json"
# HOME as a symlink to the plugin dir, the plugin dir given as the link (so only
# its resolved form matches the resolved HOME): the run still stops.
ln -s "$plugins/1.0.10" "$work/homelink"; mkdir -p "$work/cfg-hl/plugins"
jq -n --arg p "$work/homelink" '{plugins: {"pr-review-toolkit@claude-plugins-official": [{scope: "user", installPath: $p}]}}' >"$work/cfg-hl/plugins/installed_plugins.json"
HOME="$work/homelink" CLAUDE_CONFIG_DIR="$work/cfg-hl" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 6 ] && kind_is setup && ! codex_ran \
  && ok "a plugin dir that is a symlink to the home stops the run (exit 6)" || ng "symlinked home"
rm -rf "$work/homelink" "$work/cfg-hl"
GH_FAIL=1 run 42 code-reviewer
[ "$rc" = 2 ] && kind_is gh && ok "a gh failure is kind gh" || ng "gh kind"
# A success prints no failure line.
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && ! grep -qF 'failure:' "$work/stderr" && ok "a success prints no failure line" || ng "failure line on success"
# No --sandbox flag: it would select the legacy mode, which overrides the profile.
if ! grep -qxF '[--sandbox]' "$work/args" \
  && grep -qxF '[--ephemeral]' "$work/args" \
  && grep -qxF '[--output-schema]' "$work/args" \
  && grep -qxF '[-o]' "$work/args"; then
  ok "codex runs with --ephemeral --output-schema -o and without --sandbox"
else ng "codex argv: $(tr '\n' ' ' <"$work/args")"; fi
# The sandbox settings: each is the value right after a -c.
sb_settings() { grep -A1 -xF '[-c]' "$1" | grep -E '^\[(default_permissions|permissions\.|shell_environment_policy)' | sort; }
sb_exec="$(sb_settings "$work/args")"
fs_line="$(grep -E '^\[permissions\.codex-review-dotrc-ro\.filesystem=' <<<"$sb_exec")"
root_real="$(readlink -f "$(git rev-parse --show-toplevel)")"
gdir_real="$(git rev-parse --path-format=absolute --git-common-dir)"
if grep -qxF '[default_permissions="codex-review-dotrc-ro"]' <<<"$sb_exec" \
  && grep -qxF '[shell_environment_policy.inherit="core"]' <<<"$sb_exec" \
  && grep -qF "\"$gdir_real\"=\"read\"" <<<"$fs_line" \
  && grep -qF "\"$HOME/.claude/CLAUDE.md\"=\"read\"" <<<"$fs_line" \
  && grep -qxF '[permissions.codex-review-dotrc-ro.network.enabled=false]' <<<"$sb_exec" \
  && grep -qF '":minimal"="read"' <<<"$fs_line" \
  && grep -qF "\"$root_real\"=\"read\"" <<<"$fs_line" \
  && grep -qF "\"$(readlink -f "$plugins")/1.0.10\"=\"read\"" <<<"$fs_line" \
  && grep -qF "\"$HOME/.claude/rules\"=\"read\"" <<<"$fs_line" \
  && ! grep -qE "\"($HOME|/)\"=" <<<"$fs_line" && ! grep -qF '"write"' <<<"$fs_line"; then
  ok "codex exec gets the read-only profile, the core environment and no network"
else ng "sandbox settings: $sb_exec"; fi
# The preflight ran first, with the same settings and cwd, on the canary command.
if [ "$(grep -xE '\[(sandbox|exec)\]' "$work/args" | tr '\n' ' ')" = "[sandbox] [exec] " ] \
  && [ "$(sb_settings "$work/sbargs")" = "$sb_exec" ] \
  && [ "$(grep -A3 -xF '[--]' "$work/sbargs" | head -n 3 | tr '\n' ' ')" = "[--] [sh] [-c] " ] \
  && [ "$(grep -A4 -xF '[--]' "$work/sbargs" | tail -n 1)" = "[sh]" ] \
  && [[ "$(grep -A5 -xF '[--]' "$work/sbargs" | tail -n 1)" == "["*"/canary]" ]] \
  && [ "$(cat "$work/sbpwd")" = "$(cat "$work/pwd")" ]; then
  ok "the sandbox preflight runs before codex exec with the same settings, in the same cwd, on a canary"
else ng "preflight argv: $(tr '\n' ' ' <"$work/sbargs")"; fi
grep -qF 'multi_agent' "$work/args" && ng "multi-agent flag passed" || ok "no multi-agent flag"
# The user's config.toml is not loaded by codex exec: a -c table is merged into
# the user's table of the same name, so a key set there would survive.
grep -qxF '[--ignore-user-config]' "$work/args" \
  && ok "codex exec runs with --ignore-user-config" || ng "no --ignore-user-config: $(tr '\n' ' ' <"$work/args")"
# Web search is off on every path: the setting, and the apps/plugins that offer
# it again as an MCP tool.
if grep -A1 -xF '[-c]' "$work/args" | grep -qxF '[web_search="disabled"]' \
  && grep -A1 -xF '[--disable]' "$work/args" | grep -qxF '[apps]' \
  && grep -A1 -xF '[--disable]' "$work/args" | grep -qxF '[plugins]'; then
  ok "codex runs with web search, apps and plugins disabled"
else ng "web search not disabled: $(tr '\n' ' ' <"$work/args")"; fi
if grep -qF 'BODY_OF_1.0.10' "$work/stdin" && ! grep -qF 'BODY_OF_1.0.9' "$work/stdin" \
  && ! grep -qF 'FRONTMATTER_MARKER' "$work/stdin"; then
  ok "prompt carries the newest definition body without frontmatter"
else ng "prompt definition: $(cat "$work/stdin")"; fi
if grep -qF 'DIFF_MARKER' "$work/stdin" && grep -qF 'Title: T' "$work/stdin" \
  && grep -qF 'not the local `git diff`' "$work/stdin"; then
  ok "prompt carries the PR title, diff and the not-local-diff scope"
else ng "prompt data"; fi
# The PR body is third-party text the review does not need; it never reaches codex.
grep -qF 'BODY_MARKER' "$work/stdin" && ng "PR body reached the prompt" || ok "PR body is kept out of the prompt"

# A push between fetching the head sha and the diff is refused, not paired with the wrong diff.
rm -f "$work/moved"
GH_VIEW_MOVE="$work/moved" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 2 ] && ! codex_ran && [ ! -s "$out" ] && grep -qF 'PR head or base moved during fetch' "$work/stderr" \
  && ok "head moving during the fetch exits 2 without running codex" || ng "head moved"
# The same for a retarget (base branch change) during the fetch.
rm -f "$work/moved"
GH_BASE_MOVE="$work/moved" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 2 ] && ! codex_ran && [ ! -s "$out" ] && grep -qF 'PR head or base moved during fetch' "$work/stderr" \
  && grep -qF 'base main -> other' "$work/stderr" \
  && ok "base moving during the fetch exits 2 without running codex" || ng "base moved"
# Only the view after the diff failing is a gh failure, not a head move.
rm -f "$work/moved"
GH_VIEW_FAIL_AFTER="$work/moved" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 2 ] && ! codex_ran && [ ! -s "$out" ] && grep -qF 'gh pr view 42 failed' "$work/stderr" \
  && ! grep -qF 'moved' "$work/stderr" \
  && ok "a failing second pr view exits 2 as a gh failure" || ng "second view failure"

# Prohibitions are passed verbatim.
printf '%s\n' 'Never touch ~/.codex PROHIBITION_MARKER' >"$work/prohib"
CODEX_STUB_OUT="$good" run 42 code-reviewer "$work/prohib"
[ "$rc" = 0 ] && grep -qF 'Never touch ~/.codex PROHIBITION_MARKER' "$work/stdin" \
  && ok "prohibitions file reaches the prompt verbatim" || ng "prohibitions"

# A symlink under /tmp to a file inside the roots is read through (the content
# comes from the opened file). The swap between check and copy is timing-dependent
# and not tested here.
ln -s "$work/prohib" "$work/link-in"
CODEX_STUB_OUT="$good" run 42 code-reviewer "$work/link-in"
[ "$rc" = 0 ] && grep -qF 'PROHIBITION_MARKER' "$work/stdin" && ok "symlink to a file inside the roots is read through" || ng "symlink in"

# Failures must never read as "no findings".
CODEX_STUB_OUT='' run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "empty -o output exits 5 with empty stdout" || ng "empty output"

CODEX_STUB_OUT='{"findings":"x"}' run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "schema mismatch exits 5" || ng "schema mismatch"

CODEX_STUB_OUT='{"findings":[{"title":"t"}]}' run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "finding missing required keys exits 5" || ng "missing keys"

CODEX_STUB_OUT='not json' run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "non-JSON output exits 5" || ng "non-JSON"

# jq -e alone judges only the last value; an invalid value before a valid one must still fail.
CODEX_STUB_OUT="{\"x\":1}$good" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "several JSON values in the output exit 5" || ng "multiple values"

# Two objects that would each pass alone are still refused when concatenated.
CODEX_STUB_OUT="$good$good" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "two valid JSON objects in the output exit 5" || ng "two valid values"

CODEX_STUB_OUT="$good" CODEX_STUB_RC=1 run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "codex non-zero exits 5" || ng "codex non-zero"

CODEX_STUB_OUT="$good" CODEX_STUB_SLEEP=5 CODEX_REVIEW_TIMEOUT=1 run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "timeout exits 5" || ng "timeout"

GH_VIEW_NOSHA=1 CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 2 ] && ! codex_ran && ok "pr view without headRefOid exits 2 without running codex" || ng "view without sha"

# Schema-shape branches. line: null is valid; extra keys, a string confidence are not.
f='{"perspective":"code-reviewer","title":"t","detail":"d","severity_label":"L","file":"x","line":null,"confidence":0.5}'
CODEX_STUB_OUT="{\"findings\":[$f]}" run 42 code-reviewer
[ "$rc" = 0 ] && jq -e '.findings[0].line == null' "$out" >/dev/null && ok "line: null is accepted" || ng "line null"
CODEX_STUB_OUT="{\"findings\":[$(jq -c '. + {extra: 1}' <<<"$f")]}" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "extra key in a finding exits 5" || ng "extra finding key"
CODEX_STUB_OUT="{\"findings\":[$f],\"extra\":1}" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "extra top-level key exits 5" || ng "extra top-level key"
CODEX_STUB_OUT="{\"findings\":[$(jq -c '.confidence = "0.5"' <<<"$f")]}" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "string confidence exits 5" || ng "string confidence"
# The schema says line is an integer or null: 1.5 is not one.
CODEX_STUB_OUT="{\"findings\":[$(jq -c '.line = 1.5' <<<"$f")]}" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "a non-integer line exits 5" || ng "fractional line"

# The output says which PR state it reviewed.
CODEX_STUB_OUT="$good" run 42 code-reviewer
jq -e '.pr == 42 and .head_sha == "abc"' "$out" >/dev/null && ok "output carries pr and head_sha" || ng "pr / head_sha"
CODEX_STUB_OUT="$good" run 042 code-reviewer
[ "$rc" = 0 ] && jq -e '.pr == 42' "$out" >/dev/null && ok "a zero-padded PR number is normalised" || ng "zero-padded PR"

# codex runs in the checkout root, wherever the wrapper is started from.
root_here="$(git -C "$here" rev-parse --show-toplevel)"
pushd "$here/../bin" >/dev/null || exit 1
CODEX_STUB_OUT="$good" run 42 code-reviewer
popd >/dev/null || exit 1
[ "$rc" = 0 ] && [ "$(cat "$work/pwd")" = "$root_here" ] && ok "codex runs in the checkout root" || ng "codex cwd: $(cat "$work/pwd") want $root_here"

# The data markers are random per run, and a forged END line in the diff cannot close the block.
CODEX_STUB_OUT="$good" run 42 code-reviewer; m1="$(grep -o 'BEGIN-DATA-[0-9a-f]*' "$work/stdin" | head -n 1)"
CODEX_STUB_OUT="$good" run 42 code-reviewer; m2="$(grep -o 'BEGIN-DATA-[0-9a-f]*' "$work/stdin" | head -n 1)"
[ -n "$m1" ] && [ "$m1" != "$m2" ] && ok "data marker differs between runs" || ng "marker: $m1 / $m2"
[ "$(grep -c "^END-${m2#BEGIN-}\$" "$work/stdin")" = 1 ] && grep -qxF 'END-DATA-0000000000000000' "$work/stdin" \
  && ok "exactly one closing marker, matching the opening one" || ng "closing marker"

# usage is null without a turn.completed event; model_reasoning_effort is passed.
grep -qxF '[model_reasoning_effort="high"]' "$work/args" && ok "model_reasoning_effort=high is passed" || ng "reasoning effort"
CODEX_STUB_NO_USAGE=1 CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && jq -e '.usage == null' "$out" >/dev/null && ok "usage is null without turn.completed" || ng "usage null"

# A timeout and an ordinary non-zero exit are told apart.
CODEX_STUB_OUT="$good" CODEX_STUB_SLEEP=5 CODEX_REVIEW_TIMEOUT=1 run 42 code-reviewer
grep -qF 'timed out' "$work/stderr" && ok "timeout message names the timeout" || ng "timeout message"
CODEX_STUB_OUT="$good" CODEX_STUB_RC=1 run 42 code-reviewer
grep -qF 'exited 1' "$work/stderr" && ! grep -qF 'timed out' "$work/stderr" && ok "non-zero exit message names the exit code" || ng "non-zero message"

# Newest-installed selection: installed_plugins.json beats the newest directory.
mkdir -p "$HOME/.claude/plugins"
jq -n --arg p "$plugins/1.0.9" '{plugins: {"pr-review-toolkit@claude-plugins-official": [{scope: "user", installPath: $p}]}}' >"$HOME/.claude/plugins/installed_plugins.json"
CODEX_STUB_OUT="$good" run 42 code-reviewer
grep -qF 'BODY_OF_1.0.9' "$work/stdin" && ! grep -qF 'BODY_OF_1.0.10' "$work/stdin" \
  && ok "the installPath in installed_plugins.json wins over the newest directory" || ng "installPath"

# The user-scope install is chosen, wherever it sits in the array (here after a
# project-scope install of another version).
inst="$HOME/.claude/plugins/installed_plugins.json"
jq -n --arg u "$plugins/1.0.9" --arg o "$plugins/1.0.10" '{plugins: {"pr-review-toolkit@claude-plugins-official": [
  {scope: "project", projectPath: "/x", installPath: $o}, {scope: "user", installPath: $u}]}}' >"$inst"
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF 'BODY_OF_1.0.9' "$work/stdin" && ! grep -qF 'BODY_OF_1.0.10' "$work/stdin" \
  && ok "the user-scope install is chosen over an earlier project-scope one" || ng "user scope"
# ... also as the first element, and with non-object elements mixed in.
jq -n --arg u "$plugins/1.0.9" --arg o "$plugins/1.0.10" '{plugins: {"pr-review-toolkit@claude-plugins-official": [
  {scope: "user", installPath: $u}, {scope: "project", projectPath: "/x", installPath: $o}]}}' >"$inst"
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF 'BODY_OF_1.0.9' "$work/stdin" && ! grep -qF 'BODY_OF_1.0.10' "$work/stdin" \
  && ok "a user-scope install at the head of the array is chosen" || ng "user scope first"
jq -n --arg u "$plugins/1.0.9" --arg o "$plugins/1.0.10" '{plugins: {"pr-review-toolkit@claude-plugins-official": [
  "junk", null, 7, {scope: "project", projectPath: "/x", installPath: $o}, {scope: "user", installPath: $u}, ["x"]]}}' >"$inst"
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF 'BODY_OF_1.0.9' "$work/stdin" && ! grep -qF 'BODY_OF_1.0.10' "$work/stdin" \
  && ok "non-object array elements are skipped when picking the user-scope install" || ng "non-object elements"
# installed_plugins.json present but unusable: exit 3, never the cache's newest.
# inst_case <name> <content of installed_plugins.json>
inst_case() {
  printf '%s' "$2" >"$inst"
  CODEX_STUB_OUT="$good" run 42 code-reviewer
  [ "$rc" = 3 ] && ! codex_ran && [ ! -s "$out" ] && grep -qF 'installed_plugins.json' "$work/stderr" \
    && ok "installed_plugins.json $1 exits 3 without falling back" || ng "installed_plugins.json $1"
}
inst_case "that is not JSON" 'not json'
inst_case "with no user-scope install" "$(jq -n --arg p "$plugins/1.0.9" '{plugins: {"pr-review-toolkit@claude-plugins-official": [{scope: "project", installPath: $p}]}}')"
inst_case "without the plugin" '{"plugins": {}}'
inst_case "with two user-scope installs" "$(jq -n --arg p "$plugins/1.0.9" '{plugins: {"pr-review-toolkit@claude-plugins-official": [{scope: "user", installPath: $p}, {scope: "user", installPath: $p}]}}')"
inst_case "with a relative installPath" '{"plugins": {"pr-review-toolkit@claude-plugins-official": [{"scope": "user", "installPath": "1.0.9"}]}}'
inst_case "with a missing installPath dir" "$(jq -n --arg p "$work/no-such-dir" '{plugins: {"pr-review-toolkit@claude-plugins-official": [{scope: "user", installPath: $p}]}}')"
inst_case "with a non-array plugin entry" "$(jq -n --arg p "$plugins/1.0.9" '{plugins: {"pr-review-toolkit@claude-plugins-official": {scope: "user", installPath: $p}}}')"
printf '{}' >"$inst"; chmod 000 "$inst"
if [ -r "$inst" ]; then
  echo "skip: installed_plugins.json is readable despite chmod 000 (running as root?); unreadable-file case not run"
else
  CODEX_STUB_OUT="$good" run 42 code-reviewer
  [ "$rc" = 3 ] && ! codex_ran && grep -qF 'cannot read' "$work/stderr" \
    && ok "an unreadable installed_plugins.json exits 3" || ng "unreadable installed_plugins.json"
fi
chmod 644 "$inst"
rm -f "$inst"
# An entry that is not a regular file is an install record that cannot be read, not
# an absent one: the cache (usable here) must not be used instead.
# nonfile_case <name>: $inst is what the caller just set up.
nonfile_case() {
  CODEX_STUB_OUT="$good" run 42 code-reviewer
  [ "$rc" = 3 ] && ! codex_ran && [ ! -s "$out" ] && grep -qF "$inst" "$work/stderr" \
    && ! grep -qF 'fell back' "$work/stderr" \
    && ok "installed_plugins.json as $1 exits 3 without falling back" || ng "installed_plugins.json as $1"
}
ln -s "$work/no-such-target" "$inst"; nonfile_case "a dangling symlink"; rm -f "$inst"
mkdir "$inst"; nonfile_case "a directory"; rmdir "$inst"
mkfifo "$inst"; nonfile_case "a FIFO"; rm -f "$inst"
# Without the file the cache fallback is taken, and stderr says which version.
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF "fell back to $plugins/1.0.10" "$work/stderr" \
  && ok "the cache fallback names the version it took" || ng "fallback message"

# With CLAUDE_CONFIG_DIR set, everything is read from there and nothing from
# ~/.claude. $HOME/.claude gets its own installed_plugins.json and default cache
# holding a different, identifiable version; its bodies must never reach the prompt.
home_inst="$work/home-install"; mkdir -p "$home_inst/agents"
printf '%s\n' 'BODY_OF_HOME_INSTALL' >"$home_inst/agents/code-reviewer.md"
home_cache="$HOME/.claude/plugins/cache/claude-plugins-official/pr-review-toolkit/9.9.9"
mkdir -p "$home_cache/agents"
printf '%s\n' 'BODY_OF_HOME_CACHE' >"$home_cache/agents/code-reviewer.md"
jq -n --arg p "$home_inst" '{plugins: {"pr-review-toolkit@claude-plugins-official": [{scope: "user", installPath: $p}]}}' >"$HOME/.claude/plugins/installed_plugins.json"
cfg="$work/cfg"; mkdir -p "$cfg/plugins"
jq -n --arg p "$plugins/1.0.9" '{plugins: {"pr-review-toolkit@claude-plugins-official": [{scope: "user", installPath: $p}]}}' >"$cfg/plugins/installed_plugins.json"
CLAUDE_CONFIG_DIR="$cfg" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF 'BODY_OF_1.0.9' "$work/stdin" && ! grep -qF 'BODY_OF_1.0.10' "$work/stdin" \
  && ! grep -qF 'BODY_OF_HOME' "$work/stdin" \
  && ok "installed_plugins.json is read from CLAUDE_CONFIG_DIR, not ~/.claude" || ng "CLAUDE_CONFIG_DIR installPath"
rm -f "$cfg/plugins/installed_plugins.json"
# ... and so is the default plugin cache (no CODEX_REVIEW_PLUGIN_ROOT).
mkdir -p "$cfg/plugins/cache/claude-plugins-official/pr-review-toolkit"
cp -r "$plugins/1.0.9" "$cfg/plugins/cache/claude-plugins-official/pr-review-toolkit/"
: >"$work/args"; : >"$work/pwd"; rm -f "$work/stdin"; out="$work/stdout"
env -u CODEX_REVIEW_PLUGIN_ROOT CLAUDE_CONFIG_DIR="$cfg" CODEX_ARGS="$work/args" CODEX_STDIN="$work/stdin" \
  CODEX_PWD="$work/pwd" CODEX_STUB_OUT="$good" PATH="$stub:$PATH" "$bin" 42 code-reviewer >"$out" 2>"$work/stderr"
rc=$?
[ "$rc" = 0 ] && grep -qF 'BODY_OF_1.0.9' "$work/stdin" && ! grep -qF 'BODY_OF_HOME' "$work/stdin" \
  && ok "the default plugin cache is under CLAUDE_CONFIG_DIR, not ~/.claude" || ng "CLAUDE_CONFIG_DIR plugin cache"
# The baseline prompt names the conventions under <config>, the dir the sandbox
# lets codex read, not a hard-coded ~/.claude.
CLAUDE_CONFIG_DIR="$cfg" CODEX_STUB_OUT="$good" run 43 code-reviewer
# shellcheck disable=SC2088  # the literal ~/.claude must not appear (no expansion intended)
[ "$rc" = 0 ] && grep -qF "$cfg/CLAUDE.md" "$work/stdin" && grep -qF "$cfg/rules/" "$work/stdin" \
  && ! grep -qF '~/.claude' "$work/stdin" \
  && ok "the baseline prompt points at CLAUDE_CONFIG_DIR's conventions" || ng "baseline prompt config dir"
# A config dir name with a newline and a double quote is one key of the table,
# not several (a split key could name a dir that was never checked).
weird="$work/cfg"$'\n'"q\"x"
CLAUDE_CONFIG_DIR="$weird" CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 0 ] && grep -qF "\"$work/cfg\\nq\\\"x/CLAUDE.md\"=\"read\"" "$work/args" \
  && ! grep -qF ', "q' "$work/args" && ! grep -qF "\"$work/cfg\"=\"read\"" "$work/args" \
  && ok "a newline and a quote in a readable path stay inside one escaped key" || ng "newline path: $(grep filesystem "$work/args")"
# Do not leak the ~/.claude fixtures into later cases.
rm -rf "$HOME/.claude/plugins" "$home_inst"

# An agent definition that is empty after stripping (unclosed frontmatter) exits 3.
mkdir -p "$plugins/1.0.10/agents"
printf '%s\n' '---' 'name: broken' >"$plugins/1.0.10/agents/pr-test-analyzer.md"
CODEX_STUB_OUT="$good" run 42 pr-test-analyzer
[ "$rc" = 3 ] && ! codex_ran && ok "empty definition after frontmatter strip exits 3" || ng "unclosed frontmatter"

# An empty findings array is a valid, successful review.
CODEX_STUB_OUT='{"findings":[]}' run 42 code-reviewer
[ "$rc" = 0 ] && jq -e '.findings == []' "$out" >/dev/null && ok "empty findings succeed" || ng "empty findings"

# A missing or non-compiling findings lib stops the run with exit 6 before codex
# is started, not with exit 5 after a review was spent. Run copies of the script
# whose lib dir is broken in each way.
brk="$work/brk"; mkdir -p "$brk"; cp "$bin" "$brk/codex-review"; cp -r "$here/../bin/lib" "$brk/lib"
rm -f "$brk/lib/codex-review-findings.jq"
bin_orig="$bin"; bin="$brk/codex-review"
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 6 ] && ! codex_ran && [ ! -s "$out" ] && grep -qF 'codex-review-findings.jq' "$work/stderr" \
  && ok "a missing findings lib exits 6 without running codex" || ng "missing lib"
printf 'def valid_finding: (;\n' >"$brk/lib/codex-review-findings.jq"
CODEX_STUB_OUT="$good" run 42 code-reviewer
[ "$rc" = 6 ] && ! codex_ran && [ ! -s "$out" ] && ok "a findings lib that does not compile exits 6 without running codex" || ng "broken lib"
# A schema file that is empty, holds two values or lacks the perspective property
# stops the run (exit 6, setup) before codex.
cp "$here/../bin/lib/codex-review-findings.jq" "$brk/lib/codex-review-findings.jq"
for bad in '' '   ' '{"properties":{}}' '{}{}' '[]'; do
  printf '%s' "$bad" >"$brk/lib/codex-review-schema.json"
  CODEX_STUB_OUT="$good" run 42 code-reviewer
  [ "$rc" = 6 ] && ! codex_ran && [ ! -s "$out" ] && kind_is setup && ok "schema file '$bad' exits 6 (setup) without running codex" || ng "schema file '$bad'"
done
bin="$bin_orig"

# --new-dir. HOME is $outhome (outside /tmp) so that ~/.claude/jobs is a root of
# its own. new_dir [VAR=value ...]: runs `codex-review --new-dir` under env with
# CLAUDE_JOB_DIR unset unless given; sets rc and nd (the printed path).
new_dir() {
  out="$work/stdout"; : >"$work/args"
  env -u CLAUDE_JOB_DIR HOME="$outhome" "$@" CODEX_ARGS="$work/args" PATH="$stub:$PATH" \
    "$bin" --new-dir >"$out" 2>"$work/stderr"
  rc=$?
  nd="$(cat "$out")"
}
tmp_real="$(readlink -f /tmp)"
# nd_made_in <parent>: true iff $nd is a dir named <parent>/codex-review.XXXXXX,
# the form --new-dir makes. Anything the test removes or writes into must pass it,
# so a regression that prints some other path cannot make the test delete it.
nd_made_in() { [ -d "$nd" ] && [ "$(dirname "$nd")" = "$1" ] && [[ "$(basename "$nd")" == codex-review.?????? ]]; }
# rm_nd <parent>: remove $nd, only if nd_made_in <parent>.
rm_nd() { if nd_made_in "$1"; then rm -rf "$nd"; fi; }
mkdir -p "$outhome/.claude/jobs/j2"
new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j2"
jobtmp="$(readlink -f "$outhome/.claude/jobs/j2")/tmp"
[ "$rc" = 0 ] && [ "$(wc -l <"$out")" = 1 ] && nd_made_in "$jobtmp" && ! codex_ran && [ ! -s "$work/stderr" ] \
  && ok "--new-dir creates the dir under <CLAUDE_JOB_DIR>/tmp" || ng "new-dir job dir: $nd"
# A prohibitions file written into it is accepted by a review.
if nd_made_in "$jobtmp"; then
  printf 'NEWDIR_PROHIBITION\n' >"$nd/prohibitions.txt"
  HOME="$outhome" CODEX_STUB_OUT="$good" run 42 code-reviewer "$nd/prohibitions.txt"
  [ "$rc" = 0 ] && grep -qF NEWDIR_PROHIBITION "$work/stdin" \
    && ok "a prohibitions file in the --new-dir dir is accepted" || ng "new-dir prohibitions"
fi
nd1="$nd"; new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j2"
[ "$rc" = 0 ] && nd_made_in "$jobtmp" && [ "$nd" != "$nd1" ] && ok "--new-dir makes a new dir each run" || ng "new-dir fresh"
# A CLAUDE_JOB_DIR reached through a symlink: the printed path is the resolved one.
ln -s "$outhome/.claude/jobs/j2" "$outhome/.claude/jobs/j2-link"
new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j2-link"
[ "$rc" = 0 ] && nd_made_in "$jobtmp" && [ "$nd" = "$(readlink -f "$nd")" ] \
  && ok "--new-dir prints the readlink -f path when CLAUDE_JOB_DIR is a symlink" || ng "new-dir symlinked job dir: $nd"
# Without CLAUDE_JOB_DIR the dir goes directly under /tmp, silently.
new_dir
[ "$rc" = 0 ] && nd_made_in "$tmp_real" && [ ! -s "$work/stderr" ] \
  && ok "--new-dir without CLAUDE_JOB_DIR creates the dir directly under /tmp" || ng "new-dir unset: $nd"
rm_nd "$tmp_real"
# A CLAUDE_JOB_DIR that is set but not usable falls back to /tmp, saying why on
# stderr, and creates nothing under the job dir.
outjob="$outhome/elsewhere/job"; mkdir -p "$outjob"
new_dir CLAUDE_JOB_DIR="$outjob"
[ "$rc" = 0 ] && nd_made_in "$tmp_real" && [ ! -e "$outjob/tmp" ] && grep -qF 'not using CLAUDE_JOB_DIR' "$work/stderr" \
  && ok "--new-dir with a CLAUDE_JOB_DIR outside the roots uses /tmp and says why" || ng "new-dir outside: $nd"
rm_nd "$tmp_real"
# A job dir under the roots whose tmp/ is a symlink leading outside them is not used.
mkdir -p "$outhome/.claude/jobs/j3"; ln -s "$outjob" "$outhome/.claude/jobs/j3/tmp"
new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j3"
[ "$rc" = 0 ] && nd_made_in "$tmp_real" && [ -z "$(ls -A "$outjob")" ] && grep -qF 'resolves outside' "$work/stderr" \
  && ok "--new-dir with a job tmp/ that resolves outside the roots uses /tmp and says why" || ng "new-dir tmp symlink: $nd"
rm_nd "$tmp_real"
# mkdir failing (tmp is a regular file) is reported with mkdir's own message, then /tmp.
mkdir -p "$outhome/.claude/jobs/j4"; : >"$outhome/.claude/jobs/j4/tmp"
new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j4"
[ "$rc" = 0 ] && nd_made_in "$tmp_real" && grep -qF 'not using CLAUDE_JOB_DIR' "$work/stderr" && grep -qF 'mkdir:' "$work/stderr" \
  && ok "--new-dir with an uncreatable job tmp/ reports mkdir's message and uses /tmp" || ng "new-dir mkdir failure: $nd"
rm_nd "$tmp_real"
# A job tmp/ that exists but is not writable: mktemp fails, and /tmp is used with
# the reason on stderr (not an exit 6).
mkdir -p "$outhome/.claude/jobs/j5/tmp"; chmod 555 "$outhome/.claude/jobs/j5/tmp"
if [ -w "$outhome/.claude/jobs/j5/tmp" ]; then
  echo "skip: a chmod 555 dir is writable (running as root?); unwritable job tmp/ case not run"
else
  new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j5"
  [ "$rc" = 0 ] && nd_made_in "$tmp_real" && grep -qF 'not using CLAUDE_JOB_DIR' "$work/stderr" && grep -qF 'mktemp' "$work/stderr" \
    && [ "$(wc -l <"$out")" = 1 ] \
    && ok "--new-dir with an unwritable job tmp/ reports mktemp's message and uses /tmp" || ng "new-dir unwritable tmp: $nd"
  rm_nd "$tmp_real"
fi
chmod 755 "$outhome/.claude/jobs/j5/tmp"
out="$work/stdout"
env PATH="$stub:$PATH" "$bin" --new-dir extra >"$out" 2>"$work/stderr"; rc=$?
[ "$rc" = 1 ] && [ ! -s "$out" ] && ok "--new-dir with another argument is rejected" || ng "new-dir extra arg"

# trace: turns are turn.completed events, commands are completed command_execution
# items (not started ones, not other item types); files_read is always null.
evs="$(printf '%s\n' \
  '{"type":"item.started","item":{"id":"i0","type":"command_execution","command":"ls","status":"in_progress"}}' \
  '{"type":"item.completed","item":{"id":"i0","type":"command_execution","command":"ls","aggregated_output":"","exit_code":0,"status":"completed"}}' \
  '{"type":"item.completed","item":{"id":"i1","type":"command_execution","command":"sed -n 1,5p x","aggregated_output":"","exit_code":0,"status":"completed"}}' \
  '{"type":"item.completed","item":{"id":"i2","type":"agent_message","text":"done"}}' \
  '{"type":"item.completed","item":{"id":"i3","type":"reasoning","text":"r"}}' \
  '{"type":"item.completed","item":"x"}' \
  '{"type":"turn.completed","usage":{"input_tokens":5,"cached_input_tokens":0,"output_tokens":1}}' \
  'not json' \
  '{"type":"turn.completed","usage":{"input_tokens":1,"cached_input_tokens":0,"output_tokens":1}}')"
CODEX_STUB_OUT="$good" CODEX_STUB_EVENTS="$evs" run 42 code-reviewer
# Two turns: counted as 2, and usage is the last turn's. An item that is not an
# object is not a command.
[ "$rc" = 0 ] && jq -e '.trace == {"turns": 2, "commands": 2, "files_read": null} and .usage.input_tokens == 1' "$out" >/dev/null \
  && ok "trace counts turns and completed command_execution items" || ng "trace counts"

# Prompt variant by PR parity. A fixture checkout holds convention files with
# identifiable bodies; the diff changes sub/a.sh only.
repo="$work/repo"
mkdir -p "$repo/sub" "$repo/other" "$repo/.claude/rules" "$repo/sub/.claude"
git -C "$repo" init -q
printf 'ROOT_CLAUDE\n' >"$repo/CLAUDE.md"
printf 'ROOT_LOCAL\n' >"$repo/CLAUDE.local.md"
printf 'SUB_CLAUDE\n' >"$repo/sub/CLAUDE.md"
printf 'OTHER_CLAUDE\n' >"$repo/other/CLAUDE.md"
printf 'echo\n' >"$repo/sub/a.sh"
# Exists, so only the parsing of the diff keeps it out (a hunk line that looks like a header).
printf 'echo\n' >"$repo/other/fake.sh"
mkdir -p "$repo/ren"; printf 'REN_CLAUDE\n' >"$repo/ren/CLAUDE.md"; printf 'echo\n' >"$repo/ren/new.sh"
printf 'SECRET_OUTSIDE\n' >"$work/secret.txt"
ln -s "$work/secret.txt" "$repo/sub/.claude/CLAUDE.md"  # resolves outside the checkout
# rule <name> <paths frontmatter lines or ""> <body>
rule() {
  local f="$repo/.claude/rules/$1.md"
  if [ -n "$2" ]; then printf -- '---\n%s\ndescription: FM_MARKER\n---\n%s\n' "$2" "$3" >"$f"
  else printf '%s\n' "$3" >"$f"; fi
}
rule match-dir 'paths:
  - "sub/**"' MATCH_DIR_BODY
rule match-any-depth "paths:
  - '**/*.sh'" MATCH_ANY_DEPTH_BODY
rule match-brace 'paths:
  - "sub/{b,a}.sh"' MATCH_BRACE_BODY
rule match-inline 'paths: ["docs/**", "sub/a.sh"]' MATCH_INLINE_BODY
rule match-question 'paths: "sub/?.sh"' MATCH_QUESTION_BODY
rule nomatch-star 'paths:
  - "*.sh"' NOMATCH_STAR_BODY
rule nomatch-dir 'paths:
  - "other/**"' NOMATCH_DIR_BODY
rule always '' "$(printf '# Title\n\n## Always heading\n\nALWAYS_BODY')"
mkdir -p "$HOME/.claude/rules"
printf -- '---\npaths:\n  - "**/sub/*.sh"\n---\nGLOBAL_MATCH_BODY\n' >"$HOME/.claude/rules/gmatch.md"
printf -- '## Global always\nGLOBAL_ALWAYS_BODY\n' >"$HOME/.claude/rules/galways.md"
printf '%s\n' 'diff --git a/sub/a.sh b/sub/a.sh' '--- a/sub/a.sh' '+++ b/sub/a.sh' '@@ -1 +1 @@' \
  '-echo' '+echo x' '+++ b/other/fake.sh' \
  'diff --git a/old.sh b/ren/new.sh' 'similarity index 100%' 'rename from old.sh' 'rename to ren/new.sh' >"$work/diff-sub"
# run_repo <pr>: run the wrapper in the fixture checkout with that diff.
run_repo() {
  pushd "$repo" >/dev/null || exit 1
  GH_DIFF_FILE="$work/diff-sub" CODEX_STUB_OUT="$good" run "$1" code-reviewer
  popd >/dev/null || exit 1
}
has() { grep -qF -- "$1" "$work/stdin"; }
# A failed run still says its variant on stderr.
GH_FAIL=1 run 43 code-reviewer
[ "$rc" = 2 ] && grep -qxF 'codex-review: variant: baseline' "$work/stderr" && kind_is gh \
  && ok "a failed run says its variant on stderr" || ng "variant line on failure"
run_repo 43
[ "$rc" = 0 ] && jq -e '.variant == "baseline"' "$out" >/dev/null \
  && has "Read the repository's CLAUDE.md files" && ! has ROOT_CLAUDE && ! has MATCH_DIR_BODY \
  && ok "an odd PR gets the baseline prompt" || ng "baseline variant"
run_repo 42
if [ "$rc" = 0 ] && jq -e '.variant == "scoped"' "$out" >/dev/null && ! has "Read the repository's CLAUDE.md files"; then
  ok "an even PR gets the scoped prompt"
else ng "scoped variant"; fi
for m in ROOT_CLAUDE ROOT_LOCAL SUB_CLAUDE MATCH_DIR_BODY MATCH_ANY_DEPTH_BODY MATCH_BRACE_BODY \
    MATCH_QUESTION_BODY MATCH_INLINE_BODY GLOBAL_MATCH_BODY REN_CLAUDE 'Always heading' 'Global always' '.claude/rules/always.md'; do
  has "$m" && ok "scoped prompt holds $m" || ng "scoped prompt lacks $m"
done
for m in OTHER_CLAUDE NOMATCH_STAR_BODY NOMATCH_DIR_BODY ALWAYS_BODY GLOBAL_ALWAYS_BODY FM_MARKER SECRET_OUTSIDE; do
  has "$m" && ng "scoped prompt holds $m" || ok "scoped prompt leaves out $m"
done
# Root CLAUDE.md comes before the subdirectory one, and the conventions (including a global rule) sit inside one marker block.
cm="$(grep -o 'BEGIN-CONVENTIONS-[0-9a-f]*' "$work/stdin" | head -n 1)"
if [ -n "$cm" ] && [ "$(grep -c "^END-${cm#BEGIN-}\$" "$work/stdin")" = 1 ] \
  && [ "$(grep -n -m1 -xF ROOT_CLAUDE "$work/stdin" | cut -d: -f1)" -lt "$(grep -n -m1 -xF SUB_CLAUDE "$work/stdin" | cut -d: -f1)" ] \
  && [ "$(grep -n -m1 "^$cm\$" "$work/stdin" | cut -d: -f1)" -lt "$(grep -n -m1 -xF ROOT_CLAUDE "$work/stdin" | cut -d: -f1)" ] \
  && [ "$(grep -n -m1 -xF GLOBAL_MATCH_BODY "$work/stdin" | cut -d: -f1)" -lt "$(grep -n "^END-${cm#BEGIN-}\$" "$work/stdin" | cut -d: -f1)" ]; then
  ok "conventions sit inside their own marker block, root first"
else ng "conventions block: $(cat "$work/stdin")"; fi
# Past the 64 KiB cap a matching rule is listed by path only, and stderr names it.
{ printf -- '---\npaths:\n  - "sub/**"\n---\nBIG_BODY_START\n'; head -c 70000 /dev/zero | tr '\0' 'x'; printf '\n'; } >"$repo/.claude/rules/zz-big.md"
run_repo 42
[ "$rc" = 0 ] && ! has BIG_BODY_START && has '.claude/rules/zz-big.md' && has MATCH_DIR_BODY \
  && grep -qF 'listed by path only: .claude/rules/zz-big.md' "$work/stderr" \
  && ok "a convention file past the cap is listed by path and named on stderr" || ng "size cap"
rm -f "$repo/.claude/rules/zz-big.md"

# run_in <dir> <pr> <diff-file>: run the wrapper in <dir> with that diff.
run_in() {
  pushd "$1" >/dev/null || exit 1
  GH_DIFF_FILE="$3" CODEX_STUB_OUT="$good" run "$2" code-reviewer
  popd >/dev/null || exit 1
}
# A file the PR adds (absent from the checkout), a mode-only change and a deletion:
# the first two pull their path-scoped rule, the deletion does not.
rule match-new 'paths:
  - "newdir/**"' NEWDIR_BODY
rule match-mode 'paths:
  - "modeonly/x.sh"' MODEONLY_BODY
rule match-deleted 'paths:
  - "deleted/**"' DELETED_BODY
printf '%s\n' 'diff --git a/newdir/added.sh b/newdir/added.sh' 'new file mode 100644' '--- /dev/null' '+++ b/newdir/added.sh' \
  '@@ -0,0 +1 @@' '+echo' \
  'diff --git a/modeonly/x.sh b/modeonly/x.sh' 'old mode 100644' 'new mode 100755' \
  'diff --git a/deleted/y.sh b/deleted/y.sh' 'deleted file mode 100644' '--- a/deleted/y.sh' '+++ /dev/null' '@@ -1 +0,0 @@' '-echo' >"$work/diff-new"
run_in "$repo" 42 "$work/diff-new"
[ "$rc" = 0 ] && has NEWDIR_BODY && has MODEONLY_BODY && ! has DELETED_BODY \
  && ok "a rule matches a file the PR adds and a mode-only change, not a deletion" || ng "changed files absent from the checkout"
# Negative globs: `?` does not cross `/`, `.` is a literal dot.
rule neg-question 'paths: "sub?a.sh"' NEG_QUESTION_BODY
rule neg-dot 'paths: "sub/a.sh"' NEG_DOT_BODY
run_in "$repo" 42 "$work/diff-sub"
[ "$rc" = 0 ] && has MATCH_DIR_BODY && ! has NEG_QUESTION_BODY \
  && ok "a ? glob does not match across /" || ng "? crosses /"
printf '%s\n' 'diff --git a/sub/aXsh b/sub/aXsh' '--- a/sub/aXsh' '+++ b/sub/aXsh' '@@ -1 +1 @@' '-a' '+b' >"$work/diff-dot"
run_in "$repo" 42 "$work/diff-dot"
[ "$rc" = 0 ] && has MATCH_DIR_BODY && ! has NEG_DOT_BODY \
  && ok "a . in a glob is not any character" || ng ". matches any character"
# A block list with a blank line and a comment line between its items stays one list.
rule blank-list 'paths:
  - "nomatch/**"

  # a comment
  - "sub/**"' BLANKLIST_BODY
run_in "$repo" 42 "$work/diff-sub"
[ "$rc" = 0 ] && has BLANKLIST_BODY \
  && ok "a glob after a blank line and a comment in a paths list still counts" || ng "paths list cut at a blank line"
# A very large always-loaded rule: the heading is read without a pipe, so no SIGPIPE.
{ printf '## Big heading\n'; yes xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx | head -n 30000; } >"$repo/.claude/rules/zz-huge.md"
run_in "$repo" 42 "$work/diff-sub"
[ "$rc" = 0 ] && has 'zz-huge.md -- Big heading' \
  && ok "a huge always-loaded rule is listed with its heading" || ng "huge always rule"
rm -f "$repo/.claude/rules/zz-huge.md"
# An empty paths and an invalid glob: listed, named on stderr, never inlined.
rule bad-glob 'paths: "sub/{a.sh"' "$(printf '## Bad heading\nBADGLOB_BODY')"
rule empty-paths 'paths: []' "$(printf '## Empty heading\nEMPTYPATHS_BODY')"
run_in "$repo" 42 "$work/diff-sub"
[ "$rc" = 0 ] && has 'bad-glob.md -- Bad heading' && has 'empty-paths.md -- Empty heading' \
  && ! has BADGLOB_BODY && ! has EMPTYPATHS_BODY \
  && grep -qF 'invalid glob' "$work/stderr" && grep -qF 'empty-paths.md has a paths key with no usable glob' "$work/stderr" \
  && ok "an invalid glob and an empty paths list the rule and say so on stderr" || ng "bad glob / empty paths"
rm -f "$repo/.claude/rules/bad-glob.md" "$repo/.claude/rules/empty-paths.md"
# A quoted path in the diff is skipped, and stderr says so.
printf '%s\n' 'diff --git "a/sp\303\251.sh" "b/sp\303\251.sh"' '--- "a/sp\303\251.sh"' '+++ "b/sp\303\251.sh"' '@@ -1 +1 @@' '-a' '+b' >"$work/diff-quoted"
run_in "$repo" 42 "$work/diff-quoted"
[ "$rc" = 0 ] && grep -qF 'skipped quoted path' "$work/stderr" \
  && ok "a quoted diff path is skipped with a stderr line" || ng "quoted path"
# A real .claude/CLAUDE.md in the checkout root is attached.
printf 'DOTCLAUDE_MARKER\n' >"$repo/.claude/CLAUDE.md"
run_in "$repo" 42 "$work/diff-sub"
[ "$rc" = 0 ] && has DOTCLAUDE_MARKER && ok ".claude/CLAUDE.md is attached" || ng ".claude/CLAUDE.md"
rm -f "$repo/.claude/CLAUDE.md"
# A rule that is a symlink out of its rules dir is not attached.
printf 'LEAK_RULE_MARKER\n' >"$work/leak-outside.md"
ln -s "$work/leak-outside.md" "$repo/.claude/rules/leak.md"
run_in "$repo" 42 "$work/diff-sub"
[ "$rc" = 0 ] && ! has LEAK_RULE_MARKER && ok "a rule symlinked out of the rules dir is not attached" || ng "rule symlink leak"
rm -f "$repo/.claude/rules/leak.md"
# .claude/rules itself a symlink out of the checkout: none of its rules is attached.
repo2="$work/repo2"; mkdir -p "$repo2/.claude" "$work/extrules"
git -C "$repo2" init -q
printf -- '---\npaths:\n  - "**"\n---\nEXT_RULE_MARKER\n' >"$work/extrules/ext.md"
ln -s "$work/extrules" "$repo2/.claude/rules"
run_in "$repo2" 42 "$work/diff-sub"
[ "$rc" = 0 ] && ! has EXT_RULE_MARKER && grep -qF 'resolves outside the checkout' "$work/stderr" \
  && ok "a .claude/rules symlinked out of the checkout is skipped" || ng "rules dir symlink leak"
# An unreadable rules dir fails the run instead of passing as a smaller scan.
mkdir -p "$repo/.claude/rules/locked"; chmod 000 "$repo/.claude/rules/locked"
if [ -r "$repo/.claude/rules/locked" ]; then
  echo "skip: a chmod 000 dir is readable (running as root?); unreadable rules dir case not run"
else
  run_in "$repo" 42 "$work/diff-sub"
  [ "$rc" = 6 ] && ! codex_ran && kind_is setup && ok "an unreadable rules dir stops the run (exit 6)" || ng "unreadable rules dir"
fi
chmod 755 "$repo/.claude/rules/locked"; rmdir "$repo/.claude/rules/locked"
rm -rf "$HOME/.claude/rules"
# A global rules dir that is a symlink as a whole still gets its matching rules attached.
mkdir -p "$work/realglobal" "$HOME/.claude"
printf -- '---\npaths:\n  - "**/sub/*.sh"\n---\nGSYM_BODY\n' >"$work/realglobal/gsym.md"
ln -s "$work/realglobal" "$HOME/.claude/rules"
run_in "$repo" 42 "$work/diff-sub"
[ "$rc" = 0 ] && has GSYM_BODY && ok "a symlinked global rules dir is scanned" || ng "symlinked global rules dir"
# ... and the sandbox may read the dir it resolves to, not only the link.
grep -qF "\"$(readlink -f "$work/realglobal")\"=\"read\"" "$work/args" \
  && ok "the resolved target of a symlinked rules dir is readable in the sandbox" || ng "resolved rules dir not readable"
rm -f "$HOME/.claude/rules"
# No convention file at all: stderr says what is missing and the prompt says none applies.
repo3="$work/repo3"; mkdir -p "$repo3"; git -C "$repo3" init -q
run_in "$repo3" 42 "$work/diff-sub"
[ "$rc" = 0 ] && grep -qF 'no global rules dir' "$work/stderr" \
  && grep -qF 'conventions: 0 inlined, 0 listed, 0 left out' "$work/stderr" && has 'No convention file applies' \
  && ok "an empty convention set is reported on stderr and in the prompt" || ng "empty conventions"

# trace is null when codex's events hold no turn.completed event.
CODEX_STUB_OUT="$good" CODEX_STUB_EVENTS='{"type":"thread.started"}' run 42 code-reviewer
[ "$rc" = 0 ] && jq -e '.trace == null' "$out" >/dev/null && grep -qF 'trace is null' "$work/stderr" \
  && ok "trace is null when no turn.completed event was read" || ng "trace null without turns"

# --since: an incremental review. The checkout is a fixture repo: c1 holds
# base/x.sh, c2 adds inc/y.sh, and a side commit branches off c1 (not an
# ancestor of c2). Two rules are scoped to base/ and inc/, so the prompt shows
# which diff the changed files were read from.
srepo="$work/srepo"; mkdir -p "$srepo/base" "$srepo/.claude/rules" "$srepo/inc"
GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$srepo" init -q -b main
git_c() { GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$srepo" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
printf -- '---\npaths:\n  - "inc/**"\n---\nINC_BODY\n' >"$srepo/.claude/rules/inc.md"
printf -- '---\npaths:\n  - "base/**"\n---\nBASE_BODY\n' >"$srepo/.claude/rules/base.md"
printf 'echo BASE_LINE\n' >"$srepo/base/x.sh"
git_c add -A && git_c commit -q -m c1
c1="$(git -C "$srepo" rev-parse HEAD)"
# The base branch as the checkout knows it: at c1, so no base update is in c1..c2.
git_c update-ref refs/remotes/origin/main "$c1"
printf 'echo INC_LINE\n' >"$srepo/inc/y.sh"
git_c add -A && git_c commit -q -m c2
c2="$(git -C "$srepo" rev-parse HEAD)"
git_c switch -q -c side "$c1"
printf 'echo SIDE\n' >"$srepo/side.sh"
git_c add -A && git_c commit -q -m side
side="$(git -C "$srepo" rev-parse HEAD)"
git_c switch -q main
# A base update merged into the PR after c2: base2 (off c1, adds base_side.sh)
# is merged into branch prm (off c2), then c3 adds inc/z.sh. origin/main is base2.
git_c switch -q -c base2 "$c1"
printf 'echo BASE_SIDE\n' >"$srepo/base_side.sh"
git_c add -A && git_c commit -q -m base2
base2="$(git -C "$srepo" rev-parse HEAD)"
git_c switch -q -c prm "$c2"
git_c merge -q --no-ff --no-edit "$base2"
printf 'echo Z_LINE\n' >"$srepo/inc/z.sh"
git_c add -A && git_c commit -q -m c3
c3="$(git -C "$srepo" rev-parse HEAD)"
git_c switch -q main
# run_since <args...>: the wrapper in the fixture checkout, the PR head being c2 (or $PR_HEAD).
run_since() {
  pushd "$srepo" >/dev/null || exit 1
  GH_HEAD_SHA="${PR_HEAD:-$c2}" CODEX_STUB_OUT="$good" run "$@"
  popd >/dev/null || exit 1
}
run_since 42 code-reviewer --since "$c1"
if [ "$rc" = 0 ] && jq -e --arg c1 "$c1" --arg c2 "$c2" '.since == $c1 and .head_sha == $c2 and .variant == "scoped"' "$out" >/dev/null \
  && has INC_LINE && ! has BASE_LINE && has INC_BODY && ! has BASE_BODY \
  && has "it holds only what changed after commit $c1" \
  && grep -qxF "codex-review: since: $c1" "$work/stderr"; then
  ok "--since reviews the local diff since that commit: its files pick the rules, since is in the output and on stderr"
else ng "--since ancestor: $(cat "$work/stdin")"; fi
run_since 43 code-reviewer --since "$c1"
[ "$rc" = 0 ] && jq -e '.variant == "baseline" and .since != null' "$out" >/dev/null && has INC_LINE && ! has BASE_LINE \
  && ok "--since also narrows the diff of the baseline variant" || ng "--since baseline"
# Without --since the whole PR diff (from gh) is used and since is null.
run_since 42 code-reviewer
[ "$rc" = 0 ] && jq -e '.since == null' "$out" >/dev/null && grep -qxF 'codex-review: since: none' "$work/stderr" \
  && ! has 'it holds only what changed' && ok "without --since the output has since null and stderr says none" || ng "no --since"
# An abbreviated commit id is resolved to the full one in the output.
run_since 42 code-reviewer --since "${c1:0:8}"
[ "$rc" = 0 ] && jq -e --arg c1 "$c1" '.since == $c1' "$out" >/dev/null \
  && ok "an abbreviated --since is output as the full commit id" || ng "abbreviated since"
# The diff is local: gh pr diff failing does not matter, and a path-prefix config cannot hide the changed files.
git -C "$srepo" config diff.noprefix true
GH_FAIL_DIFF=1 run_since 42 code-reviewer --since "$c1"
git -C "$srepo" config --unset diff.noprefix
[ "$rc" = 0 ] && has INC_BODY && ok "--since does not call gh pr diff and ignores diff.noprefix" || ng "local diff"
# Argument placement: before the positionals, and next to a prohibitions file.
run_since --since "$c1" 42 code-reviewer
[ "$rc" = 0 ] && jq -e '.since != null and .pr == 42' "$out" >/dev/null && ok "--since may come before the positionals" || ng "since first"
run_since 42 code-reviewer "$work/prohib" --since "$c1"
[ "$rc" = 0 ] && has PROHIBITION_MARKER && jq -e '.since != null' "$out" >/dev/null \
  && ok "--since coexists with a prohibitions file" || ng "since with prohibitions"
pushd "$srepo" >/dev/null || exit 1
CODEX_STUB_OUT="$good" run --new-dir
popd >/dev/null || exit 1
[ "$rc" = 0 ] && [ -d "$(cat "$out")" ] && ok "--new-dir is unaffected" || ng "--new-dir"
# since_fail <name> <exit> <kind> <args...>: a --since failure that never starts codex.
since_fail() {
  local name="$1" want_rc="$2" want_kind="$3"; shift 3
  run_since "$@"
  [ "$rc" = "$want_rc" ] && ! codex_ran && [ ! -s "$out" ] && kind_is "$want_kind" \
    && ok "$name exits $want_rc ($want_kind) without running codex" || ng "$name"
}
since_fail "a --since that is not an ancestor of the head" 7 since 42 code-reviewer --since "$side"
since_fail "a --since missing from the checkout" 7 since 42 code-reviewer --since dddddddddddddddddddddddddddddddddddddddd
pushd "$srepo" >/dev/null || exit 1
GH_HEAD_SHA=eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee CODEX_STUB_OUT="$good" run 42 code-reviewer --since "$c1"
popd >/dev/null || exit 1
unset GH_HEAD_SHA
[ "$rc" = 7 ] && ! codex_ran && kind_is since && grep -qF 'not in the local checkout' "$work/stderr" \
  && ok "a PR head missing from the checkout exits 7 (since) without fetching or running codex" || ng "head not local"
since_fail "--since equal to the head (empty diff)" 1 usage 42 code-reviewer --since "$c2"
since_fail "a --since too short" 1 usage 42 code-reviewer --since abc12
since_fail "a --since that is not hex" 1 usage 42 code-reviewer --since zzzzzzz
since_fail "a --since that starts with a dash" 1 usage 42 code-reviewer --since -abcdef1
since_fail "a --since that looks like an option" 1 usage 42 code-reviewer --since --output=x
since_fail "a --since without a value" 1 usage 42 code-reviewer --since
since_fail "--since given twice" 1 usage 42 code-reviewer --since "$c1" --since "$c1"
# since_fail also pins that a failed --since run still says its scope on stderr
# (the tally reads it from there), and tells "not an ancestor" from a git error.
run_since 42 code-reviewer --since "$side"
grep -qxF "codex-review: since: $side" "$work/stderr" && grep -qF 'is not an ancestor of the PR head' "$work/stderr" \
  && ok "a failed --since run still prints its since line; a non-ancestor says so" || ng "since line on failure"
# A history that cannot be read is a git failure, not "not an ancestor".
c1_tree="$(git -C "$srepo" rev-parse "$c1^{tree}")"
bad_parent="$(git_c commit-tree -m p "$c1_tree")"
bad_head="$(git_c commit-tree -m x -p "$bad_parent" "$c1_tree")"
rm -f "$srepo/.git/objects/${bad_parent:0:2}/${bad_parent:2}"
PR_HEAD="$bad_head" run_since 42 code-reviewer --since "$c1"
[ "$rc" = 7 ] && kind_is since && grep -qF 'could not tell whether' "$work/stderr" && ! grep -qF 'is not an ancestor of the PR head' "$work/stderr" \
  && ok "an ancestry check that fails in git is told from a non-ancestor" || ng "is-ancestor error"

# Base updates merged into the PR after --since are not part of the increment:
# c2 -> (merge of base2) -> c3, reviewed since c2, shows c3 only.
git_c update-ref refs/remotes/origin/main "$base2"
PR_HEAD="$c3" run_since 42 code-reviewer --since "$c2"
if [ "$rc" = 0 ] && has Z_LINE && ! has BASE_SIDE && ! has 'echo INC_LINE'; then
  ok "--since leaves out a base merge: the increment is the PR's own commits after it"
else ng "base merge in the increment: $(cat "$work/stdin")"; fi
# With --increment the same range, and the changed-file list.
inc="$work/inc"; mkdir -p "$inc"
run_inc() { pushd "$srepo" >/dev/null || exit 1; GH_HEAD_SHA="${PR_HEAD:-$c2}" run --increment "$@"; popd >/dev/null || exit 1; }
PR_HEAD="$c3" run_inc 42 "$c2" "$inc"
if [ "$rc" = 0 ] && [ ! -s "$out" ] && ! codex_ran && grep -qF Z_LINE "$inc/increment.diff" && ! grep -qF BASE_SIDE "$inc/increment.diff" \
  && [ "$(cat "$inc/increment.files")" = inc/z.sh ]; then
  ok "--increment writes the increment and its changed files without running codex"
else ng "--increment with a base merge"; fi
# Without a base merge after since, it is the plain diff (also c1 -> c2 here).
git_c update-ref refs/remotes/origin/main "$c1"
run_inc 42 "$c1" "$inc"
[ "$rc" = 0 ] && grep -qF INC_LINE "$inc/increment.diff" && [ "$(cat "$inc/increment.files")" = inc/y.sh ] \
  && ok "--increment without a base merge is the plain diff" || ng "--increment plain"
# An empty increment is exit 8, not a failure, and leaves no stale file.
run_inc 42 "$c2" "$inc"
[ "$rc" = 8 ] && [ ! -e "$inc/increment.diff" ] && [ ! -e "$inc/increment.files" ] \
  && [ "$(tail -n 1 "$work/stderr")" = 'codex-review: increment: empty' ] && ! codex_ran \
  && ok "--increment on an empty increment exits 8 and removes stale files" || ng "--increment empty"
# A base merge that cancels out is also empty: c3 itself is not, so since=c3.
git_c update-ref refs/remotes/origin/main "$base2"
PR_HEAD="$c3" run_inc 42 "$c3" "$inc"
[ "$rc" = 8 ] && ok "--increment since the head itself is empty" || ng "--increment head"
for bad in "42 $side $inc:7" "42 zzzzzzz $inc:1" "42 $c1 $work/nodir:1" "42 $c1 /var/tmp:1" "abc $c1 $inc:1"; do
  # shellcheck disable=SC2086
  run_inc ${bad%:*}
  [ "$rc" = "${bad##*:}" ] && [ ! -e "$inc/increment.diff" ] && ! codex_ran && ok "--increment ${bad%:*} exits ${bad##*:}" || ng "--increment $bad"
done
run_inc 42 "$c1" "$inc" extra
[ "$rc" = 1 ] && ok "--increment with a fifth argument is bad arguments" || ng "--increment extra"
# The base branch must be known to the checkout (nothing is fetched).
git_c update-ref -d refs/remotes/origin/main
run_inc 42 "$c1" "$inc"
[ "$rc" = 7 ] && kind_is since && grep -qF 'origin/main' "$work/stderr" && ok "--increment without origin/<base> exits 7" || ng "--increment no base ref"
run_since 42 code-reviewer --since "$c1"
[ "$rc" = 7 ] && ! codex_ran && kind_is since && ok "--since without origin/<base> exits 7 without running codex" || ng "--since no base ref"
git_c update-ref refs/remotes/origin/main "$c1"
# The diff ends at the PR head, not at the checkout's HEAD.
git_c switch -q side
run_since 42 code-reviewer --since "$c1"
git_c switch -q main
[ "$rc" = 0 ] && has INC_LINE && ! has 'echo SIDE' && ok "--since ends at the PR head even when the checkout is on another commit" || ng "checkout HEAD differs"

# A head that moved during the fetch is still refused with --since.
rm -f "$work/moved"
pushd "$srepo" >/dev/null || exit 1
GH_HEAD_SHA="$c2" GH_VIEW_MOVE_2ND="$work/moved" CODEX_STUB_OUT="$good" run 42 code-reviewer --since "$c1"
popd >/dev/null || exit 1
[ "$rc" = 2 ] && ! codex_ran && grep -qF 'PR head or base moved during fetch' "$work/stderr" \
  && ok "the head check around the fetch still applies with --since" || ng "head moved with since"

exit "$fail"
