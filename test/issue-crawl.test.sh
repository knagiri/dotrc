#!/usr/bin/env bash
# Functional tests for bin/issue-crawl. Every command the crawler can reach --
# gh, mise, claude, agy, agent-queue, agent-worktree, tmux and gh-issue-group --
# is a stub on PATH that records its argv, so no test reads or writes a real
# repo, starts a session, or touches a daemon or tmux server. gh answers from
# JSON fixtures in $fix; the clustering agents answer with $fix/plan.json. No
# test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
cd "$here/.." || exit 1
crawl="$here/../bin/issue-crawl"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT
fix="$tmp/fix"; mkdir -p "$fix"
calls="$tmp/calls"

# --- stubs --------------------------------------------------------------------
stubdir="$tmp/stub"; mkdir -p "$stubdir"
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh %s\n' "$*" >>"$CALLS"
has() { local a; for a in "${@:2}"; do [ "$a" = "$1" ] && return 0; done; return 1; }
after() { local p=""; for a in "${@:2}"; do [ "$p" = "$1" ] && { echo "$a"; return; }; p="$a"; done; }
# GH_FAIL=<word>_<word> (e.g. issue_list) makes that read fail.
[ "${GH_FAIL:-}" != "$1_${2:-}" ] || { echo "gh stub: forced failure" >&2; exit 1; }
# After claude -p has run: GH_FAIL_AFTER fails that read, and groups_after.json
# (if present) replaces groups.json, as if claude -p had rewritten the groups.
if [ -e "$FIX/claude_ran" ]; then
  [ "${GH_FAIL_AFTER:-}" != "$1_${2:-}" ] || { echo "gh stub: forced failure after claude" >&2; exit 1; }
  [ ! -e "$FIX/groups_after.json" ] || groups_file="$FIX/groups_after.json"
fi
groups_file="${groups_file:-$FIX/groups.json}"
case "$1 ${2:-}" in
  "issue list")
    # Every issue read must name the issue repo; anything else is a bug.
    [ "$(after -R "$@")" = "$ISSUE_REPO" ] || { echo "gh stub: issue list without -R $ISSUE_REPO: $*" >&2; exit 1; }
    if [ "$(after --label "$@")" = group ]; then cat "$groups_file"
    elif [ "$(after --label "$@")" = kind/task ]; then
      # Only started tasks are read: closing one that was never started is wrong.
      has status/delegated "$@" || { echo "gh stub: task list without status/delegated: $*" >&2; exit 1; }
      [ -z "${GH_FAIL_TASKS:-}" ] || { echo "gh stub: forced failure of the task list" >&2; exit 1; }
      cat "$FIX/tasks.json" 2>/dev/null || echo '[]'
    elif has --search "$@"; then cat "$FIX/obs_recent.json"
    else cat "$FIX/obs_open.json"; fi ;;
  "repo view")
    # The privacy check (bin/lib/issue-repo.sh): what its --jq prints.
    [ -z "${GH_EXIT_REPO:-}" ] || { echo "gh stub: forced failure" >&2; exit "$GH_EXIT_REPO"; }
    echo "${GH_PRIVATE-true}" ;;
  "pr list")
    # GH_FAIL_MERGED fails only the merged-PR read, past every other read.
    if [ -n "${GH_FAIL_MERGED:-}" ] && [ "$(after --state "$@")" = merged ]; then
      echo "gh stub: forced failure of the merged PR list" >&2; exit 1
    fi
    if has -R "$@"; then echo "gh stub: PRs are this repo's, not -R: $*" >&2; exit 1; fi
    if [ "$(after --state "$@")" = merged ]; then cat "$FIX/merged_prs.json" 2>/dev/null || echo '[]'
    else cat "$FIX/prs.json"; fi ;;
  *) echo "gh stub: unexpected: $*" >&2; exit 1 ;;
esac
STUB
cat >"$stubdir/mise" <<'STUB'
#!/usr/bin/env bash
printf 'mise %s\n' "$*" >>"$CALLS"
dir=""
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
cd "${dir:-.}" && exec "$@"
STUB
# The clustering agents. Each records its argv, the env and dir it runs in, and
# the prompt (to $AGENT_STDIN), then answers with $FIX/plan.json, where @TOKEN@
# becomes the token on the prompt's last line (as a model that read the whole
# prompt would). AGENT_RC makes it fail; AGENT_NO_TOKEN keeps @TOKEN@ as is.
cat >"$stubdir/agent-stub-lib" <<'STUB'
agent_record() {  # agent_record <name> <args...>
  printf '%s' "$1" >>"$CALLS"; printf ' [%s]' "${@:2}" >>"$CALLS"; echo >>"$CALLS"
  printf '%s-env TMUX_PANE=%s AGENT_QUEUE_IGNORE=%s MISE_ENV=%s GH_TOKEN=%s GITHUB_TOKEN=%s GH_REPO=%s CLAUDE_CODE_SESSION_ID=%s\n' "$1" \
    "${TMUX_PANE-unset}" "${AGENT_QUEUE_IGNORE-unset}" "${MISE_ENV-unset}" "${GH_TOKEN-unset}" "${GITHUB_TOKEN-unset}" \
    "${GH_REPO-unset}" "${CLAUDE_CODE_SESSION_ID-unset}" >>"$CALLS"
  printf '%s-dir entries=%s\n' "$1" "$(ls -A | wc -l)" >>"$CALLS"
  : >"$FIX/claude_ran"
}
agent_save_stdin() {
  [ -n "${AGENT_BATCH_DIR:-}" ] || return 0
  local n=0
  [ ! -f "$AGENT_BATCH_DIR/count" ] || n="$(cat "$AGENT_BATCH_DIR/count")"
  n=$((n + 1))
  printf '%s\n' "$n" >"$AGENT_BATCH_DIR/count"
  cp "$AGENT_STDIN" "$AGENT_BATCH_DIR/stdin-$n"
  AGENT_BATCH_NUM="$n"
}
agent_plan() {
  local token plan_file="$FIX/plan.json"
  if [ -n "${AGENT_BATCH_DIR:-}" ] && [ -n "${AGENT_BATCH_NUM:-}" ] && [ -e "$AGENT_BATCH_DIR/plan-$AGENT_BATCH_NUM.json" ]; then
    plan_file="$AGENT_BATCH_DIR/plan-$AGENT_BATCH_NUM.json"
  fi
  token="$(sed -n 's/^input_end token: //p' "$AGENT_STDIN" | tail -n1)"
  [ -z "${AGENT_NO_TOKEN:-}" ] || token="@TOKEN@"
  sed "s/@TOKEN@/$token/g" "$plan_file"
}
STUB
cat >"$stubdir/claude" <<'STUB'
#!/usr/bin/env bash
. "$(dirname "$0")/agent-stub-lib"
agent_record claude "$@"
cat >"$AGENT_STDIN"
agent_save_stdin
[ -z "${AGENT_ERR:-}" ] || printf '%s\n' "$AGENT_ERR" >&2
# AGENT_RAW replaces the answer (exit AGENT_RC, default 0).
[ -z "${AGENT_RAW:-}" ] || { printf '%s\n' "$AGENT_RAW"; exit "${AGENT_RC:-0}"; }
[ -z "${AGENT_RC:-}" ] || exit "$AGENT_RC"
jq -c '{type: "result", is_error: false, structured_output: .}' <(agent_plan)
STUB
cat >"$stubdir/agy" <<'STUB'
#!/usr/bin/env bash
. "$(dirname "$0")/agent-stub-lib"
agent_record agy "$@"
jq -jr '.message.content' >"$AGENT_STDIN"
agent_save_stdin
[ -z "${AGENT_ERR:-}" ] || printf '%s\n' "$AGENT_ERR" >&2
[ -z "${AGENT_RAW:-}" ] || { printf '%s\n' "$AGENT_RAW"; exit "${AGENT_RC:-0}"; }
[ -z "${AGENT_RC:-}" ] || exit "$AGENT_RC"
echo '{"event":"init"}'
jq -c '{event: "result", result: {status: "SUCCESS", structured_output: .}}' <(agent_plan)
STUB
cat >"$stubdir/agent-queue" <<'STUB'
#!/usr/bin/env bash
printf 'agent-queue %s\n' "$*" >>"$CALLS"
exit "${DAEMON_RC:-0}"
STUB
cat >"$stubdir/agent-worktree" <<'STUB'
#!/usr/bin/env bash
printf 'agent-worktree %s\n' "$*" >>"$CALLS"
printf '%s\n' "$PWD" >>"$CALLS.pwd"
exit "${WT_RC:-0}"
STUB
# TMUX_RC / TMUX_ERR: what `tmux list-sessions` exits with and prints on stderr.
cat >"$stubdir/tmux" <<'STUB'
#!/usr/bin/env bash
printf 'tmux %s\n' "$*" >>"$CALLS"
[ -z "${TMUX_ERR:-}" ] || echo "$TMUX_ERR" >&2
exit "${TMUX_RC:-0}"
STUB
# Only the branch listing is faked; every other git call is the real git.
real_git="$(command -v git)"
cat >"$stubdir/git" <<STUB
#!/usr/bin/env bash
if [ "\${3:-}" = for-each-ref ] || [ "\${1:-}" = for-each-ref ]; then cat "\$FIX/branches.txt"; exit 0; fi
exec "$real_git" "\$@"
STUB
# Specific jq calls can be made to fail via env vars:
#   JQ_FAIL_OP (`--argjson i`), JQ_FAIL_S (`--argjson s`), JQ_FAIL_T (`--arg t`),
#   JQ_FAIL_SUBCHECK (candidate sub-issue completeness check),
#   JQ_FAIL_UNP (cluster unparented-observation count),
#   JQ_FAIL_PROMPT (prompt JSON assembly with `--slurpfile o` / `--slurpfile g`).
# Every other jq call runs the real jq.
real_jq="$(command -v jq)"
cat >"$stubdir/jq" <<STUB
#!/usr/bin/env bash
if [ -n "\${JQ_FAIL_OP:-}" ] && [[ " \$* " == *" --argjson i "* ]]; then echo "jq stub: forced failure" >&2; exit 5; fi
if [ -n "\${JQ_FAIL_S:-}" ] && [[ " \$* " == *" --argjson s "* ]]; then echo "jq stub: forced failure" >&2; exit 5; fi
if [ -n "\${JQ_FAIL_T:-}" ] && [[ " \$* " == *" --arg t "* ]]; then echo "jq stub: forced failure" >&2; exit 5; fi
if [ -n "\${JQ_FAIL_SUBCHECK:-}" ] && [[ "\$*" == *"sub_issues | length"* ]]; then echo "jq stub: forced failure" >&2; exit 5; fi
if [ -n "\${JQ_FAIL_UNP:-}" ] && [[ "\$*" == *"/obs.json"* ]] && [[ "\$*" == *"select(.parent == null)] | length"* ]]; then echo "jq stub: forced failure" >&2; exit 5; fi
if [ -n "\${JQ_FAIL_PROMPT:-}" ] && [[ " \$* " == *" --slurpfile o "* ]] && [[ " \$* " == *" --slurpfile g "* ]]; then echo "jq stub: forced failure" >&2; exit 5; fi
exec "$real_jq" "\$@"
STUB
cat >"$stubdir/gh-issue-group" <<'STUB'
#!/usr/bin/env bash
printf 'gh-issue-group %s\n' "$*" >>"$CALLS"
if [ -n "${BODY_LOG:-}" ]; then
  if [ "$1" = create ]; then
    bf=""; prev=""
    for a in "$@"; do [ "$prev" = --body-file ] && bf="$a"; prev="$a"; done
    [ -z "$bf" ] || jq -nc --arg k create --rawfile b "$bf" '{k:$k, b:$b}' >>"$BODY_LOG"
  elif [ "$1" = set-body ] && [ -n "${3:-}" ]; then
    jq -nc --arg k "set-body $2" --rawfile b "$3" '{k:$k, b:$b}' >>"$BODY_LOG"
  fi
fi
# GIG_FAIL=<args> fails exactly that call.
[ "${GIG_FAIL:-}" != "$*" ] || exit 1
# GIG_FAIL_OP=<subcommand> fails every call of that subcommand.
[ "${GIG_FAIL_OP:-}" != "$1" ] || exit 1
# create prints the new group's URL (GIG_CREATE_OUT replaces it).
[ "$1" != create ] || echo "${GIG_CREATE_OUT-https://github.com/example-owner/example-issues/issues/500}"
STUB
chmod +x "$stubdir"/*; chmod -x "$stubdir/agent-stub-lib"

# Control: each stub, not a real command, is what PATH resolves.
for c in gh mise claude agy agent-queue agent-worktree tmux gh-issue-group git jq; do
  if [ "$(PATH="$stubdir:$PATH" command -v "$c")" != "$stubdir/$c" ]; then
    echo "FAIL: $c does not resolve to its stub"; exit 1
  fi
done

now=2026-06-30T00:00:00Z
# What the crawler's caller may carry and the clustering agent must not get: a
# tmux pane, the gh token env and a Claude session marker.
leak_env=(TMUX_PANE=%99 MISE_ENV=gh GH_TOKEN=leaked-token GITHUB_TOKEN=leaked-github-token GH_REPO=example-owner/leaked CLAUDE_CODE_SESSION_ID=leaked-session)
# The plan the clustering agents return unless a test writes another.
noop_plan='{"input_end":"@TOKEN@","operations":[]}'
printf '%s\n' "$noop_plan" >"$fix/plan.json"
run() {  # run issue-crawl against the fixtures; sets $rc
  : >"$calls"; : >"$tmp/stdin"; : >"$tmp/bodies"; rm -f "$fix/claude_ran"
  env "${leak_env[@]}" CALLS="$calls" BODY_LOG="$tmp/bodies" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$stubdir:$PATH" \
    ISSUE_REPO=example-owner/example-issues \
    "$crawl" --now "$now" "$@" >"$tmp/out" 2>"$tmp/err"
  rc=$?
}
called() { grep -qxF -- "$1" "$calls"; }

# obs <number> <parent|null> <createdAt> <session|""> [state] [body]
obs() {
  local body="${6:-observation $1}"
  [ -z "$4" ] || body="$body
<!-- observed-session: $4 -->"
  jq -n --argjson n "$1" --argjson p "$2" --arg c "$3" \
    --arg s "${5:-OPEN}" --arg b "$body" \
    '{number:$n, createdAt:$c, state:$s, body:$b,
      parent:(if $p == null then null else {number:$p} end)}'
}
# group <number> <state> <labels,csv> [stateReason] [closedAt] [sub-issues,csv]
group() {
  jq -n --argjson n "$1" --arg s "$2" --arg l "$3" --arg r "${4:-}" --arg c "${5:-}" --arg subs "${6:-}" \
    '{number:$n, state:$s, title:"group \($n)", body:"body of group \($n)",
      stateReason:(if $r == "" then null else $r end),
      closedAt:(if $c == "" then null else $c end),
      labels:($l | split(",") | map({name:.})),
      subIssues:{nodes:($subs | split(",") | map(select(. != "") | {number:tonumber, title:"observation \(.)", state:"OPEN"}))},
      subIssuesSummary:{total:($subs | split(",") | map(select(. != "")) | length)}}'
}

# --- count_group ----------------------------------------------------------------
# Sourced in library mode so the counting rule can be checked on its own.
count() {  # count <json-array>
  ( ISSUE_CRAWL_LIB=1; since=2026-05-31T00:00:00Z
    # shellcheck source=bin/issue-crawl
    . "$crawl"; count_group "$1" )
}
same_session="[$(obs 1 9 2026-06-10T00:00:00Z s1),$(obs 2 9 2026-06-11T00:00:00Z s1),$(obs 3 9 2026-06-12T00:00:00Z s1)]"
if [ "$(count "$same_session")" = 1 ]; then
  echo "ok: one session filing three observations counts once"
else echo "FAIL: same session count=$(count "$same_session")"; fail=1; fi

unmarked="[$(obs 1 9 2026-06-10T00:00:00Z ''),$(obs 2 9 2026-06-11T00:00:00Z ''),$(obs 3 9 2026-06-12T00:00:00Z '')]"
if [ "$(count "$unmarked")" = 3 ]; then
  echo "ok: observations without a session marker count one each"
else echo "FAIL: unmarked count=$(count "$unmarked")"; fail=1; fi

mixed="[$(obs 1 9 2026-06-10T00:00:00Z a),$(obs 2 9 2026-06-10T00:00:00Z b),$(obs 3 9 2026-05-01T00:00:00Z c)]"
if [ "$(count "$mixed")" = 2 ]; then
  echo "ok: observations older than 30 days are not counted"
else echo "FAIL: mixed count=$(count "$mixed")"; fail=1; fi

# Discrimination (evidence-over-guesswork §4): with the session dedup removed
# the same-session case must count 3.
mutant="$tmp/issue-crawl.mutant"
sed 's#^.*session-key@dotrc$#      | null as $s#' "$crawl" >"$mutant"
if cmp -s "$crawl" "$mutant"; then
  echo "FAIL: the dedup mutant is identical; the check below is a no-op"; fail=1
fi
mcount="$( ISSUE_CRAWL_LIB=1; since=2026-05-31T00:00:00Z
  # shellcheck disable=SC1090
  . "$mutant"; count_group "$same_session" )"
if [ "$mcount" = 3 ]; then
  echo "ok: without the session dedup the same session counts 3 (the case above is discriminating)"
else echo "FAIL: dedup mutant count=$mcount"; fail=1; fi

# --- main fixture -------------------------------------------------------------
# Groups 1 and 3 reach the threshold (3), group 2 has the most (5). Group 4 was
# rejected and has nothing new since its PR closed; group 5 is delegated and
# its PR was closed unmerged; group 6 was completed but has two observations
# from after it closed (a recurrence) and one from before; group 7 has nothing
# recent; group 9 was closed as not planned with an
# older observation left open. Group 8 was completed by a PR merged on 06-12 and
# closed by the crawler only on 06-29 (the crawl time): observation 81, filed on
# 06-20 between the two, is a recurrence, and 82, filed before the merge, is a
# leftover.
secret='SECRET-BODY-TEXT'
{
  echo '['
  group 1 OPEN agent-task,group; echo ,
  group 2 OPEN agent-task,group; echo ,
  group 3 OPEN agent-task,group; echo ,
  group 4 OPEN agent-task,group,group/rejected; echo ,
  group 5 OPEN agent-task,group,group/delegated; echo ,
  group 6 CLOSED agent-task,group COMPLETED 2026-06-10T00:00:00Z; echo ,
  group 7 OPEN agent-task,group; echo ,
  group 8 CLOSED agent-task,group COMPLETED 2026-06-29T00:00:00Z; echo ,
  group 9 CLOSED agent-task,group NOT_PLANNED 2026-06-10T00:00:00Z
  echo ']'
} >"$fix/groups.json"

recent=(
  "$(obs 11 1 2026-06-20T00:00:00Z a1)" "$(obs 12 1 2026-06-20T00:00:00Z a2)"
  "$(obs 13 1 2026-06-20T00:00:00Z a3)"
  "$(obs 21 2 2026-06-20T00:00:00Z b1 OPEN "$secret")"
  "$(obs 22 2 2026-06-20T00:00:00Z b2)" "$(obs 23 2 2026-06-20T00:00:00Z b3)"
  "$(obs 24 2 2026-06-20T00:00:00Z b4)" "$(obs 25 2 2026-06-20T00:00:00Z b5)"
  "$(obs 31 3 2026-06-20T00:00:00Z c1)" "$(obs 32 3 2026-06-20T00:00:00Z c2)"
  "$(obs 33 3 2026-06-20T00:00:00Z c3)" "$(obs 34 3 2026-06-21T00:00:00Z c3)"
  "$(obs 41 4 2026-06-01T00:00:00Z d1)" "$(obs 42 4 2026-06-02T00:00:00Z d2)"
  "$(obs 43 4 2026-06-03T00:00:00Z d3)" "$(obs 44 4 2026-06-04T00:00:00Z d4)"
  "$(obs 45 4 2026-06-05T00:00:00Z d5)"
  "$(obs 51 5 2026-06-20T00:00:00Z e1)" "$(obs 52 5 2026-06-20T00:00:00Z e2)"
  "$(obs 53 5 2026-06-20T00:00:00Z e3)"
  "$(obs 61 6 2026-06-15T00:00:00Z f1)" "$(obs 62 6 2026-06-05T00:00:00Z f2)"
  "$(obs 65 6 2026-06-16T00:00:00Z f3)" "$(obs 64 9 2026-06-05T00:00:00Z h9)"
  "$(obs 81 8 2026-06-20T00:00:00Z k1)" "$(obs 82 8 2026-06-01T00:00:00Z k2)"
  "$(obs 90 null 2026-06-25T00:00:00Z g1)"
)
(IFS=,; printf '[%s]\n' "${recent[*]}") >"$fix/obs_recent.json"
open_obs=(
  "$(obs 100 1 2026-05-20T00:00:00Z h1)"
  "$(obs 102 1 2026-06-01T00:00:00Z h2)"
  "$(obs 63 6 2026-05-10T00:00:00Z f0)"
  "$(obs 61 6 2026-06-15T00:00:00Z f1)" "$(obs 62 6 2026-06-05T00:00:00Z f2)"
  "$(obs 65 6 2026-06-16T00:00:00Z f3)" "$(obs 64 9 2026-06-05T00:00:00Z h9)"
  "$(obs 81 8 2026-06-20T00:00:00Z k1)" "$(obs 82 8 2026-06-01T00:00:00Z k2)"
  "$(obs 90 null 2026-06-25T00:00:00Z g1)"
)
(IFS=,; printf '[%s]\n' "${open_obs[*]}") >"$fix/obs_open.json"
# pr <number> <state> <mergedAt|null> <closedAt|null> <headRefName>
pr() {
  jq -n --argjson n "$1" --arg s "$2" --argjson m "$3" --argjson c "$4" --arg h "$5" \
    '{number:$n, state:$s, mergedAt:$m, closedAt:$c, headRefName:$h}'
}
prs() { (IFS=,; printf '[%s]\n' "$*") >"$fix/prs.json"; }
: >"$fix/branches.txt"
prs "$(pr 500 OPEN null null other-branch)" \
  "$(pr 801 CLOSED '"2026-06-12T00:00:00Z"' '"2026-06-12T00:00:00Z"' group-8-20260610000000)" \
  "$(pr 401 CLOSED null '"2026-06-20T00:00:00Z"' group-4-20260610000000)" \
  "$(pr 501 CLOSED null '"2026-06-25T00:00:00Z"' group-5-20260615000000)"

run
[ "$rc" -eq 0 ] || { echo "FAIL: main run rc=$rc err=$(cat "$tmp/err")"; fail=1; }

# Expiry.
if called "gh-issue-group close 100 --not-planned" && ! grep -q 'gh-issue-group close 102' "$calls"; then
  echo "ok: an observation older than 30 days is closed; a younger one is not"
else echo "FAIL: observation expiry calls=$(cat "$calls")"; fail=1; fi
if called "gh-issue-group close 7 --not-planned" \
  && ! grep -qE 'gh-issue-group close [1-5]( |$)' "$calls"; then
  echo "ok: only the group with no recent observation is closed"
else echo "FAIL: group expiry calls=$(cat "$calls")"; fail=1; fi
if called "gh-issue-group reopen 6" && called "gh-issue-group close 62" \
  && [ "$(grep -c '^gh-issue-group reopen 6$' "$calls")" -eq 1 ]; then
  echo "ok: a recurrence reopens a completed group once; an older leftover is closed"
else echo "FAIL: completed group handling calls=$(cat "$calls")"; fail=1; fi
# 63 is both stale and the leftover of a completed group: closed once, as stale.
if [ "$(grep -c '^gh-issue-group close 63' "$calls")" -eq 1 ] && called "gh-issue-group close 63 --not-planned"; then
  echo "ok: an observation closed as stale is not closed again as a leftover"
else echo "FAIL: stale leftover closed twice calls=$(cat "$calls")"; fail=1; fi
# 64's group was closed as not planned: its leftovers are not "completed".
if ! grep -q '^gh-issue-group close 64' "$calls"; then
  echo "ok: leftovers of a group closed as not planned are left open"
else echo "FAIL: not-planned leftover closed calls=$(cat "$calls")"; fail=1; fi

# PR follow-up.
if called "gh-issue-group mark 5 rejected" && ! grep -q 'gh-issue-group mark 4 ' "$calls"; then
  echo "ok: a delegated group whose PR closed unmerged is marked rejected"
else echo "FAIL: rejected marking calls=$(cat "$calls")"; fail=1; fi

# Delegation: one slot left (one open auto PR), so only the largest group goes,
# on a branch of its own and marked before the worktree starts.
wt="$(grep -c '^agent-worktree ' "$calls")"
if [ "$wt" -eq 1 ] && grep -q '^agent-worktree --agent claude --model heavy group-2-20260630000000 -- ' "$calls" \
  && called "gh-issue-group mark 2 delegated"; then
  echo "ok: the cap leaves one slot, filled by the group with the most observations"
else echo "FAIL: delegation wt=$wt calls=$(cat "$calls")"; fail=1; fi
mark_line="$(grep -n '^gh-issue-group mark 2 delegated$' "$calls" | cut -d: -f1)"
wt_line="$(grep -n '^agent-worktree ' "$calls" | cut -d: -f1)"
if [ -n "$mark_line" ] && [ -n "$wt_line" ] && [ "$mark_line" -lt "$wt_line" ]; then
  echo "ok: the group is marked delegated before its worktree starts"
else echo "FAIL: mark/worktree order mark=$mark_line wt=$wt_line"; fail=1; fi
if ! grep -qE '^agent-worktree .*group-(4|5)-' "$calls"; then
  echo "ok: rejected and just-rejected groups are not delegated"
else echo "FAIL: rejected group delegated"; fail=1; fi
if ! grep '^agent-worktree ' "$calls" | grep -q "$secret"; then
  echo "ok: the delegation prompt carries no observation body"
else echo "FAIL: observation body leaked into the delegation prompt"; fail=1; fi

# The delegated worktree is anchored to agent-worktree's cwd, and since
# agent-worktree lost --global that cwd (the `cd "$root"` in issue-crawl) is the
# only thing keeping it on this repo. Run from an unrelated directory: every
# agent-worktree call must still start in the repo root. The main run is
# repeated afterwards so the checks below see its calls again.
rm -f "$calls.pwd"
( cd "$tmp" && run; exit "$rc" ); rc=$?
want_root="$(git -C "$here/.." rev-parse --show-toplevel)"
if [ "$rc" -eq 0 ] && [ -s "$calls.pwd" ] \
  && [ "$(sort -u "$calls.pwd")" = "$want_root" ]; then
  echo "ok: agent-worktree starts in the repo root even when issue-crawl runs from elsewhere"
else echo "FAIL: delegation cwd rc=$rc want=$want_root got=$(cat "$calls.pwd" 2>/dev/null)"; fail=1; fi
run

# Clustering. AGENT_ROLE_CRAWL defaults to agy. The agent gets the fixed prompt,
# then the unparented observations and candidate groups as marked data, then
# the token line; a parented observation's body is not sent.
if grep -q '^agy \[' "$calls" && ! grep -q '^claude \[' "$calls" \
  && cmp -s <(head -c "$(wc -c <"$here/../dot/claude/crawler/cluster-prompt.md")" "$tmp/stdin") \
       "$here/../dot/claude/crawler/cluster-prompt.md" \
  && grep -qE '^BEGIN-DATA-[0-9a-f]{16}$' "$tmp/stdin" && grep -qE '^END-DATA-[0-9a-f]{16}$' "$tmp/stdin" \
  && grep -q '"number":90' "$tmp/stdin" && grep -q 'observation 90' "$tmp/stdin" \
  && ! grep -q "$secret" "$tmp/stdin" \
  && grep -qE '^input_end token: END-[0-9a-f]{16}$' <<<"$(grep -v '^$' "$tmp/stdin" | tail -n1)"; then
  echo "ok: unparented observations start the crawl agent (agy by default) with the fixed prompt and the marked data"
else echo "FAIL: cluster invocation calls=$(cat "$calls") stdin=$(head -c 300 "$tmp/stdin")"; fail=1; fi
if ! grep -qE '^mise .*-- (claude|agy) ' "$calls"; then
  echo "ok: the clustering agent does not run through mise (no repo env, no gh token)"
else echo "FAIL: clustering agent run through mise calls=$(cat "$calls")"; fail=1; fi

# A completed group's leftovers are judged from when its PR merged, not from
# when the crawler got round to closing it: 81 (filed between the merge and the
# close) is a recurrence, 82 (before the merge) a leftover.
if called "gh-issue-group reopen 8" && [ "$(grep -c '^gh-issue-group reopen 8$' "$calls")" -eq 1 ] \
  && called "gh-issue-group close 82" && ! called "gh-issue-group close 81"; then
  echo "ok: an observation filed between a group's merge and its close reopens it; an older one is a leftover"
else echo "FAIL: merge-to-close recurrence calls=$(cat "$calls")"; fail=1; fi

# mroot <name> -- a throwaway checkout holding a copy of bin/ and the cluster
# prompt, so a mutated crawler can run end to end; sets $mroot.
mroot=""
mk_mroot() {
  mroot="$tmp/mroot-$1"; rm -rf "$mroot"; mkdir -p "$mroot/dot/claude/crawler"
  git init -q "$mroot"
  cp -a "$here/../bin" "$mroot/bin"
  cp "$here/../dot/claude/crawler/cluster-prompt.md" "$mroot/dot/claude/crawler/"
}
# run_script <script> [args...] -- run another copy of issue-crawl on the fixtures.
run_script() {
  : >"$calls"; : >"$tmp/stdin"; : >"$tmp/bodies"; rm -f "$fix/claude_ran"
  env "${leak_env[@]}" CALLS="$calls" BODY_LOG="$tmp/bodies" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$stubdir:$PATH" \
    ISSUE_REPO=example-owner/example-issues \
    "$1" --now "$now" "${@:2}" >"$tmp/out" 2>"$tmp/err"
  rc=$?
}
# Discrimination: the leftover threshold falls back to the group's closedAt.
mk_mroot leftover
grep -v 'leftover-threshold@dotrc' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the leftover-threshold mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if ! called "gh-issue-group reopen 8" && called "gh-issue-group close 81"; then
  echo "ok: judged from the group's closedAt, the recurrence is closed as a leftover (the case above is discriminating)"
else echo "FAIL: leftover-threshold mutant calls=$(cat "$calls")"; fail=1; fi

# --- the clustering agent's boundary ----------------------------------------------
# The agent only judges, so it is given nothing to act with: no tool (claude:
# --tools ""; agy: read_file / write_file / mcp / command / read_url /
# execute_url / download_url denied, search_web only forbidden by the prompt),
# an empty dir, no gh token or repo env, no tmux pane, and AGENT_QUEUE_IGNORE=1
# (kept out of the agent-queue ledger). The write path stays in the crawler: see
# the plan tests below.
agy_deny='{"permissions":{"deny":["read_file(*)","write_file(*)","mcp(*)","command(*)","read_url(*)","execute_url(*)","download_url(*)"]}}'
iso_env='TMUX_PANE=unset AGENT_QUEUE_IGNORE=1 MISE_ENV=unset GH_TOKEN=unset GITHUB_TOKEN=unset GH_REPO=unset CLAUDE_CODE_SESSION_ID=unset'
boundary_ok() {  # boundary_ok <claude|agy>: 0 iff the last run started that agent inside the boundary
  local line
  line="$(grep "^$1 \[" "$calls" | tail -n1)"
  [ -n "$line" ] || { echo "  $1 was not started"; return 1; }
  grep -qxF "$1-env $iso_env" "$calls" || { echo "  env: $(grep "^$1-env" "$calls")"; return 1; }
  grep -qxF "$1-dir entries=0" "$calls" || { echo "  dir: $(grep "^$1-dir" "$calls")"; return 1; }
  case "$1" in
    claude)
      [[ "$line" == "claude [-p] [--model] [sonnet] [--tools] [] [--no-session-persistence] [--disable-slash-commands] [--strict-mcp-config] [--no-chrome] [--permission-mode] [dontAsk] [--output-format] [json] [--json-schema] ["* ]] \
        || { echo "  argv: $line"; return 1; } ;;
    agy)
      [[ "$line" == "agy [--sandbox] [--disable-slash-commands] [--settings] [$agy_deny] [--model] [gemini-4-neon-medium] [--input-format] [stream-json] [--output-format] [stream-json] [--json-schema] ["* ]] \
        || { echo "  argv: $line"; return 1; } ;;
  esac
}
run
if boundary_ok agy; then
  echo "ok: agy clusters with read_file / write_file / mcp / command / read_url / execute_url / download_url denied, in an empty dir, without the token, pane or session env"
else echo "FAIL: agy boundary"; fail=1; fi
AGENT_ROLE_CRAWL=claude run
if boundary_ok claude && ! grep -q '^agy \[' "$calls"; then
  echo "ok: AGENT_ROLE_CRAWL=claude clusters with claude -p and no tool at all, under the same isolation"
else echo "FAIL: claude boundary calls=$(cat "$calls")"; fail=1; fi
# Discrimination: each part of the boundary, taken out alone, is caught.
# boundary_mutant <name> <agent> <sed-expression>
boundary_mutant() {
  mk_mroot "boundary-$1"
  sed "$3" "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
  if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
    echo "FAIL: the $1 mutant is identical; the check below is a no-op"; fail=1; return
  fi
  AGENT_ROLE_CRAWL="$2" run_script "$mroot/bin/issue-crawl"
  if ! boundary_ok "$2" >/dev/null; then
    echo "ok: without $1 the $2 boundary check fails (the case above is discriminating)"
  else echo "FAIL: $1 mutant still passed the $2 boundary check"; fail=1; fi
}
boundary_mutant 'claude --tools ""' claude 's/^\(          \)--tools "" /\1/'
boundary_mutant 'the read_file deny' agy 's/"read_file(\*)",//'
boundary_mutant 'the command deny' agy 's/,"command(\*)"//'
boundary_mutant 'the read_url deny' agy 's/,"read_url(\*)"//'
boundary_mutant 'the execute_url deny' agy 's/,"execute_url(\*)"//'
boundary_mutant 'the download_url deny' agy 's/,"download_url(\*)"//'
boundary_mutant 'unsetting TMUX_PANE' agy 's/ -u TMUX_PANE -u MISE_ENV/ -u MISE_ENV/'
boundary_mutant 'unsetting MISE_ENV' claude 's/ -u MISE_ENV -u GH_TOKEN/ -u GH_TOKEN/'
boundary_mutant 'unsetting GH_TOKEN' agy 's/ -u GH_TOKEN -u GITHUB_TOKEN/ -u GITHUB_TOKEN/'
boundary_mutant 'unsetting GITHUB_TOKEN' claude 's/ -u GH_TOKEN -u GITHUB_TOKEN/ -u GH_TOKEN/'
boundary_mutant 'AGENT_QUEUE_IGNORE=1' claude 's/^    AGENT_QUEUE_IGNORE=1)$/    )/'
boundary_mutant 'stripping the session markers' agy 's/^  local -a envp=("${AGENT_STRIP_ENV\[@\]}" /  local -a envp=(env /'
boundary_mutant 'the empty dir' agy 's#( cd "$cdir/cwd" \&\& #( #'
boundary_mutant 'unsetting GH_REPO' claude 's/ -u GITHUB_TOKEN -u GH_REPO/ -u GITHUB_TOKEN/'

# The operations the prompt describes, the schema allows and the validator
# knows are the same set (a prompt edit that drifts from them fails here).
prompt_ops="$(sed -n '/^## 返す操作/,/^## /p' "$here/../dot/claude/crawler/cluster-prompt.md" \
  | sed -n 's/^[0-9]\. \*\*`\([a-z_]*\)`\*\*.*/\1/p' | sort | tr '\n' ' ')"
schema_ops="$(jq -r '.properties.operations.items.properties.op.enum[]' "$here/../bin/lib/issue-crawl-cluster-schema.json" | sort | tr '\n' ' ')"
if [ "$prompt_ops" = "attach create merge set_body " ] && [ "$schema_ops" = "$prompt_ops" ]; then
  echo "ok: the cluster prompt and the plan schema name the same four operations"
else echo "FAIL: prompt ops [$prompt_ops] schema ops [$schema_ops]"; fail=1; fi

# A rejected group's observations that cannot be read (jq fails) are an error,
# not "nothing new": exit 2, and the group is left alone.
JQ_FAIL_T=1 run
if [ "$rc" -eq 2 ] && grep -q 'cannot read observations of group #4' "$tmp/err" && ! grep -q 'mark 4 ' "$calls"; then
  echo "ok: an unreadable rejected group is reported and left alone, with exit 2"
else echo "FAIL: rejected jq failure rc=$rc err=$(cat "$tmp/err") calls=$(cat "$calls")"; fail=1; fi
mk_mroot newer
sed 's#^        || { echo "error: cannot read observations of group \#\$g" >&2; failed=1; continue; }$##; s#^\(      newer=.*\) \\$#\1#' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the newer-guard mutant is identical; the check below is a no-op"; fail=1
fi
JQ_FAIL_T=1 run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 0 ]; then
  echo "ok: without the guard the failed read passes silently with exit 0 (the case above is discriminating)"
else echo "FAIL: newer-guard mutant rc=$rc err=$(cat "$tmp/err")"; fail=1; fi

# --- the issue repo: not configured (3), not private (5) --------------------------
# Not configured: nothing is read.
: >"$calls"
env -u ISSUE_REPO CALLS="$calls" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$stubdir:$PATH" \
  "$crawl" --now "$now" >"$tmp/out" 2>"$tmp/err"; rc=$?
if [ "$rc" -eq 3 ] && [ ! -s "$calls" ] && grep -q 'ISSUE_REPO' "$tmp/err"; then
  echo "ok: with no issue repo configured the crawler exits 3 without calling anything"
else echo "FAIL: unconfigured rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot config
sed 's/exit 3/:/' "$here/../bin/lib/issue-repo.sh" >"$mroot/bin/lib/issue-repo.sh"
if cmp -s "$here/../bin/lib/issue-repo.sh" "$mroot/bin/lib/issue-repo.sh"; then
  echo "FAIL: the exit-3 mutant is identical; the check below is a no-op"; fail=1
fi
: >"$calls"
env -u ISSUE_REPO CALLS="$calls" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$stubdir:$PATH" \
  "$mroot/bin/issue-crawl" --now "$now" >"$tmp/out" 2>"$tmp/err"; rc=$?
if [ "$rc" -ne 3 ] && [ -s "$calls" ]; then
  echo "ok: without the exit 3 an unconfigured crawler goes on to call gh (the case above is discriminating)"
else echo "FAIL: exit-3 mutant rc=$rc calls=$(cat "$calls")"; fail=1; fi

# Not private, or not verifiable: exit 5 before any issue is read, and no write.
not_private_stops() {  # not_private_stops <script>; 0 iff every case exits 5 with no issue read or write
  local bad=0 v
  for v in GH_PRIVATE=false GH_EXIT_REPO=1 GH_PRIVATE=maybe GH_PRIVATE=; do
    : >"$calls"; rm -f "$fix/claude_ran"
    env "$v" CALLS="$calls" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$stubdir:$PATH" \
      ISSUE_REPO=example-owner/example-issues "$1" --now "$now" >"$tmp/out" 2>"$tmp/err"
    rc=$?
    { [ "$rc" -eq 5 ] && ! grep -qE '^(gh issue|gh pr|gh-issue-group|claude|agy|agent-worktree) ' "$calls" \
      && grep -qE 'not private|cannot verify' "$tmp/err"; } || bad=1
  done
  return "$bad"
}
if not_private_stops "$crawl"; then
  echo "ok: a public, unverifiable or odd-answer issue repo exits 5 before anything is read or written"
else echo "FAIL: not private rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot nocheck
sed '/private-check@dotrc$/d' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the no-check mutant is identical; the check below is a no-op"; fail=1
fi
if ! not_private_stops "$mroot/bin/issue-crawl"; then
  echo "ok: without the privacy check a public issue repo is crawled (the exit-5 cases are discriminating)"
else echo "FAIL: no-check mutant still stopped everything"; fail=1; fi
mk_mroot loose
sed 's|\[ "\$last" != true \]|[ -z "$last" ]|' "$here/../bin/lib/issue-repo.sh" >"$mroot/bin/lib/issue-repo.sh"
if cmp -s "$here/../bin/lib/issue-repo.sh" "$mroot/bin/lib/issue-repo.sh"; then
  echo "FAIL: the loose-compare mutant is identical; the check below is a no-op"; fail=1
fi
if ! not_private_stops "$mroot/bin/issue-crawl"; then
  echo "ok: a comparison loosened to any output lets a public repo through (the exit-5 cases are discriminating)"
else echo "FAIL: loose-compare mutant still stopped everything"; fail=1; fi

# --- no daemon ------------------------------------------------------------------
DAEMON_RC=1 run
if [ "$rc" -eq 0 ] && ! grep -q '^agent-worktree ' "$calls" \
  && ! grep -q 'mark [0-9]* delegated' "$calls" \
  && called "gh-issue-group close 100 --not-planned" \
  && grep -q 'skip: no claude daemon' "$tmp/out"; then
  echo "ok: without a daemon nothing is delegated, but expiry still runs"
else echo "FAIL: no daemon rc=$rc calls=$(cat "$calls") out=$(cat "$tmp/out")"; fail=1; fi

# Exit 2 means "cannot tell", which is not "no daemon": it is an error.
DAEMON_RC=2 run
if [ "$rc" -eq 2 ] && ! grep -q '^agent-worktree ' "$calls" \
  && ! grep -q 'skip: no claude daemon' "$tmp/out" && grep -q 'daemon-running exited 2' "$tmp/err"; then
  echo "ok: a daemon check that cannot tell is an error, not a quiet skip"
else echo "FAIL: daemon rc 2 rc=$rc out=$(cat "$tmp/out") err=$(cat "$tmp/err")"; fail=1; fi

# --- delegation that fails to start -----------------------------------------------
WT_RC=3 run
last_mark="$(grep '^gh-issue-group mark 2 ' "$calls" | tail -n1)"
if [ "$rc" -eq 2 ] && [ "$last_mark" = "gh-issue-group mark 2 clear" ]; then
  echo "ok: a worktree that fails to start leaves the group cleared and the pass exits 2"
else echo "FAIL: worktree failure rc=$rc last_mark=$last_mark calls=$(cat "$calls")"; fail=1; fi

# --- dry run --------------------------------------------------------------------
run --dry-run
if [ "$rc" -eq 0 ] && ! grep -qE '^(gh-issue-group|agent-worktree|claude|agy) ' "$calls" \
  && grep -q 'delegate: group #2' "$tmp/out"; then
  echo "ok: --dry-run reports the plan without writing, clustering or delegating"
else echo "FAIL: dry run rc=$rc calls=$(cat "$calls")"; fail=1; fi

# --- reads fail before any write ---------------------------------------------------
for what in issue_list pr_list; do
  GH_FAIL="$what" run
  if [ "$rc" -eq 1 ] && ! grep -qE '^(gh-issue-group|agent-worktree|claude|agy) ' "$calls"; then
    echo "ok: a failing $what read exits 1 with no write"
  else echo "FAIL: $what failure rc=$rc calls=$(cat "$calls")"; fail=1; fi
done

# --- a new observation lifts a rejection ------------------------------------------
# Group 4's PR now closed shortly before 42-45 were filed (the count only takes
# observations after that), and the cap is free.
prs "$(pr 401 CLOSED null '"2026-06-01T12:00:00Z"' group-4-20260610000000)" \
  "$(pr 501 CLOSED null '"2026-06-25T00:00:00Z"' group-5-20260615000000)"
run
if called "gh-issue-group mark 4 clear" \
  && grep -q '^agent-worktree --agent claude --model heavy group-4-20260630000000 -- ' "$calls"; then
  echo "ok: a rejected group with observations newer than its closed PR is cleared and delegated again"
else echo "FAIL: rejection lift calls=$(cat "$calls")"; fail=1; fi

# --- nothing unparented, no clustering --------------------------------------------
keep='[.[] | select(.parent != null)]'
jq "$keep" "$fix/obs_open.json" >"$tmp/o.json"; mv "$tmp/o.json" "$fix/obs_open.json"
jq "$keep" "$fix/obs_recent.json" >"$tmp/o.json"; mv "$tmp/o.json" "$fix/obs_recent.json"
run
if ! grep -qE '^(claude|agy) ' "$calls"; then
  echo "ok: with no unparented observation claude -p is not started"
else echo "FAIL: claude -p started with nothing to cluster calls=$(cat "$calls")"; fail=1; fi

# An unparented observation older than the window is not a reason to cluster.
{ echo '['; "obs" 66 null 2026-05-01T00:00:00Z o1; echo ']'; } >"$tmp/old.json"
jq -s '.[0] + .[1]' "$fix/obs_recent.json" "$tmp/old.json" >"$tmp/o.json"; mv "$tmp/o.json" "$fix/obs_recent.json"
run
if ! grep -qE '^(claude|agy) ' "$calls"; then
  echo "ok: an unparented observation older than 30 days does not start clustering"
else echo "FAIL: stale unparented observation clustered calls=$(cat "$calls")"; fail=1; fi

# A closed, unparented observation (filed already resolved) is still grouped.
{ echo '['; "obs" 67 null 2026-06-26T00:00:00Z r1 CLOSED; echo ']'; } >"$tmp/closed.json"
jq -s '.[0] + .[1]' "$fix/obs_recent.json" "$tmp/closed.json" >"$tmp/o.json"; mv "$tmp/o.json" "$fix/obs_recent.json"
run
if grep -qE '^(claude|agy) ' "$calls"; then
  echo "ok: a closed unparented observation is clustered so it counts"
else echo "FAIL: closed unparented observation ignored calls=$(cat "$calls")"; fail=1; fi

# --- no group is closed on the strength of missing data ---------------------------
# Recent observations exist but none has a parent: that looks like a failed read.
jq '[.[] | select(.parent == null)]' "$fix/obs_recent.json" >"$tmp/o.json"; mv "$tmp/o.json" "$fix/obs_recent.json"
run
if [ "$rc" -eq 2 ] && ! called "gh-issue-group close 7 --not-planned" \
  && grep -q 'skipping group expiry' "$tmp/err"; then
  echo "ok: observations with no parent at all stop group expiry instead of closing every group"
else echo "FAIL: group expiry guard rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi

# --- follow and in-flight scenarios -----------------------------------------------
# Group 12: delegated, no PR yet. 13: an old closed PR and a newer open one on
# the same branch. 14: its PR merged. 16: re-delegated on a new
# branch that has no PR yet, with a closed PR on the old one. 17: rejected with
# no PR at all. 20 reaches the threshold.
{
  echo '['
  group 12 OPEN agent-task,group,group/delegated; echo ,
  group 13 OPEN agent-task,group,group/delegated; echo ,
  group 14 OPEN agent-task,group,group/delegated; echo ,
  group 16 OPEN agent-task,group,group/delegated; echo ,
  group 17 OPEN agent-task,group,group/rejected; echo ,
  group 20 OPEN agent-task,group
  echo ']'
} >"$fix/groups.json"
o20=("$(obs 201 20 2026-06-20T00:00:00Z s1)" "$(obs 202 20 2026-06-20T00:00:00Z s2)" "$(obs 203 20 2026-06-20T00:00:00Z s3)")
o14=("$(obs 141 14 2026-06-20T00:00:00Z t1)" "$(obs 142 14 2026-06-20T00:00:00Z t2)" "$(obs 143 14 2026-06-20T00:00:00Z t3)")
o12=("$(obs 121 12 2026-06-20T00:00:00Z u1)" "$(obs 131 13 2026-06-20T00:00:00Z u2)" "$(obs 171 17 2026-06-20T00:00:00Z u3)")
(IFS=,; printf '[%s]\n' "${o20[*]},${o14[*]},${o12[*]}") >"$fix/obs_recent.json"
echo '[]' >"$fix/obs_open.json"
printf 'group-16-20260620000000\n' >"$fix/branches.txt"
prs "$(pr 601 CLOSED null '"2026-06-10T00:00:00Z"' group-13-20260610000000)" \
  "$(pr 602 OPEN null null group-13-20260610000000)" \
  "$(pr 611 CLOSED null '"2026-06-01T00:00:00Z"' group-14-20260601000000)" \
  "$(pr 612 CLOSED '"2026-06-15T00:00:00Z"' '"2026-06-15T00:00:00Z"' group-14-20260610000000)" \
  "$(pr 631 CLOSED null '"2026-06-02T00:00:00Z"' group-16-20260601000000)"
run
if ! grep -q 'mark 12 \|mark 13 \|mark 16 ' "$calls"; then
  echo "ok: delegated groups with no PR yet, a mix of closed and open PRs, or a new branch without a PR are not rejected"
else echo "FAIL: premature rejection calls=$(cat "$calls")"; fail=1; fi
clear_line="$(grep -n '^gh-issue-group mark 14 clear$' "$calls" | cut -d: -f1)"
close_line="$(grep -n '^gh-issue-group close 14$' "$calls" | cut -d: -f1)"
if [ -n "$clear_line" ] && [ -n "$close_line" ] && [ "$clear_line" -lt "$close_line" ]; then
  echo "ok: a delegated group whose PR merged is cleared, then closed as completed"
else echo "FAIL: merged group calls=$(cat "$calls")"; fail=1; fi
# 14 is closed now: it neither takes a slot nor becomes a candidate.
if ! grep -q 'group-14-2026063' "$calls"; then
  echo "ok: a group closed on merge is not delegated again in the same pass"
else echo "FAIL: closed group delegated calls=$(cat "$calls")"; fail=1; fi

# Discrimination: without the close the merged group stays open.
mutant="$tmp/mbin-merged/issue-crawl"; rm -rf "$tmp/mbin-merged"; cp -a "$here/../bin" "$tmp/mbin-merged"
grep -v 'merged-close@dotrc' "$crawl" >"$mutant"; chmod +x "$mutant"
if cmp -s "$crawl" "$mutant"; then
  echo "FAIL: the merged-close mutant is identical; the check below is a no-op"; fail=1
fi
: >"$calls"; rm -f "$fix/claude_ran"
env CALLS="$calls" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$stubdir:$PATH" \
  ISSUE_REPO=example-owner/example-issues "$mutant" --now "$now" >/dev/null 2>&1
# The clear is asserted too, so a mutant that never ran cannot pass.
if called "gh-issue-group mark 14 clear" && ! called "gh-issue-group close 14"; then
  echo "ok: without the close step the merged group is left open (the case above is discriminating)"
else echo "FAIL: merged-close mutant still closed 14"; fail=1; fi
# A clear that fails must not be followed by a close: the group would be left
# closed with group/delegated still on it.
GIG_FAIL="mark 14 clear" run
if [ "$rc" -eq 2 ] && called "gh-issue-group mark 14 clear" && ! called "gh-issue-group close 14"; then
  echo "ok: a failed clear on a merged group is not followed by a close, and the pass exits 2"
else echo "FAIL: close after failed clear rc=$rc calls=$(cat "$calls")"; fail=1; fi
# A clear that works and a close that fails: the failure is reported (exit 2),
# the group is not delegated in its place, and nothing else is rewritten.
GIG_FAIL="close 14" run
if [ "$rc" -eq 2 ] && called "gh-issue-group mark 14 clear" && called "gh-issue-group close 14" \
  && grep -q 'group #14 PR merged; close as completed failed' "$tmp/err" \
  && ! grep -q 'group-14-2026063' "$calls" && ! called "gh-issue-group mark 14 delegated"; then
  echo "ok: a failed close after a successful clear is an error (exit 2), and the group is not delegated again"
else echo "FAIL: close failure after clear rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
# Discrimination: an act that does not record its failure lets both this and the
# close-task failure below pass with exit 0.
mk_mroot actfail
sed 's|echo "error: \$what failed" >&2; failed=1; return 1|echo "error: $what failed" >\&2; return 1|' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the act-failure mutant is identical; the checks below are no-ops"; fail=1
fi
GIG_FAIL="close 14" run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 0 ] && called "gh-issue-group close 14"; then
  echo "ok: an act that forgets its failure exits 0 on a failed close (the exit-2 case above is discriminating)"
else echo "FAIL: act-failure mutant rc=$rc calls=$(cat "$calls")"; fail=1; fi
run
if ! grep -q 'mark 17 ' "$calls" && grep -q 'group #17 is rejected' "$tmp/err"; then
  echo "ok: a rejected group with no closed PR is left alone with a warning"
else echo "FAIL: rejected without PR calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
# 12, 13 and 16 are delegated: that alone fills both slots, with no open auto PR
# counted for them (602 is open, but 12 and 16 have none), so group 20 waits.
if ! grep -q '^agent-worktree ' "$calls" && grep -q 'skip: 3 automatic PR(s) in flight' "$tmp/out"; then
  echo "ok: delegated groups count as in flight even without an open PR"
else echo "FAIL: in-flight count calls=$(cat "$calls") out=$(cat "$tmp/out")"; fail=1; fi
if ! grep -q 'close 12\|close 13\|close 16' "$calls"; then
  echo "ok: expiry does not close a delegated group"
else echo "FAIL: delegated group closed calls=$(cat "$calls")"; fail=1; fi

# One delegated group without a PR, no open auto PR, two candidates: one slot is
# left, so exactly one is delegated.
{
  echo '['
  group 12 OPEN agent-task,group,group/delegated; echo ,
  group 20 OPEN agent-task,group; echo ,
  group 21 OPEN agent-task,group
  echo ']'
} >"$fix/groups.json"
o21=("$(obs 211 21 2026-06-20T00:00:00Z v1)" "$(obs 212 21 2026-06-20T00:00:00Z v2)" "$(obs 213 21 2026-06-20T00:00:00Z v3)")
(IFS=,; printf '[%s]\n' "${o20[*]},${o21[*]}") >"$fix/obs_recent.json"
: >"$fix/branches.txt"
prs
run
if [ "$(grep -c '^agent-worktree ' "$calls")" -eq 1 ] && ! grep -q 'close 12' "$calls"; then
  echo "ok: a delegated group with no PR takes a slot, so one of two candidates goes"
else echo "FAIL: delegated slot calls=$(cat "$calls")"; fail=1; fi

# --- a group closed on merge is not a candidate in the same pass -------------------
# Group 14 merged and has three recent observations (the threshold) from after
# the merge; no group is delegated, so a slot is free. Only group 20 goes.
{
  echo '['
  group 14 OPEN agent-task,group,group/delegated; echo ,
  group 20 OPEN agent-task,group
  echo ']'
} >"$fix/groups.json"
(IFS=,; printf '[%s]\n' "${o14[*]},${o20[*]}") >"$fix/obs_recent.json"
prs "$(pr 612 CLOSED '"2026-06-15T00:00:00Z"' '"2026-06-15T00:00:00Z"' group-14-20260610000000)"
run
if called "gh-issue-group close 14" \
  && [ "$(grep -c '^agent-worktree ' "$calls")" -eq 1 ] && grep -q '^agent-worktree .* group-20-' "$calls" \
  && ! called "gh-issue-group mark 14 delegated"; then
  echo "ok: a group closed on merge is not delegated again, though its new count reaches the threshold"
else echo "FAIL: merged group re-delegated calls=$(cat "$calls")"; fail=1; fi
(IFS=,; printf '[%s]\n' "${o20[*]},${o21[*]}") >"$fix/obs_recent.json"

# --- a merged PR's date starts a new count ----------------------------------------
# Group 20's three observations predate its merged PR, so it does not count
# again; group 21's are newer than its older merged PR.
{
  echo '['
  group 20 OPEN agent-task,group; echo ,
  group 21 OPEN agent-task,group
  echo ']'
} >"$fix/groups.json"
prs "$(pr 701 CLOSED '"2026-06-25T00:00:00Z"' '"2026-06-25T00:00:00Z"' group-20-20260620000000)" \
  "$(pr 702 CLOSED '"2026-06-01T00:00:00Z"' '"2026-06-01T00:00:00Z"' group-21-20260601000000)"
run
if grep -q '^agent-worktree .* group-21-' "$calls" && ! grep -q '^agent-worktree .* group-20-' "$calls"; then
  echo "ok: only observations filed after the group's last merged PR are counted"
else echo "FAIL: count after merge calls=$(cat "$calls")"; fail=1; fi

# --- clustering rewrites groups: steps 3-4 judge the new picture -------------------
# Group 20 and 21 both reach the threshold, and an unparented observation makes
# the clustering agent run; its plan attaches the observation to 21. The stub
# then reports group 20 as closed (as if a merge had closed it): it must not be
# marked or delegated, while 21 is.
{
  echo '['
  group 20 OPEN agent-task,group; echo ,
  group 21 OPEN agent-task,group
  echo ']'
} >"$fix/groups.json"
{
  echo '['
  group 20 CLOSED agent-task,group NOT_PLANNED 2026-06-29T00:00:00Z; echo ,
  group 21 OPEN agent-task,group
  echo ']'
} >"$fix/groups_after.json"
(IFS=,; printf '[%s]\n' "${o20[*]},${o21[*]},$(obs 90 null 2026-06-25T00:00:00Z g1)") >"$fix/obs_recent.json"
echo '[]' >"$fix/obs_open.json"
prs
echo '{"input_end":"@TOKEN@","operations":[{"op":"attach","group":21,"source_group":0,"target_group":0,"observations":[90],"title":"","body":""}]}' >"$fix/plan.json"
run
if grep -qE '^(claude|agy) ' "$calls" && [ "$rc" -eq 0 ] && called "gh-issue-group attach 21 90" \
  && ! grep -q 'mark 20 \|group-20-' "$calls" \
  && called "gh-issue-group mark 21 delegated" && grep -q '^agent-worktree .* group-21-' "$calls"; then
  echo "ok: a group closed by the clustering step is not delegated in the same pass"
else echo "FAIL: stale groups after clustering rc=$rc calls=$(cat "$calls")"; fail=1; fi

# Without the second read the stale groups are judged (control: both go).
rm -f "$fix/groups_after.json"
run
if grep -q '^agent-worktree .* group-20-' "$calls" && grep -q '^agent-worktree .* group-21-' "$calls"; then
  echo "ok: with the groups unchanged by clustering, both candidates are delegated (the case above is discriminating)"
else echo "FAIL: control for re-read calls=$(cat "$calls")"; fail=1; fi

# A failed re-read ends the pass after clustering: error, exit 2, no delegation.
for what in issue_list pr_list; do
  GH_FAIL_AFTER="$what" run
  if [ "$rc" -eq 2 ] && grep -qE '^(claude|agy) ' "$calls" \
    && ! grep -qE '^(gh-issue-group mark|agent-worktree) ' "$calls" \
    && grep -q 'cannot re-read after clustering' "$tmp/err"; then
    echo "ok: a failing $what re-read after clustering skips follow and delegate"
  else echo "FAIL: $what re-read failure rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
done
# A write that failed is still followed by the re-read: the plan may have been
# half written.
GIG_FAIL="attach 21 90" GH_FAIL_AFTER=issue_list run
if [ "$rc" -eq 2 ] && called "gh-issue-group attach 21 90" && grep -q 'cannot re-read after clustering' "$tmp/err" \
  && ! grep -q '^agent-worktree ' "$calls"; then
  echo "ok: a failed cluster write is still followed by the re-read"
else echo "FAIL: re-read after a failed write rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
# A plan with nothing to write leaves the groups as read: no re-read.
printf '%s\n' "$noop_plan" >"$fix/plan.json"
GH_FAIL_AFTER=issue_list run
if [ "$rc" -eq 0 ] && grep -qE '^(claude|agy) ' "$calls" && grep -q 'cluster: nothing to change' "$tmp/out" \
  && ! grep -q 'cannot re-read' "$tmp/err"; then
  echo "ok: a plan that writes nothing is not followed by a re-read"
else echo "FAIL: no-op plan rc=$rc out=$(cat "$tmp/out") err=$(cat "$tmp/err")"; fail=1; fi

# --- delegated tasks closed on merge -------------------------------------------
# 40 has a merged task-40-* PR; 41 only shares a number prefix with task-411-*;
# 42's PR is not merged (absent from the merged list). Only 40 is closed.
echo '[{"number":40},{"number":41},{"number":42}]' >"$fix/tasks.json"
echo '[{"headRefName":"task-40-fix-thing"},{"headRefName":"task-411-other"},{"headRefName":"group-20-20260620000000"}]' >"$fix/merged_prs.json"
run
if [ "$rc" -eq 0 ] && called "gh-issue-group close-task 40" \
  && [ "$(grep -c '^gh-issue-group close-task ' "$calls")" -eq 1 ]; then
  echo "ok: only a delegated task whose task-<N>- branch PR merged is closed"
else echo "FAIL: task close rc=$rc calls=$(cat "$calls")"; fail=1; fi

# A close-task that fails is reported (exit 2); the pass still ran to the end.
GIG_FAIL="close-task 40" run
if [ "$rc" -eq 2 ] && called "gh-issue-group close-task 40" && grep -q 'task #40 PR merged; close failed' "$tmp/err"; then
  echo "ok: a failed close-task is an error (exit 2)"
else echo "FAIL: close-task failure rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
GIG_FAIL="close-task 40" run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 0 ] && called "gh-issue-group close-task 40"; then
  echo "ok: an act that forgets its failure exits 0 on a failed close-task (the exit-2 case above is discriminating)"
else echo "FAIL: act-failure mutant on close-task rc=$rc calls=$(cat "$calls")"; fail=1; fi

# The delegated-task read failing ends the pass before any write (exit 1): a
# read that comes back empty would otherwise mean "no task to close".
GH_FAIL_TASKS=1 run
if [ "$rc" -eq 1 ] && ! grep -qE '^(gh-issue-group|agent-worktree|claude|agy) ' "$calls" \
  && grep -q 'cannot list delegated tasks' "$tmp/err"; then
  echo "ok: a failing delegated-task read exits 1 with no write"
else echo "FAIL: task read failure rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot taskread
sed 's/|| die "cannot list delegated tasks"/|| true/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the task-read mutant is identical; the check below is a no-op"; fail=1
fi
GH_FAIL_TASKS=1 run_script "$mroot/bin/issue-crawl"
if [ "$rc" -ne 1 ]; then
  echo "ok: without the guard a failed task read goes on (the exit-1 case above is discriminating)"
else echo "FAIL: task-read mutant rc=$rc"; fail=1; fi

run --dry-run
if ! grep -q '^gh-issue-group close-task' "$calls" && grep -q 'dry-run: follow: task #40' "$tmp/out"; then
  echo "ok: --dry-run reports the task close without writing"
else echo "FAIL: task dry run calls=$(cat "$calls") out=$(cat "$tmp/out")"; fail=1; fi

# Discrimination: matching without the trailing dash closes 41 as well.
mutant="$tmp/mbin-taskprefix/issue-crawl"; rm -rf "$tmp/mbin-taskprefix"; cp -a "$here/../bin" "$tmp/mbin-taskprefix"
sed 's|"\^task-\$t-"|"^task-$t"|' "$crawl" >"$mutant"; chmod +x "$mutant"
if cmp -s "$crawl" "$mutant"; then
  echo "FAIL: the task-prefix mutant is identical; the check below is a no-op"; fail=1
fi
: >"$calls"; rm -f "$fix/claude_ran"
env CALLS="$calls" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$stubdir:$PATH" \
  ISSUE_REPO=example-owner/example-issues "$mutant" --now "$now" >/dev/null 2>&1
if called "gh-issue-group close-task 41"; then
  echo "ok: a prefix match without the dash closes the wrong task (the case above is discriminating)"
else echo "FAIL: task-prefix mutant did not close 41 calls=$(cat "$calls")"; fail=1; fi

# A failing merged-PR read (every other read succeeding) ends the pass before
# any write, with its own message.
GH_FAIL_MERGED=1 run
if [ "$rc" -eq 1 ] && ! grep -qE '^(gh-issue-group|agent-worktree|claude|agy) ' "$calls" \
  && grep -q 'cannot list merged PRs' "$tmp/err"; then
  echo "ok: a failing merged-PR read exits 1 with no write"
else echo "FAIL: merged PR read failure rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi

# A merged-PR list that fills its limit may have cut off the PR of a task that
# is still open: that is warned about, not silently ignored. Short lists are not.
run
if [ "$rc" -eq 0 ] && ! grep -q 'merged PR list reached its limit' "$tmp/err"; then
  echo "ok: a merged-PR list under its limit raises no warning"
else echo "FAIL: short merged list warned rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
jq -n '[range(999) | {headRefName: "other-\(.)"}] + [{headRefName: "task-40-fix-thing"}]' >"$fix/merged_prs.json"
run
if [ "$rc" -eq 0 ] && grep -q 'merged PR list reached its limit (1000)' "$tmp/err" && called "gh-issue-group close-task 40"; then
  echo "ok: a merged-PR list that fills its limit is warned about; the pass still runs"
else echo "FAIL: full merged list rc=$rc err=$(cat "$tmp/err") calls=$(cat "$calls")"; fail=1; fi
mk_mroot mergedlimit
sed 's|"\$merged_count" -ge "\$merged_limit"|"$merged_count" -gt 99999|' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the merged-limit mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if ! grep -q 'merged PR list reached its limit' "$tmp/err"; then
  echo "ok: without the check a full merged-PR list passes in silence (the case above is discriminating)"
else echo "FAIL: merged-limit mutant still warned"; fail=1; fi
rm -f "$fix/tasks.json" "$fix/merged_prs.json"

# --- the clustering plan: validated in full, then written by the crawler ---------
# Group 1 and 3 are open (3 holds 31 and 32), 2 is open and delegated, 4 was
# closed inside the window (a candidate), 5 before it (not one). 90-92 are
# unparented. Nothing here is expired, followed or delegated, so every
# gh-issue-group call comes from the plan.
{
  echo '['
  group 1 OPEN agent-task,group "" "" 11,12; echo ,
  group 2 OPEN agent-task,group,group/delegated "" "" 21; echo ,
  group 3 OPEN agent-task,group "" "" 31,32; echo ,
  group 4 CLOSED agent-task,group NOT_PLANNED 2026-06-20T00:00:00Z 41; echo ,
  group 5 CLOSED agent-task,group NOT_PLANNED 2026-05-01T00:00:00Z 51
  echo ']'
} >"$fix/groups.json"
rm -f "$fix/groups_after.json"
cobs=(
  "$(obs 11 1 2026-06-20T00:00:00Z p11)" "$(obs 12 1 2026-06-20T00:00:00Z p12)"
  "$(obs 21 2 2026-06-20T00:00:00Z p21)" "$(obs 31 3 2026-06-20T00:00:00Z p31)"
  "$(obs 32 3 2026-06-20T00:00:00Z p32)" "$(obs 41 4 2026-06-10T00:00:00Z p41 CLOSED)"
  "$(obs 90 null 2026-06-25T00:00:00Z u90)" "$(obs 91 null 2026-06-25T00:00:00Z u91)"
  "$(obs 92 null 2026-06-25T00:00:00Z u92)"
)
(IFS=,; printf '[%s]\n' "${cobs[*]}") >"$fix/obs_recent.json"
echo '[]' >"$fix/obs_open.json"
: >"$fix/branches.txt"
prs
body_create=$'## 共通する根本原因\n\ncreate-root\n\n## 束ねた理由\n\ncreate-why'
body_merge=$'## 共通する根本原因\n\nmerge-root\n\n## 束ねた理由\n\nmerge-why'
body_set=$'## 共通する根本原因\n\nset-root\n\n## 束ねた理由\n\nset-why'
# op <op> <group> <source> <target> <observations-json> <title> <body>
op() {
  jq -nc --arg op "$1" --argjson g "$2" --argjson s "$3" --argjson t "$4" --argjson o "$5" --arg ti "$6" --arg b "$7" \
    '{op:$op, group:$g, source_group:$s, target_group:$t, observations:$o, title:$ti, body:$b}'
}
base_plan="$(jq -nc --argjson a "$(op create 0 0 0 '[91,92]' 'a root cause' "$body_create")" \
  --argjson b "$(op attach 1 0 0 '[90]' '' '')" --argjson c "$(op merge 0 3 1 '[]' '' "$body_merge")" \
  --argjson d "$(op set_body 1 0 0 '[]' '' "$body_set")" '{input_end:"@TOKEN@", operations:[$a,$b,$c,$d]}')"
expected_bodies="$(jq -nc --arg bc "$body_create"$'\n' --arg bm "$body_merge"$'\n' --arg bs "$body_set"$'\n' \
  '{k:"create", b:$bc}, {k:"set-body 1", b:$bm}, {k:"set-body 1", b:$bs}')"
gig_calls() { grep '^gh-issue-group ' "$calls" | sed -E 's#[^ ]*/body-[0-9]+\.md#BODY#'; }
expected_writes='gh-issue-group create --title a root cause --body-file BODY
gh-issue-group attach 500 91 92
gh-issue-group attach 1 90
gh-issue-group detach 31
gh-issue-group detach 32
gh-issue-group attach 1 31 32
gh-issue-group set-body 1 BODY
gh-issue-group close 3 --not-planned
gh-issue-group set-body 1 BODY'
printf '%s\n' "$base_plan" >"$fix/plan.json"
for a in agy claude; do
  AGENT_ROLE_CRAWL="$a" run
  if [ "$rc" -eq 0 ] && [ "$(gig_calls)" = "$expected_writes" ] && [ "$(cat "$tmp/bodies")" = "$expected_bodies" ]; then
    echo "ok: a valid plan from $a is written in order with each operation's body: create then attach to its URL, attach, merge (detach, attach, set body, close as not planned), set body"
  else echo "FAIL: valid plan ($a) rc=$rc writes=$(gig_calls) bodies=$(cat "$tmp/bodies") err=$(cat "$tmp/err")"; fail=1; fi
done
mk_mroot body-content
sed 's|jq -r '\''.body'\'' <<<"\$opj" >"\$cdir/body-\$i.md"|printf "" >"$cdir/body-$i.md"|' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the body-content mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 0 ] && [ "$(gig_calls)" = "$expected_writes" ] && [ "$(cat "$tmp/bodies")" != "$expected_bodies" ]; then
  echo "ok: writing empty body files fails the body-content check (the case above is discriminating)"
else echo "FAIL: body-content mutant still matched expected bodies"; fail=1; fi

# A plan in the reverse of the execution order is written in that order.
jq -c '.operations |= reverse' <<<"$base_plan" >"$fix/plan.json"
run
if [ "$rc" -eq 0 ] && [ "$(gig_calls)" = "$expected_writes" ]; then
  echo "ok: a plan listed as set_body, merge, attach, create is still written create, attach, merge, set_body"
else echo "FAIL: reversed plan rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot no-sort
sed 's/^    | sort_by({create: 0, attach: 1, merge: 2, set_body: 3}\[.value.op\]) | .\[\].key/    | .[].key/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the no-sort mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if [ "$(gig_calls)" != "$expected_writes" ]; then
  echo "ok: without the sort a reversed plan is written out of order (the case above is discriminating)"
else echo "FAIL: no-sort mutant still wrote in order"; fail=1; fi
# Attaching to a delegated group (2) and to a candidate closed in the window (4) is allowed.
jq -nc --argjson a "$(op attach 2 0 0 '[90]' '' '')" --argjson b "$(op attach 4 0 0 '[91]' '' '')" \
  '{input_end:"@TOKEN@", operations:[$a,$b]}' >"$fix/plan.json"
run
if [ "$rc" -eq 0 ] && [ "$(gig_calls)" = "$(printf 'gh-issue-group attach 2 90\ngh-issue-group attach 4 91')" ]; then
  echo "ok: new observations may be attached to a delegated group and to a group closed inside the window"
else echo "FAIL: attach to delegated/closed rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
printf '%s\n' "$base_plan" >"$fix/plan.json"

# Every rule, broken alone, rejects the whole plan: nothing is written, exit 2.
# reject_jq maps a case name to a jq program applied to the base plan.
plan_rejected() {  # 0 iff the last run wrote nothing and exited 2 over the plan
  [ "$rc" -eq 2 ] && ! grep -q '^gh-issue-group ' "$calls" && grep -q 'the plan breaks the rules' "$tmp/err"
}
declare -A reject_jq=(
  [not-a-candidate]='.operations[1].group = 5'
  [not-recent]='.operations[1].observations = [999]'
  [already-parented]='.operations[1].observations = [11]'
  [assigned-twice]='.operations[1].observations = [91]'
  [create-one]='.operations[0].observations = [91]'
  [title-newline]='.operations[0].title = "a\nb"'
  [title-control]='.operations[0].title = "a\u0007b"'
  [title-tab]='.operations[0].title = "a\tb"'
  [title-cr]='.operations[0].title = "a\rb"'
  [title-empty]='.operations[0].title = ""'
  [title-blank]='.operations[0].title = "   "'
  [title-long]='.operations[0].title = ("x" * 121)'
  [body-heading]='.operations[0].body = "## 共通する根本原因\n\nx"'
  [body-heading-first]='.operations[0].body = "## 束ねた理由\n\ny"'
  [body-control]='.operations[0].body = "## 共通する根本原因\n\nx\u0007\n\n## 束ねた理由\n\ny"'
  [body-long]='.operations[0].body = ("## 共通する根本原因\n\n" + ("x" * 10000) + "\n\n## 束ねた理由\n\ny")'
  [body-merge-heading]='.operations[2].body = "## 共通する根本原因\n\nx"'
  [body-set-heading]='.operations[3].body = "## 共通する根本原因\n\nx"'
  [merge-source-delegated]='.operations[2].source_group = 2'
  [merge-target-delegated]='.operations[2].target_group = 2'
  [merge-source-not-candidate]='.operations[2].source_group = 5'
  [merge-target-not-candidate]='.operations[2].target_group = 5'
  [set-body-not-candidate]='.operations[3].group = 5'
  [set-body-delegated]='.operations[1].group = 2 | .operations[3].group = 2 | .operations[2].target_group = 3 | .operations[2].source_group = 1'
  [merge-source-closed]='.operations[2].source_group = 4'
  [merge-source-elsewhere]='.operations[1].group = 3'
  [merge-twice]='.operations += [.operations[2]]'
  [set-body-unchanged]='.operations[3].group = 4'
  [unknown-op]='.operations += [{op:"close", group:1, source_group:0, target_group:0, observations:[], title:"", body:""}]'
  [unused-field]='.operations[1].title = "x"'
  [shape-not-object]='.operations = [1]'
  [shape-bad-int]='.operations[1].group = -1'
  [shape-bad-obs]='.operations[1].observations = [0]'
  [plan-ops-not-array]='.operations = {}'
  [merge-self]='.operations[2].source_group = 3 | .operations[2].target_group = 3'
  [merge-chain]='.operations = [.operations[0], .operations[2], (.operations[2] | .source_group = 1 | .target_group = 4)]'
  [attach-empty]='.operations[1].observations = []'
  [set-body-twice]='.operations += [.operations[3]]'
)
for name in "${!reject_jq[@]}"; do
  jq -c "${reject_jq[$name]}" <<<"$base_plan" >"$fix/plan.json" || { echo "FAIL: reject case $name: bad jq"; fail=1; continue; }
  run
  if plan_rejected; then echo "ok: a plan with $name is rejected with nothing written"
  else echo "FAIL: reject case $name rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
done
# A plan made from a cut-off prompt cannot echo the token.
printf '%s\n' "$base_plan" >"$fix/plan.json"
AGENT_NO_TOKEN=1 run
if plan_rejected && grep -q 'input_end does not echo the token' "$tmp/err"; then
  echo "ok: a plan that does not echo the prompt's last-line token is rejected with nothing written"
else echo "FAIL: token case rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi

# Discrimination: with one rule taken out of the validator, the case it guards
# is written. plan_mutant <name> <reject case|token> <sed expression on the .jq>
plan_mutant() {
  mk_mroot "plan-$1"
  sed "${@:3}" "$here/../bin/lib/issue-crawl-plan.jq" >"$mroot/bin/lib/issue-crawl-plan.jq"
  if cmp -s "$here/../bin/lib/issue-crawl-plan.jq" "$mroot/bin/lib/issue-crawl-plan.jq"; then
    echo "FAIL: the $1 validator mutant is identical; the check below is a no-op"; fail=1; return
  fi
  if [ "$2" = token ]; then printf '%s\n' "$base_plan" >"$fix/plan.json"; export AGENT_NO_TOKEN=1
  else jq -c "${reject_jq[$2]}" <<<"$base_plan" >"$fix/plan.json"; fi
  run_script "$mroot/bin/issue-crawl"; unset AGENT_NO_TOKEN
  if grep -q '^gh-issue-group ' "$calls"; then
    echo "ok: without the $1 rule the $2 plan is written (the case above is discriminating)"
  else echo "FAIL: $1 validator mutant still rejected rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
}
plan_mutant token token 's/elif $plan.input_end != $token then/elif false then/'
plan_mutant candidate not-a-candidate 's/if $g\[$o.group | tostring\] == null then "op/if false then "op/'
plan_mutant recent not-recent 's/if $ob\[tostring\] == null then "op/if false then "op/'
# already-parented is doubly guarded: issue-crawl only passes the batch's
# unparented observations to plan_errors, and plan_errors also rejects
# parent != null. Break the crawler's filter first (plan_errors alone still
# rejects #11 with "already has a parent"), then break both to confirm writes.
mk_mroot plan-parent
sed 's|--slurpfile o <(jq -c '\''map({number, parent: null})'\'' "\$cdir/batch.json")|--slurpfile o <(jq -c '\''map({number, parent})'\'' "$cdir/obs.json")|' \
  "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the parent crawler mutant is identical; the check below is a no-op"; fail=1
fi
jq -c "${reject_jq[already-parented]}" <<<"$base_plan" >"$fix/plan.json"
run_script "$mroot/bin/issue-crawl"
if plan_rejected && grep -q 'observation #11 already has a parent' "$tmp/err"; then
  echo "ok: when obs.json is passed through, plan_errors alone still rejects an already-parented observation"
else echo "FAIL: parent single-mutant rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
sed 's/elif $ob\[tostring\].parent != null then/elif false then/' \
  "$here/../bin/lib/issue-crawl-plan.jq" >"$mroot/bin/lib/issue-crawl-plan.jq"
if cmp -s "$here/../bin/lib/issue-crawl-plan.jq" "$mroot/bin/lib/issue-crawl-plan.jq"; then
  echo "FAIL: the parent validator mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if grep -q '^gh-issue-group ' "$calls"; then
  echo "ok: without both the batch filter and the parent rule the already-parented plan is written (the case above is discriminating)"
else echo "FAIL: parent double-mutant still rejected rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
plan_mutant duplicate assigned-twice 's/| "plan: observation #\\(.\[0\]) is assigned more than once" ]/| empty ]/'
plan_mutant create-two create-one 's/(\$o.observations | length) < 2/false/'
plan_mutant title-long title-long 's/length <= 120/true/'
plan_mutant title-newline title-newline 's/and (test("\[\\n\\r\\t\]") | not) //'
plan_mutant title-tab title-tab 's/\[\\n\\r\\t\]/[\\n\\r]/'
plan_mutant merge-self merge-self -e 's/if $o.source_group == $o.target_group then/if false then/' \
  -e 's/if (\$targets | index(\$o.source_group)) != null or (\$attached | index(\$o.source_group)) != null/if false/' \
  -e 's/if (\$sources | index(\$o.target_group)) != null then "op/if false then "op/'
plan_mutant merge-chain merge-chain -e 's/if (\$targets | index(\$o.source_group)) != null or (\$attached | index(\$o.source_group)) != null/if false/' \
  -e 's/if (\$sources | index(\$o.target_group)) != null then "op/if false then "op/'
plan_mutant set-body-twice set-body-twice 's/| "plan: group #\\(.\[0\]) has more than one set_body" \]/| empty ]/'
plan_mutant attach-empty attach-empty 's/if (\$o.observations | length) == 0 then "op/if false then "op/'
plan_mutant body-heading-first body-heading-first '/^  and test(.*共通する根本原因.*)$/d'
plan_mutant body-heading body-heading 's/^  and test(.*束ねた理由.*);$/  ;/'
plan_mutant body-long body-long 's/length <= 10000/true/'
plan_mutant body-control body-control 's/length <= 10000 and (_ctrl | not)/length <= 10000/'
plan_mutant title-blank title-blank 's/ and (test("\^\\\\s\*\$") | not);$/;/'
plan_mutant merge-delegated merge-source-delegated 's/elif $s.delegated then/elif false then/'
plan_mutant merge-target-delegated merge-target-delegated 's/elif $t.delegated then/elif false then/'
plan_mutant merge-source-candidate merge-source-not-candidate -e 's/if $s == null then "op/if false then "op/' -e 's/elif $s.state != "OPEN" then/elif false then/'
plan_mutant merge-target-candidate merge-target-not-candidate 's/if $t == null then "op/if false then "op/'
plan_mutant merge-twice merge-twice 's/| "plan: group #\\(.\[0\]) is merged more than once" \]/| empty ]/'
plan_mutant set-body-candidate set-body-not-candidate \
  -e 's/if $g\[$o.group | tostring\] == null then "op/if false then "op/' \
  -e 's/if $o.op == "set_body" and ($attached | index($o.group)) == null/if false/'
plan_mutant set-body-delegated set-body-delegated 's/if $o.op == "set_body" and ($g\[$o.group | tostring\].delegated \/\/ false)/if false/'
plan_mutant merge-open merge-source-closed 's/elif $s.state != "OPEN" then/elif false then/'
plan_mutant set-body-changed set-body-unchanged 's/if $o.op == "set_body" and ($attached | index($o.group)) == null/if false/'
plan_mutant unknown-op unknown-op 's/if $used == null then \["op \\($i): unknown op \\($o.op | tojson)"\]/if $used == null then []/'
plan_mutant unused-field unused-field 's/select($o\[$k\] != 0 and $o\[$k\] != \[\] and $o\[$k\] != "")/select(false)/'

# Shape rules that emit an early _shape_errors diagnostic before later guards,
# or whose removal turns an invalid operations value into a no-op plan.
shape_mutant() {
  local name="$1" rcase="$2" want_err="$3" expr="$4"
  jq -c "${reject_jq[$rcase]}" <<<"$base_plan" >"$fix/plan.json"
  run
  if ! plan_rejected || ! grep -q -- "$want_err" "$tmp/err"; then
    echo "FAIL: $rcase baseline did not emit '$want_err' rc=$rc err=$(cat "$tmp/err")"; fail=1; return
  fi
  mk_mroot "plan-$name"
  sed "$expr" "$here/../bin/lib/issue-crawl-plan.jq" >"$mroot/bin/lib/issue-crawl-plan.jq"
  if cmp -s "$here/../bin/lib/issue-crawl-plan.jq" "$mroot/bin/lib/issue-crawl-plan.jq"; then
    echo "FAIL: the $name validator mutant is identical; the check below is a no-op"; fail=1; return
  fi
  run_script "$mroot/bin/issue-crawl"
  if [ "$rc" -eq 2 ] && ! grep -q '^gh-issue-group ' "$calls" && ! grep -q -- "$want_err" "$tmp/err"; then
    echo "ok: without the $name rule '$want_err' disappears (the case above is discriminating)"
  else echo "FAIL: $name mutant rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
}
shape_mutant shape-not-object shape-not-object 'op 0: not an object' 's/if ($o | type) != "object" then/if false then/'
shape_mutant shape-bad-int shape-bad-int 'op 1: malformed fields' 's/ and \. >= 0//'
shape_mutant shape-bad-obs shape-bad-obs 'op 1: malformed fields' 's/ and all(\.\[\]; _int)//'

mk_mroot plan-ops-array
sed 's/ or ($plan\.operations | type) != "array"//' "$here/../bin/lib/issue-crawl-plan.jq" >"$mroot/bin/lib/issue-crawl-plan.jq"
if cmp -s "$here/../bin/lib/issue-crawl-plan.jq" "$mroot/bin/lib/issue-crawl-plan.jq"; then
  echo "FAIL: the plan-ops-array validator mutant is identical; the check below is a no-op"; fail=1
fi
jq -c "${reject_jq[plan-ops-not-array]}" <<<"$base_plan" >"$fix/plan.json"
run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 0 ] && ! grep -q '^gh-issue-group ' "$calls" && ! grep -q 'not {operations:' "$tmp/err"; then
  echo "ok: without the operations-array check a non-array operations object passes with exit 0 (the case above is discriminating)"
else echo "FAIL: plan-ops-array mutant rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
printf '%s\n' "$base_plan" >"$fix/plan.json"

# A merge whose detach or attach fails does not close the source group.
for f in "detach 32" "attach 1 31 32"; do
  GIG_FAIL="$f" run
  if [ "$rc" -eq 2 ] && called "gh-issue-group $f" && ! called "gh-issue-group close 3 --not-planned" \
    && ! called "gh-issue-group close 3" && grep -q 'merge of #3 into #1 is incomplete' "$tmp/err"; then
    echo "ok: a merge whose '$f' fails leaves the source group open, and the pass exits 2"
  else echo "FAIL: merge failure ($f) rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
done
# A failed detach after one detached: what was already detached is attached to
# the target (#1) so it is not stranded, and the merge's set-body is skipped.
GIG_FAIL="detach 32" run
if called "gh-issue-group attach 1 31" && [ "$(grep -c '^gh-issue-group set-body 1 ' "$calls")" -eq 1 ]; then
  echo "ok: a merge that fails midway attaches what it detached to the target (#1) and skips its set-body"
else echo "FAIL: merge midway failure writes=$(gig_calls)"; fail=1; fi
# A create that fails attaches nothing to it; the rest of the plan goes on.
GIG_FAIL_OP=create run
if [ "$rc" -eq 2 ] && ! grep -qE '^gh-issue-group attach [0-9]+ 91 92$' "$calls" && ! grep -qE ' (91|92)( |$)' <(grep '^gh-issue-group attach' "$calls") \
  && called "gh-issue-group attach 1 90" && grep -q 'create failed' "$tmp/err"; then
  echo "ok: a failed create leaves its observations unparented, and the pass exits 2"
else echo "FAIL: create failure rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
# The observations a failed detach did not reach stay where they were.
GIG_FAIL="detach 31" run
if ! called "gh-issue-group detach 32" && ! grep -q '^gh-issue-group attach 1 3' "$calls"; then
  echo "ok: a merge stops at the first failed detach and attaches nothing it did not detach"
else echo "FAIL: merge after first detach failure writes=$(gig_calls)"; fail=1; fi
mk_mroot merge-guard
sed 's/^        if \[ "\$ok" = 1 \]; then$/        if true; then/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the merge-guard mutant is identical; the check below is a no-op"; fail=1
fi
GIG_FAIL="detach 32" run_script "$mroot/bin/issue-crawl"
if called "gh-issue-group close 3 --not-planned"; then
  echo "ok: without the guard a half-moved source group is closed (the case above is discriminating)"
else echo "FAIL: merge-guard mutant did not close 3 writes=$(gig_calls)"; fail=1; fi
mk_mroot merge-not-planned
sed 's/gh-issue-group close "\$s" --not-planned/gh-issue-group close "$s"/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the merge-not-planned mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if [ "$(gig_calls)" != "$expected_writes" ] && called "gh-issue-group close 3"; then
  echo "ok: a merge source closed as completed differs from the expected writes (the valid-plan case is discriminating)"
else echo "FAIL: merge-not-planned mutant writes=$(gig_calls)"; fail=1; fi

# create attaches only to a number read from the URL it printed.
GIG_CREATE_OUT="created" run
if [ "$rc" -eq 2 ] && ! grep -qE '^gh-issue-group attach [0-9]+ 91 92$' "$calls" && called "gh-issue-group attach 1 90" \
  && grep -q 'create printed no issue URL' "$tmp/err"; then
  echo "ok: a create that prints no issue URL attaches nothing to it, and the pass exits 2"
else echo "FAIL: create without URL rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi

# The agent failing writes nothing.
for a in agy claude; do
  AGENT_ROLE_CRAWL="$a" AGENT_RC=1 run
  if [ "$rc" -eq 2 ] && ! grep -q '^gh-issue-group ' "$calls" && grep -q "cluster: $a exited 1" "$tmp/err"; then
    echo "ok: a failing $a writes nothing, and the pass exits 2"
  else echo "FAIL: $a failure rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
done

# An agent that exits 0 but gives no plan writes nothing: an error envelope, a
# missing or non-object structured_output, a non-SUCCESS status, no result event.
no_plan_case() {  # no_plan_case <agent> <label> <raw output>
  AGENT_ROLE_CRAWL="$1" AGENT_RAW="$3" run
  if [ "$rc" -eq 2 ] && ! grep -q '^gh-issue-group ' "$calls" && grep -q "cluster: $1 returned no plan" "$tmp/err"; then
    echo "ok: $1 answering with $2 writes nothing, and the pass exits 2"
  else echo "FAIL: $1 with $2 rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
}
no_plan_case claude 'an error envelope' '{"type":"result","is_error":true,"result":"boom","structured_output":{"input_end":"x","operations":[]}}'
no_plan_case claude 'no structured_output' '{"type":"result","is_error":false}'
no_plan_case claude 'a non-object structured_output' '{"type":"result","is_error":false,"structured_output":[1]}'
no_plan_case agy 'a non-SUCCESS status' '{"event":"result","result":{"status":"ERROR","structured_output":{"input_end":"x","operations":[]}}}'
no_plan_case agy 'no result event' '{"event":"init"}'

# When an agent exits 0 with no plan, its stderr is included in the error log.
for a in claude agy; do
  AGENT_ROLE_CRAWL="$a" AGENT_RAW='{}' AGENT_ERR='agent-stderr-diagnostic' run
  if [ "$rc" -eq 2 ] && ! grep -q '^gh-issue-group ' "$calls" \
    && grep -q "cluster: $a returned no plan" "$tmp/err" && grep -q 'agent-stderr-diagnostic' "$tmp/err"; then
    echo "ok: $a returning no plan includes its stderr in the error log"
  else echo "FAIL: $a no-plan stderr rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
done
mk_mroot noplan-stderr
sed 's/err_msg="\$(tail -n 3 "\$err" | tr '\''\\n'\'' '\'' '\'')"/err_msg=""/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the noplan-stderr mutant is identical; the check below is a no-op"; fail=1
fi
AGENT_ROLE_CRAWL=agy AGENT_RAW='{}' AGENT_ERR='agent-stderr-diagnostic' run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 2 ] && ! grep -q '^gh-issue-group ' "$calls" && grep -q 'cluster: agy returned no plan' "$tmp/err" \
  && ! grep -q 'agent-stderr-diagnostic' "$tmp/err"; then
  echo "ok: without stderr logging the diagnostic disappears (the case above is discriminating)"
else echo "FAIL: noplan-stderr mutant still logged stderr"; fail=1; fi

# Cluster pre-flight failures (sub-issue check jq, unparented count jq, random
# marker generation, prompt assembly cat/jq) all fail closed before running the agent.
JQ_FAIL_SUBCHECK=1 run
if [ "$rc" -eq 2 ] && ! grep -qE '^(claude|agy|gh-issue-group) ' "$calls" \
  && grep -q 'cannot check candidate sub-issues' "$tmp/err"; then
  echo "ok: a failing sub-issue completeness jq fails closed before the agent runs"
else echo "FAIL: subcheck jq failure rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot subcheck-jq
sed 's/^    || { echo "error: cluster: cannot check candidate sub-issues" >&2; return 1; }$/    || true/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the subcheck-jq mutant is identical; the check below is a no-op"; fail=1
fi
JQ_FAIL_SUBCHECK=1 run_script "$mroot/bin/issue-crawl"
if grep -qE '^(claude|agy) ' "$calls"; then
  echo "ok: without the sub-issue jq check a failed jq lets the agent run (the case above is discriminating)"
else echo "FAIL: subcheck-jq mutant did not start agent rc=$rc err=$(cat "$tmp/err")"; fail=1; fi

JQ_FAIL_UNP=1 run
if [ "$rc" -eq 2 ] && ! grep -qE '^(claude|agy|gh-issue-group) ' "$calls" \
  && grep -q 'cannot count unparented observations' "$tmp/err"; then
  echo "ok: a failing unparented-count jq fails closed before the agent runs"
else echo "FAIL: unparented jq failure rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi

JQ_FAIL_PROMPT=1 run
if [ "$rc" -eq 2 ] && ! grep -qE '^(claude|agy|gh-issue-group) ' "$calls" \
  && grep -q 'cannot build the prompt' "$tmp/err"; then
  echo "ok: a failing jq inside prompt assembly fails closed before the agent runs"
else echo "FAIL: prompt jq failure rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot prompt-chain
sed -e 's/^      && printf/      ; printf/' \
    -e 's/^      && jq -nc/      ; jq -nc/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the prompt-chain mutant is identical; the check below is a no-op"; fail=1
fi
JQ_FAIL_PROMPT=1 run_script "$mroot/bin/issue-crawl"
if grep -qE '^(claude|agy) ' "$calls" && grep -q 'jq stub: forced failure' "$tmp/err"; then
  echo "ok: without && chaining a failed jq in prompt assembly still runs the agent (the case above is discriminating)"
else echo "FAIL: prompt-chain mutant did not start agent rc=$rc err=$(cat "$tmp/err")"; fail=1; fi

failbin="$tmp/failbin"; mkdir -p "$failbin"
real_cat="$(command -v cat)"
cat >"$failbin/cat" <<STUB
#!/usr/bin/env bash
for a in "\$@"; do case "\$a" in *cluster-prompt.md) echo "cat stub: forced failure" >&2; exit 1 ;; esac; done
exec "$real_cat" "\$@"
STUB
chmod +x "$failbin/cat"
: >"$calls"; : >"$tmp/stdin"; rm -f "$fix/claude_ran"
env "${leak_env[@]}" CALLS="$calls" BODY_LOG="$tmp/bodies" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$failbin:$stubdir:$PATH" \
  ISSUE_REPO=example-owner/example-issues "$crawl" --now "$now" >"$tmp/out" 2>"$tmp/err"; rc=$?
if [ "$rc" -eq 2 ] && ! grep -qE '^(claude|agy|gh-issue-group) ' "$calls" \
  && grep -q 'cannot build the prompt' "$tmp/err"; then
  echo "ok: a failing cat inside prompt assembly fails closed before the agent runs"
else echo "FAIL: prompt cat failure rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
rm -f "$failbin/cat"

for od_mode in fail empty; do
  if [ "$od_mode" = fail ]; then
    printf '#!/usr/bin/env bash\nexit 1\n' >"$failbin/od"
  else
    printf '#!/usr/bin/env bash\nexit 0\n' >"$failbin/od"
  fi
  chmod +x "$failbin/od"
  : >"$calls"; : >"$tmp/stdin"; rm -f "$fix/claude_ran"
  env "${leak_env[@]}" CALLS="$calls" BODY_LOG="$tmp/bodies" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$failbin:$stubdir:$PATH" \
    ISSUE_REPO=example-owner/example-issues "$crawl" --now "$now" >"$tmp/out" 2>"$tmp/err"; rc=$?
  if [ "$rc" -eq 2 ] && ! grep -qE '^(claude|agy|gh-issue-group) ' "$calls" \
    && grep -q 'cannot generate random markers' "$tmp/err"; then
    echo "ok: od ($od_mode) fails closed instead of falling back to static markers"
  else echo "FAIL: od ($od_mode) rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
done
mk_mroot od-guard
sed -e 's/^  r1="\$(od -An -N8 -tx1 \/dev\/urandom | tr -d '\'' \\n'\'')" \\$/  r1="$(od -An -N8 -tx1 \/dev\/urandom | tr -d '\'' \\n'\'')"/' \
    -e '/^    && \[\[ "\$r1" =~ \^\[0-9a-f\]{16}\$ \]\] \\$/d' \
    -e 's/^    && r2="\$(od -An -N8 -tx1 \/dev\/urandom | tr -d '\'' \\n'\'')" \\$/  r2="$(od -An -N8 -tx1 \/dev\/urandom | tr -d '\'' \\n'\'')"/' \
    -e '/^    && \[\[ "\$r2" =~ \^\[0-9a-f\]{16}\$ \]\] \\$/d' \
    -e '/^    || { echo "error: cluster: cannot generate random markers" >&2; return 1; }$/d' \
    "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the od-guard mutant is identical; the check below is a no-op"; fail=1
fi
: >"$calls"; : >"$tmp/stdin"; rm -f "$fix/claude_ran"
env "${leak_env[@]}" CALLS="$calls" BODY_LOG="$tmp/bodies" FIX="$fix" AGENT_STDIN="$tmp/stdin" PATH="$failbin:$stubdir:$PATH" \
  ISSUE_REPO=example-owner/example-issues "$mroot/bin/issue-crawl" --now "$now" >"$tmp/out" 2>"$tmp/err"; rc=$?
if grep -qE '^(claude|agy) ' "$calls"; then
  echo "ok: without the od guard empty random output still starts the agent (the case above is discriminating)"
else echo "FAIL: od-guard mutant did not start agent rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
rm -rf "$failbin"

# An unknown agent value from agent_resolve_role is rejected explicitly rather
# than silently falling through to agy (in both cluster_agent_run and delegate_gate).
mk_mroot bogus-agent
cat >"$mroot/bin/lib/agent-role.sh" <<'STUB'
agent_resolve_role() { echo bogus; }
agent_resolve_model() { echo bogus-model; }
STUB
printf '#!/usr/bin/env bash\nexit 0\n' >"$stubdir/bogus"; chmod +x "$stubdir/bogus"
run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 2 ] && ! grep -qE '^(claude|agy|gh-issue-group) ' "$calls" \
  && grep -q 'unsupported agent: bogus' "$tmp/err"; then
  echo "ok: cluster_agent_run rejects an unsupported agent explicitly instead of falling back to agy"
else echo "FAIL: cluster bogus agent rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
rm -f "$stubdir/bogus"

# A failing agent's stdout envelope and a timeout are reported even when stderr is empty.
AGENT_ROLE_CRAWL=claude AGENT_RC=1 AGENT_RAW='{"type":"result","is_error":true,"result":"api-down-marker"}' run
if [ "$rc" -eq 2 ] && grep -q 'claude exited 1: api-down-marker' "$tmp/err"; then
  echo "ok: a failing claude's stdout error is reported when stderr is empty"
else echo "FAIL: claude envelope rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
AGENT_ROLE_CRAWL=agy AGENT_RC=1 AGENT_RAW='{"event":"result","result":{"status":"ERROR","message":"api-down-marker"}}' run
if [ "$rc" -eq 2 ] && grep -q 'agy exited 1: .*api-down-marker' "$tmp/err"; then
  echo "ok: a failing agy's result event is reported when stderr is empty"
else echo "FAIL: agy envelope rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
for a in claude agy; do
  AGENT_ROLE_CRAWL="$a" AGENT_RC=124 run
  if [ "$rc" -eq 2 ] && grep -q "$a exited 124 (timeout after 1200s)" "$tmp/err"; then
    echo "ok: $a exit 124 is reported as a timeout"
  else echo "FAIL: $a timeout rc=$rc err=$(cat "$tmp/err")"; fail=1; fi
done

# A jq failure while reading a merge source's sub-issues must not close it.
mk_mroot subs-guard
sed 's/ || { echo "error: cluster: cannot read the sub-issues[^}]*}//' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the subs-guard mutant is identical; the check below is a no-op"; fail=1
fi
JQ_FAIL_S=1 run
if [ "$rc" -eq 2 ] && ! called "gh-issue-group close 3 --not-planned" && ! called "gh-issue-group detach 31" \
  && grep -q 'cannot read the sub-issues of #3' "$tmp/err"; then
  echo "ok: an unreadable sub-issue list skips the merge and leaves the source open"
else echo "FAIL: subs read failure rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
JQ_FAIL_S=1 run_script "$mroot/bin/issue-crawl"
if called "gh-issue-group close 3 --not-planned"; then
  echo "ok: without the check the source is closed after a failed read (the case above is discriminating)"
else echo "FAIL: subs-guard mutant did not close 3 writes=$(gig_calls)"; fail=1; fi

# An operation that cannot be read is reported and fails the pass, not dropped silently.
JQ_FAIL_OP=1 run
if [ "$rc" -eq 2 ] && ! grep -q '^gh-issue-group ' "$calls" && grep -q 'cannot read operation' "$tmp/err"; then
  echo "ok: an unreadable operation is reported and skipped, and the pass exits 2"
else echo "FAIL: op read failure rc=$rc writes=$(gig_calls) err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot op-guard
sed -e 's/ || { echo "\$skip" >&2; failed=1; continue; }/ || true/' -e '/^      \*) echo "error: cluster: unknown op/d' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the op-guard mutant is identical; the check below is a no-op"; fail=1
fi
JQ_FAIL_OP=1 run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 0 ] && ! grep -q 'cannot read operation' "$tmp/err"; then
  echo "ok: without the checks an unreadable operation vanishes silently (the case above is discriminating)"
else echo "FAIL: op-guard mutant rc=$rc err=$(cat "$tmp/err")"; fail=1; fi

# A candidate's sub-issue list shorter than its count stops clustering before
# the agent: a merge would leave the missing ones in a closed group.
jq '(.[] | select(.number == 3) | .subIssuesSummary.total) = 3' "$fix/groups.json" >"$tmp/g.json"
cp "$fix/groups.json" "$tmp/groups.keep"; mv "$tmp/g.json" "$fix/groups.json"
run
if [ "$rc" -eq 2 ] && ! grep -qE '^(claude|agy) ' "$calls" && ! grep -q '^gh-issue-group ' "$calls" \
  && grep -q 'sub-issue list of group(s) #3 is incomplete' "$tmp/err"; then
  echo "ok: an incomplete sub-issue list stops clustering before the agent runs"
else echo "FAIL: incomplete sub-issues rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
mv "$tmp/groups.keep" "$fix/groups.json"
printf '%s\n' "$noop_plan" >"$fix/plan.json"

# --- the delegation gate follows AGENT_ROLE_DELEGATE -------------------------------
# Group 20 reaches the threshold; nothing is unparented.
{ echo '['; group 20 OPEN agent-task,group; echo ']'; } >"$fix/groups.json"
(IFS=,; printf '[%s]\n' "${o20[*]}") >"$fix/obs_recent.json"
prs
AGENT_ROLE_DELEGATE=agy run
if [ "$rc" -eq 0 ] && grep -qxF 'tmux list-sessions' "$calls" && ! grep -q '^agent-queue ' "$calls" \
  && grep -q '^agent-worktree --agent agy --model heavy group-20-20260630000000 -- ' "$calls"; then
  echo "ok: an agy delegate starts when a tmux server is up, via agent-worktree --agent agy --model heavy"
else echo "FAIL: agy delegate rc=$rc calls=$(cat "$calls")"; fail=1; fi
run
if [ "$rc" -eq 0 ] && grep -qxF 'agent-queue daemon-running' "$calls" && ! grep -q '^tmux ' "$calls" \
  && grep -q '^agent-worktree --agent claude --model heavy group-20-' "$calls"; then
  echo "ok: a claude delegate is gated on agent-queue daemon-running, not tmux"
else echo "FAIL: claude delegate rc=$rc calls=$(cat "$calls")"; fail=1; fi
gate_skips() {  # gate_skips <script>: 0 iff all "no server" answers skip quietly
  local e bad=0
  for e in "no server running on /tmp/tmux-1000/default" \
      "error connecting to /tmp/tmux-1000/default (No such file or directory)" \
      "error connecting to /tmp/tmux-1000/default (Connection refused)"; do
    if [ "$1" = "$crawl" ]; then AGENT_ROLE_DELEGATE=agy TMUX_RC=1 TMUX_ERR="$e" run
    else AGENT_ROLE_DELEGATE=agy TMUX_RC=1 TMUX_ERR="$e" run_script "$1"; fi
    { [ "$rc" -eq 0 ] && ! grep -q '^agent-worktree ' "$calls" && ! grep -q 'mark 20 ' "$calls" \
      && grep -q 'skip: no tmux server' "$tmp/out"; } || bad=1
  done
  return "$bad"
}
gate_errors() {  # gate_errors <script>: 0 iff another tmux failure is an error, not a skip
  if [ "$1" = "$crawl" ]; then AGENT_ROLE_DELEGATE=agy TMUX_RC=1 TMUX_ERR="server exited unexpectedly" run
  else AGENT_ROLE_DELEGATE=agy TMUX_RC=1 TMUX_ERR="server exited unexpectedly" run_script "$1"; fi
  [ "$rc" -eq 2 ] && ! grep -q '^agent-worktree ' "$calls" && ! grep -q 'mark 20 ' "$calls" \
    && grep -q 'tmux list-sessions exited 1' "$tmp/err"
}
if gate_skips "$crawl"; then
  echo "ok: with no tmux server an agy delegate is skipped (next pass retries), exit 0"
else echo "FAIL: no tmux server rc=$rc calls=$(cat "$calls") out=$(cat "$tmp/out")"; fail=1; fi
if gate_errors "$crawl"; then
  echo "ok: a tmux check that cannot tell is an error, not a quiet skip"
else echo "FAIL: tmux error rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot gate-loose
sed 's/^      if \[\[ "\$out" =~ /      if true || [[ "$out" =~ /' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the gate-loose mutant is identical; the check below is a no-op"; fail=1
fi
if ! gate_errors "$mroot/bin/issue-crawl"; then
  echo "ok: a gate that skips on any tmux failure hides the error (the case above is discriminating)"
else echo "FAIL: gate-loose mutant still errored"; fail=1; fi
mk_mroot gate-strict
sed 's/echo "skip: no tmux server; not delegating (next pass will retry)"; return 1/return 2/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the gate-strict mutant is identical; the check below is a no-op"; fail=1
fi
if ! gate_skips "$mroot/bin/issue-crawl"; then
  echo "ok: a gate with no quiet skip fails the no-server cases (the case above is discriminating)"
else echo "FAIL: gate-strict mutant still skipped quietly"; fail=1; fi
mk_mroot gate-none
sed 's/^    delegate_gate; drc=\$?$/    delegate_agent=agy; drc=0/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the gate-none mutant is identical; the check below is a no-op"; fail=1
fi
if ! gate_skips "$mroot/bin/issue-crawl"; then
  echo "ok: without the gate an agy delegate starts with no tmux server (the case above is discriminating)"
else echo "FAIL: gate-none mutant still skipped"; fail=1; fi
mk_mroot gate-bogus
cat >"$mroot/bin/lib/agent-role.sh" <<'STUB'
agent_resolve_role() { echo bogus; }
agent_resolve_model() { echo bogus-model; }
STUB
run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 2 ] && ! grep -qE '^(tmux|agent-queue|agent-worktree) ' "$calls" \
  && grep -q 'unsupported delegate agent: bogus' "$tmp/err"; then
  echo "ok: delegate_gate rejects an unsupported agent explicitly instead of falling back to agy"
else echo "FAIL: delegate bogus agent rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi

# --- cluster prompt byte budget, batching and diagnostics ------------------------
# Invalid ISSUE_CRAWL_CLUSTER_MAX_BYTES values fail before any issue/PR read or write.
for bad_budget in 0 -5 abc 010; do
  ISSUE_CRAWL_CLUSTER_MAX_BYTES="$bad_budget" run
  if [ "$rc" -eq 1 ] && ! grep -qE '^(gh issue|gh pr|gh-issue-group|claude|agy|agent-worktree) ' "$calls" \
    && grep -q 'ISSUE_CRAWL_CLUSTER_MAX_BYTES' "$tmp/err"; then
    echo "ok: ISSUE_CRAWL_CLUSTER_MAX_BYTES=$bad_budget exits 1 before reading issues or writing"
  else echo "FAIL: bad budget ($bad_budget) rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
done
mk_mroot budget-env
sed 's/^\[\[ "\$cluster_max_bytes" =~ \^\[1-9\]\[0-9\]\*\$ \]\] || die .*$/:/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the budget-env mutant is identical; the check below is a no-op"; fail=1
fi
ISSUE_CRAWL_CLUSTER_MAX_BYTES=0 run_script "$mroot/bin/issue-crawl"
if [ "$rc" -ne 1 ]; then
  echo "ok: without the env validation ISSUE_CRAWL_CLUSTER_MAX_BYTES=0 is not rejected with exit 1 (the case above is discriminating)"
else echo "FAIL: budget-env mutant still exited 1"; fail=1; fi

# Extract the JSON payload between BEGIN-DATA-... and END-DATA-... from a saved prompt.
prompt_json() { sed -n '/^BEGIN-DATA-/,/^END-DATA-/{ /^BEGIN-DATA-/d; /^END-DATA-/d; p; }' "$1"; }
prompt_obs_ids() { prompt_json "$1" | jq -c '[.observations[].number]'; }
prompt_group_ids() { prompt_json "$1" | jq -c '[.groups[].number]'; }
prompt_token() { sed -n 's/^input_end token: //p' "$1" | tail -n1; }

# Four unparented observations in unsorted (newest-first) order, with a
# createdAt tie between #91 and #92 so tie-breaking by number is exercised too.
{ echo '['; group 1 OPEN agent-task,group "" "" 11; echo ']'; } >"$fix/groups.json"
rm -f "$fix/groups_after.json"
pad500="$(printf 'p%.0s' {1..500})"
bobs=(
  "$(obs 11 1 2026-06-20T00:00:00Z p11)"
  "$(obs 94 null 2026-06-28T00:00:00Z u94 OPEN "obs-94-$pad500")"
  "$(obs 92 null 2026-06-25T00:00:00Z u92 OPEN "obs-92-$pad500")"
  "$(obs 91 null 2026-06-25T00:00:00Z u91 OPEN "obs-91-$pad500")"
  "$(obs 90 null 2026-06-20T00:00:00Z u90 OPEN "obs-90-$pad500")"
)
(IFS=,; printf '[%s]\n' "${bobs[*]}") >"$fix/obs_recent.json"
echo '[]' >"$fix/obs_open.json"
: >"$fix/branches.txt"
prs
printf '%s\n' "$noop_plan" >"$fix/plan.json"

# Measure exact prompt sizes from a single-batch run so the budget adapts to
# cluster-prompt.md edits without brittle hardcoded constants.
bdir="$tmp/batches"; rm -rf "$bdir"; mkdir -p "$bdir"
AGENT_BATCH_DIR="$bdir" run
all4_bytes="$(wc -c <"$bdir/stdin-1")"
obs4_json_bytes="$(prompt_json "$bdir/stdin-1" | jq -c '.observations' | tr -d '\n' | wc -c)"
obs1_json_bytes="$(prompt_json "$bdir/stdin-1" | jq -c '.observations[0]' | tr -d '\n' | wc -c)"
# base_bytes = prompt with observations: [] (2 bytes instead of $obs4_json_bytes)
base_prompt_bytes=$((all4_bytes - obs4_json_bytes + 2))
# Budget that fits 2 observations (with room for groups_after growth) but not 3.
two_obs_budget=$((base_prompt_bytes + obs1_json_bytes * 2 + 250))

# (1) Oldest-first batching, fresh tokens per batch, and group re-read after a
# write so batch 2 sees the newly created group #500.
{
  echo '['
  group 1 OPEN agent-task,group "" "" 11; echo ,
  group 500 OPEN agent-task,group "" "" 90,91
  echo ']'
} >"$fix/groups_after.json"
rm -rf "$bdir"; mkdir -p "$bdir"
jq -nc --argjson a "$(op create 0 0 0 '[90,91]' 'batched root cause' "$body_create")" \
  '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-1.json"
jq -nc --argjson a "$(op attach 500 0 0 '[92,94]' '' '')" \
  '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-2.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run
b1_bytes="$(wc -c <"$bdir/stdin-1" 2>/dev/null || echo 0)"
b2_bytes="$(wc -c <"$bdir/stdin-2" 2>/dev/null || echo 0)"
group_reads="$(grep -c '^gh issue list .* --label group ' "$calls")"
if [ "$rc" -eq 0 ] && [ "$(cat "$bdir/count" 2>/dev/null)" = 2 ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-1")" = '[90,91]' ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-2")" = '[92,94]' ] \
  && [ "$b1_bytes" -le "$two_obs_budget" ] && [ "$b2_bytes" -le "$two_obs_budget" ] \
  && [ "$(prompt_group_ids "$bdir/stdin-1")" = '[1]' ] \
  && [ "$(prompt_group_ids "$bdir/stdin-2")" = '[1,500]' ] \
  && [ "$(prompt_token "$bdir/stdin-1")" != "$(prompt_token "$bdir/stdin-2")" ] \
  && [ "$group_reads" -eq 4 ] \
  && called "gh-issue-group attach 500 90 91" && called "gh-issue-group attach 500 92 94"; then
  echo "ok: unparented observations split oldest-first into budget-sized batches, with fresh tokens and group re-read after writes"
else echo "FAIL: multi-batch oldest-first rc=$rc count=$(cat "$bdir/count" 2>/dev/null) b1=$(prompt_obs_ids "$bdir/stdin-1" 2>/dev/null) b2=$(prompt_obs_ids "$bdir/stdin-2" 2>/dev/null) g2=$(prompt_group_ids "$bdir/stdin-2" 2>/dev/null) greads=$group_reads err=$(cat "$tmp/err")"; fail=1; fi

# Discrimination (1a): without sort_by(.createdAt, .number), newest-first input
# puts [94,92] in batch 1 instead of [90,91].
mk_mroot batch-sort
sed 's/ | sort_by(\.createdAt, \.number)//' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the batch-sort mutant is identical; the check below is a no-op"; fail=1
fi
rm -rf "$bdir"; mkdir -p "$bdir"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run_script "$mroot/bin/issue-crawl"
if [ "$(prompt_obs_ids "$bdir/stdin-1")" = '[94,92]' ]; then
  echo "ok: without sorting batch 1 receives newest observations first (the oldest-first case above is discriminating)"
else echo "FAIL: batch-sort mutant b1=$(prompt_obs_ids "$bdir/stdin-1" 2>/dev/null)"; fail=1; fi

# Discrimination (1b): without the batch-packing budget break, all 4
# observations are sent in a single oversized prompt.
mk_mroot batch-pack
sed 's/\[ "\$next_bytes" -le "\$cluster_max_bytes" \] || break/true/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the batch-pack mutant is identical; the check below is a no-op"; fail=1
fi
rm -rf "$bdir"; mkdir -p "$bdir"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run_script "$mroot/bin/issue-crawl"
if [ "$(cat "$bdir/count" 2>/dev/null)" = 1 ] && [ "$(wc -c <"$bdir/stdin-1")" -gt "$two_obs_budget" ]; then
  echo "ok: without the packing budget check all observations go in one oversized batch (the split case above is discriminating)"
else echo "FAIL: batch-pack mutant count=$(cat "$bdir/count" 2>/dev/null) bytes=$(wc -c <"$bdir/stdin-1" 2>/dev/null)"; fail=1; fi

# Discrimination (1c): without re-reading groups after a write, batch 2 does
# not see group #500 and fails validation.
mk_mroot batch-reread
sed 's/if \[ "\$need_reread" = 1 \]; then/if false; then/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the batch-reread mutant is identical; the check below is a no-op"; fail=1
fi
rm -rf "$bdir"; mkdir -p "$bdir"
jq -nc --argjson a "$(op create 0 0 0 '[90,91]' 'batched root cause' "$body_create")" \
  '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-1.json"
jq -nc --argjson a "$(op attach 500 0 0 '[92,94]' '' '')" \
  '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-2.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 2 ] && [ "$(prompt_group_ids "$bdir/stdin-2")" = '[1]' ] \
  && grep -q 'group #500 is not a candidate' "$tmp/err"; then
  echo "ok: without group re-read batch 2 misses group #500 and rejects the plan (the re-read case above is discriminating)"
else echo "FAIL: batch-reread mutant rc=$rc g2=$(prompt_group_ids "$bdir/stdin-2" 2>/dev/null) err=$(cat "$tmp/err")"; fail=1; fi

# Re-read before batch 2 also re-runs the sub-issue completeness check.
jq '(.[] | select(.number == 500) | .subIssuesSummary.total) = 99' "$fix/groups_after.json" >"$tmp/ga.json"
cp "$fix/groups_after.json" "$tmp/ga.keep"; mv "$tmp/ga.json" "$fix/groups_after.json"
rm -rf "$bdir"; mkdir -p "$bdir"
jq -nc --argjson a "$(op create 0 0 0 '[90,91]' 'batched root cause' "$body_create")" \
  '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-1.json"
jq -nc --argjson a "$(op attach 500 0 0 '[92,94]' '' '')" \
  '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-2.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run
if [ "$rc" -eq 2 ] && [ "$(cat "$bdir/count" 2>/dev/null)" = 1 ] \
  && grep -q 'sub-issue list of group(s) #500 is incomplete' "$tmp/err"; then
  echo "ok: an incomplete sub-issue list on group re-read stops before batch 2 runs"
else echo "FAIL: reread sub-issues rc=$rc count=$(cat "$bdir/count" 2>/dev/null) err=$(cat "$tmp/err")"; fail=1; fi
mv "$tmp/ga.keep" "$fix/groups_after.json"

# (2) Empty operations or unassigned observations terminate without looping,
# never send an observation twice, and skip group re-read when nothing wrote.
rm -f "$fix/groups_after.json"
rm -rf "$bdir"; mkdir -p "$bdir"
printf '%s\n' "$noop_plan" >"$fix/plan.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run
group_reads="$(grep -c '^gh issue list .* --label group ' "$calls")"
if [ "$rc" -eq 0 ] && [ "$(cat "$bdir/count" 2>/dev/null)" = 2 ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-1")" = '[90,91]' ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-2")" = '[92,94]' ] \
  && [ "$group_reads" -eq 2 ]; then
  echo "ok: empty plans across batches finish without looping, never resend observations, and do not re-read groups"
else echo "FAIL: empty multi-batch rc=$rc count=$(cat "$bdir/count" 2>/dev/null) greads=$group_reads err=$(cat "$tmp/err")"; fail=1; fi

# Partial assignment (leaving #91 and #94 unparented) also terminates cleanly.
rm -rf "$bdir"; mkdir -p "$bdir"
jq -nc --argjson a "$(op attach 1 0 0 '[90]' '' '')" '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-1.json"
jq -nc --argjson a "$(op attach 1 0 0 '[92]' '' '')" '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-2.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run
if [ "$rc" -eq 0 ] && [ "$(cat "$bdir/count" 2>/dev/null)" = 2 ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-1")" = '[90,91]' ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-2")" = '[92,94]' ] \
  && called "gh-issue-group attach 1 90" && called "gh-issue-group attach 1 92"; then
  echo "ok: leaving ambiguous observations unparented does not resend them or loop"
else echo "FAIL: partial assignment rc=$rc count=$(cat "$bdir/count" 2>/dev/null) b2=$(prompt_obs_ids "$bdir/stdin-2" 2>/dev/null) err=$(cat "$tmp/err")"; fail=1; fi

# Discrimination (2a): always setting need_reread=1 triggers an unnecessary
# group re-read on empty plans.
mk_mroot noop-reread
sed 's/\[ "\$batch_wrote" = 0 \] || need_reread=1/need_reread=1/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the noop-reread mutant is identical; the check below is a no-op"; fail=1
fi
rm -rf "$bdir"; mkdir -p "$bdir"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run_script "$mroot/bin/issue-crawl"
if [ "$(grep -c '^gh issue list .* --label group ' "$calls")" -eq 3 ]; then
  echo "ok: without the batch_wrote gate an empty batch still re-reads groups (the no-reread check above is discriminating)"
else echo "FAIL: noop-reread mutant greads=$(grep -c '^gh issue list .* --label group ' "$calls")"; fail=1; fi

# Discrimination (2b): slicing from 0 instead of $batch_start resends earlier
# observations in batch 2.
mk_mroot batch-slice
sed 's/\.\[\$start:\$end\]/.[0:$end]/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the batch-slice mutant is identical; the check below is a no-op"; fail=1
fi
rm -rf "$bdir"; mkdir -p "$bdir"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$two_obs_budget" run_script "$mroot/bin/issue-crawl"
if [ "$(prompt_obs_ids "$bdir/stdin-2")" != '[92,94]' ]; then
  echo "ok: slicing from 0 resends batch 1 observations in batch 2 (the non-resend check above is discriminating)"
else echo "FAIL: batch-slice mutant still gave [92,94]"; fail=1; fi

# (3) Fixed prompt (instructions + markers + groups + empty observations + token)
# exceeding budget stops with exit 2 without invoking the agent.
too_small_budget=$((base_prompt_bytes - 1))
ISSUE_CRAWL_CLUSTER_MAX_BYTES="$too_small_budget" run
if [ "$rc" -eq 2 ] && ! grep -qE '^(claude|agy|gh-issue-group) ' "$calls" \
  && grep -q "fixed prompt alone is $base_prompt_bytes bytes (budget $too_small_budget)" "$tmp/err"; then
  echo "ok: fixed prompt exceeding budget exits 2 with bytes and budget on stderr without starting the agent"
else echo "FAIL: fixed-prompt budget rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi
mk_mroot base-budget
sed 's/if \[ "\$base_bytes" -gt "\$cluster_max_bytes" \]; then/if false; then/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the base-budget mutant is identical; the check below is a no-op"; fail=1
fi
ISSUE_CRAWL_CLUSTER_MAX_BYTES="$too_small_budget" run_script "$mroot/bin/issue-crawl"
if ! grep -q 'fixed prompt alone' "$tmp/err"; then
  echo "ok: without the fixed-prompt guard the fixed-prompt error disappears (the case above is discriminating)"
else echo "FAIL: base-budget mutant still printed fixed prompt error"; fail=1; fi

# (4) One huge observation that alone exceeds the budget is skipped (logged with
# number and bytes, failed=1 -> exit 2), while the remaining observations still
# run and write.
pad2500="$(printf 'h%.0s' {1..2500})"
hobs=(
  "$(obs 11 1 2026-06-20T00:00:00Z p11)"
  "$(obs 90 null 2026-06-20T00:00:00Z u90 OPEN "small-90")"
  "$(obs 91 null 2026-06-22T00:00:00Z u91 OPEN "huge-91-$pad2500")"
  "$(obs 92 null 2026-06-25T00:00:00Z u92 OPEN "small-92")"
)
(IFS=,; printf '[%s]\n' "${hobs[*]}") >"$fix/obs_recent.json"
huge_budget=$((base_prompt_bytes + 500))
rm -rf "$bdir"; mkdir -p "$bdir"
jq -nc --argjson a "$(op attach 1 0 0 '[90]' '' '')" '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-1.json"
jq -nc --argjson a "$(op attach 1 0 0 '[92]' '' '')" '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-2.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$huge_budget" run
if [ "$rc" -eq 2 ] && [ "$(cat "$bdir/count" 2>/dev/null)" = 2 ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-1")" = '[90]' ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-2")" = '[92]' ] \
  && called "gh-issue-group attach 1 90" && called "gh-issue-group attach 1 92" \
  && grep -qE 'observation #91 is too large to fit \([0-9]+ bytes with fixed prompt, [0-9]+ bytes alone; budget '"$huge_budget"'\)' "$tmp/err"; then
  echo "ok: an observation exceeding the budget alone is skipped with number/bytes logged, exit 2, and others still run"
else echo "FAIL: huge single obs rc=$rc count=$(cat "$bdir/count" 2>/dev/null) err=$(cat "$tmp/err") calls=$(cat "$calls")"; fail=1; fi

# Discrimination (4a): forgetting failed=1 when skipping exits 0 instead of 2.
mk_mroot huge-fail
sed '/observation #\${obs_nums\[idx\]} is too large/{n; s/failed=1/:/;}' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the huge-fail mutant is identical; the check below is a no-op"; fail=1
fi
rm -rf "$bdir"; mkdir -p "$bdir"
jq -nc --argjson a "$(op attach 1 0 0 '[90]' '' '')" '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-1.json"
jq -nc --argjson a "$(op attach 1 0 0 '[92]' '' '')" '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-2.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$huge_budget" run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 0 ]; then
  echo "ok: without failed=1 a skipped oversized observation exits 0 (the exit-2 check above is discriminating)"
else echo "FAIL: huge-fail mutant rc=$rc"; fail=1; fi

# Discrimination (4b): without the single-observation budget check, #91 is sent
# to the agent in an oversized prompt.
mk_mroot huge-skip
sed 's/if \[ "\$one_bytes" -gt "\$cluster_max_bytes" \]; then/if false; then/' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the huge-skip mutant is identical; the check below is a no-op"; fail=1
fi
rm -rf "$bdir"; mkdir -p "$bdir"
printf '%s\n' "$noop_plan" >"$fix/plan.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$huge_budget" run_script "$mroot/bin/issue-crawl"
if grep -q '"number":91' "$bdir"/stdin-*; then
  echo "ok: without the single-observation guard the huge observation is sent to the agent (the skip case above is discriminating)"
else echo "FAIL: huge-skip mutant did not send #91"; fail=1; fi

# (5) Validation failure prints the batch prompt's exact bytes and the first 80
# bytes of input_end on one line, with newlines and control characters stripped.
dobs=(
  "$(obs 11 1 2026-06-20T00:00:00Z p11)"
  "$(obs 90 null 2026-06-20T00:00:00Z u90 OPEN "SECRET-OBS-BODY")"
)
(IFS=,; printf '[%s]\n' "${dobs[*]}") >"$fix/obs_recent.json"
long_ie=$'trunc\nline2\r\t\x07\x1b'
long_ie="${long_ie}$(printf 'Z%.0s' {1..90})TAIL-MUST-NOT-APPEAR"
jq -nc --arg ie "$long_ie" '{input_end:$ie, operations:[]}' >"$fix/plan.json"
run
actual_prompt_bytes="$(wc -c <"$tmp/stdin")"
diag_line="$(grep '^error: cluster: the plan breaks the rules' "$tmp/err")"
if plan_rejected && [ "$(printf '%s\n' "$diag_line" | wc -l)" -eq 1 ] \
  && grep -qF "prompt=$actual_prompt_bytes bytes, input_end=trunc line2  $(printf 'Z%.0s' {1..67})" <<<"$diag_line" \
  && ! grep -q 'TAIL-MUST-NOT-APPEAR' "$tmp/err" \
  && ! grep -q 'SECRET-OBS-BODY' "$tmp/err" \
  && ! LC_ALL=C grep -q $'[\x01-\x08\x0b-\x1f\x7f]' <<<"$diag_line"; then
  echo "ok: validation failure logs exact prompt bytes and sanitized first 80 bytes of input_end on one line without leaking obs bodies"
else echo "FAIL: validation diag rc=$rc bytes=$actual_prompt_bytes diag=[$diag_line] err=$(cat "$tmp/err")"; fail=1; fi

# Discrimination (5a): without head -c 80, text past 80 bytes leaks into stderr.
mk_mroot diag-trunc
sed 's/ | head -c 80//' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the diag-trunc mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if plan_rejected && grep -q 'TAIL-MUST-NOT-APPEAR' "$tmp/err"; then
  echo "ok: without head -c 80 the tail past 80 bytes appears on stderr (the truncation check above is discriminating)"
else echo "FAIL: diag-trunc mutant still truncated rc=$rc err=$(cat "$tmp/err")"; fail=1; fi

# Discrimination (5b): without stripping control chars, raw ESC/BEL/newline leak.
mk_mroot diag-ctrl
sed 's/| LC_ALL=C tr '\''\\r\\n\\t'\'' '\''   '\'' | LC_ALL=C tr -d '\''\\000-\\037\\177'\'' //' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the diag-ctrl mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if plan_rejected && { grep -q '^line2' "$tmp/err" || LC_ALL=C grep -q $'[\x07\x1b]' "$tmp/err"; }; then
  echo "ok: without sanitization newlines/control chars leak into stderr (the sanitization check above is discriminating)"
else echo "FAIL: diag-ctrl mutant did not leak control chars rc=$rc err=$(cat "$tmp/err")"; fail=1; fi

# Discrimination (5c): without printing prompt bytes and input_end, both disappear.
mk_mroot diag-info
sed 's/ (prompt=\$prompt_bytes bytes, input_end=\$ie)//' "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the diag-info mutant is identical; the check below is a no-op"; fail=1
fi
run_script "$mroot/bin/issue-crawl"
if plan_rejected && ! grep -q "prompt=$actual_prompt_bytes bytes" "$tmp/err" && ! grep -q 'input_end=' "$tmp/err"; then
  echo "ok: without the diagnostic suffix prompt bytes and input_end disappear (the diagnostic check above is discriminating)"
else echo "FAIL: diag-info mutant still logged diagnostics rc=$rc err=$(cat "$tmp/err")"; fail=1; fi

# (6) A plan referencing an unparented observation that belongs to another batch
# is rejected with nothing written, and subsequent batches do not run.
oobs=(
  "$(obs 11 1 2026-06-20T00:00:00Z p11)"
  "$(obs 90 null 2026-06-20T00:00:00Z u90 OPEN "obs-90-$pad500")"
  "$(obs 91 null 2026-06-25T00:00:00Z u91 OPEN "obs-91-$pad500")"
)
(IFS=,; printf '[%s]\n' "${oobs[*]}") >"$fix/obs_recent.json"
one_obs_budget=$((base_prompt_bytes + obs1_json_bytes + 50))
rm -rf "$bdir"; mkdir -p "$bdir"
jq -nc --argjson a "$(op attach 1 0 0 '[91]' '' '')" '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-1.json"
printf '%s\n' "$noop_plan" >"$bdir/plan-2.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$one_obs_budget" run
if plan_rejected && [ "$(cat "$bdir/count" 2>/dev/null)" = 1 ] \
  && [ "$(prompt_obs_ids "$bdir/stdin-1")" = '[90]' ]; then
  echo "ok: a plan referencing an observation outside the current batch is rejected and stops before batch 2"
else echo "FAIL: out-of-batch ref rc=$rc count=$(cat "$bdir/count" 2>/dev/null) err=$(cat "$tmp/err") calls=$(cat "$calls")"; fail=1; fi

# Discrimination (6): passing all of obs.json instead of batch.json lets batch 1
# attach #91 even though #91 was not in batch 1's prompt.
mk_mroot out-of-batch
sed 's|--slurpfile o <(jq -c '\''map({number, parent: null})'\'' "\$cdir/batch.json")|--slurpfile o <(jq -c '\''map({number, parent})'\'' "$cdir/obs.json")|' \
  "$crawl" >"$mroot/bin/issue-crawl"; chmod +x "$mroot/bin/issue-crawl"
if cmp -s "$crawl" "$mroot/bin/issue-crawl"; then
  echo "FAIL: the out-of-batch mutant is identical; the check below is a no-op"; fail=1
fi
rm -rf "$bdir"; mkdir -p "$bdir"
jq -nc --argjson a "$(op attach 1 0 0 '[91]' '' '')" '{input_end:"@TOKEN@", operations:[$a]}' >"$bdir/plan-1.json"
printf '%s\n' "$noop_plan" >"$bdir/plan-2.json"
AGENT_BATCH_DIR="$bdir" ISSUE_CRAWL_CLUSTER_MAX_BYTES="$one_obs_budget" run_script "$mroot/bin/issue-crawl"
if [ "$rc" -eq 0 ] && called "gh-issue-group attach 1 91"; then
  echo "ok: validating against obs.json lets an out-of-batch observation be written (the batch-only check above is discriminating)"
else echo "FAIL: out-of-batch mutant rc=$rc calls=$(cat "$calls") err=$(cat "$tmp/err")"; fail=1; fi

exit "$fail"
