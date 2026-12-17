#!/usr/bin/env bash
# Tests for bin/lib/review-list.sh (the findings list and convergence records).
# No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
lib="$here/../bin/lib/review-list.sh"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

repo="$tmp/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
git -C "$repo" commit -q --allow-empty -m init
git -C "$repo" branch feature/foo
git -C "$repo" branch feature-foo
git -C "$repo" worktree add -q "$tmp/wt" feature/foo

# rl <dir> <function> [args...] -- run one library function in <dir>, the way a
# review-* script does (a fresh shell that sources the library).
rl() {
  local d="$1"; shift
  # shellcheck source=bin/lib/review-list.sh
  (cd "$d" && . "$lib" && "$@")
}

# --- list_path_per_worktree --------------------------------------------------
main_p="$(rl "$repo" rl_list_path)"
wt_p="$(rl "$tmp/wt" rl_list_path)"
wt_gitdir="$(git -C "$tmp/wt" rev-parse --path-format=absolute --git-dir)"
if [ -n "$main_p" ] && [ -n "$wt_p" ] && [ "$main_p" != "$wt_p" ] \
  && case "$wt_p" in "$wt_gitdir"/*) true ;; *) false ;; esac \
  && case "$main_p" in "$repo/.git/dotrc-review/"*) true ;; *) false ;; esac; then
  pass list_path_per_worktree
else
  nope "list_path_per_worktree: main=$main_p wt=$wt_p (wt git dir $wt_gitdir)"
fi
# Nothing lands in either working tree.
if [ -z "$(git -C "$repo" status --porcelain)" ] && [ -z "$(git -C "$tmp/wt" status --porcelain)" ]; then
  pass list_path_outside_working_tree
else
  nope "list_path_outside_working_tree: $(git -C "$tmp/wt" status --porcelain)"
fi

# --- list_path_branch_with_slash ---------------------------------------------
git -C "$repo" switch -q feature-foo
dash_p="$(rl "$repo" rl_list_path)"
git -C "$repo" switch -q main
git -C "$repo" worktree remove "$tmp/wt"
git -C "$repo" switch -q feature/foo
slash_p="$(rl "$repo" rl_list_path)"
if [ -n "$dash_p" ] && [ -n "$slash_p" ] && [ "$dash_p" != "$slash_p" ] && [ -d "$(dirname "$slash_p")" ] \
  && [ "$(basename "$(dirname "$slash_p")")" = "feature%2Ffoo" ]; then
  pass list_path_branch_with_slash
else
  nope "list_path_branch_with_slash: dash=$dash_p slash=$slash_p"
fi

git -C "$repo" switch -q --detach
if rl "$repo" rl_dir >/dev/null 2>&1; then nope detached_head_refused; else pass detached_head_refused; fi
git -C "$repo" switch -q feature/foo

state_of() { rl "$repo" rl_list | jq -r --arg id "$1" '.items[] | select(.id == $id) | .state'; }
field_of() { rl "$repo" rl_list | jq -r --arg id "$1" --arg k "$2" '.items[] | select(.id == $id) | .[$k] // "null"'; }

# --- add and merge ----------------------------------------------------------
ids="$(rl "$repo" rl_add_items '[{"sources":["specialist:pr-test-analyzer"],"location":"bin/x:3","summary":"no test","severity":"medium","category":"other"},
  {"sources":["reviewer"],"summary":"wrong exit code","severity":"high","category":"correctness"},
  {"sources":["bot:example-bot"],"pr":{"id":"PRRT_1","kind":"thread","updatedAt":"2026-12-01T00:00:00Z"}}]')"
if [ "$ids" = '["F1","F2","F3"]' ] && [ "$(state_of F1)" = unsorted ]; then pass add_items_assigns_ids; else nope "add_items_assigns_ids: $ids"; fi

ids="$(rl "$repo" rl_add_items '[{"id":"F1","sources":["bot:example-bot"]}]')"
srcs="$(rl "$repo" rl_list | jq -c '.items[] | select(.id == "F1") | .sources')"
count="$(rl "$repo" rl_list | jq '.items | length')"
if [ "$ids" = '["F1"]' ] && [ "$srcs" = '["bot:example-bot","specialist:pr-test-analyzer"]' ] && [ "$count" = 3 ]; then
  pass merge_sources_by_id
else
  nope "merge_sources_by_id: ids=$ids sources=$srcs count=$count"
fi
# Similar text without an id is a new item: nothing is guessed.
ids="$(rl "$repo" rl_add_items '[{"sources":["bot:example-bot"],"location":"bin/x:3","summary":"no test"}]')"
if [ "$ids" = '["F4"]' ]; then pass no_merge_without_id; else nope "no_merge_without_id: $ids"; fi
if rl "$repo" rl_add_items '[{"id":"F99","sources":["x"]}]' >/dev/null 2>&1; then nope merge_unknown_id_refused; else pass merge_unknown_id_refused; fi
# The same GitHub object seen again is not a second item.
ids="$(rl "$repo" rl_add_items '[{"sources":["bot:example-bot"],"pr":{"id":"PRRT_1","kind":"thread","updatedAt":"2026-12-01T00:00:00Z"}}]')"
if [ "$ids" = '["F3"]' ] && [ "$(rl "$repo" rl_list | jq '.items | length')" = 4 ]; then pass same_pr_object_not_added_twice; else nope "same_pr_object_not_added_twice: $ids"; fi

# --- human_needs_reason -----------------------------------------------------
rl "$repo" rl_apply '{"review":1,"changes":[{"id":"F4","state":"human","reason":"needs the owner"}]}' >/dev/null
out="$(rl "$repo" rl_apply '{"review":2,"changes":[{"id":"F4","state":"rejected"}]}')"
if [ "$(state_of F4)" = human ] && [ "$(jq -r '.refused[0].id' <<<"$out")" = F4 ]; then
  pass human_needs_reason_refused
else
  nope "human_needs_reason_refused: state=$(state_of F4) out=$out"
fi
rl "$repo" rl_apply '{"review":2,"changes":[{"id":"F4","state":"rejected","reason":"the owner answered in the PR body"}]}' >/dev/null
if [ "$(state_of F4)" = rejected ] && [ "$(field_of F4 changed_at_review)" = 2 ]; then pass human_with_reason_moves; else nope "human_with_reason_moves: $(state_of F4)"; fi

# --- rejected_not_reopened_by_reviewer --------------------------------------
out="$(rl "$repo" rl_apply '{"review":3,"changes":[{"id":"F4","state":"to_fix","reason":"on second thought"}]}')"
if [ "$(state_of F4)" = rejected ] && [ "$(jq '.refused | length' <<<"$out")" = 1 ]; then
  pass rejected_not_reopened_by_reviewer
else
  nope "rejected_not_reopened_by_reviewer: state=$(state_of F4) out=$out"
fi
out="$(rl "$repo" rl_apply '{"review":1,"changes":[{"id":"F2","state":"rejected"}]}')"
if [ "$(state_of F2)" = unsorted ] && [ "$(jq '.refused | length' <<<"$out")" = 1 ]; then pass high_reject_needs_reason; else nope "high_reject_needs_reason: $out"; fi
out="$(rl "$repo" rl_apply '{"review":1,"changes":[{"id":"F99","state":"to_fix"}]}')"
if [ "$(jq -r '.refused[0].reason' <<<"$out")" = "no such item" ]; then pass unknown_id_refused; else nope "unknown_id_refused: $out"; fi

# --- fixed_keeps_fix_text ---------------------------------------------------
rl "$repo" rl_apply '{"review":1,"changes":[{"id":"F2","state":"to_fix","fix":"exit 2 when the file is missing; callers rely on it"}]}' >/dev/null
rl "$repo" rl_apply '{"review":1,"changes":[{"id":"F2","state":"fixed","fix":""}]}' >/dev/null
if [ "$(state_of F2)" = fixed ] && [ "$(field_of F2 fix)" = "exit 2 when the file is missing; callers rely on it" ]; then
  pass fixed_keeps_fix_text
else
  nope "fixed_keeps_fix_text: state=$(state_of F2) fix=$(field_of F2 fix)"
fi
out="$(rl "$repo" rl_apply '{"review":2,"changes":[{"id":"F2","state":"unsorted"}]}')"
if [ "$(state_of F2)" = fixed ] && [ "$(jq '.refused | length' <<<"$out")" = 1 ]; then pass not_moved_back_to_unsorted; else nope "not_moved_back_to_unsorted: $out"; fi

if rl "$repo" rl_apply '{"changes":"x"}' >/dev/null 2>&1; then nope apply_malformed_rejected; else pass apply_malformed_rejected; fi

# --- bot_item_reopens_on_update ---------------------------------------------
rl "$repo" rl_apply '{"review":1,"changes":[{"id":"F3","state":"not_finding"}]}' >/dev/null
rl "$repo" rl_set_progress F3 '{"reply":true,"resolve":true}'
r1="$(rl "$repo" rl_reopen_if_updated PRRT_1 2026-12-01T00:00:00Z)"
s1="$(state_of F3)"
r2="$(rl "$repo" rl_reopen_if_updated PRRT_1 2026-12-02T00:00:00.123Z)"
pg="$(rl "$repo" rl_list | jq -c '.items[] | select(.id == "F3") | .pr.progress')"
r3="$(rl "$repo" rl_reopen_if_updated PRRT_none 2026-12-02T00:00:00Z)"
if [ "$r1" = unchanged ] && [ "$s1" = not_finding ] && [ "$r2" = reopened ] && [ "$(state_of F3)" = unsorted ] \
  && [ "$pg" = '{"issue":null,"reply":false,"resolve":false,"body":false}' ] && [ "$r3" = absent ]; then
  pass bot_item_reopens_on_update
else
  nope "bot_item_reopens_on_update: r1=$r1 s1=$s1 r2=$r2 state=$(state_of F3) progress=$pg r3=$r3"
fi

# --- progress.issue survives a reopen; an empty/non-ISO stored time reopens ----
rl "$repo" rl_add_items '[{"sources":["bot:example-bot"],"pr":{"id":"PRRT_2","kind":"thread","updatedAt":"2026-12-01T00:00:00Z","progress":{"issue":"https://example.com/issues/9"}}},
  {"sources":["bot:example-bot"],"pr":{"id":"PRC_3","kind":"comment","updatedAt":""}}]' >/dev/null
rl "$repo" rl_apply '{"review":1,"changes":[{"id":"F5","state":"deferred","reason":"later"}]}' >/dev/null
rr="$(rl "$repo" rl_reopen_if_updated PRRT_2 2026-12-05T00:00:00Z)"
if [ "$rr" = reopened ] && [ "$(rl "$repo" rl_list | jq -r '.items[] | select(.id == "F5") | .pr.progress.issue')" = "https://example.com/issues/9" ]; then
  pass reopen_keeps_progress_issue
else
  nope "reopen_keeps_progress_issue: $rr"
fi
rr="$(rl "$repo" rl_reopen_if_updated PRC_3 2026-12-05T00:00:00Z 2>&1)"
if [ "$rr" = reopened ] && [ "$(state_of F6)" = unsorted ]; then pass reopen_with_empty_stored_time; else nope "reopen_with_empty_stored_time: $rr"; fi
for st in deferred stale not_finding; do
  rl "$repo" rl_add_items '[{"sources":["x"],"state":"'"$st"'","reason":"r"}]' >/dev/null
done
rl "$repo" rl_apply '{"review":4,"changes":[{"id":"F7","state":"deferred","reason":"r"},{"id":"F8","state":"stale","reason":"r"},{"id":"F9","state":"not_finding","reason":"r"}]}' >/dev/null
if [ "$(state_of F7)$(state_of F8)$(state_of F9)" = deferredstalenot_finding ]; then pass final_states_stay_final; else nope "final_states_stay_final"; fi

# --- a no-op change cannot rewrite a final item ---------------------------------
rl "$repo" rl_apply '{"review":1,"changes":[{"id":"F4","state":"rejected","reason":"x"}]}' >/dev/null
rl "$repo" rl_add_items '[{"sources":["x"],"severity":"high","state":"rejected","reason":"kept"}]' >/dev/null
out="$(rl "$repo" rl_apply '{"review":5,"changes":[{"id":"F10","reason":null},{"id":"F10","state":"rejected","reason":"kept"}]}')"
if [ "$(field_of F10 reason)" = kept ] && [ "$(jq '.refused | length' <<<"$out")" = 1 ] && [ "$(jq '.applied | length' <<<"$out")" = 1 ]; then
  pass final_item_fields_not_rewritten
else
  nope "final_item_fields_not_rewritten: reason=$(field_of F10 reason) out=$out"
fi

# --- a failed jq upstream or an empty stdin leaves list.json as it was ----------
lp="$(rl "$repo" rl_list_path)"
before="$(cat "$lp")"
rl "$repo" rl_set_progress F99 '{"reply":true}' >/dev/null 2>&1; a=$?
rl "$repo" rl_set_progress F1 '{"reply":true}' >/dev/null 2>&1; b=$?   # F1 is not a PR item
if [ "$a" != 0 ] && [ "$b" != 0 ] && [ -s "$lp" ] && [ "$(cat "$lp")" = "$before" ]; then pass set_progress_failure_keeps_list; else nope "set_progress_failure_keeps_list: $a $b"; fi
if rl "$repo" rl_write "$lp" </dev/null >/dev/null 2>&1; then nope write_empty_refused; elif [ -s "$lp" ] && [ "$(cat "$lp")" = "$before" ]; then pass write_empty_refused; else nope "write_empty_refused: file changed"; fi
if printf '1 2' | rl "$repo" rl_write "$lp" >/dev/null 2>&1; then nope write_two_values_refused; else pass write_two_values_refused; fi

# --- a failed write leaves the list as it was --------------------------------
before="$(rl "$repo" rl_list)"
rl "$repo" rl_add_items 'not json' >/dev/null 2>&1
if [ "$(rl "$repo" rl_list)" = "$before" ]; then pass bad_input_keeps_list; else nope bad_input_keeps_list; fi

# --- base names and the local record ------------------------------------------
names="$(for r in main origin/main refs/heads/main refs/remotes/origin/main feature/base origin/feature/base; do rl "$repo" rl_base_name "$r"; done | paste -sd' ')"
if [ "$names" = "main main main main feature/base feature/base" ]; then pass base_name_strips_prefixes; else nope "base_name_strips_prefixes: $names"; fi

rec="$(rl "$repo" rl_local_record_path)"
if rl "$repo" rl_local_record_valid main; then nope local_record_absent_invalid; else pass local_record_absent_invalid; fi
jq -n --arg h "$(git -C "$repo" rev-parse HEAD)" '{head: $h, base: "main", approve_gate: "ok"}' >"$rec"
v1=0; rl "$repo" rl_local_record_valid origin/main || v1=$?
v2=0; rl "$repo" rl_local_record_valid develop || v2=$?
git -C "$repo" commit -q --allow-empty -m after-review
v3=0; rl "$repo" rl_local_record_valid main || v3=$?
if [ "$v1" = 0 ] && [ "$v2" != 0 ] && [ "$v3" != 0 ]; then
  pass local_record_valid_head_and_base
else
  nope "local_record_valid_head_and_base: same=$v1 other_base=$v2 new_head=$v3"
fi

exit "$fail"
