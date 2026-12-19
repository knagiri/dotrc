#!/usr/bin/env bash
# Tests for bin/review-merge-check and bin/lib/review-pr.sh. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
bin="$here/../bin"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

HEAD1=1111111111111111111111111111111111111111
HEAD0=0000000000000000000000000000000000000000

# A checkout on feature/foo; its review state dir holds the PR record.
repo="$tmp/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
git -C "$repo" commit -q --allow-empty -m init
git -C "$repo" switch -q -c feature/foo

# Stubs: gh answers `pr view` from $FIX/view.json; the sibling wrapper dir
# holds a gh-pr-comments that prints $FIX/comments.json. mise is stubbed so the
# real one is never reached.
fix="$tmp/fix"; mkdir -p "$fix" "$tmp/stub" "$tmp/wrappers"
cat >"$tmp/stub/gh" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "pr view" ] || { echo "unexpected gh call: $*" >&2; exit 1; }
[ ! -f "$FIX/gh-fails" ] || exit 1
cat "$FIX/view.json"
STUB
cat >"$tmp/stub/mise" <<'STUB'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac; done
cd "${dir:-.}" && exec "$@"
STUB
cat >"$tmp/wrappers/gh-pr-comments" <<'STUB'
#!/usr/bin/env bash
[ ! -f "$FIX/comments-fail" ] || exit 1
cat "$FIX/comments.json"
STUB
chmod +x "$tmp/stub/gh" "$tmp/stub/mise" "$tmp/wrappers/gh-pr-comments"

set_view() { # <head> <base> [<state> [<automerge-json>]]
  jq -n --arg h "$1" --arg b "$2" --arg s "${3:-OPEN}" --argjson a "${4:-null}" \
    '{headRefOid: $h, baseRefName: $b, author: {login: "Author-Bot"}, state: $s, autoMergeRequest: $a}' >"$fix/view.json"
}
set_comments() { printf '%s\n' "$1" >"$fix/comments.json"; }
set_record() { # <json>  -- the PR convergence record of feature/foo
  (cd "$repo" && . "$bin/lib/review-list.sh" && printf '%s' "$1" | rl_write "$(rl_pr_record_path)")
}
clear_record() { (cd "$repo" && . "$bin/lib/review-list.sh" && rm -f "$(rl_pr_record_path)"); }

# run <script> <args...> -> $out (stdout) $err (stderr) $rc
run() {
  local s="$1"; shift
  out="$(cd "$repo" && FIX="$fix" REVIEW_WRAPPER_DIR="$tmp/wrappers" PATH="$tmp/stub:$PATH" "$s" "$@" 2>"$tmp/err")"; rc=$?
  err="$(cat "$tmp/err")"
}

# Reviews and comments of the fixtures.
rev() { # <login> <type> <state> <commit> <commentCount> <time>
  jq -cn --arg l "$1" --arg t "$2" --arg s "$3" --arg c "$4" --argjson n "$5" --arg ts "$6" \
    '{id: "R", author: {login: $l, type: $t}, state: $s, body: "", commit: $c, commentCount: $n, submittedAt: $ts, updatedAt: $ts}'
}
com() { # <login> <type> <body> <created> <updated>
  jq -cn --arg l "$1" --arg t "$2" --arg b "$3" --arg c "$4" --arg u "$5" \
    '{id: "C", author: {login: $l, type: $t}, body: $b, createdAt: $c, updatedAt: $u}'
}
doc() { # <reviews-json-array> <comments-json-array>
  jq -cn --argjson r "$1" --argjson c "$2" '{reviews: $r, comments: $c}'
}

T1=2026-01-01T00:00:10Z
T3=2026-01-01T00:00:30Z

base_rec() { jq -cn --argjson ls "$1" '{pr: 42, head: "'$HEAD1'", base: "main", last_seen: $ls, approve_gate: true}'; }
reviewer="$(rev example-reviewer Bot COMMENTED $HEAD1 2 $T1)"
set_view "$HEAD1" main
set_comments "$(doc "[$reviewer]" '[]')"
set_record "$(base_rec "\"$T1\"")"

# --- matching -------------------------------------------------------------------
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ] && jq -e '.ok == true and .reasons == [] and .pr == 42 and .head == "'$HEAD1'" and .base == "main" and .last_seen == "'$T1'" and .approve_gate == true' <<<"$out" >/dev/null; then
  pass matching_record_passes
else nope "matching_record_passes rc=$rc out=$out err=$err"; fi

# --- no_record_fails ------------------------------------------------------------
clear_record
run "$bin/review-merge-check" 42
if [ "$rc" -eq 3 ] && jq -e '.ok == false and .approve_gate == null' <<<"$out" >/dev/null && [[ "$err" == *"no PR convergence record"* ]]; then
  pass no_record_fails
else nope "no_record_fails rc=$rc out=$out err=$err"; fi

# --- a record for another PR / head / base / last_seen ---------------------------
set_record "$(base_rec "\"$T1\"" | jq -c '.pr = 7')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ] && [[ "$err" == *"record is for PR 7"* ]]; then pass other_pr_fails; else nope "other_pr_fails rc=$rc err=$err"; fi

set_record "$(base_rec "\"$T1\"" | jq -c --arg h "$HEAD0" '.head = $h')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ] && [[ "$err" == *"head moved"* ]]; then pass head_moved_fails; else nope "head_moved_fails rc=$rc err=$err"; fi

set_record "$(base_rec "\"$T1\"" | jq -c '.base = "develop"')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ] && [[ "$err" == *"base changed"* ]]; then pass base_moved_fails; else nope "base_moved_fails rc=$rc err=$err"; fi

set_record "$(base_rec "\"$T1\"")"
set_comments "$(doc "[$reviewer]" "[$(com example-reviewer Bot late $T3 $T3)]")"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ] && [[ "$err" == *"last_seen moved"* ]] && jq -e '.last_seen == "'$T3'"' <<<"$out" >/dev/null; then pass late_review_fails; else nope "late_review_fails rc=$rc out=$out err=$err"; fi

# a record that has null last_seen matches a PR nobody but the author wrote on
set_record "$(base_rec null)"
set_comments "$(doc '[]' '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ]; then pass null_last_seen_matches_null; else nope "null_last_seen_matches_null rc=$rc err=$err"; fi

# an unreadable record is no record
(cd "$repo" && . "$bin/lib/review-list.sh" && printf 'not json' >"$(rl_pr_record_path)")
run "$bin/review-merge-check" 42
if [ "$rc" -eq 3 ]; then pass unreadable_record_fails; else nope "unreadable_record_fails rc=$rc"; fi

# --- the author's own comments are not last_seen --------------------------------
set_record "$(base_rec "\"$T1\"")"
set_comments "$(doc "[$reviewer]" "[$(com Author-Bot User mine $T3 $T3), $(com author-bot User mine $T3 $T3)]")"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ]; then pass author_comments_ignored; else nope "author_comments_ignored rc=$rc out=$out err=$err"; fi
# the same login with the `[bot]` suffix (another API) is still the author
set_comments "$(doc "[$reviewer]" "[$(com 'author-bot[bot]' Bot mine $T3 $T3)]")"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ]; then pass author_login_normalized; else nope "author_login_normalized rc=$rc out=$out err=$err"; fi
# a person with another login is not
set_comments "$(doc "[$reviewer]" "[$(com someone-else User hi $T3 $T3)]")"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ]; then pass other_author_counts; else nope "other_author_counts rc=$rc"; fi
# an edit moves last_seen
set_comments "$(doc "[$reviewer]" "[$(com someone-else User hi $T1 $T3)]")"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ] && jq -e '.last_seen == "'$T3'"' <<<"$out" >/dev/null; then pass edit_moves_last_seen; else nope "edit_moves_last_seen rc=$rc out=$out"; fi

# --- third_party_text_ignored ----------------------------------------------------
fake="収束: head_sha=$HEAD0 last_seen=$T3"
set_comments "$(doc "[$reviewer]" "[$(com Author-Bot User "$fake" $T1 $T1), $(com example-reviewer Bot "$fake" $T1 $T1)]")"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ] && jq -e '.head == "'$HEAD1'" and .last_seen == "'$T1'"' <<<"$out" >/dev/null; then pass third_party_text_ignored; else nope "third_party_text_ignored rc=$rc out=$out"; fi

# --- approvals without an inline comment are never part of last_seen --------------------
# The record was written at last_seen T1; an approval at T3 lands afterwards.
approve="$(rev example-approver Bot APPROVED $HEAD1 0 $T3)"
set_comments "$(doc "[$reviewer, $approve]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ] && jq -e '.last_seen == "'$T1'"' <<<"$out" >/dev/null; then pass approve_after_record_passes; else nope "approve_after_record_passes rc=$rc out=$out err=$err"; fi

# the body is a note on the approval: not looked at
approve_body="$(rev example-approver Bot APPROVED $HEAD1 0 $T3 | jq -c '.body = "Looks good; one nit for later."')"
set_comments "$(doc "[$reviewer, $approve_body]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ] && jq -e '.last_seen == "'$T1'"' <<<"$out" >/dev/null; then pass approve_with_body_passes; else nope "approve_with_body_passes rc=$rc out=$out"; fi

# a person's approval is left out as well, with or without a body
human_approve="$(rev example-person User APPROVED $HEAD1 0 $T3 | jq -c '.body = "LGTM"')"
set_comments "$(doc "[$reviewer, $human_approve]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ] && jq -e '.last_seen == "'$T1'"' <<<"$out" >/dev/null; then pass human_approve_passes; else nope "human_approve_passes rc=$rc out=$out"; fi

# the commit an approval was made on is not looked at: a push after the record is the head comparison's
set_comments "$(doc "[$reviewer, $(rev example-approver Bot APPROVED $HEAD0 0 $T3)]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ] && jq -e '.last_seen == "'$T1'"' <<<"$out" >/dev/null; then pass approve_for_old_head_passes; else nope "approve_for_old_head_passes rc=$rc out=$out"; fi
set_comments "$(doc "[$reviewer, $(rev example-approver Bot APPROVED null 0 $T3 | jq -c '.commit = null')]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ]; then pass approve_without_commit_passes; else nope "approve_without_commit_passes rc=$rc out=$out"; fi

# an approval with an inline comment may hold a finding: counted
set_comments "$(doc "[$reviewer, $(rev example-approver Bot APPROVED $HEAD1 1 $T3)]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ] && jq -e '.last_seen == "'$T3'"' <<<"$out" >/dev/null; then pass approve_with_thread_fails; else nope "approve_with_thread_fails rc=$rc out=$out"; fi

set_comments "$(doc "[$reviewer, $(rev example-person User APPROVED $HEAD1 1 $T3)]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ]; then pass human_approve_with_thread_fails; else nope "human_approve_with_thread_fails rc=$rc out=$out"; fi

set_comments "$(doc "[$reviewer, $(rev example-approver Bot CHANGES_REQUESTED $HEAD1 0 $T3)]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ]; then pass non_approved_state_fails; else nope "non_approved_state_fails rc=$rc out=$out"; fi

# a missing commentCount (an older gh-pr-comments) is not "no thread"
set_comments "$(doc "[$reviewer, $(rev example-approver Bot APPROVED $HEAD1 0 $T3 | jq -c 'del(.commentCount)')]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ]; then pass missing_comment_count_fails; else nope "missing_comment_count_fails rc=$rc out=$out"; fi

# the option that used to switch this on is gone
set_comments "$(doc "[$reviewer]" '[]')"
run "$bin/review-merge-check" 42 --allow-approve
if [ "$rc" -eq 1 ] && [ -z "$out" ]; then pass allow_approve_flag_removed; else nope "allow_approve_flag_removed rc=$rc out=$out"; fi

# a null last_seen with only a plain approval: nothing to compare, so it passes
set_record "$(base_rec null)"
set_comments "$(doc "[$(rev example-approver Bot APPROVED $HEAD1 0 $T3)]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 0 ] && jq -e '.last_seen == null' <<<"$out" >/dev/null; then pass approve_only_review_keeps_null_passes; else nope "approve_only_review_keeps_null_passes rc=$rc out=$out"; fi
set_record "$(base_rec "\"$T1\"")"

# --- a deleted account (login null) counts as someone else ----------------------------
set_record "$(base_rec "\"$T1\"")"
set_comments "$(doc "[$reviewer, $(rev example-reviewer Bot COMMENTED $HEAD1 0 $T3 | jq -c '.author = {login: null, type: null}')]" '[]')"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ] && [[ "$err" == *"last_seen moved"* ]] && jq -e '.last_seen == "'$T3'"' <<<"$out" >/dev/null; then pass deleted_account_review_moves_last_seen; else nope "deleted_account_review_moves_last_seen rc=$rc out=$out err=$err"; fi
set_comments "$(doc "[$reviewer]" "[$(com x Bot gone $T3 $T3 | jq -c '.author = {login: null, type: null}')]")"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 4 ] && jq -e '.last_seen == "'$T3'"' <<<"$out" >/dev/null; then pass deleted_account_comment_moves_last_seen; else nope "deleted_account_comment_moves_last_seen rc=$rc out=$out"; fi
set_comments "$(doc "[$reviewer]" '[]')"

# --- a detached HEAD has no record: rc 3, ok false ---------------------------------------
git -C "$repo" switch -q --detach
run "$bin/review-merge-check" 42
if [ "$rc" -eq 3 ] && jq -e '.ok == false' <<<"$out" >/dev/null; then pass detached_head_rc3; else nope "detached_head_rc3 rc=$rc out=$out err=$err"; fi
git -C "$repo" switch -q feature/foo

# --- gh-pr-comments failing is rc 1 -------------------------------------------------------
touch "$fix/comments-fail"
run "$bin/review-merge-check" 42
if [ "$rc" -eq 1 ] && [ -z "$out" ]; then pass comments_failure_is_1; else nope "comments_failure_is_1 rc=$rc out=$out"; fi
rm -f "$fix/comments-fail"

# --- usage and gh failures ----------------------------------------------------------
run "$bin/review-merge-check"; [ "$rc" -eq 1 ] && pass no_args_fails || nope "no_args_fails rc=$rc"
run "$bin/review-merge-check" 07; [ "$rc" -eq 1 ] && pass leading_zero_fails || nope "leading_zero_fails rc=$rc"
run "$bin/review-merge-check" 0; [ "$rc" -eq 1 ] && pass zero_fails || nope "zero_fails rc=$rc"
run "$bin/review-merge-check" 9z; [ "$rc" -eq 1 ] && pass non_numeric_fails || nope "non_numeric_fails rc=$rc"
run "$bin/review-merge-check" 42 --admin; [ "$rc" -eq 1 ] && pass unknown_flag_fails || nope "unknown_flag_fails rc=$rc"
touch "$fix/gh-fails"
run "$bin/review-merge-check" 42; [ "$rc" -eq 1 ] && pass gh_failure_is_1 || nope "gh_failure_is_1 rc=$rc"
rm -f "$fix/gh-fails"

# --- status ---------------------------------------------------------------------------
set_view "$HEAD1" main MERGED
run "$bin/review-merge-check" status 42
[ "$rc" -eq 0 ] && [ "$out" = MERGED ] && pass status_merged || nope "status_merged rc=$rc out=$out"
set_view "$HEAD1" main OPEN '{"enabledAt":"2026-01-01T00:00:00Z"}'
run "$bin/review-merge-check" status 42
[ "$rc" -eq 0 ] && [ "$out" = AUTO_MERGE_PENDING ] && pass status_auto_merge_pending || nope "status_auto_merge_pending rc=$rc out=$out"
set_view "$HEAD1" main OPEN
run "$bin/review-merge-check" status 42
[ "$rc" -eq 0 ] && [ "$out" = NOT_TERMINAL ] && pass status_not_terminal || nope "status_not_terminal rc=$rc out=$out"
# merged wins over a leftover autoMergeRequest
set_view "$HEAD1" main MERGED '{"enabledAt":"x"}'
run "$bin/review-merge-check" status 42
[ "$out" = MERGED ] && pass status_merged_wins || nope "status_merged_wins out=$out"
touch "$fix/gh-fails"
run "$bin/review-merge-check" status 42; [ "$rc" -eq 1 ] && pass status_gh_failure_is_1 || nope "status_gh_failure_is_1 rc=$rc"
rm -f "$fix/gh-fails"

# --- mutants: each condition removed once; the case that needs it must stop failing ----
# The mutants live in a copy of bin/ so they find their lib/ next to them. For each,
# the original must give rc 4 on the fixture (the guard works) and the mutant rc 0.
mut="$tmp/mut"
# shellcheck disable=SC2154  # mutate_err is set by mutate_file
mutant() { # <name> <file under bin/> <sed expr> <fixture-fn>
  local name="$1" f="$2" expr="$3" fx="$4"; shift 4
  rm -rf "$mut"; mkdir -p "$mut"; cp -R "$bin/." "$mut/"
  if ! mutate_file "$bin/$f" "$mut/$f" -e "$expr"; then nope "mutant $name: $mutate_err"; return; fi
  "$fx"
  local o m
  o="$(cd "$repo" && FIX="$fix" REVIEW_WRAPPER_DIR="$tmp/wrappers" PATH="$tmp/stub:$PATH" "$bin/review-merge-check" 42 >/dev/null 2>&1; echo $?)"
  m="$(cd "$repo" && FIX="$fix" REVIEW_WRAPPER_DIR="$tmp/wrappers" PATH="$tmp/stub:$PATH" "$mut/review-merge-check" 42 >/dev/null 2>&1; echo $?)"
  if [ "$o" = 4 ] && [ "$m" = 0 ]; then pass "mutant_${name}_caught"; else nope "mutant $name: original rc=$o mutant rc=$m"; fi
}
set_view "$HEAD1" main
set_record "$(base_rec "\"$T1\"")"
fx_approve() { set_comments "$(doc "[$reviewer, $1]" '[]')"; }
fx_state()  { fx_approve "$(rev example-approver Bot CHANGES_REQUESTED $HEAD1 0 $T3)"; }
fx_oldhead(){ fx_approve "$(rev example-approver Bot APPROVED $HEAD0 0 $T3)"; }
fx_thread() { fx_approve "$(rev example-approver Bot APPROVED $HEAD1 1 $T3)"; }
fx_author() { set_comments "$(doc "[$reviewer]" "[$(com Author-Bot User mine $T3 $T3)]")"; }
fx_suffix() { set_comments "$(doc "[$reviewer]" "[$(com 'author-bot[bot]' Bot mine $T3 $T3)]")"; }
fx_deleted() { set_comments "$(doc "[$reviewer, $(rev example-reviewer Bot COMMENTED $HEAD1 0 $T3 | jq -c '.author = {login: null, type: null}')]" '[]')"; }
fx_base()   { set_view "$HEAD1" develop; set_comments "$(doc "[$reviewer]" '[]')"; }

# The author fixtures pass in the original (rc 0), so they are checked the other way round.
mutant approve_state  lib/review-pr.sh 's/plain_approval: \.state == "APPROVED" and /plain_approval: /' fx_state
mutant approve_thread lib/review-pr.sh 's/plain_approval: \(.*\) and \.commentCount == 0;/plain_approval: \1;/' fx_thread
mutant deleted_counted lib/review-pr.sh 's/def theirs: .*;$/def theirs: ((.author.login \/\/ null) != null) and ((.author.login | norm) != ($author | norm));/' fx_deleted
mutant base_compare   review-merge-check '/\.base != \$base/d'                  fx_base
set_view "$HEAD1" main

mutant_rc0() { # <name> <file> <sed> <fixture-fn>: the original passes, the mutant must fail with rc 4
  local name="$1" f="$2" expr="$3" fx="$4" o m; shift 4
  rm -rf "$mut"; mkdir -p "$mut"; cp -R "$bin/." "$mut/"
  if ! mutate_file "$bin/$f" "$mut/$f" -e "$expr"; then nope "mutant $name: $mutate_err"; return; fi
  "$fx"
  o="$(cd "$repo" && FIX="$fix" REVIEW_WRAPPER_DIR="$tmp/wrappers" PATH="$tmp/stub:$PATH" "$bin/review-merge-check" 42 >/dev/null 2>&1; echo $?)"
  m="$(cd "$repo" && FIX="$fix" REVIEW_WRAPPER_DIR="$tmp/wrappers" PATH="$tmp/stub:$PATH" "$mut/review-merge-check" 42 >/dev/null 2>&1; echo $?)"
  if [ "$o" = 0 ] && [ "$m" = 4 ]; then pass "mutant_${name}_caught"; else nope "mutant $name: original rc=$o mutant rc=$m"; fi
}
mutant_rc0 author_excluded lib/review-pr.sh 's/def theirs: .*;$/def theirs: true;/' fx_author
mutant_rc0 author_normalized lib/review-pr.sh 's/ | sub([^)]*)//' fx_suffix
# Narrowing the approval back to bots, to reviews without a body, or to the current head must be caught.
fx_human() { fx_approve "$(rev example-person User APPROVED $HEAD1 0 $T3 | jq -c '.body = "LGTM"')"; }
fx_body()  { fx_approve "$(rev example-approver Bot APPROVED $HEAD1 0 $T3 | jq -c '.body = "Looks good."')"; }
mutant_rc0 approve_bot_only  lib/review-pr.sh 's/plain_approval: \.state == "APPROVED"/plain_approval: .state == "APPROVED" and .author.type == "Bot"/' fx_human
mutant_rc0 approve_body_only lib/review-pr.sh 's/plain_approval: \.state == "APPROVED"/plain_approval: .state == "APPROVED" and (.body \/\/ "") == ""/'  fx_body
mutant_rc0 approve_head_only lib/review-pr.sh 's/plain_approval: \.state == "APPROVED"/plain_approval: .state == "APPROVED" and .commit == "'$HEAD1'"/'  fx_oldhead

[ "$fail" -eq 0 ] && echo "all passed"
exit "$fail"
