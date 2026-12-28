#!/usr/bin/env bash
# Tests for bin/review-pr-state. No test framework; run with bash. gh is a stub
# on PATH that answers only `pr view <N> --json ...`; the sibling wrappers are
# stubs in REVIEW_WRAPPER_DIR that print fixtures and log their arguments. No
# stub forwards to a real command.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# the caller's own caps would change what the cases see
unset GH_AWAIT_REVIEWS_TIMEOUT REVIEW_PR_CI_TIMEOUT
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
real_bin="$here/../bin"
bin="$real_bin"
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
git -C "$repo" commit -q --allow-empty -m work
H1="$(git -C "$repo" rev-parse HEAD)"

fix="$tmp/fix"; stub="$tmp/stub"; wrappers="$tmp/wrappers"
mkdir -p "$fix" "$stub" "$wrappers"
export FIX="$fix"

cat >"$stub/gh" <<'EOF'
#!/usr/bin/env bash
[ "$1 $2 $4" = "pr view --json" ] || { echo "unexpected gh $*" >>"$FIX/log"; exit 1; }
echo "gh $*" >>"$FIX/log"
if [ "$5" = body ]; then jq -n --rawfile b "$FIX/body" '{body: $b}'; exit 0; fi
m="$(cat "$FIX/mergeable")"
if [ -s "$FIX/mergeable-seq" ]; then
  m="$(head -n 1 "$FIX/mergeable-seq")"; tail -n +2 "$FIX/mergeable-seq" >"$FIX/seq.tmp"; mv "$FIX/seq.tmp" "$FIX/mergeable-seq"
fi
h="$(cat "$FIX/head")"
# head-seq: the heads the next reads give, one a line (a read that lags behind a push)
if [ -s "$FIX/head-seq" ]; then
  h="$(head -n 1 "$FIX/head-seq")"; tail -n +2 "$FIX/head-seq" >"$FIX/hseq.tmp"; mv "$FIX/hseq.tmp" "$FIX/head-seq"
fi
jq -n --arg h "$h" --arg m "$m" \
  '{headRefOid: $h, baseRefName: "main", author: {login: "example-author"}, mergeable: $m}'
EOF
cat >"$stub/mise" <<'EOF'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac; done
cd "${dir:-.}" && exec "$@"
EOF
cat >"$wrappers/gh-await-reviews" <<'EOF'
#!/usr/bin/env bash
echo "await $*" >>"$FIX/log"
echo "cap ${GH_AWAIT_REVIEWS_TIMEOUT:-unset}" >>"$FIX/log"
# await-advance: seconds this wait takes; await-fail: the wait fails;
# await-newhead: a push lands before the report, which then names the new head
[ ! -e "$FIX/await-advance" ] || echo $(($(cat "$FIX/clock") + $(cat "$FIX/await-advance"))) >"$FIX/clock"
[ ! -e "$FIX/await-fail" ] || exit 1
[ ! -e "$FIX/await-newhead" ] || cp "$FIX/await-newhead" "$FIX/head"
[ ! -e "$FIX/await-nohead" ] || { echo '{"head": null, "ci": "none"}'; exit 0; }
# await-timeout holds the done flag of one participant; the wait then timed out
parts='[]'; to=false
if [ -e "$FIX/await-timeout" ]; then
  to=true
  parts="$(jq -cn --argjson d "$(cat "$FIX/await-timeout")" '[{login: "example-bot", signal: "activity", done: $d, last_activity_at: null}]')"
fi
jq -n --arg h "$(cat "$FIX/head")" --arg ci "$(cat "$FIX/await-ci")" --argjson p "$parts" --argjson to "$to" \
  '{pr: 7, head: $h, base_time: "2026-01-01T00:00:00Z", ci: $ci, has_failure: false, participants: $p,
    timed_out: $to, waited_seconds: 90, last_activity_at: "2026-01-01T09:00:00Z"}'
# a push lands while waiting: the PR's head moves after the wait returns
[ ! -e "$FIX/await-moves" ] || echo 7777777777777777777777777777777777777777 >"$FIX/head"
EOF
cat >"$wrappers/gh-pr-comments" <<'EOF'
#!/usr/bin/env bash
cat "$FIX/comments.json"
EOF
cat >"$wrappers/gh-list-threads" <<'EOF'
#!/usr/bin/env bash
echo "threads $*" >>"$FIX/log"
# threads-late: the threads the reads after the first one give (one added during the wait)
if [ -e "$FIX/threads-late" ] && grep -q '^threads' "$FIX/threads-seen" 2>/dev/null; then cat "$FIX/threads-late"; exit 0; fi
echo threads >>"$FIX/threads-seen"
cat "$FIX/threads.json"
EOF
cat >"$wrappers/gh-pr-checks" <<'EOF'
#!/usr/bin/env bash
echo checks >>"$FIX/log"
# checks-raw: printed as it is (an output that is not a checks object)
[ ! -e "$FIX/checks-raw" ] || { cat "$FIX/checks-raw"; exit 0; }
sha="$(cat "$FIX/head")"; [ ! -e "$FIX/checks-sha" ] || sha="$(cat "$FIX/checks-sha")"
# checks-sha-once: the head the first read gives (a read that lags behind)
if [ -e "$FIX/checks-sha-once" ]; then sha="$(cat "$FIX/checks-sha-once")"; rm -f "$FIX/checks-sha-once"; fi
jq --arg h "$sha" '.sha = $h' "$FIX/checks.json"
EOF
chmod +x "$stub"/* "$wrappers"/*

# --- fixtures ----------------------------------------------------------------
T1=2026-01-01T00:00:10Z
T2=2026-01-01T00:00:20Z
T3=2026-01-01T00:00:30Z
rev() { # <id> <login> <type> <body> <time>
  jq -cn --arg id "$1" --arg l "$2" --arg t "$3" --arg b "$4" --arg ts "$5" \
    '{id: $id, author: {login: $l, type: $t}, state: "COMMENTED", body: $b, commit: null, commentCount: 0, submittedAt: $ts, updatedAt: $ts}'
}
com() { # <id> <login> <type> <body> <created> [<updated>]
  jq -cn --arg id "$1" --arg l "$2" --arg t "$3" --arg b "$4" --arg c "$5" --arg u "${6:-$5}" \
    '{id: $id, author: {login: $l, type: $t}, body: $b, createdAt: $c, updatedAt: $u}'
}
thr() { # <id> <first-author-type> <resolved> [<second-author-type>]
  jq -cn --arg id "$1" --arg t "$2" --argjson r "$3" --arg t2 "${4:-}" '
    {id: $id, isResolved: $r, isOutdated: false,
     comments: {nodes: ([{author: {login: (if $t == "Bot" then "example-bot" else "example-person" end), __typename: $t},
                          body: "x", path: "src/foo.sh", line: 3}]
                        + (if $t2 == "" then [] else [{author: {login: "example-person", __typename: $t2}, body: "y", path: "src/foo.sh", line: 3}] end))}}'
}
thr_replied() { # <id> [<extra-user-login>] -- a bot thread with our reply (the PR author) and maybe one more user
  jq -cn --arg id "$1" --arg x "${2:-}" '
    {id: $id, isResolved: false, isOutdated: false,
     comments: {nodes: ([{author: {login: "example-bot", __typename: "Bot"}, body: "x", path: "src/foo.sh", line: 3},
                         {author: {login: "Example-Author", __typename: "User"}, body: "reply", path: "src/foo.sh", line: 3}]
                        + (if $x == "" then [] else [{author: {login: $x, __typename: "User"}, body: "y", path: "src/foo.sh", line: 3}] end))}}'
}
run_() { # <id> <status> <conclusion> [<workflow_id> <run_number> <superseded>]
  jq -cn --argjson id "$1" --arg s "$2" --arg c "$3" --argjson w "${4:-1}" --argjson n "${5:-1}" --argjson sup "${6:-false}" \
    '{name: "ci", source: "actions", status: $s, conclusion: (if $c == "" then null else $c end),
      run_number: $n, workflow_id: $w, id: $id, superseded: $sup}'
}
status_fail() { jq -cn --arg c "${1:-failure}" '{name: "example-status", source: "status", status: "completed", conclusion: $c, run_number: null, workflow_id: null, id: null, superseded: false}'; }
status_pending() { jq -cn '{name: "example-status", source: "status", status: "pending", conclusion: null, run_number: null, workflow_id: null, id: null, superseded: false}'; }
status_() { jq -cn '{name: "example-status", source: "status", status: "completed", conclusion: "success", run_number: null, workflow_id: null, id: null, superseded: false}'; }
set_comments() { jq -cn --argjson r "$1" --argjson c "$2" '{reviews: $r, comments: $c}' >"$fix/comments.json"; }
set_threads() { printf '%s\n' "$1" >"$fix/threads.json"; }
set_checks() { jq -cn --argjson c "$1" '{pr: 7, sha: "", checks: $c, has_failure: false, pending_count: 0, summary: ""}' >"$fix/checks.json"; }

# in_repo <cmd...> -- run with review-list.sh sourced in the checkout.
in_repo() { (cd "$repo" && . "$real_bin/lib/review-list.sh" && "$@"); }
state_dir() { in_repo rl_dir; }
set_local_record() { # <head> [<base>]
  jq -cn --arg h "$1" --arg b "${2:-main}" '{head: $h, base: $b, approve_gate: "ok"}' \
    | in_repo bash -c '. "$0" && rl_write "$(rl_local_record_path)"' "$real_bin/lib/review-list.sh"
}
list_json() { in_repo rl_list; }
apply() { in_repo rl_apply "$1" >/dev/null; }
progress() { in_repo rl_set_progress "$1" "$2"; }
record() { local p; p="$(state_dir)/pr-record.json"; [ -f "$p" ] && cat "$p"; }

# reset -- a PR that converges: no bots, CI green, mergeable, a local record.
reset() {
  git -C "$repo" reset -q --hard "$H1"
  rm -rf "$(state_dir)"
  echo 1767225600 >"$fix/clock" # 2026-01-01T00:00:00Z
  : >"$fix/log"; rm -f "$fix/await-timeout" "$fix/mergeable-seq" "$fix/await-nohead" "$fix/await-moves" "$fix/checks-sha"
  rm -f "$fix/head-seq" "$fix/threads-late" "$fix/threads-seen" "$fix/checks-sha-once" "$fix/checks-raw"
  rm -f "$fix/await-advance" "$fix/await-fail" "$fix/await-newhead"
  printf '%s\n' "$H1" >"$fix/head"
  echo MERGEABLE >"$fix/mergeable"
  echo completed >"$fix/await-ci"
  : >"$fix/body"
  set_comments '[]' '[]'
  set_threads '[]'
  set_checks "[$(run_ 101 completed success), $(status_)]"
  set_local_record "$H1"
}
# next -> $out $rc $action; clock_file='' next runs on the real clock
next() {
  rc=0
  out="$(cd "$repo" && PATH="$stub:$PATH" REVIEW_WRAPPER_DIR="$wrappers" REVIEW_PR_STATE_MERGEABLE_WAIT=0 REVIEW_PR_STATE_HEAD_WAIT=0 \
    REVIEW_PR_STATE_CLOCK_FILE="${clock_file-$fix/clock}" \
    "$bin/review-pr-state" next 7 2>"$tmp/err")" || rc=$?
  action="$(jq -r '.action' <<<"$out" 2>/dev/null)"
}
pushed() { (cd "$repo" && "$bin/review-pr-state" pushed 7 >/dev/null); }
awaits() { grep -c '^await' "$fix/log" || true; }
clock() { echo $((1767225600 + $1)) >"$fix/clock"; } # <seconds after 2026-01-01T00:00:00Z>
new_head() { # commit locally and make the PR follow
  git -C "$repo" commit -q --allow-empty -m "$1"
  git -C "$repo" rev-parse HEAD >"$fix/head"
}

suite() {
  fail=0
  local l a1 r1

  # --- converges and writes the PR record ------------------------------------
  reset; next
  if [ "$rc" -eq 0 ] && [ "$action" = converged ] && record | jq -e --arg h "$H1" \
      '.pr == 7 and .head == $h and .base == "main" and .last_seen == null and .approve_gate == "ok"' >/dev/null; then
    pass converges_and_writes_record
  else nope "converges_and_writes_record rc=$rc out=$out err=$(cat "$tmp/err")"; fi

  # --- waits_once_per_head ----------------------------------------------------
  reset; next; next
  if [ "$(awaits)" -eq 1 ] && [ "$action" = converged ]; then pass waits_once_per_head
  else nope "waits_once_per_head awaits=$(awaits) out=$out"; fi
  new_head again; set_local_record "$(cat "$fix/head")"; next
  if [ "$(awaits)" -eq 2 ]; then pass waits_again_for_new_head; else nope "waits_again_for_new_head awaits=$(awaits)"; fi

  # --- since_passed_from_push_record --------------------------------------------
  reset
  jq -cn --arg h "$H1" '{time: "2026-01-01T00:05:00Z", head: $h}' >"$(state_dir)/push.json"
  next
  if grep -q '^await 7 --since 2026-01-01T00:05:00Z$' "$fix/log"; then pass since_passed_from_push_record
  else nope "since_passed_from_push_record log=$(cat "$fix/log")"; fi
  reset
  jq -cn '{time: "2026-01-01T00:05:00Z", head: "0000000000000000000000000000000000000000"}' >"$(state_dir)/push.json"
  next
  if grep -q '^await 7$' "$fix/log"; then pass since_not_passed_for_other_head
  else nope "since_not_passed_for_other_head log=$(cat "$fix/log")"; fi
  # a push.json that is not a record is an error, not "no record"
  local bad
  for bad in '' '{broken' '[]'; do
    reset; printf '%s' "$bad" >"$(state_dir)/push.json"; next
    if [ "$rc" -eq 3 ] && [ -z "$out" ] && grep -q 'not a push record' "$tmp/err"; then pass "bad_push_record_fails [$bad]"
    else nope "bad_push_record_fails [$bad] rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  done
  # the same, met after the head was waited on and CI finished (no wait, no lag)
  for bad in '{broken' '[]'; do
    reset; printf '%s\n' "$H1" >"$(in_repo rl_waited_head_path)"
    printf '%s' "$bad" >"$(state_dir)/push.json"; next
    if [ "$rc" -eq 3 ] && [ -z "$out" ] && [ "$(awaits)" -eq 0 ] && grep -q 'not a push record' "$tmp/err"; then pass "bad_push_record_fails_without_wait [$bad]"
    else nope "bad_push_record_fails_without_wait [$bad] rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  done
  # a time date cannot read, met without a wait (the head is already waited on)
  reset; set_checks "[$(run_ 101 in_progress '')]"
  printf '%s\n' "$H1" >"$(in_repo rl_waited_head_path)"
  jq -cn --arg h "$H1" '{time: "not-a-time", head: $h}' >"$(state_dir)/push.json"
  next
  if [ "$rc" -eq 3 ] && [ -z "$out" ] && [ "$(awaits)" -eq 0 ] && grep -q 'bad time in' "$tmp/err"; then pass bad_push_time_fails
  else nope "bad_push_time_fails rc=$rc out=$out err=$(cat "$tmp/err")"; fi

  # --- adds_bot_items_unsorted ----------------------------------------------------
  reset
  set_comments "[$(rev R1 example-bot Bot 'secret review text' $T1)]" "[$(com C1 example-bot Bot 'secret comment text' $T1)]"
  set_threads "[$(thr TH1 Bot false), $(thr TH2 Bot true)]"
  next
  l="$(list_json)"
  if [ "$action" = run_local_review ] && jq -e '[.items[] | select(.state == "unsorted") | .pr.kind] | sort == ["comment","review","thread"]' <<<"$l" >/dev/null \
      && jq -e '.narrow == false and .sort_only == false' <<<"$out" >/dev/null \
      && ! grep -q secret "$(state_dir)/list.json" && [ -z "$(record)" ]; then
    pass adds_bot_items_unsorted
  else nope "adds_bot_items_unsorted out=$out list=$l"; fi

  # --- human posts are not items, and only their unresolved threads stop ----------
  # a review and a comment outside a thread, and a resolved thread: no item, no stop
  reset
  set_comments "[$(rev R1 example-person User 'please fix' $T1)]" "[$(com C1 example-person User 'hm' $T1)]"
  set_threads "[$(thr TH1 User true)]"
  next
  if [ "$action" = converged ] && jq -e '.items == []' <<<"$(list_json)" >/dev/null; then pass human_not_item
  else nope "human_not_item out=$out list=$(list_json)"; fi
  # a person's unresolved thread: stop before the wait, with the count, no record
  reset
  set_threads "[$(thr TH1 User false), $(thr TH2 User false), $(thr TH3 User true)]"
  next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *"2 件"* ]] && [ "$(awaits)" -eq 0 ] \
      && [ -z "$(record)" ] && jq -e '.items == []' <<<"$(list_json)" >/dev/null; then pass human_thread_stops
  else nope "human_thread_stops out=$out awaits=$(awaits) list=$(list_json)"; fi
  # it wins over a conflict (checked before every other rule)
  reset; echo CONFLICTING >"$fix/mergeable"; set_threads "[$(thr TH1 User false)]"; next
  if [ "$action" = stop ]; then pass human_thread_stops_before_conflict
  else nope "human_thread_stops_before_conflict out=$out"; fi
  # a bot thread a person joined: stop as well
  reset
  set_threads "[$(thr TH1 Bot false User)]"
  next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *"1 件"* ]]; then pass bot_thread_joined_by_person_stops
  else nope "bot_thread_joined_by_person_stops out=$out"; fi
  # 100 threads (all resolved bot threads): not every thread could be read, stop with
  # a reason of its own and no made-up count
  reset
  set_threads "$(jq -cn --argjson t "$(thr TH1 Bot true)" '[range(100) | $t]')"
  next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *"100 件以上"* ]] && [[ "$(jq -r .reason <<<"$out")" != *"人が書き込んだ"* ]]; then pass truncated_threads_stop
  else nope "truncated_threads_stop out=$out"; fi
  reset
  set_threads "$(jq -cn --argjson t "$(thr TH1 Bot true)" '[range(99) | $t]')"
  next
  if [ "$action" = converged ]; then pass ninety_nine_threads_converge
  else nope "ninety_nine_threads_converge out=$out"; fi
  # a deleted account (author null) is a person
  reset
  set_threads "[$(thr TH1 Bot false User | jq -c '.comments.nodes[1].author = null')]"
  next
  if [ "$action" = stop ]; then pass deleted_account_thread_stops
  else nope "deleted_account_thread_stops out=$out"; fi
  # the PR author's own thread (login compared without case and [bot]): no stop
  reset
  set_threads "[$(thr TH1 User false | jq -c '.comments.nodes[0].author.login = "Example-Author"'), $(thr TH2 Bot false Bot | jq -c '.comments.nodes[1].author.login = "example-author[bot]"')]"
  next
  if [ "$action" = run_local_review ] || [ "$action" = converged ]; then pass author_thread_not_stopped
  else nope "author_thread_not_stopped out=$out"; fi
  reset
  set_threads "[$(thr TH1 User false | jq -c '.comments.nodes[0].author.login = "Example-Author"')]"
  next
  if [ "$action" = converged ]; then pass author_thread_converges
  else nope "author_thread_converges out=$out"; fi
  # a person's thread added during the wait: the reads after it stop
  reset
  printf '%s\n' "[$(thr TH1 User false)]" >"$fix/threads-late"
  next
  if [ "$action" = stop ] && [ "$(awaits)" -eq 1 ] && [ -z "$(record)" ]; then pass human_thread_after_wait_stops
  else nope "human_thread_after_wait_stops out=$out awaits=$(awaits)"; fi

  # --- empty_review_not_item ---------------------------------------------------------
  reset
  set_comments "[$(rev R1 example-bot Bot '' $T1), $(rev R2 example-bot Bot $'  \n' $T1)]" '[]'
  next
  if [ "$action" = converged ] && jq -e '.items == []' <<<"$(list_json)" >/dev/null; then pass empty_review_not_item
  else nope "empty_review_not_item out=$out list=$(list_json)"; fi

  # --- the PR author's own posts are not items -----------------------------------------
  reset
  set_comments '[]' "[$(com C1 example-author Bot 'my own' $T1)]"
  next
  if [ "$action" = converged ]; then pass author_post_not_item; else nope "author_post_not_item out=$out"; fi

  # --- walkthrough_update_reopens ------------------------------------------------------
  reset
  set_comments '[]' "[$(com C1 example-bot Bot walkthrough $T1)]"
  next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "not_finding"}]}'
  next
  local a1="$action"
  set_comments '[]' "[$(com C1 example-bot Bot walkthrough $T1 $T2)]"
  next
  if [ "$a1" = converged ] && [ "$action" = run_local_review ] \
      && jq -e '.items[0].state == "unsorted" and .items[0].pr.updatedAt == "'$T2'"' <<<"$(list_json)" >/dev/null; then
    pass walkthrough_update_reopens
  else nope "walkthrough_update_reopens a1=$a1 out=$out list=$(list_json)"; fi

  # --- converges_only_when_ci_completed --------------------------------------------------
  reset
  set_checks "[$(run_ 101 in_progress '')]"
  next
  a1="$action"; r1="$(record)"
  set_checks "[$(run_ 101 completed success)]"
  next
  if [ "$a1" = wait ] && [ -z "$r1" ] && [ "$action" = converged ]; then pass converges_only_when_ci_completed
  else nope "converges_only_when_ci_completed a1=$a1 r1=$r1 out=$out"; fi
  # no run: only the wait's `none` on this head counts as no CI
  reset; set_checks '[]'; echo none >"$fix/await-ci"; next
  local a1="$action"
  reset; set_checks '[]'; echo timed_out >"$fix/await-ci"; next
  if [ "$a1" = converged ] && [ "$action" = wait ]; then pass no_ci_only_from_wait
  else nope "no_ci_only_from_wait a1=$a1 out=$out"; fi
  # a failing CI run is a ci item
  reset; set_checks "[$(run_ 101 completed failure)]"; next
  if [ "$action" = run_local_review ] && jq -e '.items[0].pr == {id: "101", kind: "ci", updatedAt: null, progress: {issue: null, reply: false, resolve: false, body: false}}' <<<"$(list_json)" >/dev/null; then
    pass ci_failure_is_item
  else nope "ci_failure_is_item out=$out list=$(list_json)"; fi
  # sorted as not fixable by code: nothing left, CI still failing -> stop
  apply '{"review": 1, "changes": [{"id": "F1", "state": "rejected", "reason": "flaky outside the PR"}]}'
  next
  if [ "$action" = stop ] && [ -z "$(record)" ]; then pass ci_rejected_failing_stops; else nope "ci_rejected_failing_stops out=$out"; fi

  # a commit status still pending is not completed CI, with or without Actions runs
  reset; set_checks "[$(run_ 101 completed success), $(status_pending)]"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *CI\ が完了していない*commit\ status* ]] && [ -z "$(record)" ]; then pass pending_status_stops
  else nope "pending_status_stops out=$out"; fi
  reset; set_checks "[$(status_pending)]"; echo none >"$fix/await-ci"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *CI\ が完了していない*commit\ status* ]]; then pass pending_status_without_runs_stops
  else nope "pending_status_without_runs_stops out=$out"; fi
  # an unfinished run is waited for even with a pending status; the status stops once the run ends
  reset; set_checks "[$(run_ 101 in_progress ''), $(status_pending)]"; echo timed_out >"$fix/await-ci"; next; a1="$action"
  set_checks "[$(run_ 101 completed success), $(status_pending)]"; echo completed >"$fix/await-ci"; next
  if [ "$a1" = wait ] && [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *commit\ status* ]]; then pass pending_status_waits_for_runs_first
  else nope "pending_status_waits_for_runs_first a1=$a1 out=$out"; fi

  # --- CI that has not finished: wait up to the CI cap, then stop ---
  # with a push record the cap runs from the push, and every wait gets the same --since
  reset; set_checks "[$(run_ 101 in_progress '')]"; echo timed_out >"$fix/await-ci"
  jq -cn --arg h "$H1" '{time: "2026-01-01T00:00:00Z", head: $h}' >"$(state_dir)/push.json"
  clock 500; next; a1="$action"
  clock 3599; next; r1="$action"
  if [ "$a1" = wait ] && [ "$r1" = wait ] && [ -z "$(record)" ] \
      && [ "$(grep -c '^await 7 --since 2026-01-01T00:00:00Z$' "$fix/log")" -eq 2 ]; then pass ci_unfinished_waits_again
  else nope "ci_unfinished_waits_again a1=$a1 r1=$r1 log=$(cat "$fix/log")"; fi
  clock 3600; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *上限の\ 3600\ 秒に達した* ]] && [ "$(awaits)" -eq 3 ]; then pass ci_cap_from_push_stops
  else nope "ci_cap_from_push_stops out=$out awaits=$(awaits)"; fi
  next # only `wait` leads to another wait on the same head
  if [ "$action" = stop ] && [ "$(awaits)" -eq 3 ]; then pass ci_cap_stop_not_waited_again
  else nope "ci_cap_stop_not_waited_again out=$out awaits=$(awaits)"; fi
  # without one it runs from the first wait on this head; another head starts anew
  reset; set_checks "[$(run_ 101 in_progress '')]"; echo timed_out >"$fix/await-ci"
  clock 5000; next; clock 8599; next; a1="$action"
  clock 8600; next; r1="$action"
  new_head newer; next
  if [ "$a1" = wait ] && [ "$r1" = stop ] && [ "$action" = wait ]; then pass ci_cap_from_first_wait
  else nope "ci_cap_from_first_wait a1=$a1 r1=$r1 out=$out"; fi
  # the time is kept from before the wait, so a failed (or killed) wait counts
  local c1
  reset; set_checks "[$(run_ 101 in_progress '')]"; echo timed_out >"$fix/await-ci"
  touch "$fix/await-fail"; next; c1="$rc"; rm "$fix/await-fail"
  clock 3599; next; a1="$action"
  clock 3600; next
  if [ "$c1" -eq 1 ] && [ "$a1" = wait ] && [ "$action" = stop ]; then pass ci_cap_from_failed_wait
  else nope "ci_cap_from_failed_wait c1=$c1 a1=$a1 out=$out"; fi
  # the cap counts from the start of the wait, not from its end
  reset; set_checks "[$(run_ 101 in_progress '')]"; echo timed_out >"$fix/await-ci"
  echo 480 >"$fix/await-advance"; next; a1="$action"; rm "$fix/await-advance"
  clock 3599; next; r1="$action"
  clock 3600; next
  if [ "$a1" = wait ] && [ "$r1" = wait ] && [ "$action" = stop ]; then pass ci_cap_counts_the_wait
  else nope "ci_cap_counts_the_wait a1=$a1 r1=$r1 out=$out"; fi
  # a head that appeared during the wait counts from the start of that wait too
  reset; set_checks "[$(run_ 101 in_progress '')]"; echo timed_out >"$fix/await-ci"
  echo 480 >"$fix/await-advance"; echo 8888888888888888888888888888888888888888 >"$fix/await-newhead"
  next; a1="$action"; rm "$fix/await-advance" "$fix/await-newhead"
  clock 3600; next
  if [ "$a1" = wait ] && [ "$action" = stop ]; then pass ci_cap_for_head_found_by_wait
  else nope "ci_cap_for_head_found_by_wait a1=$a1 out=$out"; fi
  # REVIEW_PR_CI_TIMEOUT sets the cap
  reset; set_checks "[$(run_ 101 in_progress '')]"; echo timed_out >"$fix/await-ci"
  jq -cn --arg h "$H1" '{time: "2026-01-01T00:00:00Z", head: $h}' >"$(state_dir)/push.json"
  clock 99; REVIEW_PR_CI_TIMEOUT=100 next; a1="$action"
  clock 100; REVIEW_PR_CI_TIMEOUT=100 next
  if [ "$a1" = wait ] && [ "$action" = stop ]; then pass ci_cap_from_env
  else nope "ci_cap_from_env a1=$a1 out=$out"; fi
  # a state without ci_wait (the head is already waited on, no push record):
  # the cap starts at this next
  reset; set_checks "[$(run_ 101 in_progress '')]"
  printf '%s\n' "$H1" >"$(in_repo rl_waited_head_path)"
  clock 1000; next; c1="$rc"; a1="$action"; local n0; n0="$(awaits)"
  clock 4599; next; r1="$action"
  clock 4600; next
  if [ "$c1" -eq 0 ] && [ "$a1" = wait ] && [ "$n0" -eq 0 ] && [ "$r1" = wait ] && [ "$action" = stop ]; then pass ci_cap_starts_without_stored_wait
  else nope "ci_cap_starts_without_stored_wait c1=$c1 a1=$a1 n0=$n0 r1=$r1 out=$out err=$(cat "$tmp/err")"; fi
  # without REVIEW_PR_STATE_CLOCK_FILE the cap is measured with the real clock, in epoch seconds
  local t0 t1
  reset; set_checks "[$(run_ 101 in_progress '')]"
  t0="$(date -u +%s)"; clock_file='' next; t1="$(date -u +%s)"
  if [ "$rc" -eq 0 ] && [ "$action" = wait ] \
      && jq -e --argjson a "$t0" --argjson b "$t1" '.ci_wait.since >= $a and .ci_wait.since <= $b' "$(state_dir)/pr-state-7.json" >/dev/null; then
    pass ci_cap_on_real_clock
  else nope "ci_cap_on_real_clock rc=$rc out=$out t0=$t0 t1=$t1 err=$(cat "$tmp/err")"; fi
  # a `wait` returned for another head does not make this head wait again
  reset; set_checks "[$(run_ 101 in_progress '')]"; next; a1="$action"
  new_head after-wait; set_local_record "$(cat "$fix/head")"
  set_checks "[$(run_ 101 completed success)]"
  echo 5555555555555555555555555555555555555555 >"$fix/checks-sha"; next; c1="$rc"
  rm "$fix/checks-sha"; next
  if [ "$a1" = wait ] && [ "$c1" -eq 1 ] && [ "$action" = converged ] && [ "$(awaits)" -eq 2 ]; then pass wait_of_other_head_not_waited_again
  else nope "wait_of_other_head_not_waited_again a1=$a1 c1=$c1 out=$out awaits=$(awaits)"; fi
  # CI finishes after a `wait`: the usual decision, on what the second wait saw
  reset; set_checks "[$(run_ 101 in_progress '')]"; echo timed_out >"$fix/await-ci"; echo false >"$fix/await-timeout"
  next; a1="$action"
  set_checks "[$(run_ 101 completed success)]"; echo completed >"$fix/await-ci"; rm "$fix/await-timeout"; next
  if [ "$a1" = wait ] && [ "$action" = converged ] && [ "$(awaits)" -eq 2 ]; then pass ci_finishes_after_wait_converges
  else nope "ci_finishes_after_wait_converges a1=$a1 out=$out awaits=$(awaits)"; fi
  # the wait was cut before CI finished, CI is finished now: the participant is waited on again
  reset; echo timed_out >"$fix/await-ci"; echo false >"$fix/await-timeout"; next; a1="$action"
  clock 3600; next
  if [ "$a1" = wait ] && [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *時間切れ* ]] \
      && [ "$(awaits)" -eq 2 ]; then pass cut_wait_participant_waited_again
  else nope "cut_wait_participant_waited_again a1=$a1 out=$out awaits=$(awaits)"; fi
  # the second wait sees the participant done: converged
  reset; echo timed_out >"$fix/await-ci"; echo false >"$fix/await-timeout"; next; a1="$action"
  echo completed >"$fix/await-ci"; rm "$fix/await-timeout"; next
  if [ "$a1" = wait ] && [ "$action" = converged ] && [ "$(awaits)" -eq 2 ]; then pass cut_wait_participant_done_converges
  else nope "cut_wait_participant_done_converges a1=$a1 out=$out awaits=$(awaits)"; fi
  # a cut wait with no participant left open has nothing to wait for
  reset; echo timed_out >"$fix/await-ci"; next
  a1="$action"; r1="$(awaits)"
  reset; echo timed_out >"$fix/await-ci"; echo true >"$fix/await-timeout"; next
  if [ "$a1" = converged ] && [ "$r1" -eq 1 ] && [ "$action" = converged ]; then pass cut_wait_without_open_participant_converges
  else nope "cut_wait_without_open_participant_converges a1=$a1 awaits=$r1 out=$out"; fi
  # findings come before the wait for CI
  reset; set_checks "[$(run_ 101 in_progress '')]"; echo timed_out >"$fix/await-ci"
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"; next
  if [ "$action" = run_local_review ]; then pass findings_before_ci_wait; else nope "findings_before_ci_wait out=$out"; fi
  # one wait is capped so that next fits the foreground limit; the environment wins
  reset; next; a1="$(grep '^cap' "$fix/log")"
  reset; GH_AWAIT_REVIEWS_TIMEOUT=7 next
  if [ "$a1" = "cap 480" ] && grep -q '^cap 7$' "$fix/log"; then pass one_wait_capped
  else nope "one_wait_capped a1=$a1 log=$(cat "$fix/log")"; fi

  # --- a wait that timed out with a participant not done does not converge ---
  reset; echo false >"$fix/await-timeout"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *時間切れ* ]] && [ -z "$(record)" ]; then pass await_timeout_open_participant_stops
  else nope "await_timeout_open_participant_stops out=$out"; fi
  next  # the same head is not waited on again; the stored result still stops
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *時間切れ* ]] && [ "$(awaits)" -eq 1 ]; then pass await_timeout_stops_on_same_head
  else nope "await_timeout_stops_on_same_head out=$out awaits=$(awaits)"; fi
  reset; echo true >"$fix/await-timeout"; next
  if [ "$action" = converged ]; then pass await_timeout_all_done_converges
  else nope "await_timeout_all_done_converges out=$out"; fi

  # --- mergeable_unknown_refetched ---------------------------------------------------------
  reset; printf 'UNKNOWN\nUNKNOWN\nMERGEABLE\n' >"$fix/mergeable-seq"; next
  if [ "$action" = converged ]; then pass mergeable_unknown_refetched
  else nope "mergeable_unknown_refetched out=$out"; fi
  reset; echo UNKNOWN >"$fix/mergeable"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *UNKNOWN* ]] \
      && [ "$(grep -c 'headRefOid' "$fix/log")" -eq 10 ]; then
    pass mergeable_unknown_stays_stops
  else nope "mergeable_unknown_stays_stops out=$out views=$(grep -c headRefOid "$fix/log")"; fi

  # --- conflicting_returns_resolve_conflict ----------------------------------------------------
  reset; echo CONFLICTING >"$fix/mergeable"; next
  if [ "$action" = resolve_conflict ] && [ "$(awaits)" -eq 0 ]; then pass conflicting_returns_resolve_conflict
  else nope "conflicting_returns_resolve_conflict out=$out awaits=$(awaits)"; fi
  pushed; pushed; pushed; next
  if [ "$action" = stop ]; then pass conflict_after_cap_stops; else nope "conflict_after_cap_stops out=$out"; fi

  # --- head_mismatch_with_local_record_not_converged ---------------------------------------------
  reset; new_head after-review; next
  if [ "$action" = run_local_review ] && [ -z "$(record)" ]; then pass head_mismatch_with_local_record_not_converged
  else nope "head_mismatch_with_local_record_not_converged out=$out"; fi
  reset; set_local_record "$H1" develop; next
  if [ "$action" = run_local_review ]; then pass base_mismatch_not_converged; else nope "base_mismatch_not_converged out=$out"; fi
  # a record written for an older head is removed when this head does not converge
  reset; next; new_head later; next
  if [ -z "$(record)" ]; then pass stale_pr_record_removed; else nope "stale_pr_record_removed rec=$(record)"; fi

  # --- narrow_after_first_fix_push --------------------------------------------------------------
  reset
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"
  next
  local n1; n1="$(jq -r .narrow <<<"$out")"
  apply '{"review": 1, "changes": [{"id": "F1", "state": "fixed", "fix": "do it"}]}'
  new_head fix1; pushed; progress F1 '{"body": true}'
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1), $(com C2 example-bot Bot another $T2)]"
  next
  if [ "$n1" = false ] && [ "$action" = run_local_review ] && jq -e '.narrow == true and .sort_only == false and .pushes == 1' <<<"$out" >/dev/null; then
    pass narrow_after_first_fix_push
  else nope "narrow_after_first_fix_push n1=$n1 out=$out"; fi

  # --- push_cap_3 ------------------------------------------------------------------------------
  reset; pushed; pushed; pushed
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"
  next
  local o1="$out"
  apply '{"review": 1, "changes": [{"id": "F1", "state": "to_fix", "category": "correctness", "fix": "x"}]}'
  next
  local a2="$action"
  apply '{"review": 1, "changes": [{"id": "F1", "state": "rejected", "reason": "minor"}]}' # to_fix -> rejected
  progress F1 '{"body": true}'
  next
  if jq -e '.action == "run_local_review" and .sort_only == true and .narrow == true and .pushes == 3' <<<"$o1" >/dev/null \
      && [ "$a2" = stop ] && [ "$action" = converged ]; then
    pass push_cap_3
  else nope "push_cap_3 o1=$o1 a2=$a2 out=$out"; fi
  # before the cap, to_fix goes to the local review
  reset; pushed; pushed
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"
  next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "to_fix", "category": "other", "fix": "x"}]}'
  new_head moved; next
  if [ "$action" = run_local_review ] && jq -e '.sort_only == false' <<<"$out" >/dev/null; then pass to_fix_before_cap_runs_review
  else nope "to_fix_before_cap_runs_review out=$out"; fi

  # --- no_change_cycle_stops ----------------------------------------------------------------------
  reset
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"
  next
  local a1="$action"
  next
  if [ "$a1" = run_local_review ] && [ "$action" = stop ]; then pass no_change_cycle_stops
  else nope "no_change_cycle_stops a1=$a1 out=$out"; fi
  # a disposition that keeps failing
  reset
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"
  next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "rejected", "reason": "no"}]}'
  next
  local a1="$action"
  next
  if [ "$a1" = dispose ] && [ "$action" = stop ]; then pass dispose_no_change_stops
  else nope "dispose_no_change_stops a1=$a1 out=$out"; fi
  # a round that only disposes moves on to convergence
  reset
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"
  next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "rejected", "reason": "no"}]}'
  next; progress F1 '{"body": true}'; next
  if [ "$action" = converged ]; then pass dispose_round_converges; else nope "dispose_round_converges out=$out"; fi

  # --- cancelled_only_stops -------------------------------------------------------------------------
  reset; set_checks "[$(run_ 101 completed cancelled)]"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *cancelled* ]]; then pass cancelled_only_stops
  else nope "cancelled_only_stops out=$out"; fi
  reset; set_checks "[$(run_ 101 completed cancelled 1 2), $(run_ 100 completed success 1 1)]"; next
  if [ "$action" = converged ]; then pass cancelled_with_earlier_result_converges
  else nope "cancelled_with_earlier_result_converges out=$out"; fi

  # a success of another workflow does not hide a cancelled run
  reset; set_checks "[$(run_ 101 completed cancelled 1 2), $(run_ 102 completed success 2 1)]"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *cancelled* ]]; then pass cancelled_not_hidden_by_other_workflow
  else nope "cancelled_not_hidden_by_other_workflow out=$out"; fi
  # a cancelled run a newer run replaced counts for nothing
  reset; set_checks "[$(run_ 101 completed cancelled 1 1 true), $(run_ 102 completed success 1 2)]"; next
  if [ "$action" = converged ]; then pass superseded_cancelled_converges
  else nope "superseded_cancelled_converges out=$out"; fi
  reset; set_checks "[$(run_ 101 completed cancelled 1 1 true)]"; next
  if [ "$action" = converged ]; then pass superseded_cancelled_only_converges
  else nope "superseded_cancelled_only_converges out=$out"; fi

  # --- fixed thread: resolve only, no reply ---
  reset; set_threads "[$(thr TH1 Bot false)]"; next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "fixed", "fix": "do it"}]}'
  progress F1 '{"reply": false, "resolve": false}'
  next
  a1="$action"
  progress F1 '{"resolve": true}'
  next
  if [ "$a1" = dispose ] && [ "$action" = converged ]; then pass fixed_thread_needs_resolve_only
  else nope "fixed_thread_needs_resolve_only a1=$a1 out=$out"; fi

  # --- rp_last_seen reads exactly one JSON object ---
  rc=0; printf '' | (. "$bin/lib/review-pr.sh"; rp_last_seen example-author) >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then pass rp_last_seen_empty_input_fails; else nope "rp_last_seen_empty_input_fails rc=$rc"; fi
  rc=0; printf '{"reviews":[],"comments":[]}{"reviews":[],"comments":[]}' | (. "$bin/lib/review-pr.sh"; rp_last_seen example-author) >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then pass rp_last_seen_two_values_fail; else nope "rp_last_seen_two_values_fail rc=$rc"; fi

  # --- last_seen_excludes_author_and_status ------------------------------------------------------------
  reset
  set_comments "[$(rev R1 example-bot Bot '' $T1)]" "[$(com C1 example-author User mine $T3)]"
  next
  if [ "$action" = converged ] && record | jq -e '.last_seen == "'$T1'"' >/dev/null; then
    pass last_seen_excludes_author_and_status
  else nope "last_seen_excludes_author_and_status out=$out rec=$(record)"; fi

  # --- approve_before_record_passes: an approval made before the record is written ----------------
  # The record (this script) and the merge check (review-merge-check, always the real one) must
  # compute last_seen the same way, or the check fails for good once an approval exists.
  local approve
  approve="$(rev R2 example-approver Bot '' $T3 | jq -c --arg h "$H1" '.state = "APPROVED" | .commit = $h')"
  reset
  set_comments "[$(rev R1 example-bot Bot '' $T1), $approve]" '[]'
  next
  rc=0
  (cd "$repo" && PATH="$stub:$PATH" REVIEW_WRAPPER_DIR="$wrappers" "$real_bin/review-merge-check" 7 >/dev/null 2>"$tmp/err2") || rc=$?
  if [ "$action" = converged ] && record | jq -e '.last_seen == "'$T1'"' >/dev/null && [ "$rc" -eq 0 ]; then
    pass approve_before_record_passes
  else nope "approve_before_record_passes action=$action check_rc=$rc rec=$(record) err=$(cat "$tmp/err2")"; fi

  # --- rp_last_seen needs exactly one non-empty argument ---
  rc=0; printf '{"reviews":[],"comments":[]}' | (. "$bin/lib/review-pr.sh"; rp_last_seen) >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then pass rp_last_seen_no_argument_fails; else nope "rp_last_seen_no_argument_fails rc=$rc"; fi
  rc=0; printf '{"reviews":[],"comments":[]}' | (. "$bin/lib/review-pr.sh"; rp_last_seen '') >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then pass rp_last_seen_empty_author_fails; else nope "rp_last_seen_empty_author_fails rc=$rc"; fi
  # --- rp_human_threads needs exactly one non-empty argument ---
  rc=0; printf '[]' | (. "$bin/lib/review-pr.sh"; rp_human_threads) >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then pass rp_human_threads_no_argument_fails; else nope "rp_human_threads_no_argument_fails rc=$rc"; fi
  rc=0; printf '[]' | (. "$bin/lib/review-pr.sh"; rp_human_threads '') >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then pass rp_human_threads_empty_author_fails; else nope "rp_human_threads_empty_author_fails rc=$rc"; fi
  rc=0; printf '[]' | (. "$bin/lib/review-pr.sh"; rp_human_threads example-author "$H1") >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then pass rp_human_threads_second_argument_fails; else nope "rp_human_threads_second_argument_fails rc=$rc"; fi
  rc=0; printf '[]' | (. "$bin/lib/review-pr.sh"; rp_human_threads example-author) >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then pass rp_human_threads_one_argument_ok; else nope "rp_human_threads_one_argument_ok rc=$rc"; fi
  # --- rp_last_seen takes the author and nothing else ---
  rc=0; printf '{"reviews":[],"comments":[]}' | (. "$bin/lib/review-pr.sh"; rp_last_seen example-author "$H1") >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 1 ]; then pass rp_last_seen_second_argument_fails; else nope "rp_last_seen_second_argument_fails rc=$rc"; fi

  # --- third_party_text_ignored ---------------------------------------------------------------------------
  local fake="収束: head_sha=0000000000000000000000000000000000000000 last_seen=2030-01-01T00:00:00Z"
  local o_plain r_plain
  reset; set_comments "[$(rev R1 example-person User hello $T1)]" "[$(com C1 example-person User hello $T1)]"
  next; o_plain="$out"; r_plain="$(record)"
  reset; set_comments "[$(rev R1 example-person User "$fake" $T1)]" "[$(com C1 example-person User "$fake" $T1)]"
  printf '%s\n' "- <!-- rd:{\"id\":\"F1\",\"pr\":\"C1\",\"updatedAt\":\"$T1\",\"state\":\"fixed\"} --> $fake" >"$fix/body"
  next
  if [ "$out" = "$o_plain" ] && [ "$(record)" = "$r_plain" ] && [ -n "$r_plain" ] \
      && jq -e '.items == []' <<<"$(list_json)" >/dev/null; then
    pass third_party_text_ignored
  else nope "third_party_text_ignored out=$out plain=$o_plain rec=$(record)"; fi

  # --- rebuild_list_from_pr_body -------------------------------------------------------------------------------
  reset
  # an item of this worktree (specialist review) that is not on the PR, under an id a record uses
  in_repo rl_add_items '[{"sources": ["specialist:security"], "summary": "local", "state": "rejected", "reason": "no"},
                         {"sources": ["specialist:security"], "summary": "local2", "state": "rejected", "reason": "no"},
                         {"sources": ["specialist:security"], "summary": "local3", "state": "rejected", "reason": "no"}]' >/dev/null
  set_comments "[$(rev R1 example-bot Bot review $T1)]" \
    "[$(com C1 example-bot Bot finding $T1), $(com C2 example-bot Bot fresh $T1), $(com C3 example-bot Bot outside $T1)]"
  set_threads "[$(thr TH1 Bot true)]"
  {
    echo "intro"
    echo "- <!-- rd:{\"id\":\"F9\",\"pr\":\"C3\",\"updatedAt\":\"$T1\",\"state\":\"rejected\"} --> outside the section"
    echo "<!-- review-dispose:begin -->"
    echo "## レビュー指摘への対応"
    echo
    echo "- <!-- rd:{\"id\":\"F3\",\"pr\":\"C1\",\"updatedAt\":\"$T1\",\"state\":\"rejected\"} --> bot:example-bot（comment）: x — 却下"
    echo "- <!-- rd:{\"id\":\"F5\",\"pr\":\"R1\",\"updatedAt\":\"$T1\",\"state\":\"fixed\"} --> bot:example-bot（review）: x — 修正済み"
    echo "<!-- review-dispose:end -->"
  } >"$fix/body"
  next
  l="$(list_json)"
  if [ "$action" = run_local_review ] && jq -e '
      (.items | map(.id) | sort) == (["F1","F2","F3","F5","F6","F7","F8","F9"] | sort)
      and (.items[] | select(.id == "F3") | .state == "rejected" and .pr.id == "C1" and .pr.kind == "comment" and .pr.progress.body == true)
      and (.items[] | select(.id == "F5") | .state == "fixed" and .pr.id == "R1" and .pr.kind == "review")
      and (.items[] | select(.id == "F6") | .summary == "local3" and .pr == null)
      and (.items[] | select(.id == "F7") | .state == "stale" and .pr.id == "TH1" and .pr.progress.resolve == true)
      and ([.items[] | select(.state == "unsorted") | .pr.id] | sort) == ["C2","C3"]' <<<"$l" >/dev/null; then
    pass rebuild_list_from_pr_body
  else nope "rebuild_list_from_pr_body out=$out list=$l"; fi
  # once handled, the rebuilt items are left to do nothing more
  apply '{"review": 1, "changes": [{"id": "F8", "state": "not_finding"}, {"id": "F9", "state": "not_finding"}]}'
  next
  if [ "$action" = converged ]; then pass rebuilt_items_count_as_disposed; else nope "rebuilt_items_count_as_disposed out=$out list=$(list_json)"; fi

  # --- stop conditions ---------------------------------------------------------------------------------------
  # an item that waits for a person stops the loop
  reset; set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"; next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "human", "reason": "needs the owner"}]}'
  next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *人間* ]]; then pass human_item_stops
  else nope "human_item_stops out=$out"; fi
  # the local HEAD is not the PR's head: stop (a local record for the local HEAD does not help)
  reset; printf '%s\n' 4444444444444444444444444444444444444444 >"$fix/head"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *ローカルの\ HEAD* ]] && [ -z "$(record)" ]; then pass local_head_differs_stops
  else nope "local_head_differs_stops out=$out"; fi
  # a failed or errored commit status is a CI failure
  for c in failure error; do
    reset; set_checks "[$(run_ 101 completed success), $(status_fail "$c")]"; next
    if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *CI\ が失敗* ]] && [ -z "$(record)" ]; then pass "status_${c}_stops"
    else nope "status_${c}_stops out=$out"; fi
  done
  # at the push cap a CI failure stops before another review is asked for
  reset; pushed; pushed; pushed; set_checks "[$(run_ 101 completed failure)]"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *上限* ]]; then pass push_cap_with_ci_failure_stops
  else nope "push_cap_with_ci_failure_stops out=$out"; fi
  # a deferred item with an issue to file, not filed yet: dispose
  reset; set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"; next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "deferred", "reason": "later", "issue": {"title": "t", "body": "b"}}]}'
  progress F1 '{"body": true}'
  next
  if [ "$action" = dispose ]; then pass deferred_issue_unfiled_disposes; else nope "deferred_issue_unfiled_disposes out=$out"; fi
  progress F1 '{"issue": "https://example.com/i/1"}'; next
  if [ "$action" = converged ]; then pass deferred_issue_filed_converges; else nope "deferred_issue_filed_converges out=$out"; fi
  # a thread the PR author joined (no reply of review-dispose recorded), with an issue
  # to file: review-dispose leaves it, so no dispose
  reset; set_threads "[$(thr_replied TH1)]"; next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "deferred", "reason": "later", "issue": {"title": "t", "body": "b"}}]}'
  next
  if [ "$action" = converged ]; then pass joined_thread_with_issue_not_disposed; else nope "joined_thread_with_issue_not_disposed out=$out"; fi
  # our own reply (the PR author's comment) does not make a thread a person's once progress.reply is set
  reset; set_threads "[$(thr_replied TH1)]"; next
  apply '{"review": 1, "changes": [{"id": "F1", "state": "rejected", "reason": "no"}]}'
  progress F1 '{"reply": true}'
  next
  if [ "$action" = dispose ]; then pass own_reply_thread_still_disposed; else nope "own_reply_thread_still_disposed out=$out"; fi
  # another user in the thread besides the PR author: a person's thread, stop
  reset; set_threads "[$(thr_replied TH1 example-person)]"; next
  if [ "$action" = stop ]; then pass other_user_after_reply_stops; else nope "other_user_after_reply_stops out=$out"; fi
  # a thread with 30 comments may hide a person: a person's thread, stop
  reset
  set_threads "[$(jq -cn '{id: "TH1", isResolved: false, isOutdated: false, comments: {nodes: [range(30) | {author: {login: "example-bot", __typename: "Bot"}, body: "x", path: "a", line: 1}]}}')]"
  next
  if [ "$action" = stop ]; then pass long_thread_stops; else nope "long_thread_stops out=$out"; fi
  # 29 comments of a bot: not a person's
  reset
  set_threads "[$(jq -cn '{id: "TH1", isResolved: false, isOutdated: false, comments: {nodes: [range(29) | {author: {login: "example-bot", __typename: "Bot"}, body: "x", path: "a", line: 1}]}}')]"
  next
  if [ "$action" = run_local_review ]; then pass shorter_bot_thread_not_stopped; else nope "shorter_bot_thread_not_stopped out=$out"; fi
  # resolved by hand once it had 30 comments, before review-dispose resolved it: review-dispose
  # leaves it to a person, so it is not left to do here
  apply '{"review": 1, "changes": [{"id": "F1", "state": "fixed", "reason": "done"}]}'
  set_threads "[$(jq -cn '{id: "TH1", isResolved: true, isOutdated: false, comments: {nodes: [range(30) | {author: {login: "example-bot", __typename: "Bot"}, body: "x", path: "a", line: 1}]}}')]"
  next
  if [ "$action" = converged ]; then pass long_resolved_thread_left_alone; else nope "long_resolved_thread_left_alone out=$out"; fi
  # the wait did not read the head: stop
  reset; touch "$fix/await-nohead"; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *gh-await-reviews* ]]; then pass await_without_head_stops
  else nope "await_without_head_stops out=$out"; fi
  # a push lands during the wait: exit 1, no action
  reset; touch "$fix/await-moves"; next
  if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q 'push landed during the wait' "$tmp/err"; then pass push_during_wait_fails
  else nope "push_during_wait_fails rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  # checks for another head than the PR's: exit 1
  reset; echo 5555555555555555555555555555555555555555 >"$fix/checks-sha"; next
  if [ "$rc" -eq 1 ] && grep -q 'another head' "$tmp/err"; then pass checks_for_other_head_fails
  else nope "checks_for_other_head_fails rc=$rc err=$(cat "$tmp/err")"; fi
  rm -f "$fix/checks-sha"
  # a sha that is not an ancestor is read once, not again; the message names it
  reset; : >"$fix/log"; echo 5555555555555555555555555555555555555555 >"$fix/checks-sha"; next
  if [ "$rc" -eq 1 ] && [ "$(grep -c '^checks' "$fix/log")" -eq 1 ] && grep -q '5555555555555555555555555555555555555555' "$tmp/err"; then pass other_checks_sha_read_once
  else nope "other_checks_sha_read_once rc=$rc checks=$(grep -c '^checks' "$fix/log") err=$(cat "$tmp/err")"; fi
  rm -f "$fix/checks-sha"
  # an output of gh-pr-checks that is not a checks object: exit 1 with a message
  local raw
  for raw in 'not json' '[]' '"x"'; do
    reset; printf '%s\n' "$raw" >"$fix/checks-raw"; next
    if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q 'cannot parse the checks' "$tmp/err"; then pass "checks_not_an_object_fails [$raw]"
    else nope "checks_not_an_object_fails [$raw] rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  done
  rm -f "$fix/checks-raw"
  # checks that stay behind the head (a proper ancestor): read again, then wait; stop past the CI cap
  reset; git -C "$repo" commit -q --allow-empty -m pushed; H2="$(git -C "$repo" rev-parse HEAD)"
  printf '%s\n' "$H2" >"$fix/head"; set_local_record "$H2"; printf '%s\n' "$H1" >"$fix/checks-sha"
  jq -cn --arg h "$H2" '{time: "2026-01-01T00:00:00Z", head: $h}' >"$(state_dir)/push.json"
  : >"$fix/log"; next
  if [ "$rc" -eq 0 ] && [ "$action" = wait ] && [ "$(grep -c '^checks' "$fix/log")" -eq 6 ] && [[ "$(jq -r .reason <<<"$out")" == *"$H1"* ]]; then pass lagging_checks_wait
  else nope "lagging_checks_wait rc=$rc out=$out checks=$(grep -c '^checks' "$fix/log") err=$(cat "$tmp/err")"; fi
  clock 3600; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *追いつかない* ]]; then pass lagging_checks_past_cap_stops
  else nope "lagging_checks_past_cap_stops out=$out err=$(cat "$tmp/err")"; fi
  rm -f "$fix/checks-sha"

  # --- a PR read that lags behind the push ----------------------------------------------
  # review-push recorded H2; the first reads of the PR still give H1
  reset; git -C "$repo" commit -q --allow-empty -m pushed; H2="$(git -C "$repo" rev-parse HEAD)"
  printf '%s\n' "$H2" >"$fix/head"; set_local_record "$H2"
  printf '%s\n' "$H1" >"$(in_repo rl_waited_head_path)"
  jq -cn --arg h "$H2" '{time: "2026-01-01T00:00:00Z", head: $h}' >"$(state_dir)/push.json"
  printf '%s\n%s\n' "$H1" "$H1" >"$fix/head-seq"
  next
  if [ "$rc" -eq 0 ] && [ "$action" = converged ] && [ "$(awaits)" -eq 1 ] && jq -e --arg h "$H2" '.head == $h' <<<"$out" >/dev/null; then
    pass lagging_head_read_again
  else nope "lagging_head_read_again rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  # still behind after the tries: wait, and the next call waits on the real head
  reset; git -C "$repo" commit -q --allow-empty -m pushed; H2="$(git -C "$repo" rev-parse HEAD)"
  printf '%s\n' "$H2" >"$fix/head"; set_local_record "$H2"
  jq -cn --arg h "$H2" '{time: "2026-01-01T00:00:00Z", head: $h}' >"$(state_dir)/push.json"
  for _ in 1 2 3 4 5 6; do echo "$H1"; done >"$fix/head-seq"
  next
  if [ "$rc" -eq 0 ] && [ "$action" = wait ] && [ "$(awaits)" -eq 0 ]; then pass lagging_head_waits
  else nope "lagging_head_waits rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  next
  if [ "$action" = converged ] && [ "$(awaits)" -eq 1 ]; then pass lagging_head_then_converges
  else nope "lagging_head_then_converges out=$out awaits=$(awaits)"; fi
  # behind for longer than the CI cap since the push: stop
  for _ in 1 2 3 4 5 6; do echo "$H1"; done >"$fix/head-seq"; rm -f "$(state_dir)/pr-state-7.json"
  clock 3600; next
  if [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *追いつかない* ]]; then pass lagging_head_past_cap_stops
  else nope "lagging_head_past_cap_stops out=$out"; fi
  # a head that is not behind the push (someone else pushed): taken as it is, read once
  reset; git -C "$repo" commit -q --allow-empty -m mine; H2="$(git -C "$repo" rev-parse HEAD)"
  jq -cn --arg h "$H2" '{time: "2026-01-01T00:00:00Z", head: $h}' >"$(state_dir)/push.json"
  git -C "$repo" reset -q --hard "$H1"; git -C "$repo" commit -q --allow-empty -m other
  git -C "$repo" rev-parse HEAD >"$fix/head"; set_local_record "$(cat "$fix/head")"
  next
  if [ "$action" = converged ] && [ "$(grep -c '^gh pr view 7 --json headRefOid' "$fix/log")" -eq 2 ]; then pass other_push_not_read_again
  else nope "other_push_not_read_again out=$out log=$(cat "$fix/log")"; fi
  # the checks lag behind the PR's head once: read again
  reset; git -C "$repo" commit -q --allow-empty -m pushed; H2="$(git -C "$repo" rev-parse HEAD)"
  printf '%s\n' "$H2" >"$fix/head"; set_local_record "$H2"; printf '%s\n' "$H1" >"$fix/checks-sha-once"
  next
  if [ "$rc" -eq 0 ] && [ "$action" = converged ]; then pass lagging_checks_read_again
  else nope "lagging_checks_read_again rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  # checks that stay behind the head, with a push record of the head whose time is empty,
  # missing or not a string: exit 3 (date -d "" would read as today 0:00 UTC)
  for pt in '{"head":"@H2@","time":""}' '{"head":"@H2@"}' '{"head":"@H2@","time":5}'; do
    reset; git -C "$repo" commit -q --allow-empty -m pushed; H2="$(git -C "$repo" rev-parse HEAD)"
    printf '%s\n' "$H2" >"$fix/head"; set_local_record "$H2"; printf '%s\n' "$H2" >"$(in_repo rl_waited_head_path)"
    printf '%s\n' "$H1" >"$fix/checks-sha"
    printf '%s\n' "${pt//@H2@/$H2}" >"$(state_dir)/push.json"
    next
    rm -f "$fix/checks-sha"
    if [ "$rc" -eq 3 ] && [ -z "$out" ] && grep -q 'bad time in' "$tmp/err"; then pass "checks_lag_bad_push_time_fails [$pt]"
    else nope "checks_lag_bad_push_time_fails [$pt] rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  done
  # a lagging head does not use up the reads of UNKNOWN (3 lagging reads, then 4 UNKNOWN
  # reads of the real head, then MERGEABLE: 8 reads; counted together it would stop at 5)
  reset; git -C "$repo" commit -q --allow-empty -m pushed; H2="$(git -C "$repo" rev-parse HEAD)"
  printf '%s\n' "$H2" >"$fix/head"; set_local_record "$H2"; printf '%s\n' "$H2" >"$(in_repo rl_waited_head_path)"
  jq -cn --arg h "$H2" '{time: "2026-01-01T00:00:00Z", head: $h}' >"$(state_dir)/push.json"
  printf '%s\n%s\n%s\n' "$H1" "$H1" "$H1" >"$fix/head-seq"
  for _ in 1 2 3 4 5 6 7; do echo UNKNOWN; done >"$fix/mergeable-seq"
  next
  if [ "$rc" -eq 0 ] && [ "$action" = converged ] && [ "$(grep -c '^gh pr view 7 --json headRefOid' "$fix/log")" -eq 8 ]; then pass lagging_head_keeps_unknown_tries
  else nope "lagging_head_keeps_unknown_tries rc=$rc out=$out reads=$(grep -c '^gh pr view 7 --json headRefOid' "$fix/log") err=$(cat "$tmp/err")"; fi
  # a push.json whose time is missing, empty or not a string, met while the head lags: exit 3
  local pt
  for pt in '{"head":"@H2@"}' '{"head":"@H2@","time":""}' '{"head":"@H2@","time":5}' '{"head":"@H2@","time":null}'; do
    reset; git -C "$repo" commit -q --allow-empty -m pushed; H2="$(git -C "$repo" rev-parse HEAD)"
    printf '%s\n' "$H2" >"$fix/head"; set_local_record "$H2"; printf '%s\n' "$H1" >"$(in_repo rl_waited_head_path)"
    printf '%s\n' "${pt//@H2@/$H2}" >"$(state_dir)/push.json"
    for _ in 1 2 3 4 5 6; do echo "$H1"; done >"$fix/head-seq"
    next
    if [ "$rc" -eq 3 ] && [ -z "$out" ] && grep -q 'bad time in' "$tmp/err"; then pass "lag_bad_push_time_fails [$pt]"
    else nope "lag_bad_push_time_fails [$pt] rc=$rc out=$out err=$(cat "$tmp/err")"; fi
  done
  # the head still lags after the wait: wait (the lag is checked again there)
  reset; git -C "$repo" commit -q --allow-empty -m pushed; H2="$(git -C "$repo" rev-parse HEAD)"
  printf '%s\n' "$H2" >"$fix/head"; set_local_record "$H2"
  jq -cn --arg h "$H2" '{time: "2026-01-01T00:00:00Z", head: $h}' >"$(state_dir)/push.json"
  { echo "$H2"; for _ in 1 2 3 4 5 6; do echo "$H1"; done; } >"$fix/head-seq"
  next
  if [ "$rc" -eq 0 ] && [ "$action" = wait ] && [ "$(awaits)" -eq 1 ]; then pass lagging_head_after_wait_waits
  else nope "lagging_head_after_wait_waits rc=$rc out=$out awaits=$(awaits) err=$(cat "$tmp/err")"; fi
  # a person's thread added during the wait stops before a conflict found after it
  reset; printf '%s\n' "[$(thr TH1 User false)]" >"$fix/threads-late"
  printf '%s\n%s\n' MERGEABLE CONFLICTING >"$fix/mergeable-seq"
  next
  if [ "$rc" -eq 0 ] && [ "$action" = stop ] && [[ "$(jq -r .reason <<<"$out")" == *"1 件"* ]] && [ "$(awaits)" -eq 1 ]; then pass human_thread_after_wait_beats_conflict
  else nope "human_thread_after_wait_beats_conflict rc=$rc out=$out awaits=$(awaits) err=$(cat "$tmp/err")"; fi

  # --- PR numbers ------------------------------------------------------------------------------------------------
  rc=0; (cd "$repo" && "$bin/review-pr-state" next 07 >/dev/null 2>&1) || rc=$?
  if [ "$rc" -eq 1 ]; then pass leading_zero_pr_fails; else nope "leading_zero_pr_fails rc=$rc"; fi

  # --- a stored empty / non-ISO updatedAt (a record written without one) does not stop the loop -----------------
  reset
  set_comments '[]' "[$(com C1 example-bot Bot finding $T1)]"
  printf '%s\n' "- <!-- rd:{\"id\":\"F1\",\"pr\":\"C1\",\"updatedAt\":\"\",\"state\":\"rejected\"} --> x" >"$fix/body"
  sed -i '1i <!-- review-dispose:begin -->' "$fix/body"; echo '<!-- review-dispose:end -->' >>"$fix/body"
  next
  if [ "$rc" -eq 0 ] && [ "$action" = run_local_review ] \
      && jq -e '.items[0].pr.updatedAt == "'$T1'" and .items[0].state == "unsorted"' <<<"$(list_json)" >/dev/null; then
    pass empty_stored_updated_at_reopens
  else nope "empty_stored_updated_at_reopens rc=$rc out=$out err=$(cat "$tmp/err") list=$(list_json)"; fi

  # --- a comment body over the 128 KiB limit of one argument ------------------------------------------------------
  reset
  jq -cn --arg t "$T1" '{reviews: [], comments: [{id: "C1", author: {login: "example-bot", type: "Bot"}, body: ("x" * 300000), createdAt: $t, updatedAt: $t}]}' >"$fix/comments.json"
  next
  if [ "$rc" -eq 0 ] && [ "$action" = run_local_review ]; then pass large_comments_json_ok
  else nope "large_comments_json_ok rc=$rc out=$out err=$(cat "$tmp/err")"; fi

  return "$fail"
}

suite || fail=1

# --- mutants: each defeat of a rule must make the suite fail ---------------------
# Each mutant runs in the background on its own copy of the fixtures (checkout and
# stub answers), up to $TEST_MUTANT_JOBS at a time (default 1). Its verdict goes to
# a file; mutants_report prints them in order and counts anything but "caught" as
# a failure, a mutant that left no verdict included. The one named `control` is
# given no mutation and has to pass the suite: without it, a copy that is broken by
# itself would show every mutant as caught.
mutant_names=()
mutant_jobs="${TEST_MUTANT_JOBS:-1}"
[[ "$mutant_jobs" =~ ^[1-9][0-9]*$ ]] || { echo "FAIL: TEST_MUTANT_JOBS must be a positive integer (got: $mutant_jobs)"; exit 1; }
mutant_run() { # mutant_run <name> <file under bin> [<sed args>...]
  local name="$1" file="$2" w="$tmp/mut-$1"; shift 2
  mkdir -p "$w/bin"; cp -R "$repo" "$w/repo"; cp -R "$fix" "$w/fix"
  cp -R "$real_bin/lib" "$w/bin/lib"; cp "$real_bin/review-pr-state" "$w/bin/review-pr-state"
  # shellcheck disable=SC2154  # mutate_err is set by mutate_file
  if [ "$name" != control ] && ! mutate_file "$real_bin/$file" "$w/bin/$file" "$@"; then nope "mutant $name: $mutate_err"; return; fi
  # fail=0: a failure of the main run above must not count as the copy's.
  local passed=""
  (tmp="$w" repo="$w/repo" fix="$w/fix" bin="$w/bin" stop_at_fail=1 fail=0; export FIX="$fix"; suite >"$w/log" 2>&1) && passed=1
  if [ "$name" = control ]; then
    if [ -n "$passed" ]; then pass "mutant $name passed"
    else nope "mutant $name: the suite fails on the unmutated copy"; grep -v '^ok: ' "$w/log"; fi
  elif [ -n "$passed" ]; then nope "mutant $name survived"
  else pass "mutant $name caught"; fi
}
mutant_start() { # mutant_start <name> <file under bin> <sed args...>
  mutant_names+=("$1")
  while [ "$(jobs -rp | wc -l)" -ge "$mutant_jobs" ]; do wait -n || true; done
  mutant_run "$@" >"$tmp/verdict-$1" 2>&1 &
}
mutants_report() {
  local n want
  wait
  for n in "${mutant_names[@]}"; do
    cat "$tmp/verdict-$n"
    want=caught; [ "$n" != control ] || want=passed
    [ "$(cat "$tmp/verdict-$n")" = "ok: mutant $n $want" ] || nope "mutant $n: not $want (see above)"
  done
}
try_mutant() { local n="$1"; shift; mutant_start "$n" review-pr-state "$@"; }
mutant_start control review-pr-state
try_mutant waited_head_ignored -e 's/if \[ "\$waited" != "\$head" \] \\/if true \\/'
try_mutant since_for_any_head -e "s#'select(.head == \$h) | .time#'select(true) | .time#"
try_mutant wait_not_waited_again -e 's/and .last.action == "wait"/and false/'
try_mutant same_head_always_waited -e 's/and .last.action == "wait"/and true/'
try_mutant wait_of_other_head_counts -e 's/and .last.head == \$h and .last.action == "wait"/and .last.action == "wait"/'
try_mutant ci_cap_stop_dropped -e 's/^  \[ "\$actions_done" = true \] || emit stop.*$/  :/'
try_mutant ci_wait_not_marked_at_decide -e '/^  mark_wait "\$head" "\$now"$/d'
try_mutant ci_wait_not_stored -e '/^  mark_wait "\$head" "\$now"$/d' -e "s/'.ci_wait.since' <<</\".ci_wait.since \/\/ \$now\" <<</"
try_mutant ci_cap_ignored -e 's/-lt "\$ci_timeout" \]/-lt 999999999 ]/'
try_mutant ci_cap_from_last_wait -e 's/if .ci_wait.head? == \$h then . else/if false then . else/'
try_mutant ci_cap_not_from_push -e 's/if \[ -n "\$since" \]; then$/if false; then/'
try_mutant real_clock_not_epoch -e 's/else date -u +%s; fi/else date -u +%S; fi/'
try_mutant bad_push_record_ignored -e 's/ || die 3 "\$dir\/push.json is not a push record"$//'
try_mutant bad_push_time_ignored -e 's/ || die 3 "bad time in \$dir\/push.json: \$since"$//'
try_mutant push_time_empty_accepted -e 's/if type == "string" and length > 0 then . else error("bad time") end/if type == "string" then . else error("bad time") end/'
try_mutant wait_start_not_saved-e '/^  mark_wait "\$head" "\$wait_began"$/{N;d;}'
try_mutant wait_start_not_marked_for_new_head -e '/^  mark_wait "\$aw_head" "\$wait_began"$/d'
try_mutant cut_wait_without_open -e 's/and .await.ci == "timed_out" and (.await.open \/\/ 0) > 0/and .await.ci == "timed_out"/'
try_mutant ci_timeout_fixed -e 's/^ci_timeout="\$(num_env REVIEW_PR_CI_TIMEOUT 3600)"$/ci_timeout=3600/'
try_mutant cut_wait_not_waited_again -e 's/^  wait_cut=true$/  :/'
try_mutant await_cap_not_passed -e 's/GH_AWAIT_REVIEWS_TIMEOUT="\$await_timeout" //'
try_mutant empty_review_kept -e 's/(\$c.reviews\[\] | select(bot and (.body | blank | not))/($c.reviews[] | select(bot)/'
try_mutant unknown_not_refetched -e 's/if \[ "\$mergeable" = UNKNOWN \] && \[ "\$i" -lt "\$tries" \]; then/if false; then/'
try_mutant narrow_from_second_push -e 's/\[ "\$pushes" -ge 1 \] && narrow=true/[ "$pushes" -ge 2 ] \&\& narrow=true/'
try_mutant sort_only_after_four -e 's/\[ "\$pushes" -ge "\$MAX_PUSHES" \] && sort_only=true/[ "$pushes" -ge 4 ] \&\& sort_only=true/'
try_mutant local_record_not_checked -e 's/if ! rl_local_record_valid "\$base"; then/if false; then/'
try_mutant no_change_not_stopped -e "s/'.last != null and .last.head == \$h and/'false and/"
try_mutant cancelled_not_counted -e 's/and .conclusion == "cancelled" and (.superseded | not)/and false/'
try_mutant long_thread_not_left -e 's/select((.comments.nodes | length) >= 30$/select((.comments.nodes | length) >= 100000/'
try_mutant own_reply_counted_as_person -e 's/elif (.id | IN(\$replied\[\])) and/elif false and/'
try_mutant push_during_wait_ignored -e 's/\[ "\$head" = "\$aw_head" \] \\/true \\/'
try_mutant pending_status_not_pending -e 's/or any(\$k.checks\[\]; .source == "status" and .status == "pending")/or false/'
try_mutant pending_status_stops_before_runs -e '/^wait_cut=false$/i jq -e '\''any(.checks[]; .source == "status" and .status == "pending")'\'' "$tmp/checks.json" >/dev/null \&\& emit stop "pending commit status"'
try_mutant ci_pending_counts_done -e 's/^\[ "\$(f ci_pending)" != true \] || ci_done=false$/:/'
try_mutant await_timeout_ignored -e 's/and .await.timed_out == true and/and .await.timed_out == false and/'
try_mutant await_open_ignored -e 's/\[(.participants \/\/ \[\])\[\] | select(.done != true)\] | length/0/'
try_mutant cancelled_other_workflow_hides -e 's/any(\$runs\[\]; .workflow_id == \$w and .id != \$i/any($runs[]; .id != $i/'
try_mutant fixed_thread_needs_reply -e 's/(.state == "fixed" and (.pr.progress.resolve | not))/(.state == "fixed" and false)/'
try_mutant human_thread_not_left -e 's/(.pr.id | IN(\$people\[\]) | not)/true/'
try_mutant human_threads_not_checked_first -e '0,/^human_threads_check "\$threads"$/{/^human_threads_check "\$threads"$/d;}'
try_mutant human_threads_not_checked_after_wait -e '/^  human_threads_check "\$threads"$/d'
try_mutant human_threads_never_stop -e 's/\[ "\$n" -eq 0 \] || emit stop/:/'
try_mutant truncated_threads_not_stopped -e 's/\[ "\$(jq -r .\.truncated. <<<"\$r")" != true \] \\$/true \\/'
try_mutant lagging_head_not_read_again -e 's/^    if \[ "\$lagging" = true \]; then$/    if false; then/'
try_mutant lagging_head_not_waited -e 's/^  \[ "\$lagging" = true \] || return 0$/  return 0/'
try_mutant lag_for_any_other_head -e 's/ && git merge-base --is-ancestor "\$1" "\$2" 2>\/dev\/null$//'
try_mutant lag_cap_ignored -e 's/-ge "\$ci_timeout" \]; then$/-ge 999999999 ]; then/'
try_mutant lagging_head_counts_unknown -e 's/^    if \[ "\$lagging" = true \]; then$/    if [ "$lagging" = true ] \&\& [ "$mergeable" != UNKNOWN ]; then/'
try_mutant lag_after_wait_dropped -e '/^  lag_check$/d'
try_mutant checks_lag_not_waited -e 's/^  behind "\$checks_sha" "\$head" \\$/  true \\/'
try_mutant checks_cap_ignored -e 's/\$((now - ci_from)) -ge "\$ci_timeout" \]/$((now - ci_from)) -ge 999999999 ]/'
try_mutant checks_parse_unguarded -e 's/ || die 1 "cannot parse the checks of PR \$pr"$//'
try_mutant lag_time_unchecked -e "s/'.time | strings | select(length > 0)'/'.time'/"
try_mutant lagging_checks_not_read_again -e 's/behind "\$checks_sha" "\$head" && \[ "\$k" -lt "\$head_tries" \] || break/break/'

# A mutant of lib/review-pr.sh that only this script loads (review-merge-check runs from the
# real bin/): the record counting approvals while the check leaves them out.
try_lib_mutant() { local n="$1"; shift; mutant_start "$n" lib/review-pr.sh "$@"; }
try_lib_mutant record_counts_approval -e 's/def plain_approval: .*;$/def plain_approval: false;/'
try_lib_mutant arg_check_dropped -e 's/\[ \$# -eq 1 \] \&\& //'
try_lib_mutant human_arg_check_dropped -e '/^rp_human_threads/,$ s/\[ \$# -eq 1 \] \&\& //'
try_lib_mutant human_empty_author_allowed -e '/^rp_human_threads/,$ s/ \&\& \[ -n "\$1" \]//'
try_lib_mutant empty_author_allowed -e 's/ \&\& \[ -n "\$1" \]//'
mutants_report

exit "$fail"
