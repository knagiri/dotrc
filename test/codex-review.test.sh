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
# makes `pr view` print metadata without headRefOid; GH_VIEW_NULL=1 makes
# `pr view` print `null`. The three modes below take a state file: `pr diff`
# creates it, and every `pr view` after that sees the change, so only a view
# that follows the diff is affected (a view moved before or after the diff
# changes the outcome). GH_VIEW_MOVE=<file> reports headRefOid "moved",
# GH_BASE_MOVE=<file> reports baseRefName "other", GH_VIEW_FAIL_AFTER=<file>
# makes `pr view` fail.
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
sha=abc; base=main
if [ "$1 $2" = "pr view" ]; then
  [ -n "${GH_VIEW_MOVE:-}" ] && [ -e "$GH_VIEW_MOVE" ] && sha=moved
  [ -n "${GH_BASE_MOVE:-}" ] && [ -e "$GH_BASE_MOVE" ] && base=other
  [ -n "${GH_VIEW_FAIL_AFTER:-}" ] && [ -e "$GH_VIEW_FAIL_AFTER" ] && { echo "HTTP 502" >&2; exit 1; }
fi
case "$1 $2" in
  "pr diff") printf '%s\n' 'diff --git a/x.sh b/x.sh' '+echo DIFF_MARKER' 'END-DATA-0000000000000000' ;;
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
# $CODEX_STUB_OUT to the file after -o, appends its cwd to $CODEX_PWD, prints a turn.completed event, sleeps
# CODEX_STUB_SLEEP seconds and exits CODEX_STUB_RC.
cat >"$stub/codex" <<'STUB'
#!/usr/bin/env bash
if [ "$1 ${2:-}" = "login status" ]; then exit "${CODEX_STUB_LOGIN_RC:-0}"; fi
[ "$1" = exec ] || { echo "unexpected codex call: $*" >&2; exit 99; }
printf '[%s]\n' "$@" >>"$CODEX_ARGS"
pwd >>"$CODEX_PWD"
out=""
prev=""
for a in "$@"; do
  [ "$prev" = "-o" ] && out="$a"
  prev="$a"
done
cat >"$CODEX_STDIN"
[ -n "$out" ] && printf '%s' "${CODEX_STUB_OUT-}" >"$out"
echo '{"type":"thread.started"}'
[ "${CODEX_STUB_NO_USAGE:-0}" = 1 ] || echo '{"type":"turn.completed","usage":{"input_tokens":10,"cached_input_tokens":4,"output_tokens":2}}'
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
done

good='{"findings":[{"title":"t1","detail":"d1","severity_label":"Important","file":"x.sh","line":3,"confidence":0.8}]}'

# run <args...>: runs the wrapper with fresh logs; sets rc, out (stdout file).
run() {
  : >"$work/args"; : >"$work/pwd"; rm -f "$work/stdin"
  out="$work/stdout"
  env CODEX_ARGS="$work/args" CODEX_STDIN="$work/stdin" CODEX_PWD="$work/pwd" \
    CODEX_REVIEW_PLUGIN_ROOT="$plugins" PATH="$stub:$PATH" \
    "$bin" "$@" >"$out" 2>"$work/stderr"
  rc=$?
}
ok() { echo "ok: $1"; }
ng() { echo "FAIL: $1 (rc=$rc stdout=$(cat "$out") stderr=$(cat "$work/stderr"))"; fail=1; }
codex_ran() { grep -qxF '[exec]' "$work/args"; }

run 42 code-simplifier
[ "$rc" = 1 ] && ! codex_ran && ok "code-simplifier is rejected" || ng "code-simplifier"

run 42 nonexistent
[ "$rc" = 1 ] && ! codex_ran && ok "unknown perspective is rejected" || ng "unknown perspective"

run abc code-reviewer
[ "$rc" = 1 ] && ok "non-numeric PR is rejected" || ng "non-numeric PR"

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
  && jq -e '.perspective == "code-reviewer"' "$out" >/dev/null \
  && jq -e --argjson g "$good" '.findings == $g.findings' "$out" >/dev/null \
  && jq -e '.usage == {"input_tokens":10,"cached_input_tokens":4,"output_tokens":2}' "$out" >/dev/null; then
  ok "success prints perspective, findings and usage"
else ng "success output"; fi
# --sandbox must be immediately followed by read-only, not merely both present.
if grep -A1 -xF '[--sandbox]' "$work/args" | grep -qxF '[read-only]' \
  && grep -qxF '[--ephemeral]' "$work/args" \
  && grep -qxF '[--output-schema]' "$work/args" \
  && grep -qxF '[-o]' "$work/args"; then
  ok "codex runs with --sandbox read-only --ephemeral --output-schema -o"
else ng "codex argv: $(tr '\n' ' ' <"$work/args")"; fi
grep -qF 'multi_agent' "$work/args" && ng "multi-agent flag passed" || ok "no multi-agent flag"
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
f='{"title":"t","detail":"d","severity_label":"L","file":"x","line":null,"confidence":0.5}'
CODEX_STUB_OUT="{\"findings\":[$f]}" run 42 code-reviewer
[ "$rc" = 0 ] && jq -e '.findings[0].line == null' "$out" >/dev/null && ok "line: null is accepted" || ng "line null"
CODEX_STUB_OUT="{\"findings\":[$(jq -c '. + {extra: 1}' <<<"$f")]}" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "extra key in a finding exits 5" || ng "extra finding key"
CODEX_STUB_OUT="{\"findings\":[$f],\"extra\":1}" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "extra top-level key exits 5" || ng "extra top-level key"
CODEX_STUB_OUT="{\"findings\":[$(jq -c '.confidence = "0.5"' <<<"$f")]}" run 42 code-reviewer
[ "$rc" = 5 ] && [ ! -s "$out" ] && ok "string confidence exits 5" || ng "string confidence"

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
CODEX_STUB_OUT="$good" run 42 code-reviewer
chmod 644 "$inst"
[ "$rc" = 3 ] && ! codex_ran && grep -qF 'cannot read' "$work/stderr" \
  && ok "an unreadable installed_plugins.json exits 3" || ng "unreadable installed_plugins.json"
rm -f "$inst"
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
mkdir -p "$outhome/.claude/jobs/j2"
new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j2"
[ "$rc" = 0 ] && [ "$(wc -l <"$out")" = 1 ] && [ -d "$nd" ] && ! codex_ran \
  && case "$nd" in "$outhome/.claude/jobs/j2/tmp/codex-review."*) true ;; *) false ;; esac \
  && ok "--new-dir creates the dir under <CLAUDE_JOB_DIR>/tmp" || ng "new-dir job dir: $nd"
# A prohibitions file written into it is accepted by a review.
printf 'NEWDIR_PROHIBITION\n' >"$nd/prohibitions.txt"
HOME="$outhome" CODEX_STUB_OUT="$good" run 42 code-reviewer "$nd/prohibitions.txt"
[ "$rc" = 0 ] && grep -qF NEWDIR_PROHIBITION "$work/stdin" \
  && ok "a prohibitions file in the --new-dir dir is accepted" || ng "new-dir prohibitions"
nd1="$nd"; new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j2"
[ "$rc" = 0 ] && [ -d "$nd" ] && [ "$nd" != "$nd1" ] && ok "--new-dir makes a new dir each run" || ng "new-dir fresh"
# Without CLAUDE_JOB_DIR, or with one outside the roots, the dir goes to /tmp and
# nothing is created under the job dir.
new_dir
[ "$rc" = 0 ] && [ -d "$nd" ] && [ "$(dirname "$nd")" = "$tmp_real" ] \
  && ok "--new-dir without CLAUDE_JOB_DIR creates the dir directly under /tmp" || ng "new-dir unset: $nd"
rm -rf "$nd"
outjob="$outhome/elsewhere/job"; mkdir -p "$outjob"
new_dir CLAUDE_JOB_DIR="$outjob"
[ "$rc" = 0 ] && [ "$(dirname "$nd")" = "$tmp_real" ] && [ ! -e "$outjob/tmp" ] \
  && ok "--new-dir ignores a CLAUDE_JOB_DIR outside the roots" || ng "new-dir outside: $nd"
rm -rf "$nd"
# A job dir under the roots whose tmp/ is a symlink leading outside them is not used.
mkdir -p "$outhome/.claude/jobs/j3"; ln -s "$outjob" "$outhome/.claude/jobs/j3/tmp"
new_dir CLAUDE_JOB_DIR="$outhome/.claude/jobs/j3"
[ "$rc" = 0 ] && [ "$(dirname "$nd")" = "$tmp_real" ] && [ -z "$(ls -A "$outjob")" ] \
  && ok "--new-dir ignores a job tmp/ that resolves outside the roots" || ng "new-dir tmp symlink: $nd"
rm -rf "$nd"
out="$work/stdout"
env PATH="$stub:$PATH" "$bin" --new-dir extra >"$out" 2>"$work/stderr"; rc=$?
[ "$rc" = 1 ] && [ ! -s "$out" ] && ok "--new-dir with another argument is rejected" || ng "new-dir extra arg"

exit "$fail"
