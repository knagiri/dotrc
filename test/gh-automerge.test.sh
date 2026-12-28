#!/usr/bin/env bash
# Tests for bin/gh-automerge's checks before a merge call: reading the PR (exit 1
# when it cannot be read), the <SHA> head check (exit 6), the branch rules check
# (exit 7), the convergence check via review-merge-check (exit 8), and the head
# pin on both merge calls. The wrapper does not judge the PR's changes, so it
# must not read a diff, a file or the base tip either.
# gh and mise are PATH stubs; the gh stub never forwards to the real gh, and
# `pr merge` only appends its argv to a log. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
bindir="$here/../bin"
fail=0
RUN_ENV=()
RUN_ARGS=()  # extra arguments after the PR number (e.g. the head SHA)

work="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$work"' EXIT
stub="$work/stub"; mkdir -p "$stub"

# Scratch git repo on feature/foo so review-merge-check reads its PR convergence
# record without touching the real checkout's git dir.
repo="$work/repo"
git init -q -b main "$repo"
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
git -C "$repo" commit -q --allow-empty -m init
git -C "$repo" switch -q -c feature/foo

HEAD=2222222222222222222222222222222222222222

# gh stub.
# `pr view` serves both gh-automerge (`baseRefName,headRefOid` with `--jq`) and
# review-merge-check (`headRefOid,baseRefName,author,state,autoMergeRequest`
# without `--jq`), failing on any other --json field.
# `api repos/{owner}/{repo}/rules/branches/<baseRefName>?per_page=100` prints $GH_RULES (default: one
# pull_request rule with count 1 and dismiss true); GH_RULES_FAIL=1: the call fails. Only that exact
# endpoint for $GH_BASEREF exists; each call is appended to $GH_RULES_LOG.
# `api graphql` serves gh-pr-comments (invoked by review-merge-check), returning
# $GH_COMMENTS_REVIEWS (default []) or $GH_COMMENTS_COMMENTS (default []), and
# gh-list-threads (a reviewThreads query, also invoked by review-merge-check),
# returning $GH_THREADS (default []). `repo view` (gh-list-threads' owner/repo)
# prints a fixed owner and name.
# Any other `api` call (a diff, a file, a ref) is appended to $GH_OTHER_LOG and is a 404.
# `pr merge` appends its argv to $GH_MERGE_LOG and succeeds
# (one `[arg]` per line, so each call starts with `[pr]`).
cat >"$stub/gh" <<'STUB'
#!/usr/bin/env bash
[ -z "${GH_CALL_LOG:-}" ] || echo "$*" >>"$GH_CALL_LOG"
# GH_REPO_LOG: the GH_REPO each call sees ("unset" when it is not set)
[ -z "${GH_REPO_LOG:-}" ] || echo "${GH_REPO-unset}" >>"$GH_REPO_LOG"
DEFAULT_RULES='[{"type":"deletion"},{"type":"pull_request","parameters":{"required_approving_review_count":1,"dismiss_stale_reviews_on_push":true}},{"type":"required_status_checks"}]'
case "$1 $2" in
  "pr view")
    [ "${GH_VIEW_FAIL:-0}" = 1 ] && { echo "HTTP 500" >&2; exit 1; }
    fields=""; filter=""; shift 2
    while [ $# -gt 0 ]; do
      case "$1" in --json) fields="$2"; shift 2 ;; --jq) filter="$2"; shift 2 ;; *) shift ;; esac
    done
    if [ "$fields" = "headRefOid,baseRefName,author,state,autoMergeRequest" ] && [ -z "$filter" ]; then
      jq -n --arg b "${GH_CHECK_BASE-${GH_BASEREF-main}}" --arg h "${GH_CHECK_HEAD-$GH_HEAD}" \
        '{headRefOid:$h,baseRefName:$b,author:{login:"example-author"},state:"OPEN",autoMergeRequest:null}'
      exit 0
    fi
    for f in ${fields//,/ }; do
      case "$f" in baseRefName|headRefOid) ;; *) echo "gh stub: unknown --json field: $f" >&2; exit 1 ;; esac
    done
    json="$(jq -n --arg b "${GH_BASEREF-main}" --arg h "$GH_HEAD" '{baseRefName:$b,headRefOid:$h}')"
    out="$(jq -r "$filter" <<<"$json")" || exit 1
    echo "$out${GH_VIEW_EXTRA:+ $GH_VIEW_EXTRA}"
    exit 0 ;;
  "repo view") echo "example-org example-repo"; exit 0 ;;
  "pr merge")
    printf '[%s]\n' "$@" >>"$GH_MERGE_LOG"
    # GH_AUTO_CLEAN=1: refuse --auto the way GitHub does for a clean PR.
    if [ "${GH_AUTO_CLEAN:-0}" = 1 ] && [[ " $* " == *" --auto "* ]]; then
      echo "Pull request is in clean status" >&2; exit 1
    fi
    exit 0 ;;
esac
if [ "$1" = api ]; then
  case "$2" in
    graphql)
      [ -z "${GH_CHECK_LOG:-}" ] || echo "graphql" >>"$GH_CHECK_LOG"
      if [[ "$*" == *"reviewThreads("* ]]; then
        printf '%s\n' "${GH_THREADS-[]}"
      elif [[ "$*" == *"reviews("* ]]; then
        printf '%s\n' "${GH_COMMENTS_REVIEWS-[]}"
      else
        printf '%s\n' "${GH_COMMENTS_COMMENTS-[]}"
      fi
      exit 0 ;;
    repos/\{owner\}/\{repo\}/rules/branches/*)
      echo "$2" >>"$GH_RULES_LOG"
      [ "${GH_RULES_FAIL:-0}" = 1 ] && { echo "HTTP 500" >&2; exit 1; }
      [ "$2" = "repos/{owner}/{repo}/rules/branches/${GH_BASEREF-main}?per_page=100" ] \
        || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
      printf '%s\n' "${GH_RULES-$DEFAULT_RULES}"; exit 0 ;;
  esac
  echo "$*" >>"$GH_OTHER_LOG"
  echo "gh: Not Found (HTTP 404)" >&2; exit 1
fi
echo "gh stub: unexpected call: $*" >&2
exit 1
STUB
# Stands in for `mise exec -C <dir> -- <cmd>` so the real mise is never reached.
cat >"$stub/mise" <<'STUB'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
cd "${dir:-.}" && exec "$@"
STUB
chmod +x "$stub/gh" "$stub/mise"

set_pr_record() {  # set_pr_record <json>
  (cd "$repo" && . "$bindir/lib/review-list.sh" && printf '%s' "$1" | rl_write "$(rl_pr_record_path)")
}
clear_pr_record() {
  (cd "$repo" && . "$bindir/lib/review-list.sh" && rm -f "$(rl_pr_record_path)")
}

# ---- runner -----------------------------------------------------------------
run() {  # run <bindir> -> sets rc, out (stderr); logs in $work/{merges,rules,other}
  # RUN_ENV (an array of VAR=value) adds to the stub's environment for one check.
  local base=main e
  for e in "${RUN_ENV[@]}"; do
    case "$e" in GH_BASEREF=*) base="${e#GH_BASEREF=}" ;; esac
  done
  if [ "${NO_RECORD:-0}" = 1 ]; then
    clear_pr_record
  elif [ -n "${RECORD_JSON:-}" ]; then
    set_pr_record "$RECORD_JSON"
  else
    set_pr_record "$(jq -cn --arg h "$HEAD" --arg b "$base" '{pr:42,head:$h,base:$b,last_seen:null,approve_gate:"ok"}')"
  fi
  : >"$work/merges"; : >"$work/rules"; : >"$work/other"; : >"$work/check"
  out="$(cd "$repo" && env GH_RULES_LOG="$work/rules" GH_OTHER_LOG="$work/other" GH_CHECK_LOG="$work/check" \
    GH_HEAD="$HEAD" GH_MERGE_LOG="$work/merges" \
    "${RUN_ENV[@]}" PATH="$stub:$PATH" "$1/gh-automerge" 42 ${RUN_ARGS[@]+"${RUN_ARGS[@]}"} 2>&1 >/dev/null)"
  rc=$?
}
merged() { [ -s "$work/merges" ]; }

# passed <bindir>: merged once, with the head pinned, and nothing read but the PR and the rules
passed() {
  run "$1"
  [ "$rc" -eq 0 ] && merged && grep -qxF '[--auto]' "$work/merges" \
    && grep -qxF '[--match-head-commit]' "$work/merges" && grep -qxF "[$HEAD]" "$work/merges" \
    && [ ! -s "$work/other" ]
}
# refused1 <bindir> <stderr text>: exit 1, nothing merged, the rules not read
refused1() {
  run "$1"
  [ "$rc" -eq 1 ] && ! merged && [ ! -s "$work/rules" ] && grep -qF -- "$2" <<<"$out" \
    && grep -qF 'not merging' <<<"$out"
}

# The clean-status fallback (direct merge) must pin the head too: two merge
# calls, the second without --auto, each with --match-head-commit <head>.
check_fallback_pin() {
  RUN_ENV=(GH_AUTO_CLEAN=1); run "$1"; local r=0
  { [ "$rc" -eq 0 ] && [ "$(grep -cxF '[pr]' "$work/merges")" -eq 2 ] \
    && [ "$(grep -cxF '[--auto]' "$work/merges")" -eq 1 ] \
    && [ "$(grep -cxF '[--match-head-commit]' "$work/merges")" -eq 2 ] \
    && [ "$(grep -cxF "[$HEAD]" "$work/merges")" -eq 2 ]; } || r=1
  RUN_ENV=(); return $r
}
check_unrelated() { passed "$1"; }
check_view_fail() {
  RUN_ENV=(GH_VIEW_FAIL=1); refused1 "$1" "could not read the base branch and head commit"
  local r=$?; RUN_ENV=(); return $r
}
check_view_null() {
  RUN_ENV=(GH_HEAD=null); refused1 "$1" "unexpected head commit"
  local r=$?; RUN_ENV=(); return $r
}
# A third field (e.g. a --jq that still prints changedFiles) must refuse the read,
# not be silently dropped.
check_view_extra() {
  RUN_ENV=(GH_VIEW_EXTRA=1); refused1 "$1" "unexpected head commit"
  local r=$?; RUN_ENV=(); return $r
}
check_bad_branch() {
  RUN_ENV=(GH_BASEREF='a;b'); refused1 "$1" "unexpected base branch name"
  local r=$?; RUN_ENV=(); return $r
}

# ---- branch rules check (exit 7) and <SHA> (exit 6) -------------------------
pr_rule() {  # pr_rule <count json> <dismiss json> -> one pull_request rule
  printf '{"type":"pull_request","parameters":{"required_approving_review_count":%s,"dismiss_stale_reviews_on_push":%s}}' "$1" "$2"
}
# refused7 <bindir> <GH_RULES json> [stderr text]: exit 7, nothing merged
refused7() {
  RUN_ENV=(GH_RULES="$2"); run "$1"
  local r=0
  { [ "$rc" -eq 7 ] && ! merged && [ ! -s "$work/other" ] \
    && grep -qF 'left for a human' <<<"$out" && grep -qF -- "${3:-}" <<<"$out"; } || r=1
  RUN_ENV=(); return $r
}
passed_rules() { RUN_ENV=(GH_RULES="$2"); passed "$1"; local r=$?; RUN_ENV=(); return $r; }
check_rules_default() {
  passed "$1" && [ "$(cat "$work/rules")" = "repos/{owner}/{repo}/rules/branches/main?per_page=100" ]
}
check_rules_count0()   { refused7 "$1" "[$(pr_rule 0 true)]" 'required_approving_review_count=0'; }
check_rules_nodismiss() { refused7 "$1" "[$(pr_rule 1 false)]" 'dismiss_stale_reviews_on_push=false'; }
check_rules_norule()   { refused7 "$1" '[{"type":"deletion"}]'; }
check_rules_empty()    { refused7 "$1" '[]'; }
check_rules_strictest() {  # the strictest of several pull_request rules counts
  passed_rules "$1" "[$(pr_rule 0 false),$(pr_rule 1 true)]" && passed_rules "$1" "[$(pr_rule 1 true),$(pr_rule 0 false)]" \
    && passed_rules "$1" "[$(pr_rule 2 false),$(pr_rule 1 true)]"
}
check_rules_lax_combo() {  # no single rule is strict on both, and neither is the max: still refused
  refused7 "$1" "[$(pr_rule 0 true),$(pr_rule 0 false)]" && refused7 "$1" "[$(pr_rule 1 false),$(pr_rule 0 false)]" \
    && refused7 "$1" "[$(pr_rule 0 false),$(pr_rule 0 false)]"
}
check_rules_split() {  # count from one rule, dismiss from another: the strictest of each counts
  passed_rules "$1" "[$(pr_rule 1 false),$(pr_rule 0 true)]"
}
check_rules_fail() {
  RUN_ENV=(GH_RULES_FAIL=1); run "$1"; local r=0
  { [ "$rc" -eq 7 ] && ! merged && grep -qF 'could not read the rules' <<<"$out"; } || r=1
  RUN_ENV=(); return $r
}
check_rules_shape() {
  refused7 "$1" '{"type":"pull_request"}' && refused7 "$1" 'not json' 'well-formed' && refused7 "$1" '' \
    && refused7 "$1" '"x"' && refused7 "$1" '[1,"a",null]' \
    && refused7 "$1" '[{"type":"pull_request"}]' \
    && refused7 "$1" '[{"type":"pull_request","parameters":{"dismiss_stale_reviews_on_push":true}}]' \
    && refused7 "$1" '[{"type":"pull_request","parameters":{"required_approving_review_count":1}}]' \
    && refused7 "$1" '[{"type":"pull_request","parameters":null}]' \
    && refused7 "$1" "{\"a\":$(pr_rule 1 true)}"  # an object holding a good rule is still not an array
}
check_rules_types() {
  refused7 "$1" "[$(pr_rule '"1"' true)]" 'well-formed' && refused7 "$1" "[$(pr_rule 1.5 true)]" \
    && refused7 "$1" "[$(pr_rule null true)]" && refused7 "$1" "[$(pr_rule 1 '"true"')]" \
    && refused7 "$1" "[$(pr_rule 1 null)]" && refused7 "$1" "[$(pr_rule 1 1)]" \
    && refused7 "$1" "[$(pr_rule -1 true)]" \
    && refused7 "$1" "[$(pr_rule 1 true),$(pr_rule '"x"' true)]"  # one malformed rule among good ones
}
check_rules_100() {
  local pad=""; for _ in $(seq 1 99); do pad="$pad{\"type\":\"deletion\"},"; done
  refused7 "$1" "[${pad}$(pr_rule 1 true)]" || return 1  # 100 elements
  pad=""; for _ in $(seq 1 98); do pad="$pad{\"type\":\"deletion\"},"; done
  passed_rules "$1" "[${pad}$(pr_rule 1 true)]"
}
check_rules_bypass() {  # real rules/branches items carry no bypass field; an unexpected extra one changes nothing
  passed_rules "$1" "[$(pr_rule 1 true | sed 's/^{/{"current_user_can_bypass":"always",/')]" \
    && refused7 "$1" "[$(pr_rule 0 true | sed 's/^{/{"current_user_can_bypass":"never",/')]"
}
check_rules_slash() {  # the rules read uses the base branch name, a slash kept as it is
  RUN_ENV=(GH_BASEREF=feature/foo); passed "$1" \
    && [ "$(cat "$work/rules")" = "repos/{owner}/{repo}/rules/branches/feature/foo?per_page=100" ]
  local r=$?; RUN_ENV=(); return $r
}
check_sha_equal() {
  RUN_ARGS=("$HEAD"); passed "$1" && grep -qxF "[$HEAD]" "$work/merges"
  local r=$?; RUN_ARGS=(); return $r
}
check_sha_diff() {
  RUN_ARGS=("$(printf '%040d' 0 | tr 0 a)"); run "$1"; local r=0
  { [ "$rc" -eq 6 ] && ! merged && [ ! -s "$work/rules" ] \
    && grep -qF 'not the given' <<<"$out"; } || r=1
  RUN_ARGS=(); return $r
}
check_sha_lax_rules() {  # <SHA> does not relax the rules check
  RUN_ARGS=("$HEAD"); RUN_ENV=(GH_RULES="[$(pr_rule 0 false)]"); run "$1"; local r=0
  { [ "$rc" -eq 7 ] && ! merged; } || r=1
  RUN_ARGS=(); RUN_ENV=(); return $r
}
check_sha_bad() {  # rejected before any gh call (the stub would log a rules call)
  local a
  for a in "${HEAD:0:39}" "${HEAD}a" "--admin" "$(printf '%040d' 0 | tr 0 A)" "$(printf '%040d' 0 | tr 0 g)"; do
    RUN_ARGS=("$a"); run "$1"
    { [ "$rc" -eq 1 ] && ! merged && [ ! -s "$work/rules" ]; } || { RUN_ARGS=(); return 1; }
  done
  RUN_ARGS=(); return 0
}
check_disable_extra() {  # --disable takes exactly one argument; rejected before any gh call
  : >"$work/calls"; : >"$work/rules"; : >"$work/merges"
  out="$(cd "$repo" && env GH_CALL_LOG="$work/calls" GH_RULES_LOG="$work/rules" GH_MERGE_LOG="$work/merges" PATH="$stub:$PATH" \
    "$1/gh-automerge" --disable 42 "$HEAD" 2>&1 >/dev/null)"
  rc=$?
  [ "$rc" -eq 1 ] && [ ! -s "$work/calls" ] && ! merged
}

# ---- convergence check (exit 8) ---------------------------------------------
check_automerge_calls_check_first() {
  # 1. Missing convergence record -> exit 8, nothing merged.
  NO_RECORD=1 run "$1"; local r1=$rc m1=0; merged && m1=1
  # 2. Late comment moves last_seen -> exit 8, nothing merged.
  RUN_ENV=(GH_COMMENTS_COMMENTS='[{"id":"C1","author":{"login":"example-bot","type":"Bot"},"body":"late","createdAt":"2026-01-01T00:00:30Z","updatedAt":"2026-01-01T00:00:30Z"}]')
  NO_RECORD=0 run "$1"; local r2=$rc m2=0; merged && m2=1
  # 3. Plain approval after record -> still passes (last_seen excludes plain approvals).
  RUN_ENV=(GH_COMMENTS_REVIEWS='[{"id":"R1","author":{"login":"example-approver","type":"Bot"},"state":"APPROVED","body":"ok","commit":"'"$HEAD"'","commentCount":0,"submittedAt":"2026-01-01T00:00:30Z","updatedAt":"2026-01-01T00:00:30Z"}]')
  NO_RECORD=0 run "$1"; local r3=$rc m3=0; merged && m3=1
  RUN_ENV=()
  [ "$r1" -eq 8 ] && [ "$m1" -eq 0 ] && [ "$r2" -eq 8 ] && [ "$m2" -eq 0 ] \
    && [ "$r3" -eq 0 ] && [ "$m3" -eq 1 ] && [ -s "$work/check" ]
}
check_check_head_mismatch() {
  # Head moved between gh-automerge's pr view and review-merge-check (with a
  # record matching the new head): gh-automerge must still refuse with exit 8.
  local h2=3333333333333333333333333333333333333333
  RECORD_JSON="$(jq -cn --arg h "$h2" '{pr:42,head:$h,base:"main",last_seen:null,approve_gate:"ok"}')"
  RUN_ENV=(GH_CHECK_HEAD="$h2")
  run "$1"; local r=$rc m=0; merged && m=1
  RECORD_JSON=""; RUN_ENV=()
  [ "$r" -eq 8 ] && [ "$m" -eq 0 ] && grep -qF 'does not match' <<<"$out"
}
check_check_base_mismatch() {
  # Base changed between gh-automerge's pr view and review-merge-check (with a
  # record matching the new base): gh-automerge must still refuse with exit 8.
  RECORD_JSON="$(jq -cn --arg h "$HEAD" '{pr:42,head:$h,base:"other",last_seen:null,approve_gate:"ok"}')"
  RUN_ENV=(GH_CHECK_BASE="other")
  run "$1"; local r=$rc m=0; merged && m=1
  RECORD_JSON=""; RUN_ENV=()
  [ "$r" -eq 8 ] && [ "$m" -eq 0 ] && grep -qF 'review-merge-check base' <<<"$out" && grep -qF 'does not match' <<<"$out"
}
check_check_bad_output() {
  # review-merge-check exits 0 with non-JSON, missing/non-string .head or .base,
  # or empty .head: gh-automerge must refuse with exit 8 and merge nothing.
  local wrap="$work/wrap-bad-check" payload m
  rm -rf "$wrap"; mkdir -p "$wrap"; cp -a "$1/." "$wrap/"
  cat >"$wrap/review-merge-check" <<'FAKE'
#!/usr/bin/env bash
printf '%s\n' "$FAKE_CHECK_OUT"
exit 0
FAKE
  chmod +x "$wrap/review-merge-check"
  for payload in 'not json' '{"base":"main"}' '{"head":null,"base":"main"}' '{"head":123,"base":"main"}' "{\"head\":\"$HEAD\"}" "{\"head\":\"$HEAD\",\"base\":null}" "{\"head\":\"$HEAD\",\"base\":123}" "{\"head\":\"$HEAD\",\"base\":\"main\"}{\"head\":\"$HEAD\",\"base\":\"main\"}"; do
    RUN_ENV=(FAKE_CHECK_OUT="$payload")
    run "$wrap"; m=0; merged && m=1
    RUN_ENV=()
    [ "$rc" -eq 8 ] && [ "$m" -eq 0 ] && grep -qF 'cannot parse review-merge-check output' <<<"$out" || return 1
  done
  RUN_ENV=(FAKE_CHECK_OUT='{"head":"","base":"main"}')
  run "$wrap"; m=0; merged && m=1
  RUN_ENV=()
  [ "$rc" -eq 8 ] && [ "$m" -eq 0 ]
}
check_human_thread() {
  # A person's unresolved thread (already part of the record's last_seen) -> exit 8, nothing merged.
  RUN_ENV=(GH_THREADS='[{"id":"T1","isResolved":false,"isOutdated":false,"comments":{"nodes":[{"author":{"login":"example-person","__typename":"User"},"body":"x","path":"a","line":1}]}}]')
  run "$1"; local r=$rc m=0; merged && m=1
  RUN_ENV=()
  [ "$r" -eq 8 ] && [ "$m" -eq 0 ]
}
check_wrapper_dir_pinned() {
  # A caller-supplied REVIEW_WRAPPER_DIR with a fake gh-pr-comments returning
  # empty comments (and a gh-list-threads returning no thread) must not bypass
  # the real late comment.
  local fake="$work/fake-wrappers"; mkdir -p "$fake"
  printf '#!/usr/bin/env bash\necho '\''{"reviews":[],"comments":[]}'\''\n' >"$fake/gh-pr-comments"
  printf '#!/usr/bin/env bash\necho '\''[]'\''\n' >"$fake/gh-list-threads"
  chmod +x "$fake/gh-pr-comments" "$fake/gh-list-threads"
  RUN_ENV=(REVIEW_WRAPPER_DIR="$fake"
    GH_COMMENTS_COMMENTS='[{"id":"C1","author":{"login":"example-bot","type":"Bot"},"body":"late","createdAt":"2026-01-01T00:00:30Z","updatedAt":"2026-01-01T00:00:30Z"}]')
  run "$1"; local r=$rc m=0; merged && m=1
  RUN_ENV=()
  [ "$r" -eq 8 ] && [ "$m" -eq 0 ]
}

# Control: the gh the wrapper reaches is the stub, and the merge call lands in
# its log (so the mutants below cannot reach a real merge).
if [ "$(PATH="$stub:$PATH" command -v gh)" = "$stub/gh" ] && check_unrelated "$bindir"; then
  echo "ok: control: gh resolves to the stub and the merge call is captured by it"
else echo "FAIL: control: gh=$(PATH="$stub:$PATH" command -v gh) rc=$rc out=$out"; fail=1; fi

# A GH_REPO of another repo in the caller's env reaches none of the gh calls
# (gh would take it as -R and read, then merge, that repo's PR #42).
check_ghrepo() {
  : >"$work/repos"
  RUN_ENV=(GH_REPO=example-owner/other-repo GH_REPO_LOG="$work/repos"); passed "$1"; local r=$?
  RUN_ENV=()
  [ "$r" -eq 0 ] && [ "$(wc -l <"$work/repos")" -ge 3 ] && ! grep -qvx unset "$work/repos"
}

for c in unrelated ghrepo fallback_pin view_fail view_null view_extra bad_branch \
  rules_default rules_count0 rules_nodismiss rules_norule rules_empty rules_strictest rules_lax_combo rules_split \
  rules_fail rules_shape rules_types rules_100 rules_bypass rules_slash \
  sha_equal sha_diff sha_lax_rules sha_bad disable_extra \
  automerge_calls_check_first check_head_mismatch check_base_mismatch check_bad_output wrapper_dir_pinned human_thread; do
  if "check_$c" "$bindir"; then echo "ok: gh-automerge: $c"
  else echo "FAIL: gh-automerge: $c rc=$rc out=$out merges=$(cat "$work/merges")"; fail=1; fi
done

# ---- discrimination (evidence-over-guesswork §4) ----------------------------
# Each check is broken one at a time and the case covering it must fail.
# mutate_file (test/lib/mutate.sh) refuses a sed that failed, matched nothing or
# emptied the file. The whole bin/ is copied so the mutant sources the real libs.
mutant() {  # mutant <name> <check fn> <sed expression>...
  local name="$1" check="$2" d="$work/mutant-$1" target=gh-automerge; shift 2
  local args=() e
  for e in "$@"; do args+=(-e "$e"); done
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/." "$d/"
  if ! mutate_file "$bindir/$target" "$d/$target" "${args[@]}"; then
    echo "FAIL: mutant '$name': $mutate_err"; fail=1
  elif ! bash -n "$d/$target" 2>/dev/null; then
    echo "FAIL: mutant '$name' does not parse; it would be caught for the wrong reason"; fail=1
  elif ! "$check" "$d"; then echo "ok: mutant '$name' is caught by $check"
  else echo "FAIL: mutant '$name' still passes $check"; fail=1; fi
}
mutant nopin check_unrelated 's/ --match-head-commit "\$head_oid" "\$pr" 2>/ "$pr" 2>/'
mutant nopin_fallback check_fallback_pin 's/^gh_mise pr merge --merge --match-head-commit "\$head_oid" "\$pr"$/gh_mise pr merge --merge "$pr"/'
mutant noviewfail check_view_fail 's/|| read_refuse "could not read the base branch and head commit/|| true "could not read the base branch and head commit/'
mutant nooid check_view_null 's/^\[\[ "\${head_oid:-}" =~ .* \\$/true \\/'
mutant badquery check_unrelated 's/\\(\.headRefOid)/\\(.headRefName)/'
mutant noextra check_view_extra 's/ \&\& -z "\${extra:-}" \]\]/ ]]/'
mutant nobranch_check check_bad_branch 's/^\[\[ "\${base_ref:-}" =~ .* \\$/true \\/'
mutant readexit7 check_view_fail 's/^  exit 1$/  exit 7/'
# `passed` sees a read of anything but the PR and the rules (the control for the
# wrapper not judging the changes).
mutant readsdiff check_unrelated 's/^rc=0$/gh_mise api "repos\/{owner}\/{repo}\/compare\/x...y" >\/dev\/null 2>\&1 || true; rc=0/'

# ---- mutants for the branch rules check and <SHA> ---------------------------
mutant norulesfail check_rules_fail 's/|| rules_refuse "could not read the rules of base branch/|| true "could not read the rules of base branch/'
mutant nocountcheck check_rules_count0 's/^{ \[ "\$rules_count" -ge 1 \] \&\& /{ true \&\& /'
mutant nodismisscheck check_rules_nodismiss 's/ \&\& \[ "\$rules_dismiss" = true \]; }/; }/'
mutant countge0 check_rules_count0 's/\[ "\$rules_count" -ge 1 \]/[ "$rules_count" -ge 0 ]/'
mutant nomax check_rules_strictest 's/\[\$p\[\]\.parameters\.required_approving_review_count\] | max/[$p[0].parameters.required_approving_review_count] | max/'
mutant noany check_rules_split 's/\[\$p\[\]\.parameters\.dismiss_stale_reviews_on_push\] | any/[$p[0].parameters.dismiss_stale_reviews_on_push] | any/'
mutant minnotmax check_rules_strictest 's/\] | max)/] | min)/'
mutant noarraycheck check_rules_shape 's/if (type != "array") or (length >= 100) then empty/if (length >= 100) then empty/'
mutant no100check check_rules_100 's/ or (length >= 100)//'
mutant nonorule check_rules_norule 's/if (\$p | length) == 0 then empty/if (\$p | length) == 0 then "1 true"/'
mutant noboolcheck check_rules_types 's/ == "boolean"/ != "x"/'
mutant nonumcheck check_rules_types 's/ | type == "number"/ | type != "x"/'
mutant rulesexit1 check_rules_count0 's/^  exit 7$/  exit 1/'
mutant rulesbase check_rules_slash 's#rules/branches/\$base_ref?#rules/branches/main?#'
mutant noshaeq check_sha_diff 's/\[ "\$head_oid" != "\$want_sha" \]/false/'
mutant shalaxrules check_sha_lax_rules 's/^{ \[ "\$rules_count" -ge 1 \]/[ -n "$want_sha" ] || { [ "$rules_count" -ge 1 ]/'
mutant norulesguard check_rules_shape 's/^\[\[ "\$rules_seen" =~ .* \\$/true \\/'
mutant shaexit1 check_sha_diff 's/^  exit 6$/  exit 1/'
mutant shaignored check_sha_diff 's/^  want_sha="\$2"$/  :/'
mutant noshacheck check_sha_bad 's/\[\[ ! "\$2" =~ \^\[0-9a-f\]{40}\$ \]\]/false/'
mutant disableextra check_disable_extra 's/--disable) disable=1; shift; \[ \$# -eq 1 \] || usage 1 ;;/--disable) disable=1; shift ;;/'
mutant nocheck check_automerge_calls_check_first 's/^if \[ "\$check_rc" -ne 0 \]; then$/if false; then/'
mutant checkhead check_check_head_mismatch 's/^if \[ "\$check_head" != "\$head_oid" \]; then$/if false; then/'
mutant checkhead_nonempty check_check_bad_output 's/^if \[ "\$check_head" != "\$head_oid" \]; then$/if [ -n "$check_head" ] \&\& [ "$check_head" != "$head_oid" ]; then/'
mutant checkbadout check_check_bad_output 's/check_head="\$(jq -esr '\''if length == 1 and (\.\[0\] | type == "object") then \.\[0\]\.head | strings else error("expected one object") end'\''/check_head="$(jq -r '\''.head \/\/ ""'\''/'
mutant checkbase_strings check_check_bad_output 's/\.\[0\]\.base | strings/.[0].base \/\/ error("missing")/'
mutant checkbase check_check_base_mismatch 's/^if \[ "\$check_base" != "\$base_ref" \]; then$/if false; then/'
mutant pinwrapper check_wrapper_dir_pinned 's/REVIEW_WRAPPER_DIR="\$here" "\$here\/review-merge-check"/"$here\/review-merge-check"/'
# GH_REPO is dropped in gh_mise (bin/lib/gh-mise.sh), so that is what is mutated.
d="$work/mutant-keeprepo"; rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/." "$d/"
if ! mutate_file "$bindir/lib/gh-mise.sh" "$d/lib/gh-mise.sh" 's/^    unset GH_REPO$/    :/'; then
  echo "FAIL: mutant 'keeprepo': $mutate_err"; fail=1
elif ! check_ghrepo "$d"; then echo "ok: mutant 'keeprepo' (gh-mise.sh) is caught by check_ghrepo"
else echo "FAIL: mutant 'keeprepo' (gh-mise.sh) still passes check_ghrepo"; fail=1; fi

exit "$fail"
