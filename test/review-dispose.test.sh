#!/usr/bin/env bash
# Tests for bin/review-dispose and bin/lib/review-dispose-record.sh. No test
# framework; run with bash. The sibling wrappers are stubs in REVIEW_WRAPPER_DIR
# that record what they were asked and never reach GitHub; gh itself is a stub
# on PATH that answers only `pr view <N> --json body`.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
real_bin="$here/../bin"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
# In a mutant run ($stop_at_fail set) the first failure ends the subshell the suite
# runs in: one failure already means "caught", the cases after it cannot change that.
stop_at_fail=""
nope() { echo "FAIL: $1"; fail=1; [ -z "$stop_at_fail" ] || exit 1; }

repo="$tmp/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
git -C "$repo" commit -q --allow-empty -m init
git -C "$repo" switch -q -c feature/foo

stub="$tmp/stub"; mkdir -p "$stub/path"
export STUB="$stub"

cat >"$stub/path/gh" <<'EOF'
#!/usr/bin/env bash
if [ "$1 $2 $4" = "pr view --json" ] && [ "$5" = body ]; then
  echo "gh $*" >>"$STUB/log"
  if [ -e "$STUB/no-body-key" ]; then echo '{}'; exit 0; fi
  jq -n --rawfile b "$STUB/body" '{body: $b}'
  exit 0
fi
if [ "$1 $2 $4 $5" = "pr view --json author" ]; then
  echo "gh $*" >>"$STUB/log"
  [ ! -e "$STUB/fail-author" ] || exit 1
  if [ -e "$STUB/empty-author" ]; then echo ""; exit 0; fi
  echo "Example-Author"
  exit 0
fi
echo "unexpected gh $*" >>"$STUB/log"; exit 1
EOF
cat >"$stub/path/mise" <<'EOF'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
cd "${dir:-.}" && exec "$@"
EOF
cat >"$stub/gh-list-threads" <<'EOF'
#!/usr/bin/env bash
echo "list-threads $1" >>"$STUB/log"
[ ! -e "$STUB/fail-list-threads" ] || { echo "list boom" >&2; exit 1; }
cat "$STUB/threads.json"
EOF
cat >"$stub/gh-reply-thread" <<'EOF'
#!/usr/bin/env bash
[ ! -e "$STUB/fail-reply" ] || { echo "reply boom" >&2; exit 1; }
[ ! -e "$STUB/fail-reply-$1" ] || { echo "reply boom $1" >&2; exit 1; }
[ ! -e "$STUB/reply-exit2" ] || { echo "not a bot thread" >&2; exit 2; }
printf 'reply|%s|%s\n' "$1" "$(cat "$2")" >>"$STUB/log"
# the reply is posted with the PR author's token: it shows up as a User comment
jq -c --arg id "$1" 'map(if .id == $id then .comments.nodes += [{author: {login: "example-author", __typename: "User"}, body: "reply"}] else . end)' \
  "$STUB/threads.json" >"$STUB/threads.json.new" && mv "$STUB/threads.json.new" "$STUB/threads.json"
EOF
cat >"$stub/gh-resolve-thread" <<'EOF'
#!/usr/bin/env bash
[ ! -e "$STUB/fail-resolve" ] || { echo "resolve boom" >&2; exit 1; }
printf 'resolve|%s\n' "$1" >>"$STUB/log"
# lock-after-resolve names a directory made read-only once a resolve succeeded
[ ! -e "$STUB/lock-after-resolve" ] || chmod a-w "$(cat "$STUB/lock-after-resolve")"
EOF
cat >"$stub/gh-pr-edit-body" <<'EOF'
#!/usr/bin/env bash
[ ! -e "$STUB/fail-edit" ] || { echo "edit boom" >&2; exit 1; }
printf 'edit|%s\n' "$1" >>"$STUB/log"
cp "$2" "$STUB/body"
EOF
cat >"$stub/gh-issue-file" <<'EOF'
#!/usr/bin/env bash
printf 'issue|%s\n' "$*" >>"$STUB/log"
cp "${@: -1}" "$STUB/last-issue-body" 2>/dev/null || true
n="$(grep -c '^issue|' "$STUB/log")"
url="https://github.com/example-org/example-issues/issues/9$n"
if [ -e "$STUB/issue-exit" ]; then echo "issue boom" >&2; exit "$(cat "$STUB/issue-exit")"; fi
if [ -e "$STUB/issue-exit4-nourl" ]; then echo "filed (follow-up failed)" >&2; exit 4; fi
if [ -e "$STUB/issue-exit4" ]; then echo "filed $url (follow-up failed)" >&2; exit 4; fi
echo "$url"
EOF
chmod +x "$stub"/gh-* "$stub/path/gh" "$stub/path/mise"

# --- helpers -----------------------------------------------------------------
bot_thread() { jq -nc --arg id "$1" '{id: $id, isResolved: false, isOutdated: false, comments: {nodes: [{author: {login: "example-bot", __typename: "Bot"}, body: "x"}]}}'; }
human_thread() { jq -nc --arg id "$1" '{id: $id, isResolved: false, isOutdated: false, comments: {nodes: [{author: {login: "example-person", __typename: "User"}, body: "x"}]}}'; }
joined_thread() { jq -nc --arg id "$1" '{id: $id, isResolved: false, isOutdated: false, comments: {nodes: [{author: {login: "example-bot", __typename: "Bot"}, body: "x"}, {author: {login: "example-person", __typename: "User"}, body: "y"}]}}'; }
# it <state> <kind> <pr-node-id> [reason] [issue-json]
it() {
  jq -nc --arg st "$1" --arg k "$2" --arg pid "$3" --arg r "${4:-}" --argjson iss "${5:-null}" \
    '{sources: ["bot:example-bot"], summary: "summary of \($pid)", state: $st, reason: (if $r == "" then null else $r end),
      issue: $iss, pr: {id: $pid, kind: $k, updatedAt: "2026-01-02T03:04:05Z"}}'
}
# reset <body> <threads-json-array> <item>... -- fresh stub state, fresh list
reset() {
  local body="$1" threads="$2"; shift 2
  rm -f "$stub"/log "$stub"/fail-* "$stub"/no-body-key "$stub"/issue-exit "$stub"/reply-exit2 "$stub"/issue-exit4 "$stub"/issue-exit4-nourl "$stub"/fail-author "$stub"/empty-author "$stub"/lock-after-resolve "$stub"/last-issue-body
  : >"$stub/log"
  printf '%s' "$body" >"$stub/body"
  printf '%s\n' "$threads" >"$stub/threads.json"
  (
    cd "$repo" || exit 1
    # shellcheck source=bin/lib/review-list.sh
    . "$real_bin/lib/review-list.sh"
    rm -f "$(rl_list_path)"
    rl_add_items "$(printf '%s\n' "$@" | jq -sc .)" >/dev/null
  )
}
run() {  # run -- sets $out, $rc
  rc=0
  out="$(cd "$repo" && PATH="$stub/path:$PATH" REVIEW_WRAPPER_DIR="$stub" "$bin/review-dispose" 7 2>"$stub/stderr")" || rc=$?
}
count() { grep -c -- "$1" "$stub/log" || true; }
progress_of() {  # progress_of <id> -> pr.progress JSON
  (cd "$repo" && . "$real_bin/lib/review-list.sh" && rl_list | jq -c --arg id "$1" '.items[] | select(.id == $id) | .pr.progress')
}
issue_json='{"title": "Follow up for the foo parser", "body": "## やること（WHAT）\nfix it\n"}'

suite() {
  fail=0
  local body threads

  # --- fixed_resolve_only ---
  reset "" "[$(bot_thread T1)]" "$(it fixed thread T1 "fixed in abc")"
  run
  if [ "$rc" -eq 0 ] && [ "$(count '^resolve|T1$')" -eq 1 ] && [ "$(count '^reply|')" -eq 0 ] \
    && [ "$(count '^edit|')" -eq 0 ] && [ "$(jq -c '.done' <<<"$out")" = '[{"id":"F1","steps":["resolve"]}]' ]; then
    pass fixed_resolve_only
  else nope "fixed_resolve_only: rc=$rc out=$out log=$(cat "$stub/log")"; fi

  # --- stale / rejected reply then resolve; reply text carries label and reason ---
  reset "" "[$(bot_thread T1),$(bot_thread T2)]" "$(it stale thread T1 "already fixed in abc")" "$(it rejected thread T2 "not needed")"
  run
  if [ "$rc" -eq 0 ] && [ "$(count '^reply|T1|解消済み: already fixed in abc$')" -eq 1 ] \
    && [ "$(count '^reply|T2|却下: not needed$')" -eq 1 ] && [ "$(count '^resolve|')" -eq 2 ]; then
    pass reply_then_resolve
  else nope "reply_then_resolve: rc=$rc log=$(cat "$stub/log")"; fi

  # --- human_thread_no_reply: started by a person, joined by a person, even fixed ---
  reset "" "[$(human_thread T1),$(joined_thread T2),$(bot_thread T3)]" \
    "$(it rejected thread T1 "no")" "$(it fixed thread T2)" "$(it rejected thread T3 "no")"
  run
  if [ "$rc" -eq 0 ] && [ "$(count '|T1')" -eq 0 ] && [ "$(count '|T2')" -eq 0 ] && [ "$(count '^reply|T3|')" -eq 1 ] \
    && [ "$(jq -c '[.human_left[].thread] | sort' <<<"$out")" = '["T1","T2"]' ]; then
    pass human_thread_no_reply
  else nope "human_thread_no_reply: rc=$rc out=$out log=$(cat "$stub/log")"; fi

  # --- a thread with 30 comments may hide a person past them: left alone ---
  long="$(jq -nc '{id: "T1", isResolved: false, isOutdated: false, comments: {nodes: [range(30) | {author: {login: "example-bot", __typename: "Bot"}, body: "x"}]}}')"
  reset "" "[$long]" "$(it rejected thread T1 "no")"
  run
  if [ "$rc" -eq 0 ] && [ "$(count '|T1')" -eq 0 ] && [ "$(jq -c '[.human_left[].thread]' <<<"$out")" = '["T1"]' ]; then
    pass truncated_thread_left_alone
  else nope "truncated_thread_left_alone: rc=$rc out=$out log=$(cat "$stub/log")"; fi

  # --- a thread missing from the thread list is a failure and nothing is sent ---
  reset "" "[]" "$(it rejected thread T1 "no")"
  run
  if [ "$rc" -eq 2 ] && [ "$(count '^reply|')" -eq 0 ] && [ "$(jq -r '.failed[0].step' <<<"$out")" = verify ]; then
    pass unknown_thread_not_touched
  else nope "unknown_thread_not_touched: rc=$rc out=$out"; fi

  # --- unsorted / to_fix / human / not_finding / ci are left alone ---
  reset "" "[$(bot_thread T1),$(bot_thread T2),$(bot_thread T3)]" \
    "$(it unsorted thread T1)" "$(it to_fix thread T2)" "$(it human thread T3 "x")" \
    "$(it not_finding comment C1 "n/a" | jq -c '.summary = "WALKTHROUGHMARK"')" "$(it fixed ci 12345)"
  run
  if [ "$rc" -eq 0 ] && [ "$(wc -l <"$stub/log")" -eq 0 ] && [ "$(jq -c '.done' <<<"$out")" = '[]' ]; then
    pass other_states_untouched
  else nope "other_states_untouched: rc=$rc log=$(cat "$stub/log")"; fi

  # --- retry_does_not_double_file_issue: reply fails after the issue was filed ---
  reset "" "[$(bot_thread T1)]" "$(it deferred thread T1 "later" "$issue_json")"
  touch "$stub/fail-reply"
  run
  rc1=$rc; p1="$(progress_of F1)"
  rm -f "$stub/fail-reply"
  run
  if [ "$rc1" -eq 2 ] && [ "$rc" -eq 0 ] && [ "$(count '^issue|')" -eq 1 ] && [ "$(count '^reply|')" -eq 1 ] \
    && [ "$(count '^resolve|')" -eq 1 ] && [ "$(jq -r '.issue' <<<"$p1")" = "https://github.com/example-org/example-issues/issues/91" ] \
    && [ "$(jq -c '.done' <<<"$out")" = '[{"id":"F1","steps":["reply","resolve"]}]' ]; then
    pass retry_does_not_double_file_issue
  else nope "retry_does_not_double_file_issue: rc1=$rc1 rc=$rc p1=$p1 log=$(cat "$stub/log")"; fi

  # --- an exit 4 from gh-issue-file means filed: the URL is kept, no re-file ---
  reset "" "[$(bot_thread T1)]" "$(it deferred thread T1 "later" "$issue_json")"
  touch "$stub/issue-exit4" "$stub/fail-reply"
  run
  rm -f "$stub/fail-reply"
  run
  if [ "$(count '^issue|')" -eq 1 ] && [ "$(progress_of F1 | jq -r .issue)" = "https://github.com/example-org/example-issues/issues/91" ]; then
    pass issue_exit4_not_refiled
  else nope "issue_exit4_not_refiled: log=$(cat "$stub/log")"; fi

  # --- exit 4 without a URL on stderr: progress.issue is `filed`, url null, no re-file ---
  reset "" "[$(bot_thread T1)]" "$(it deferred thread T1 "later" "$issue_json")"
  touch "$stub/issue-exit4-nourl"
  run
  rm -f "$stub/issue-exit4-nourl"
  run2out="$out"
  run
  if [ "$(count '^issue|')" -eq 1 ] && [ "$(progress_of F1 | jq -r .issue)" = filed ] \
    && [ "$(jq -c '.issues' <<<"$run2out")" = '[{"id":"F1","url":null}]' ]; then
    pass issue_exit4_without_url_is_filed
  else nope "issue_exit4_without_url_is_filed: out=$run2out log=$(cat "$stub/log")"; fi

  # --- progress cannot be recorded after an API call: stop at once, report, exit 1 ---
  reset "" "[$(bot_thread T1),$(bot_thread T2)]" "$(it fixed thread T1 "ok")" "$(it fixed thread T2 "ok")"
  state_d="$(cd "$repo" && . "$real_bin/lib/review-list.sh" && rl_dir)"
  printf '%s\n' "$state_d" >"$stub/lock-after-resolve"
  run
  chmod u+w "$state_d"; rm -f "$stub/lock-after-resolve"
  if [ "$rc" -eq 1 ] && [ "$(count '^resolve|')" -eq 1 ] && [ "$(count '^resolve|T2$')" -eq 0 ] \
    && jq -e '.done' <<<"$out" >/dev/null 2>&1 && grep -q 'cannot record progress' "$stub/stderr"; then
    pass progress_write_failure_stops_run
  else nope "progress_write_failure_stops_run: rc=$rc out=$out log=$(cat "$stub/log") err=$(cat "$stub/stderr")"; fi

  # --- the PR author cannot be read when retrying a replied thread: not resolved, failed ---
  for mode in fail-author empty-author; do
    reset "" "[$(bot_thread T1)]" "$(it rejected thread T1 "no")"
    touch "$stub/fail-resolve"
    run
    rm -f "$stub/fail-resolve"
    touch "$stub/$mode"
    run
    if [ "$rc" -eq 2 ] && [ "$(count '^resolve|')" -eq 0 ] && [ "$(jq -r '.failed[0].step' <<<"$out")" = verify ]; then
      pass "unreadable_author_${mode}_not_resolved"
    else nope "unreadable_author_${mode}_not_resolved: rc=$rc out=$out log=$(cat "$stub/log")"; fi
  done

  # --- retry_does_not_double_reply: resolve fails after the reply ---
  reset "" "[$(bot_thread T1)]" "$(it rejected thread T1 "no")"
  touch "$stub/fail-resolve"
  run
  rc1=$rc
  rm -f "$stub/fail-resolve"
  run
  if [ "$rc1" -eq 2 ] && [ "$rc" -eq 0 ] && [ "$(count '^reply|')" -eq 1 ] && [ "$(count '^resolve|')" -eq 1 ]; then
    pass retry_does_not_double_reply
  else nope "retry_does_not_double_reply: rc1=$rc1 rc=$rc log=$(cat "$stub/log")"; fi

  # --- a person joins after our reply: the retry leaves the thread alone ---
  reset "" "[$(bot_thread T1)]" "$(it rejected thread T1 "no")"
  touch "$stub/fail-resolve"
  run
  rm -f "$stub/fail-resolve"
  jq -c 'map(.comments.nodes += [{author: {login: "example-person", __typename: "User"}, body: "z"}])' "$stub/threads.json" >"$stub/t.new" && mv "$stub/t.new" "$stub/threads.json"
  run
  if [ "$rc" -eq 0 ] && [ "$(count '^resolve|')" -eq 0 ] && [ "$(jq -c '[.human_left[].thread]' <<<"$out")" = '["T1"]' ]; then
    pass person_after_reply_is_human
  else nope "person_after_reply_is_human: rc=$rc out=$out log=$(cat "$stub/log")"; fi

  # --- mentions_neutralized: reply, body line and issue ---
  reset "" "[$(bot_thread T1)]" "$(it rejected thread T1 "ask @example-user and @example-org/team, mail a@example.com")" \
    "$(it deferred review R1 "see @example-user" '{"title": "t @example-user", "body": "body @example-user"}')"
  run
  mention_bad="$(grep -P '(?<![`A-Za-z0-9_-])@example-(user|org)' "$stub/log" "$stub/body" "$stub/last-issue-body" || true)"
  if [ "$rc" -eq 0 ] && [ -z "$mention_bad" ] \
    && [ "$(count '^reply|T1|却下: ask `@example-user` and `@example-org/team`, mail a@example.com$')" -eq 1 ] \
    && grep -qF '`@example-user`' "$stub/body" && grep -qF '`@example-user`' "$stub/last-issue-body"; then
    pass mentions_neutralized
  else nope "mentions_neutralized: rc=$rc bad=$mention_bad log=$(cat "$stub/log")"; fi

  # --- a backtick next to a mention cannot reopen the mention ---
  reset "" "[$(bot_thread T1)]" "$(it rejected thread T1 'see `@example-user` and x` @example-user `y')"
  run
  if [ "$rc" -eq 0 ] && [ "$(grep -c '`' "$stub/log")" -eq 1 ] \
    && [ "$(count "^reply|T1|却下: see '\`@example-user\`' and x' \`@example-user\` 'y$")" -eq 1 ]; then
    pass backtick_cannot_reopen_mention
  else nope "backtick_cannot_reopen_mention: rc=$rc log=$(cat "$stub/log")"; fi

  # --- issue_url_not_in_pr_body ---
  reset "" "[$(bot_thread T1)]" "$(it deferred thread T1 "later" "$issue_json")" "$(it deferred review R1 "later too" "$issue_json")"
  run
  url1="$(jq -r '.issues[0].url' <<<"$out")"
  if [ "$rc" -eq 0 ] && [[ "$url1" == https://github.com/example-org/example-issues/issues/* ]] \
    && [ "$(jq '.issues | length' <<<"$out")" -eq 2 ] \
    && ! grep -qE 'example-issues|issues/9|https?://' "$stub/body" \
    && ! grep -E '^reply\|' "$stub/log" | grep -qE 'issues/|https?://' \
    && grep -qF 'issue 起票済み' "$stub/body" && [ "$(count '^reply|T1|後回し: later / issue 起票済み$')" -eq 1 ]; then
    pass issue_url_not_in_pr_body
  else nope "issue_url_not_in_pr_body: rc=$rc out=$out body=$(cat "$stub/body")"; fi

  # --- body: outside the section unchanged; not_finding absent; second run idempotent ---
  body=$'Intro text\n\n## Summary\n- a thing @someone wrote\n\ntail\n'
  reset "$body" "[]" "$(it rejected review R1 "not needed")" \
    "$(it not_finding comment C1 | jq -c '.summary = "WALKTHROUGHMARK"')" "$(it stale comment C2 "done")"
  run
  new1="$(cat "$stub/body")"
  if [ "$rc" -eq 0 ] && [ "${new1:0:${#body}}" = "$body" ] && ! grep -q WALKTHROUGHMARK "$stub/body" \
    && [ "$(grep -c '^- <!-- rd:' "$stub/body")" -eq 2 ]; then
    pass body_outside_unchanged_and_not_finding_absent
  else nope "body_outside_unchanged_and_not_finding_absent: rc=$rc body=$new1"; fi
  run
  if [ "$rc" -eq 0 ] && [ "$(cat "$stub/body")" = "$new1" ] && [ "$(count '^edit|')" -eq 1 ]; then
    pass second_run_no_double
  else nope "second_run_no_double: rc=$rc"; fi

  # --- body with markers in the middle: only between them is rewritten ---
  body=$'before\n\n<!-- review-dispose:begin -->\n## レビュー指摘への対応\n\n- <!-- rd:{"id":"F9","pr":"OLD","updatedAt":"x","state":"fixed"} --> old line\n<!-- review-dispose:end -->\n\nafter\n'
  reset "$body" "[]" "$(it rejected review R1 "no")"
  run
  new2="$(cat "$stub/body")"
  if [ "$rc" -eq 0 ] && [ "${new2:0:8}" = $'before\n\n' ] && [ "${new2: -6}" = $'\nafter' ] \
    && grep -qF 'old line' "$stub/body" && [ "$(grep -c '^- <!-- rd:' "$stub/body")" -eq 2 ]; then
    pass body_markers_in_middle
  else nope "body_markers_in_middle: rc=$rc body=$new2"; fi

  # --- body edit failure: nothing recorded as done, a re-run writes it ---
  reset "" "[]" "$(it fixed review R1 "ok")"
  touch "$stub/fail-edit"
  run; rc1=$rc; p1="$(progress_of F1)"
  rm -f "$stub/fail-edit"
  run
  if [ "$rc1" -eq 2 ] && [ "$(jq -r .body <<<"$p1")" = false ] && [ "$rc" -eq 0 ] && [ "$(grep -c '^- <!-- rd:' "$stub/body")" -eq 1 ]; then
    pass body_failure_retried
  else nope "body_failure_retried: rc1=$rc1 p1=$p1 rc=$rc"; fi

  # --- a failing item does not stop the others (contract: one failure, the rest go on) ---
  reset "" "[$(bot_thread T1),$(bot_thread T2)]" "$(it rejected thread T1 "no")" "$(it rejected thread T2 "no")"
  touch "$stub/fail-reply-T1"
  run
  if [ "$rc" -eq 2 ] && [ "$(jq -c '[.failed[] | [.id, .step]]' <<<"$out")" = '[["F1","reply"]]' ] \
    && [ "$(jq -c '[.done[].id]' <<<"$out")" = '["F2"]' ] && [ "$(count '^resolve|T2$')" -eq 1 ] && [ "$(count '^resolve|T1$')" -eq 0 ]; then
    pass one_failure_others_continue
  else nope "one_failure_others_continue: rc=$rc out=$out log=$(cat "$stub/log")"; fi

  # --- gh-reply-thread exit 2: human_left, no resolve, not failed ---
  reset "" "[$(bot_thread T1)]" "$(it rejected thread T1 "no")"
  touch "$stub/reply-exit2"
  run
  if [ "$rc" -eq 0 ] && [ "$(jq -c '[.human_left[].thread]' <<<"$out")" = '["T1"]' ] && [ "$(jq '.failed | length' <<<"$out")" -eq 0 ] \
    && [ "$(count '^resolve|')" -eq 0 ]; then
    pass reply_exit2_is_human_left
  else nope "reply_exit2_is_human_left: rc=$rc out=$out log=$(cat "$stub/log")"; fi

  # --- gh-issue-file exit 1 / 3: failed at `issue`, nothing else is sent ---
  for code in 1 3; do
    reset "" "[$(bot_thread T1)]" "$(it deferred thread T1 "later" "$issue_json")" "$(it deferred review R1 "later" "$issue_json")"
    echo "$code" >"$stub/issue-exit"
    run
    if [ "$rc" -eq 2 ] && [ "$(jq -c '[.failed[] | .step]' <<<"$out")" = '["issue","issue"]' ] \
      && [ "$(progress_of F1 | jq -r .issue)" = null ] && [ "$(progress_of F2 | jq -r .issue)" = null ] \
      && [ "$(count '^reply|')" -eq 0 ] && [ "$(count '^resolve|')" -eq 0 ] && [ "$(count '^edit|')" -eq 0 ]; then
      pass "issue_file_exit_${code}_stops_item"
    else nope "issue_file_exit_${code}_stops_item: rc=$rc out=$out log=$(cat "$stub/log")"; fi
  done

  # --- gh-list-threads fails: threads fail at verify, a review still reaches the body ---
  reset "" "[$(bot_thread T1)]" "$(it rejected thread T1 "no")" "$(it rejected review R1 "no")"
  touch "$stub/fail-list-threads"
  run
  if [ "$rc" -eq 2 ] && [ "$(jq -c '[.failed[] | [.id, .step]]' <<<"$out")" = '[["F1","verify"]]' ] \
    && [ "$(jq -c '[.done[].id]' <<<"$out")" = '["F2"]' ] && [ "$(count '^edit|')" -eq 1 ] && [ "$(count '^reply|')" -eq 0 ]; then
    pass list_threads_failure_only_blocks_threads
  else nope "list_threads_failure_only_blocks_threads: rc=$rc out=$out log=$(cat "$stub/log")"; fi

  # --- gh-list-threads runs once however many threads there are ---
  reset "" "[$(bot_thread T1),$(bot_thread T2)]" "$(it rejected thread T1 "no")" "$(it rejected thread T2 "no")"
  run
  if [ "$rc" -eq 0 ] && [ "$(count '^list-threads')" -eq 1 ] && [ "$(count '^resolve|')" -eq 2 ]; then
    pass list_threads_called_once
  else nope "list_threads_called_once: rc=$rc log=$(cat "$stub/log")"; fi

  # --- a view without .body is reported as a failure and nothing is written back ---
  reset "keep" "[]" "$(it rejected review R1 "no")"
  touch "$stub/no-body-key"
  run
  if [ "$rc" -eq 2 ] && [ "$(jq -r '.failed[0].step' <<<"$out")" = body ] && [[ "$(jq -r '.failed[0].error' <<<"$out")" == *"no usable body"* ]] \
    && [ "$(count '^edit|')" -eq 0 ] && [ "$(cat "$stub/body")" = keep ]; then
    pass missing_body_key_reported
  else nope "missing_body_key_reported: rc=$rc out=$out"; fi

  # --- record lines: the reader returns what was written; text outside the section is ignored ---
  (
    . "$bin/lib/review-dispose-record.sh"
    : >"$tmp/l"; rdr_line F2 NODE2 2026-01-02T03:04:05Z rejected "t" >>"$tmp/l"
    printf -- '- <!-- rd:{"id":"F8","pr":"FAKE","updatedAt":"x","state":"fixed"} --> fake\n' >"$tmp/b"
    rdr_upsert "$tmp/b" "$tmp/l" >"$tmp/b2"
    rdr_upsert "$tmp/b2" "$tmp/l" >"$tmp/b3"
    [ "$(cat "$tmp/b2")" = "$(cat "$tmp/b3")" ] || exit 1
    [ "$(rdr_read "$tmp/b3" | jq -c '[.[] | .id]')" = '["F2"]' ] || exit 2
    [ "$(rdr_read "$tmp/b3" | jq -r '.[0].pr')" = NODE2 ] || exit 3
    [ "$(printf 'a <b> & @user\nsecond' | rdr_text)" = 'a &lt;b&gt; &amp; `@user` second' ] || exit 4
    # an unclosed begin marker quoted in the body: the text around it survives two upserts
    printf 'Intro: <!-- review-dispose:begin --> is the marker\nhuman text between\nend of body\n' >"$tmp/q"
    rdr_upsert "$tmp/q" "$tmp/l" >"$tmp/q2"
    rdr_upsert "$tmp/q2" "$tmp/l" >"$tmp/q3"
    grep -qF 'Intro: <!-- review-dispose:begin --> is the marker' "$tmp/q3" || exit 5
    grep -qF 'human text between' "$tmp/q3" || exit 6
    grep -qF 'end of body' "$tmp/q3" || exit 7
    [ "$(grep -c '^- <!-- rd:' "$tmp/q3")" -eq 1 ] || exit 8
    [ "$(cat "$tmp/q2")" = "$(cat "$tmp/q3")" ] || exit 9
    # an existing id is replaced (state and text), not doubled
    rdr_line F2 NODE2 2026-01-03T00:00:00Z fixed "new text" >"$tmp/l2"
    rdr_upsert "$tmp/q3" "$tmp/l2" >"$tmp/q4"
    [ "$(grep -c '^- <!-- rd:' "$tmp/q4")" -eq 1 ] || exit 10
    grep -qF 'new text' "$tmp/q4" && ! grep -qF -- '--> t' "$tmp/q4" || exit 11
    [ "$(rdr_read "$tmp/q4" | jq -r '.[0].state')" = fixed ] || exit 12
    # ordered by the number in the id: F2 before F10
    { rdr_line F10 N10 x rejected "ten"; rdr_line F2 NODE2 x rejected "two"; } >"$tmp/l3"
    rdr_upsert "$tmp/q4" "$tmp/l3" >"$tmp/q5"
    [ "$(rdr_read "$tmp/q5" | jq -c '[.[].id]')" = '["F2","F10"]' ] || exit 13
    # an unclosed begin marker quoted AFTER the section: the section is still read and kept single
    printf '%s\nmemo: <!-- review-dispose:begin --> is the marker\n' "$(cat "$tmp/q5")" >"$tmp/a"
    [ "$(rdr_read "$tmp/a" | jq -c '[.[].id]')" = '["F2","F10"]' ] || exit 16
    rdr_upsert "$tmp/a" "$tmp/l" >"$tmp/a2"
    [ "$(grep -c 'review-dispose:end' "$tmp/a2")" -eq 1 ] || exit 17
    [ "$(grep -c '^- <!-- rd:' "$tmp/a2")" -eq 2 ] || exit 18
    grep -qF 'memo: <!-- review-dispose:begin --> is the marker' "$tmp/a2" || exit 19
    # an unreadable body file is an error, not an empty body
    if rdr_read "$tmp/does-not-exist" >/dev/null 2>&1; then exit 14; fi
    if rdr_upsert "$tmp/does-not-exist" "$tmp/l" >/dev/null 2>&1; then exit 15; fi
    # an unreadable lines file makes jq fail: an error, not an emptied section
    if rdr_upsert "$tmp/q5" "$tmp/does-not-exist" >"$tmp/q6" 2>/dev/null; then exit 20; fi
  ) ; rrc=$?
  if [ "$rrc" -eq 0 ]; then pass record_roundtrip; else nope "record_roundtrip: step $rrc"; fi

  return "$fail"
}

# --- real script ---------------------------------------------------------------
bin="$real_bin"
suite || fail=1

# --- mutants: each defeat of a guard must make the suite fail --------------------
mutants_dir="$tmp/mut"
try_mutant() {  # try_mutant <name> <file under bin> <sed args...>
  local name="$1" file="$2"; shift 2
  rm -rf "$mutants_dir"; mkdir -p "$mutants_dir"; cp -R "$real_bin/lib" "$mutants_dir/lib"
  cp "$real_bin/review-dispose" "$mutants_dir/review-dispose"
  # shellcheck disable=SC2154  # mutate_err is set by mutate_file
  if ! mutate_file "$real_bin/$file" "$mutants_dir/$file" "$@"; then nope "mutant $name: $mutate_err"; return; fi
  chmod +x "$mutants_dir/review-dispose"
  if (bin="$mutants_dir"; stop_at_fail=1; suite >/dev/null 2>&1); then nope "mutant $name survived"; else pass "mutant $name caught"; fi
}
try_mutant progress_not_recorded review-dispose 's|rl_set_progress "\$1" "\$2" \|\||true \|\||'
try_mutant human_not_detected review-dispose 's|else "human" end|else "bot" end|'
try_mutant own_reply_counted_as_human review-dispose 's|elif \$replied == "true" and|elif false and|'
try_mutant truncated_thread_trusted review-dispose 's|(\$t.comments.nodes \| length) >= 30|false|'
try_mutant jq_failure_swallowed lib/review-dispose-record.sh 's/\(| join.*\)" || return 1$/\1"/'
try_mutant empty_author_trusted review-dispose 's/ || \[ -z "\$pr_author" \]; then/; then/'
try_mutant filed_url_kept_as_filed review-dispose 's/(if \$u == "filed" then null else \$u end)/$u/'
try_mutant backticks_kept lib/review-dispose-record.sh 's|gsub("`"; "\\u0027") \| ||'
try_mutant mentions_not_neutralized lib/review-dispose-record.sh 's|"`@\\(.n)`"|"@\\(.n)"|'

exit "$fail"
