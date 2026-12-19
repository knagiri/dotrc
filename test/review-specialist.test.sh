#!/usr/bin/env bash
# Tests for bin/review-specialist. agent-review-once is a stub (no claude / agy
# is run); its --new-dir and --increment go to the real script, which needs no
# gh for a local range. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
bin="$here/../bin/review-specialist"
real_aro="$here/../bin/agent-review-once"
lib="$here/../bin/lib/review-list.sh"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp" "$outside"' EXIT
outside="$(mktemp -d -p /var/tmp)"

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

# --- scratch repo: feat/x has a base update merged in between its two commits --
repo="$tmp/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
echo v1 >"$repo/a.txt"; git -C "$repo" add a.txt; git -C "$repo" commit -q -m init
git -C "$repo" checkout -q -b feat/x
echo pr1 >"$repo/pr.txt"; git -C "$repo" add pr.txt; git -C "$repo" commit -q -m "pr step 1"
since_sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" checkout -q main
echo v2 >"$repo/base_only.txt"; git -C "$repo" add base_only.txt; git -C "$repo" commit -q -m "base update"
git -C "$repo" checkout -q feat/x
git -C "$repo" merge -q --no-edit main
echo pr2 >>"$repo/pr.txt"; git -C "$repo" add pr.txt; git -C "$repo" commit -q -m "pr step 2"
head_sha="$(git -C "$repo" rev-parse HEAD)"
# A base that is not the merge base: the diff must be the three-dot one.
git -C "$repo" checkout -q -b side main
echo side >"$repo/side.txt"; git -C "$repo" add side.txt; git -C "$repo" commit -q -m "side change"
git -C "$repo" checkout -q feat/x
# A tag that looks like an option: only the leading "-" check refuses it.
git -C "$repo" update-ref refs/tags/-x HEAD
orphan_sha="$(git -C "$repo" commit-tree -m orphan "$(git -C "$repo" rev-parse 'HEAD^{tree}')")"

# --- stubs ---------------------------------------------------------------------
stubs="$tmp/stubs"; mkdir -p "$stubs"
cat >"$stubs/agent-review-once" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  --new-dir|--increment) exec "$real_aro" "\$@" ;;
  review)
    printf '%s\n' "\$*" >>"\$STUB_LOG"
    if [ "\${STUB_FAIL:-0}" = 1 ]; then
      echo "agent-review-once: failure: quota: out of credits" >&2
      exit 5
    fi
    printf '%s\n' "\$STUB_OUT"
    exit 0 ;;
esac
echo "unexpected stub args: \$*" >&2
exit 1
EOF
chmod +x "$stubs/agent-review-once"
cat >"$stubs/gh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$GH_LOG"
exit 1
EOF
chmod +x "$stubs/gh"

stub_log="$tmp/stub.log"; gh_log="$tmp/gh.log"
ok_out='{"pr":null,"head_sha":"x","perspectives":["pr-test-analyzer","silent-failure-hunter"],"findings":[{"perspective":"pr-test-analyzer","title":"Missing edge test","detail":"Add a test for empty input","severity_label":"Critical Gap (8)","file":"pr.txt","line":2,"confidence":0.9},{"perspective":"silent-failure-hunter","title":"Swallowed error","detail":"The error is dropped","severity_label":"HIGH","file":"a.txt","line":null,"confidence":0.7}],"usage":null,"since":null,"agent":"agy","model":null,"definition_source":"builtin"}'
persp="pr-test-analyzer,silent-failure-hunter"

# run <env...> -- <args...>: run review-specialist in the repo; sets rc, out, err.
run() {
  local -a extra=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do extra+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  : >"$stub_log"; : >"$gh_log"
  out="$(cd "$repo" && env PATH="$stubs:$PATH" \
    REVIEW_SPECIALIST_AGENT_REVIEW_ONCE="$stubs/agent-review-once" \
    STUB_LOG="$stub_log" GH_LOG="$gh_log" STUB_OUT="$ok_out" "${extra[@]}" \
    "$bin" "$@" 2>"$tmp/err")"
  rc=$?
  err="$(cat "$tmp/err")"
}
# list: print the findings list of the repo.
# shellcheck disable=SC1090
list() { (cd "$repo" && . "$lib" && rl_list); }
reset_list() { rm -rf "$(cd "$repo" && git rev-parse --path-format=absolute --git-path dotrc-review)"; }

# --- local_range_diff_matches_git_diff: what reaches agent-review-once -------------
reset_list
run -- --base main --perspectives "$persp"
want_args="review --model heavy --base main --head $head_sha --perspectives $persp"
if [ "$rc" -eq 0 ] && [ "$(cat "$stub_log")" = "$want_args" ] && [ ! -s "$gh_log" ] \
   && jq -e '.range == "full" and .failed == [] and .fallback == []' <<<"$out" >/dev/null; then
  pass "local_range_diff_matches_git_diff: the range is passed as --base/--head (head = HEAD sha), no PR number, no gh"
else
  nope "local_range_diff_matches_git_diff args (rc=$rc out=$out log=$(cat "$stub_log") err=$err)"
fi

# --- items_added_unsorted --------------------------------------------------------
reset_list
run -- --base main --perspectives "$persp"
l="$(list)"
if [ "$rc" -eq 0 ] \
   && jq -e '.added == 2 and .ids == ["F1","F2"] and .agent == "agy" and .definition_source == "builtin" and .failure_reason == null' <<<"$out" >/dev/null \
   && jq -e '.items | length == 2
       and all(.[]; .state == "unsorted" and .severity == null and .pr == null)
       and .[0].sources == ["specialist:pr-test-analyzer"] and .[0].location == "pr.txt:2"
       and (.[0].summary | contains("Missing edge test") and contains("Add a test for empty input") and contains("Critical Gap (8)"))
       and .[1].sources == ["specialist:silent-failure-hunter"] and .[1].location == "a.txt"
       and (.[1].summary | contains("HIGH"))' <<<"$l" >/dev/null; then
  pass "items_added_unsorted: findings become unsorted items with source, location, summary and no severity"
else
  nope "items_added_unsorted (rc=$rc out=$out list=$l err=$err)"
fi
# A review with no findings adds nothing.
reset_list
run STUB_OUT='{"pr":null,"head_sha":"x","perspectives":["pr-test-analyzer"],"findings":[],"usage":null,"since":null,"agent":"claude","model":null,"definition_source":"plugin"}' \
  -- --base main --perspectives pr-test-analyzer
if [ "$rc" -eq 0 ] && jq -e '.added == 0 and .failed == []' <<<"$out" >/dev/null && [ "$(list | jq '.items | length')" = 0 ]; then
  pass "a review with no findings adds no item"
else
  nope "no findings (rc=$rc out=$out)"
fi

# --- since_limits_increment ------------------------------------------------------
reset_list
run -- --base main --since "$since_sha" --perspectives "$persp"
if [ "$rc" -eq 0 ] && [ "$(cat "$stub_log")" = "review --model heavy --base main --head $head_sha --since $since_sha --perspectives $persp" ] \
   && jq -e '.range == "increment"' <<<"$out" >/dev/null; then
  pass "since_limits_increment: --since is passed on when an increment can be made"
else
  nope "since_limits_increment pass-through (rc=$rc out=$out log=$(cat "$stub_log") err=$err)"
fi
# The increment is what a failed review leaves for the fallback to read.
run STUB_FAIL=1 -- --base main --since "$since_sha" --perspectives "$persp"
inc_diff="$(jq -r '.fallback[0].diff // empty' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$inc_diff" ] && grep -q '^+pr2$' "$inc_diff" \
   && ! grep -q 'base_only\|^+pr1$' "$inc_diff"; then
  pass "since_limits_increment: the fallback diff is only what was added after --since (base update dropped)"
else
  nope "since_limits_increment diff (rc=$rc out=$out)"
fi
# A commit that is not an ancestor: the whole range, with the reason.
run -- --base main --since "$orphan_sha" --perspectives "$persp"
if [ "$rc" -eq 0 ] && jq -e '.range == "full" and (.range_reason | contains("whole range"))' <<<"$out" >/dev/null \
   && ! grep -q -- '--since' "$stub_log" && [ -s "$stub_log" ]; then
  pass "since_limits_increment: an increment that cannot be made falls back to the whole range and says why"
else
  nope "since_limits_increment orphan (rc=$rc out=$out log=$(cat "$stub_log") err=$err)"
fi
# An empty increment: no review is run.
reset_list
run -- --base main --since "$head_sha" --perspectives "$persp"
if [ "$rc" -eq 0 ] && [ ! -s "$stub_log" ] \
   && jq -e '.range == "skipped" and .added == 0 and .failed == [] and .fallback == []' <<<"$out" >/dev/null; then
  pass "since_limits_increment: an empty increment skips the review"
else
  nope "since_limits_increment empty (rc=$rc out=$out log=$(cat "$stub_log"))"
fi
# An empty whole range: no review either.
run -- --base feat/x --perspectives "$persp"
if [ "$rc" -eq 0 ] && [ ! -s "$stub_log" ] && jq -e '.range == "skipped"' <<<"$out" >/dev/null; then
  pass "an empty whole range skips the review"
else
  nope "empty range (rc=$rc out=$out log=$(cat "$stub_log"))"
fi

# --- three-dot, not two-dot, against a base that moved on ------------------------
run STUB_FAIL=1 -- --base side --perspectives "$persp"
fb_diff="$(jq -r '.fallback[0].diff // empty' <<<"$out")"
if [ "$rc" -eq 0 ] && [ -f "$fb_diff" ] && [ "$(cat "$fb_diff")" = "$(git -C "$repo" diff side...HEAD)" ] \
   && ! grep -q 'side.txt' "$fb_diff"; then
  pass "local_range_diff_matches_git_diff: against a base that moved on, the diff is git diff <base>...HEAD"
else
  nope "three-dot diff (rc=$rc out=$out)"
fi

# --- failed_perspective_falls_back -----------------------------------------------
reset_list
run STUB_FAIL=1 -- --base main --perspectives "$persp"
want_diff="$(git -C "$repo" diff main...HEAD)"
fb_diff="$(jq -r '.fallback[0].diff // empty' <<<"$out")"
out_a="$(jq -r '.fallback[0].output // empty' <<<"$out")"
out_b="$(jq -r '.fallback[1].output // empty' <<<"$out")"
if [ "$rc" -eq 0 ] && jq -e '.added == 0 and .failed == ["pr-test-analyzer","silent-failure-hunter"]
      and (.fallback | length == 2) and .fallback[0].perspective == "pr-test-analyzer"
      and .fallback[1].perspective == "silent-failure-hunter"
      and (.failure_reason | contains("quota"))' <<<"$out" >/dev/null \
   && [ "$(cat "$fb_diff")" = "$want_diff" ] && [ -n "$out_a" ] && [ "$out_a" != "$out_b" ] \
   && [[ "$out_a" == /tmp/* ]] && [ -d "$(dirname "$out_a")" ] && [ "$(list | jq '.items | length')" = 0 ]; then
  pass "failed_perspective_falls_back: failed perspectives get a diff (= git diff <base>...HEAD) and an output path; nothing added yet"
else
  nope "failed_perspective_falls_back run (rc=$rc out=$out)"
fi
# fallback-done: a valid file is added; a broken one, a missing one and one
# outside the temp roots are dropped and the run goes on.
echo '[{"perspective":"pr-test-analyzer","title":"T","detail":"D","severity_label":"CRITICAL","file":"pr.txt","line":1,"confidence":0.5}]' >"$out_a"
echo 'not json' >"$out_b"
out_c="$(dirname "$out_a")/missing.findings.json"
out_d="$outside/outside.findings.json"
echo '[{"perspective":"pr-test-analyzer","title":"X","detail":"Y","severity_label":"LOW","file":"a.txt","line":3,"confidence":0.5}]' >"$out_d"
fd_out="$(cd "$repo" && env PATH="$stubs:$PATH" "$bin" fallback-done "$out_a" "$out_b" "$out_c" "$out_d" 2>"$tmp/err")"; fd_rc=$?
if [ "$fd_rc" -eq 0 ] \
   && jq -e '.added == 1 and (.dropped | length == 3)' <<<"$fd_out" >/dev/null \
   && list | jq -e '.items | length == 1 and .[0].state == "unsorted" and .[0].sources == ["specialist:pr-test-analyzer"]
        and .[0].location == "pr.txt:1" and (.[0].summary | contains("CRITICAL") and contains("T") and contains("D"))' >/dev/null; then
  pass "failed_perspective_falls_back: fallback-done adds the valid findings and drops a missing, broken or out-of-root file"
else
  nope "failed_perspective_falls_back fallback-done (rc=$fd_rc out=$fd_out list=$(list | tr -d '\n'))"
fi
# A subagent that found nothing writes [] and adds nothing.
echo '[]' >"$out_a"
fd_out="$(cd "$repo" && "$bin" fallback-done "$out_a" 2>/dev/null)"
if jq -e '.added == 0 and .dropped == []' <<<"$fd_out" >/dev/null; then
  pass "fallback-done accepts an empty findings array"
else
  nope "fallback-done empty array (out=$fd_out)"
fi
# Findings that are a JSON array but do not fit the schema are dropped, not added.
reset_list
bad_dir="$(mktemp -d)"
echo '[{"perspective":"code-reviewer","title":"T","detail":"D"}]' >"$bad_dir/persp.json"
echo '[{"perspective":"pr-test-analyzer","title":7,"detail":"D"}]' >"$bad_dir/title.json"
echo '[{"perspective":"pr-test-analyzer","title":"T","detail":"D","line":"3"}]' >"$bad_dir/line.json"
echo '{"perspective":"pr-test-analyzer","title":"T","detail":"D"}' >"$bad_dir/object.json"
fd_out="$(cd "$repo" && "$bin" fallback-done "$bad_dir/persp.json" "$bad_dir/title.json" "$bad_dir/line.json" "$bad_dir/object.json" 2>/dev/null)"; fd_rc=$?
rm -rf "$bad_dir"
if [ "$fd_rc" -eq 0 ] && jq -e '.added == 0 and (.dropped | length == 4) and all(.dropped[]; .reason == "not a JSON array of findings")' <<<"$fd_out" >/dev/null \
   && [ "$(list | jq '.items | length')" = 0 ]; then
  pass "fallback-done drops findings that do not fit the schema (perspective, title, line)"
else
  nope "fallback-done schema (rc=$fd_rc out=$fd_out)"
fi
# A file holding two JSON values is dropped as a whole (validation and reading
# must see the same value), and the run still ends with exit 0.
reset_list
two_dir="$(mktemp -d)"
good='[{"perspective":"pr-test-analyzer","title":"T","detail":"D"}]'
printf '%s\n%s\n' 'not an array' "$good" >"$two_dir/bad-then-good.json"
printf '%s\n%s\n' "$good" "$good" >"$two_dir/good-then-good.json"
fd_out="$(cd "$repo" && "$bin" fallback-done "$two_dir/bad-then-good.json" "$two_dir/good-then-good.json" 2>/dev/null)"; fd_rc=$?
rm -rf "$two_dir"
if [ "$fd_rc" -eq 0 ] && jq -e '.added == 0 and (.dropped | length == 2)' <<<"$fd_out" >/dev/null \
   && [ "$(list | jq '.items | length')" = 0 ]; then
  pass "fallback-done drops a file with two JSON values and still exits 0"
else
  nope "fallback-done two values (rc=$fd_rc out=$fd_out)"
fi
# --new-dir failing: the review still runs on the whole range, with the reason; an
# empty range is told apart with `git diff --quiet` (no diff file to look at).
nd="$tmp/stubs-nodir"; mkdir -p "$nd"
cat >"$nd/agent-review-once" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
  --new-dir) echo "agent-review-once: no writable scratch root" >&2; exit 1 ;;
  review) printf '%s\n' "\$*" >>"\$STUB_LOG"; printf '%s\n' "\$STUB_OUT"; exit 0 ;;
esac
echo "unexpected stub args: \$*" >&2
exit 1
EOF
chmod +x "$nd/agent-review-once"
reset_list
run REVIEW_SPECIALIST_AGENT_REVIEW_ONCE="$nd/agent-review-once" -- --base main --perspectives "$persp"
if [ "$rc" -eq 0 ] && jq -e '.range == "full" and (.range_reason | contains("no scratch dir")) and .added == 2' <<<"$out" >/dev/null; then
  pass "new_dir_failure: the range is reviewed whole and the reason says there was no scratch dir"
else
  nope "new_dir_failure non-empty (rc=$rc out=$out err=$err)"
fi
run REVIEW_SPECIALIST_AGENT_REVIEW_ONCE="$nd/agent-review-once" -- --base feat/x --perspectives "$persp"
if [ "$rc" -eq 0 ] && [ ! -s "$stub_log" ] && jq -e '.range == "skipped" and (.range_reason | contains("is empty"))' <<<"$out" >/dev/null; then
  pass "new_dir_failure: an empty range is still skipped (git diff --quiet)"
else
  nope "new_dir_failure empty (rc=$rc out=$out log=$(cat "$stub_log") err=$err)"
fi
# Output that is not the review JSON counts as a failed call too.
run STUB_OUT='{"unexpected":true}' -- --base main --perspectives "$persp"
if [ "$rc" -eq 0 ] && jq -e '.failed | length == 2' <<<"$out" >/dev/null; then
  pass "a review output that is not the review JSON is a failure and falls back"
else
  nope "bad review output (rc=$rc out=$out)"
fi

# --- usage errors --------------------------------------------------------------
bad=0
for args in \
  "--base main --perspectives code-reviewer" \
  "--base main --perspectives code-simplifier" \
  "--base main --perspectives pr-test-analyzer,code-reviewer" \
  "--base main --perspectives unknown" \
  "--base main --perspectives pr-test-analyzer,pr-test-analyzer" \
  "--base main --perspectives pr-test-analyzer," \
  "--base -x --perspectives pr-test-analyzer" \
  "--base no-such-ref --perspectives pr-test-analyzer" \
  "--base main --since zzz --perspectives pr-test-analyzer" \
  "--perspectives pr-test-analyzer" \
  "--base main" \
  "fallback-done"; do
  # shellcheck disable=SC2086
  run -- $args
  if [ "$rc" -eq 0 ] || [ -n "$out" ] || [ -s "$stub_log" ]; then
    nope "usage error expected for '$args' (rc=$rc out=$out)"; bad=1
  fi
done
[ "$bad" = 0 ] && pass "usage errors exit non-0 with empty stdout and never run a review"

# Source hygiene: the script knows no bot by name.
if rg -qi 'copilot|coderabbit' "$bin"; then nope "review-specialist names a bot"; else pass "review-specialist names no bot"; fi

exit "$fail"
