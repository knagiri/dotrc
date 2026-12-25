#!/usr/bin/env bash
# Functional tests for the gh wrappers. A gh stub records its argv (one element
# per bracketed line) so we assert each wrapper issues exactly the intended gh
# command -- and, for gh-automerge, that no extra flags (e.g. --admin) leak
# through. No test framework; run with bash.
#
# Every wrapper now reaches gh through `mise exec -C <repo root> -- gh`
# (bin/lib/gh-mise.sh), so each stub directory also carries a mise stub that
# re-runs the command after `--`. Without it these tests would fall through to
# the real mise on PATH, which is both slower and not hermetic. The mise stub
# records into MISE_ARGS_FILE rather than GH_ARGS_FILE because the gh stubs
# below truncate the latter on entry; only the mise-plumbing section at the end
# sets it.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
bindir="$here/../bin"
fail=0

stubdir="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$stubdir"' EXIT
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
: >"$GH_ARGS_FILE"
printf '[%s]\n' "$@" >>"$GH_ARGS_FILE"
# Where gh was run matters now that the wrappers move its cwd to the repo root;
# only the mise-plumbing section sets GH_PWD_FILE, so nothing else is affected.
[ -z "${GH_PWD_FILE:-}" ] || pwd -P >"$GH_PWD_FILE"
# The token gh would authenticate with; only the real-mise case sets GH_TOKEN_FILE.
[ -z "${GH_TOKEN_FILE:-}" ] || printf '%s\n' "${GH_TOKEN:-}" >"$GH_TOKEN_FILE"
STUB
chmod +x "$stubdir/gh"

# Stands in for `mise exec -C <dir> -- <cmd> [args...]`: records its own argv
# under a `mise:` prefix, followed by the MISE_ENV it was called with, then runs
# the command in <dir> exactly as mise does.
# Installed into every stub directory so no test reaches the real mise.
install_mise_stub() {  # install_mise_stub <dir>
  cat >"$1/mise" <<'STUB'
#!/usr/bin/env bash
[ -z "${MISE_ARGS_FILE:-}" ] || printf '[mise:%s]\n' "$@" "MISE_ENV=${MISE_ENV:-}" >>"$MISE_ARGS_FILE"
dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    -C) dir="$2"; shift 2 ;;
    --) shift; break ;;
    *)  shift ;;
  esac
done
cd "${dir:-.}" && exec "$@"
STUB
  chmod +x "$1/mise"
}
install_mise_stub "$stubdir"

# gh-automerge: missing / non-numeric arg fail.
PATH="$stubdir:$PATH" "$bindir/gh-automerge" >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-automerge missing arg fails" || { echo "FAIL: gh-automerge missing arg"; fail=1; }
PATH="$stubdir:$PATH" "$bindir/gh-automerge" 1a >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-automerge non-numeric fails" || { echo "FAIL: gh-automerge non-numeric"; fail=1; }
PATH="$stubdir:$PATH" "$bindir/gh-automerge" 42 --admin >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-automerge rejects extra flag arg" || { echo "FAIL: gh-automerge extra flag"; fail=1; }

# gh-automerge clean-status fallback. A second stub, kept under $stubdir so the
# existing trap cleans it up: it appends (rather than truncates) so both gh
# calls of one run are visible in one argv log, and fails the `--auto` call with
# whatever GH_AUTO_FAIL_MSG says. GitHub refuses enablePullRequestAutoMerge on a
# CLEAN pull request ("Pull request is in clean status"), which a repo with no
# CI workflows hits almost immediately -- so that one refusal, and only it, must
# fall through to a direct merge.
#
# gh-automerge reads the PR, its base branch's rules, and its convergence record
# (via review-merge-check, see test/gh-automerge.test.sh) before merging, so the
# stub answers `pr view` for both callers, `api graphql` (gh-pr-comments) with
# an empty list, and the rules (`api .../rules/branches/...`) with one strict
# pull_request rule; only `pr merge` calls are logged.
amdir="$stubdir/am"; mkdir -p "$amdir"
cat >"$amdir/gh" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view")
    fields=""; filter=""; shift 2
    while [ $# -gt 0 ]; do
      case "$1" in --json) fields="$2"; shift 2 ;; --jq) filter="$2"; shift 2 ;; *) shift ;; esac
    done
    if [ "$fields" = "headRefOid,baseRefName,author,state,autoMergeRequest" ] && [ -z "$filter" ]; then
      printf '{"headRefOid":"%s","baseRefName":"main","author":{"login":"example-author"},"state":"OPEN","autoMergeRequest":null}\n' \
        "$(printf 'c%.0s' {1..40} | tr c a)"
      exit 0
    fi
    echo "main $(printf 'c%.0s' {1..40})" | tr c a
    exit 0 ;;
  "api graphql")
    echo '[]'
    exit 0 ;;
  "api repos/{owner}/{repo}/rules/branches/"*) echo '[{"type":"pull_request","parameters":{"required_approving_review_count":1,"dismiss_stale_reviews_on_push":true}}]'; exit 0 ;;
esac
printf '[%s]\n' "$@" >>"$GH_ARGS_FILE"
case "$*" in
  *--auto*)
    [ -n "${GH_AUTO_FAIL_MSG:-}" ] || exit 0
    echo "$GH_AUTO_FAIL_MSG" >&2
    exit "${GH_AUTO_FAIL_RC:-1}" ;;
esac
exit 0
STUB
chmod +x "$amdir/gh"
install_mise_stub "$amdir"

# Scratch git repo on feature/foo so review-merge-check reads its PR convergence
# record without touching the real checkout's git dir.
amrepo="$stubdir/am-repo"
git init -q -b main "$amrepo"
git -C "$amrepo" config user.name test
git -C "$amrepo" config user.email test@example.com
git -C "$amrepo" commit -q --allow-empty -m init
git -C "$amrepo" switch -q -c feature/foo
amhead="$(printf 'c%.0s' {1..40} | tr c a)"
(cd "$amrepo" && . "$bindir/lib/review-list.sh" \
  && printf '{"pr":42,"head":"%s","base":"main","last_seen":null,"approve_gate":"ok"}' "$amhead" \
  | rl_write "$(rl_pr_record_path)")

amrun() {  # $1 = --auto failure message ("" = succeed), $2 = its exit code
  : >"$amdir/args"
  (cd "$amrepo" && env GH_ARGS_FILE="$amdir/args" GH_AUTO_FAIL_MSG="$1" GH_AUTO_FAIL_RC="${2:-1}" \
    PATH="$amdir:$PATH" "$bindir/gh-automerge" 42)
}
amcount() { grep -cxF "$1" "$amdir/args"; }  # occurrences of one argv element

# gh-automerge: numeric PR issues `gh pr merge --auto --merge --match-head-commit <head> <PR>`,
# no --admin.
amrun '' >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] \
  && grep -qxF '[pr]' "$amdir/args" && grep -qxF '[merge]' "$amdir/args" \
  && grep -qxF '[--auto]' "$amdir/args" && grep -qxF '[--merge]' "$amdir/args" \
  && grep -qxF '[42]' "$amdir/args" && grep -qxF '[--match-head-commit]' "$amdir/args" \
  && ! grep -qxF '[--admin]' "$amdir/args"; then
  echo "ok: gh-automerge issues gh pr merge --auto --merge --match-head-commit <head> <PR>, no --admin"
else echo "FAIL: gh-automerge rc=$rc args=$(cat "$amdir/args" 2>/dev/null)"; fail=1; fi

# Case A: the clean refusal falls back to `gh pr merge --merge --match-head-commit <head> <PR>`
# (two --merge, one --auto), still without --admin.
amrun 'X GraphQL: Pull request is in clean status (enablePullRequestAutoMerge)' 1 >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] \
  && [ "$(amcount '[--auto]')" -eq 1 ] && [ "$(amcount '[--merge]')" -eq 2 ] \
  && [ "$(amcount '[42]')" -eq 2 ] && [ "$(amcount '[--match-head-commit]')" -eq 2 ] \
  && ! grep -qxF '[--admin]' "$amdir/args"; then
  echo "ok: gh-automerge falls back to a direct merge when auto-merge is refused for clean status"
else echo "FAIL: gh-automerge clean fallback rc=$rc args=$(cat "$amdir/args" 2>/dev/null)"; fail=1; fi

# Case B: any other refusal (unmet required check, conflict, ...) must NOT fall
# back -- the failure is the caller's to handle, and its exit code is preserved.
amrun 'X GraphQL: Required status check "build" is expected (enablePullRequestAutoMerge)' 2 >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 2 ] \
  && [ "$(amcount '[--auto]')" -eq 1 ] && [ "$(amcount '[--merge]')" -eq 1 ]; then
  echo "ok: gh-automerge does not fall back on a non-clean-status failure and preserves its exit code"
else echo "FAIL: gh-automerge non-clean failure rc=$rc args=$(cat "$amdir/args" 2>/dev/null)"; fail=1; fi

# Case C: when auto-merge is enabled successfully, no direct merge is issued.
amrun '' >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] \
  && [ "$(amcount '[--auto]')" -eq 1 ] && [ "$(amcount '[--merge]')" -eq 1 ]; then
  echo "ok: gh-automerge issues no direct merge once auto-merge is enabled"
else echo "FAIL: gh-automerge success path rc=$rc args=$(cat "$amdir/args" 2>/dev/null)"; fail=1; fi

# gh-automerge --disable. This stub plays the PR: `pr view --json ...` answers
# with GH_PR_STATE and an autoMergeRequest that is non-null iff GH_AUTO_ON=1,
# applying --jq like gh does. `pr merge --disable-auto` turns it off by leaving
# a marker -- unless GH_DISABLE_STICKS=0, which models a disable that GitHub
# did not apply. GH_MERGE_ON_DISABLE=1 makes the PR read MERGED once the disable
# happened (auto-merge fired in between). Every argv is appended to one log.
dadir="$stubdir/da"; mkdir -p "$dadir"
cat >"$dadir/gh" <<'STUB'
#!/usr/bin/env bash
printf '[%s]\n' "$@" >>"$GH_ARGS_FILE"
if [ "$1 $2" = "pr merge" ]; then
  case " $* " in *" --disable-auto "*) [ "${GH_DISABLE_STICKS:-1}" = 0 ] || : >"$GH_STUB_DIR/off" ;; esac
  exit 0
fi
if [ "$1 $2" = "pr view" ]; then
  am=null
  [ "${GH_AUTO_ON:-0}" = 1 ] && [ ! -e "$GH_STUB_DIR/off" ] && am='{"mergeMethod":"MERGE"}'
  st="$GH_PR_STATE"
  [ "${GH_MERGE_ON_DISABLE:-0}" = 1 ] && [ -e "$GH_STUB_DIR/off" ] && st=MERGED
  json="{\"state\":\"$st\",\"autoMergeRequest\":$am}"
  q=""; while [ $# -gt 0 ]; do [ "$1" = --jq ] && q="$2"; shift; done
  if [ -n "$q" ]; then printf '%s\n' "$json" | jq -r "$q"; else printf '%s\n' "$json"; fi
  exit 0
fi
exit 0
STUB
chmod +x "$dadir/gh"
install_mise_stub "$dadir"

darun() {  # darun <bindir> <state> <auto on 0|1> <disable sticks 0|1> [args...]
  : >"$dadir/args"; rm -f "$dadir/off"
  env GH_ARGS_FILE="$dadir/args" GH_STUB_DIR="$dadir" GH_PR_STATE="$2" GH_AUTO_ON="$3" \
    GH_DISABLE_STICKS="$4" PATH="$dadir:$PATH" "$1/gh-automerge" "${@:5}" >/dev/null 2>&1
}
da_disabled() { grep -qxF '[--disable-auto]' "$dadir/args"; }
da_merged() {  # any merge other than --disable-auto (enable or direct merge)
  grep -qxF '[--auto]' "$dadir/args" || grep -qxF '[--merge]' "$dadir/args" \
    || grep -qxF '[--admin]' "$dadir/args"
}

da_check_merged_closed() {  # <bindir> -> 0 iff MERGED and CLOSED exit 3 without a merge call
  local st on
  for st in MERGED CLOSED; do
    for on in 0 1; do  # a merged PR usually has no auto-merge request left
      darun "$1" "$st" "$on" 1 --disable 42; [ $? -eq 3 ] || return 1
      ! da_disabled && ! da_merged || return 1
    done
  done
}
da_check_raced() {  # merged between the first read and the re-read -> exit 3
  GH_MERGE_ON_DISABLE=1 darun "$1" OPEN 1 1 --disable 42; [ $? -eq 3 ] && da_disabled
}
da_check_null() {  # already disabled -> 0, nothing issued
  darun "$1" OPEN 0 1 --disable 42; [ $? -eq 0 ] && ! da_disabled && ! da_merged
}
da_check_on() {  # enabled -> --disable-auto on #42, then 0
  darun "$1" OPEN 1 1 --disable 42; [ $? -eq 0 ] && da_disabled && ! da_merged \
    && grep -qxF '[42]' "$dadir/args"
}
da_check_stuck() {  # still enabled after --disable-auto -> non-zero
  darun "$1" OPEN 1 0 --disable 42; [ $? -ne 0 ] && da_disabled
}
da_check_rejects() {  # unknown option / wrong arity -> rejected before any gh call
  local a
  for a in "--disable" "--disable 42 43" "--disable --admin 42" "--admin 42" \
           "--disable-auto 42" "42 --disable" "--disable 4x" "42 43 44" \
           "42 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "--disable 42 aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"; do
    # shellcheck disable=SC2086
    darun "$1" OPEN 1 1 $a; [ $? -ne 0 ] || return 1
    [ ! -s "$dadir/args" ] || return 1
  done
}

da_check_merged_closed "$bindir" && echo "ok: gh-automerge --disable exits 3 on a merged / closed PR without touching it" \
  || { echo "FAIL: gh-automerge --disable merged/closed args=$(cat "$dadir/args")"; fail=1; }
da_check_raced "$bindir" && echo "ok: gh-automerge --disable exits 3 when the PR merged while disabling" \
  || { echo "FAIL: gh-automerge --disable raced args=$(cat "$dadir/args")"; fail=1; }
da_check_null "$bindir" && echo "ok: gh-automerge --disable is a no-op when auto-merge is already off" \
  || { echo "FAIL: gh-automerge --disable already-off args=$(cat "$dadir/args")"; fail=1; }
da_check_on "$bindir" && echo "ok: gh-automerge --disable issues gh pr merge --disable-auto when auto-merge is on" \
  || { echo "FAIL: gh-automerge --disable enabled args=$(cat "$dadir/args")"; fail=1; }
da_check_stuck "$bindir" && echo "ok: gh-automerge --disable fails when auto-merge is still on afterwards" \
  || { echo "FAIL: gh-automerge --disable stuck args=$(cat "$dadir/args")"; fail=1; }
da_check_rejects "$bindir" && echo "ok: gh-automerge rejects unknown options and wrong arity around --disable" \
  || { echo "FAIL: gh-automerge --disable bad call args=$(cat "$dadir/args")"; fail=1; }

# Discrimination (evidence-over-guesswork §4). --disable is new code, so it is
# mutated one guard at a time and each mutant must break the case covering it.
# mutate_file (test/lib/mutate.sh) keeps a sed that failed, matched nothing or
# emptied the file from turning a mutant into a no-op or a wrong-reason catch.
da_mutant() {  # da_mutant <name> <sed expression> <check fn>
  local d="$dadir/mutant-$1"
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/." "$d/"
  if ! mutate_file "$bindir/gh-automerge" "$d/gh-automerge" "$2"; then
    echo "FAIL: gh-automerge mutant '$1': $mutate_err"; fail=1
  elif ! { chmod +x "$d/gh-automerge"; "$3" "$d"; }; then
    echo "ok: gh-automerge mutant '$1' is caught by $3"
  else echo "FAIL: gh-automerge mutant '$1' still passes $3"; fail=1; fi
}
da_mutant nomerged 's/"MERGED "\*|//' da_check_merged_closed
da_mutant noclosed 's/|"CLOSED "\*//' da_check_merged_closed
da_mutant exit1 's/exit 3 ;;/exit 1 ;;/' da_check_merged_closed
da_mutant nonoop 's/\*" false")/*" never")/; s/\*" true") ;;/*" true"|*" false") ;;/' da_check_null
da_mutant nodisable 's/gh_mise pr merge --disable-auto "\$pr"/:/' da_check_on
da_mutant noverify 's/    "OPEN false")/    *" false")/' da_check_raced
da_mutant noverifyexit 's/"OPEN false")/*)/' da_check_stuck
da_mutant falsefirst '0,/"MERGED "\*|"CLOSED "\*)/s//*" false")\n      exit 0 ;;\n    "MERGED "*|"CLOSED "*)/' da_check_merged_closed
da_mutant anyflag 's/  --disable) disable=1/  --*) disable=1/' da_check_rejects
da_mutant noargc 's/^\[ \$# -eq 1 \] || \[ \$# -eq 2 \] /true /' da_check_rejects
da_mutant nodisableargc 's/--disable) disable=1; shift; \[ \$# -eq 1 \] || usage 1 ;;/--disable) disable=1; shift ;;/' da_check_rejects

# gh-resolve-thread: valid id issues resolveReviewThread mutation with threadId.
GH_ARGS_FILE="$stubdir/args" PATH="$stubdir:$PATH" "$bindir/gh-resolve-thread" 'PRRT_kwABC-_=' >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] \
  && grep -qxF '[api]' "$stubdir/args" && grep -qxF '[graphql]' "$stubdir/args" \
  && grep -qxF '[threadId=PRRT_kwABC-_=]' "$stubdir/args" \
  && grep -q 'resolveReviewThread' "$stubdir/args"; then
  echo "ok: gh-resolve-thread issues resolveReviewThread mutation with threadId"
else echo "FAIL: gh-resolve-thread rc=$rc args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# gh-resolve-thread: missing / unsafe id fail.
PATH="$stubdir:$PATH" "$bindir/gh-resolve-thread" >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-resolve-thread missing arg fails" || { echo "FAIL: gh-resolve-thread missing arg"; fail=1; }
PATH="$stubdir:$PATH" "$bindir/gh-resolve-thread" 'bad;id' >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-resolve-thread unsafe id fails" || { echo "FAIL: gh-resolve-thread unsafe id"; fail=1; }

# --- gh-reply-thread ---------------------------------------------------------
# The wrapper posts on a real PR, so its stub never runs the real gh: it appends
# every argv to one log and answers only the author lookup, from GH_THREAD_NODE
# (the JSON of `.data.node`), applying --jq through system jq in place of gh's built-in jq --
# the Bot test under scrutiny is computed by that --jq. The Bot case is the
# control that the mutation is caught by this stub on the wrapper's real path
# (gh_mise -> mise stub -> gh stub).
rtdir="$stubdir/replythread"; mkdir -p "$rtdir"
cat >"$rtdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '[%s]\n' "$@" >>"$GH_ARGS_FILE"
jqexpr=""; prev=""
for a in "$@"; do [ "$prev" = "--jq" ] && jqexpr="$a"; prev="$a"; done
case "$*" in
  *addPullRequestReviewThreadReply*) out='{"data":{"addPullRequestReviewThreadReply":{"comment":{"url":"https://example.invalid/r1"}}}}' ;;
  *) out="{\"data\":{\"node\":${GH_THREAD_NODE:-null}}}" ;;
esac
printf '%s' "$out" | jq -r "$jqexpr"
STUB
chmod +x "$rtdir/gh"
install_mise_stub "$rtdir"
printf 'Declined: the suggested guard duplicates the check in line 12.\n' >"$rtdir/body.md"
printf ' \n\n' >"$rtdir/empty.md"

rt_run() {  # rt_run <bindir> <thread node JSON> [args...]; returns the wrapper's rc
  : >"$rtdir/args"
  env GH_ARGS_FILE="$rtdir/args" GH_THREAD_NODE="$2" PATH="$rtdir:$PATH" \
    "$1/gh-reply-thread" "${@:3}" >/dev/null 2>&1
}
rt_node() {  # rt_node <__typename> <login>: a thread whose first comment has that author
  printf '{"__typename":"PullRequestReviewThread","comments":{"nodes":[{"author":{"__typename":"%s","login":"%s"}}]}}' "$1" "$2"
}
rt_mutated() { grep -q 'addPullRequestReviewThreadReply' "$rtdir/args"; }

rt_run "$bindir" "$(rt_node Bot coderabbitai)" PRRT_kwABC "$rtdir/body.md"; rc=$?
if [ "$rc" -eq 0 ] && rt_mutated \
  && grep -qxF '[threadId=PRRT_kwABC]' "$rtdir/args" \
  && grep -qxF '[body=Declined: the suggested guard duplicates the check in line 12.]' "$rtdir/args" \
  && ! grep -q 'resolveReviewThread' "$rtdir/args"; then
  echo "ok: gh-reply-thread replies to a Bot-started thread with the file's body, without resolving it"
else echo "FAIL: gh-reply-thread Bot rc=$rc args=$(cat "$rtdir/args" 2>/dev/null)"; fail=1; fi

# The body and thread id go in as raw string fields: the line after each `-f`
# is the field (`-F` would type-convert the body or read `@file`).
rt_rawfields() {  # rt_rawfields <bindir> -> 0 iff both mutation fields follow a -f
  rt_run "$1" "$(rt_node Bot coderabbitai)" PRRT_kwABC "$rtdir/body.md" || return 1
  local f
  for f in 'threadId=PRRT_kwABC' 'body=Declined: the suggested guard duplicates the check in line 12.'; do
    grep -x -A1 -F '[-f]' "$rtdir/args" | grep -qxF "[$f]" || return 1
  done
}
rt_rawfields "$bindir" \
  && echo "ok: gh-reply-thread passes threadId and body as raw -f fields" \
  || { echo "FAIL: gh-reply-thread did not pass threadId/body via -f args=$(cat "$rtdir/args" 2>/dev/null)"; fail=1; }

# Both gh calls (lookup and mutation) go through mise with MISE_ENV=gh; a
# mutation fired with a bare gh would fall to hosts.yml's token.
rt_viamise() {  # rt_viamise <bindir> -> 0 iff exactly two mise calls, both MISE_ENV=gh
  : >"$rtdir/mise-args"
  env MISE_ARGS_FILE="$rtdir/mise-args" GH_ARGS_FILE="$rtdir/args" \
    GH_THREAD_NODE="$(rt_node Bot coderabbitai)" PATH="$rtdir:$PATH" \
    "$1/gh-reply-thread" PRRT_kwABC "$rtdir/body.md" >/dev/null 2>&1 || return 1
  [ "$(grep -cxF '[mise:MISE_ENV=gh]' "$rtdir/mise-args")" -eq 2 ]
}
rt_viamise "$bindir" \
  && echo "ok: gh-reply-thread sends both the lookup and the mutation through MISE_ENV=gh mise exec" \
  || { echo "FAIL: gh-reply-thread mise calls=$(cat "$rtdir/mise-args" 2>/dev/null)"; fail=1; }

# Refusals: a person, a deleted account (null author) and a thread without
# comments all exit 2 with the lookup made and no mutation sent.
rt_refuses() {  # rt_refuses <bindir> -> 0 iff every non-Bot thread is refused before the mutation
  local bad=0 node
  for node in "$(rt_node User someone)" "$(rt_node Mannequin old)" \
      '{"__typename":"PullRequestReviewThread","comments":{"nodes":[{"author":null}]}}' \
      '{"__typename":"PullRequestReviewThread","comments":{"nodes":[]}}'; do
    rt_run "$1" "$node" PRRT_kwABC "$rtdir/body.md"
    [ $? -eq 2 ] || bad=1
    rt_mutated && bad=1
    grep -q '__typename' "$rtdir/args" || bad=1
  done
  return "$bad"
}
rt_refuses "$bindir" \
  && echo "ok: gh-reply-thread refuses (exit 2) a thread not started by a Bot, before any mutation" \
  || { echo "FAIL: gh-reply-thread replied to a non-Bot thread args=$(cat "$rtdir/args" 2>/dev/null)"; fail=1; }

# A node id that is not a review thread (another node type, or the null node gh
# would normally already have rejected itself) exits 1, not 2, and sends no mutation.
rt_notthread() {  # rt_notthread <bindir> -> 0 iff each non-thread node exits 1 before the mutation
  local bad=0 node
  for node in '{"__typename":"PullRequest"}' '{}' 'null'; do
    rt_run "$1" "$node" PRRT_kwABC "$rtdir/body.md"
    [ $? -eq 1 ] || bad=1
    rt_mutated && bad=1
    grep -q '__typename' "$rtdir/args" || bad=1
  done
  return "$bad"
}
rt_notthread "$bindir" \
  && echo "ok: gh-reply-thread exits 1 for an id that is not a review thread, before any mutation" \
  || { echo "FAIL: gh-reply-thread mishandled a non-thread node args=$(cat "$rtdir/args" 2>/dev/null)"; fail=1; }

# Bad arguments: each fails AND leaves gh uncalled.
rt_rejects() {  # rt_rejects <bindir> -> 0 iff every bad call fails without reaching gh
  local bad=0 bot; bot="$(rt_node Bot coderabbitai)"
  rt_run "$1" "$bot"                                          && bad=1; [ -s "$rtdir/args" ] && bad=1
  rt_run "$1" "$bot" PRRT_kwABC                               && bad=1; [ -s "$rtdir/args" ] && bad=1
  rt_run "$1" "$bot" 'bad;id' "$rtdir/body.md"                && bad=1; [ -s "$rtdir/args" ] && bad=1
  rt_run "$1" "$bot" PRRT_kwABC "$rtdir/missing.md"           && bad=1; [ -s "$rtdir/args" ] && bad=1
  rt_run "$1" "$bot" PRRT_kwABC "$rtdir/empty.md"             && bad=1; [ -s "$rtdir/args" ] && bad=1
  rt_run "$1" "$bot" PRRT_kwABC "$rtdir/body.md" --resolve    && bad=1; [ -s "$rtdir/args" ] && bad=1
  return "$bad"
}
rt_rejects "$bindir" \
  && echo "ok: gh-reply-thread rejects missing args, an unsafe id, a missing or empty body and extra args" \
  || { echo "FAIL: gh-reply-thread accepted a bad call args=$(cat "$rtdir/args" 2>/dev/null)"; fail=1; }

# Discrimination (evidence-over-guesswork §4). gh-reply-thread is a new file, so
# the NEW code is mutated one check at a time and each mutant must break the
# case covering it. mutate_file (test/lib/mutate.sh) keeps a sed that failed,
# matched nothing or emptied the file from making these no-ops.
rt_mutant() {  # rt_mutant <name> <sed expression>; the mutant bindir is $stubdir/rtmutant-<name>
  local d="$stubdir/rtmutant-$1"
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/." "$d/"
  mutate_file "$bindir/gh-reply-thread" "$d/gh-reply-thread" "$2" \
    || { echo "FAIL: gh-reply-thread mutant '$1': $mutate_err"; fail=1; }
  chmod +x "$d/gh-reply-thread"
}
rt_mutant nobotcheck 's|if \[ "\${author%% \*}" != "Bot" \]; then|if false; then|'
rt_mutant nonull 's|(.__typename // "none") + " " + (.login|(.__typename // "Bot") + " " + (.login|'
for m in nobotcheck nonull; do
  if ! rt_refuses "$stubdir/rtmutant-$m"; then
    echo "ok: mutant '$m' lets a non-Bot thread get a reply (the refusal case is discriminating)"
  else echo "FAIL: gh-reply-thread mutant '$m' still refused every non-Bot thread"; fail=1; fi
done
rt_mutant nonodetype 's|if \[ "\$nodetype" != "PullRequestReviewThread" \]; then|if false; then|'
rt_mutant rawF 's|-f threadId="\$tid" -f body="\$body"|-f threadId="$tid" -F body="$body"|'
rt_mutant barewrite '/^gh_mise api graphql \\$/s|gh_mise|gh|'
if ! rt_notthread "$stubdir/rtmutant-nonodetype"; then
  echo "ok: mutant 'nonodetype' lets a non-thread node through (the exit-1 case is discriminating)"
else echo "FAIL: gh-reply-thread mutant 'nonodetype' still exited 1 for non-thread nodes"; fail=1; fi
if ! rt_rawfields "$stubdir/rtmutant-rawF"; then
  echo "ok: mutant 'rawF' breaks the raw-field check (-F is caught)"
else echo "FAIL: gh-reply-thread mutant 'rawF' still passed the raw-field check"; fail=1; fi
if ! rt_viamise "$stubdir/rtmutant-barewrite"; then
  echo "ok: mutant 'barewrite' breaks the mise check (a bare gh mutation is caught)"
else echo "FAIL: gh-reply-thread mutant 'barewrite' still passed the mise check"; fail=1; fi
rt_mutant noargc 's|^\[ \$# -eq 2 \] |true |'
rt_mutant noid 's|\[\[ ! "\$tid" =~ ^\[-A-Za-z0-9_=\]+\$ \]\]|false|'
# The `-f` check has no mutant of its own: it is a double guard. Without it,
# `body="$(<"$2")"` still fails on a missing file under `set -e`, so gh is
# never reached either way; the check only buys the clearer message.
rt_mutant noempty 's|\[ -z "\${body//\[\[:space:\]\]/}" \]|false|'
for m in noargc noid noempty; do
  if ! rt_rejects "$stubdir/rtmutant-$m"; then
    echo "ok: mutant '$m' lets a bad call reach gh (the rejection case is discriminating)"
  else echo "FAIL: gh-reply-thread mutant '$m' still rejected every bad call"; fail=1; fi
done

# gh-list-threads: numeric PR issues a reviewThreads query carrying pr=<PR>.
GH_ARGS_FILE="$stubdir/args" PATH="$stubdir:$PATH" "$bindir/gh-list-threads" 7 >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] \
  && grep -qxF '[graphql]' "$stubdir/args" \
  && grep -qxF '[pr=7]' "$stubdir/args" \
  && grep -q 'reviewThreads' "$stubdir/args"; then
  echo "ok: gh-list-threads issues reviewThreads query for the PR"
else echo "FAIL: gh-list-threads rc=$rc args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# The author's __typename is part of the output contract: it is how a reader
# tells a thread a bot started (author type Bot) from one a person started,
# which the login alone does not show (a bot's GraphQL login has no [bot]).
if grep -Eq 'author\{[^}]*__typename' "$stubdir/args"; then
  echo "ok: gh-list-threads asks for each comment author's __typename"
else echo "FAIL: gh-list-threads query lacks author __typename args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# gh-list-threads: output is the bare thread array, so the obvious unresolved
# count is the real one. The stub prints the GraphQL envelope and, unlike the
# recorder above, honours --jq (via system jq) -- the unwrap under test *is* the
# --jq, so a stub that ignored it could not tell the two shapes apart. Against
# the envelope the same filter yields 0 without an error, which is the failure
# this guards: an "all resolved" that looks safe.
ltdir="$stubdir/lt"; mkdir -p "$ltdir"
cat >"$ltdir/gh" <<'STUB'
#!/usr/bin/env bash
jqexpr=""
prev=""
for a in "$@"; do
  [ "$prev" = "--jq" ] && jqexpr="$a"
  prev="$a"
done
case "$1" in
  repo) out='{"owner":{"login":"o"},"name":"r"}' ;;
  api)  out='{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
          {"id":"PRRT_1","isResolved":false,"isOutdated":false,"comments":{"nodes":[
            {"author":{"login":"copilot-pull-request-reviewer","__typename":"Bot"},"body":"x","path":"a","line":1}]}},
          {"id":"PRRT_2","isResolved":true,"isOutdated":false,"comments":{"nodes":[]}},
          {"id":"PRRT_3","isResolved":false,"isOutdated":true,"comments":{"nodes":[]}}]}}}}}' ;;
esac
if [ -n "$jqexpr" ]; then printf '%s' "$out" | jq -r "$jqexpr"; else printf '%s\n' "$out"; fi
STUB
chmod +x "$ltdir/gh"
install_mise_stub "$ltdir"
out="$(PATH="$ltdir:$PATH" "$bindir/gh-list-threads" 7 2>/dev/null)"; rc=$?
unresolved="$(printf '%s' "$out" | jq '[.[] | select(.isResolved == false)] | length' 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$unresolved" = 2 ] \
  && printf '%s' "$out" | jq -e 'type == "array" and length == 3' >/dev/null; then
  echo "ok: gh-list-threads prints the thread array, so the unresolved count is real"
else echo "FAIL: gh-list-threads shape rc=$rc unresolved=$unresolved out=$out"; fail=1; fi

# The output (not just the query string) must carry the comment author's __typename.
if printf '%s' "$out" | jq -e '.[0].comments.nodes[0].author.__typename == "Bot"' >/dev/null 2>&1; then
  echo "ok: gh-list-threads output keeps each comment author's __typename"
else echo "FAIL: gh-list-threads output lacks author __typename out=$out"; fail=1; fi
# Mutant: a --jq that strips author down to {login} breaks that contract; the
# assertion above must catch it (the query-string grep alone would not).
ltmut="$stubdir/ltmutant"; rm -rf "$ltmut"; mkdir -p "$ltmut"; cp -a "$bindir/." "$ltmut/"
sed "s#--jq '.data.repository.pullRequest.reviewThreads.nodes'#--jq '.data.repository.pullRequest.reviewThreads.nodes | map(.comments.nodes |= map(.author |= {login}))'#" \
  "$bindir/gh-list-threads" >"$ltmut/gh-list-threads"
chmod +x "$ltmut/gh-list-threads"
if cmp -s "$bindir/gh-list-threads" "$ltmut/gh-list-threads"; then
  echo "FAIL: gh-list-threads mutant 'dropauthortype' is identical; the check is a no-op"; fail=1
else
  mout="$(PATH="$ltdir:$PATH" "$ltmut/gh-list-threads" 7 2>/dev/null)"
  if ! printf '%s' "$mout" | jq -e '.[0].comments.nodes[0].author.__typename == "Bot"' >/dev/null 2>&1; then
    echo "ok: mutant 'dropauthortype' loses __typename (the output assertion is discriminating)"
  else echo "FAIL: gh-list-threads mutant 'dropauthortype' still passed the __typename assertion"; fail=1; fi
fi

# gh-list-threads: missing / non-numeric arg fail.
PATH="$stubdir:$PATH" "$bindir/gh-list-threads" >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-list-threads missing arg fails" || { echo "FAIL: gh-list-threads missing arg"; fail=1; }
PATH="$stubdir:$PATH" "$bindir/gh-list-threads" x9 >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-list-threads non-numeric fails" || { echo "FAIL: gh-list-threads non-numeric"; fail=1; }

# gh-pr-comments reads reviews and comments with two paginated GraphQL queries.
# The stub answers each query with the raw GraphQL pages from $PC_DIR
# (reviews-<n>.json / comments-<n>.json) and, like gh, applies the wrapper's
# --jq to each page separately, so the reshape under test is the wrapper's own.
# It only hands out page 2.. when --paginate was passed, as gh does.
pcdir="$stubdir/pc"; mkdir -p "$pcdir/bin"
cat >"$pcdir/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '[%s]\n' "$@" >>"$PC_DIR/args"
jqexpr="" prev="" paginate=0 query=""
for a in "$@"; do
  [ "$prev" = "--jq" ] && jqexpr="$a"
  [ "$a" = "--paginate" ] && paginate=1
  case "$a" in query=*) query="$a" ;; esac
  prev="$a"
done
case "$query" in
  *"reviews(first"*) kind=reviews ;;
  *"comments(first"*) kind=comments ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
for f in $(ls "$PC_DIR" | grep -E "^$kind-[0-9]+\.json$" | sort -t- -k2 -n); do
  jq -c "$jqexpr" "$PC_DIR/$f"
  [ "$paginate" -eq 1 ] || break
done
STUB
chmod +x "$pcdir/bin/gh"
install_mise_stub "$pcdir/bin"
pc_page() {  # pc_page <kind> <nodes-json> -> a GraphQL response page
  jq -n --arg k "$1" --argjson n "$2" \
    '{data: {repository: {pullRequest: {($k): {pageInfo: {hasNextPage: false, endCursor: null}, nodes: $n}}}}}'
}
pc_run() {  # pc_run <bindir>
  : >"$pcdir/args"
  PC_DIR="$pcdir" PATH="$pcdir/bin:$PATH" "$1/gh-pr-comments" 42 2>/dev/null
}
rm -f "$pcdir"/*.json
pc_page reviews '[{"id":"PRR_1","author":{"login":"example-bot","__typename":"Bot"},"state":"COMMENTED","body":"r","commit":{"oid":"aaa"},"comments":{"totalCount":3},"submittedAt":"2020-01-01T00:00:00Z","updatedAt":"2020-01-01T00:01:00Z"},
                  {"id":"PRR_2","author":null,"state":"APPROVED","body":"","commit":null,"submittedAt":"2020-01-01T00:02:00Z","updatedAt":"2020-01-01T00:02:00Z"},
                  {"id":"PRR_3","author":null,"state":"APPROVED","body":"","commit":null,"comments":{"totalCount":0},"submittedAt":"2020-01-01T00:02:00Z","updatedAt":"2020-01-01T00:02:00Z"}]' >"$pcdir/reviews-1.json"
pc_page comments '[{"id":"IC_1","author":{"login":"alice","__typename":"User"},"body":"c","createdAt":"2020-01-01T00:03:00Z","updatedAt":"2020-01-01T00:04:00Z"}]' >"$pcdir/comments-1.json"
out="$(pc_run "$bindir")"; rc=$?
# pr_comments_graphql_shape
if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '
    (keys == ["comments", "reviews"])
    and (.reviews | map(keys) | all(. == ["author", "body", "commentCount", "commit", "id", "state", "submittedAt", "updatedAt"]))
    and (.comments | map(keys) | all(. == ["author", "body", "createdAt", "id", "updatedAt"]))
    and ([.reviews[], .comments[]] | map(.author | keys) | all(. == ["login", "type"]))
    and .reviews[0] == {id: "PRR_1", author: {login: "example-bot", type: "Bot"}, state: "COMMENTED", body: "r",
                        commit: "aaa", commentCount: 3, submittedAt: "2020-01-01T00:00:00Z", updatedAt: "2020-01-01T00:01:00Z"}
    and .reviews[1].author == {login: null, type: null} and .reviews[1].commit == null and .reviews[1].commentCount == null
    and ([.reviews[] | select(.id == "PRR_3")] | .[0].commentCount == 0)
    and .comments[0] == {id: "IC_1", author: {login: "alice", type: "User"}, body: "c",
                         createdAt: "2020-01-01T00:03:00Z", updatedAt: "2020-01-01T00:04:00Z"}' >/dev/null; then
  echo "ok: gh-pr-comments prints {reviews, comments} in the GraphQL shape"
else echo "FAIL: gh-pr-comments shape rc=$rc out=$out"; fail=1; fi
# pr_comments_bot_type
if printf '%s' "$out" | jq -e '.reviews[0].author.type == "Bot" and .comments[0].author.type == "User"' >/dev/null 2>&1; then
  echo "ok: gh-pr-comments reports the author's __typename as author.type"
else echo "FAIL: gh-pr-comments author type out=$out"; fail=1; fi
# The query asks for what the reshape reads, and follows gh-commands.md §2's
# argument order: endpoint, fields, --paginate, then --jq.
if grep -qxF '[graphql]' "$pcdir/args" && grep -q '__typename' "$pcdir/args" \
  && grep -q 'updatedAt' "$pcdir/args" && grep -q 'commit{oid}' "$pcdir/args" \
  && [ "$(grep -cxF '[--paginate]' "$pcdir/args")" = 2 ] \
  && awk '/^\[graphql\]$/{g=NR} /^\[--paginate\]$/{p=NR; if (!(g && g < p)) bad=1}
          /^\[--jq\]$/{if (!(p && p < NR)) bad=1} END{exit bad}' "$pcdir/args"; then
  echo "ok: gh-pr-comments queries both connections with --paginate in gh-commands.md §2 order"
else echo "FAIL: gh-pr-comments query args=$(cat "$pcdir/args")"; fail=1; fi

# pr_comments_paginates: 101 reviews over two pages all come back.
rm -f "$pcdir"/*.json
pc_page reviews "$(jq -nc '[range(100) | {id: "PRR_\(.)", author: {login: "u", __typename: "User"}, state: "COMMENTED", body: "", commit: {oid: "aaa"}, submittedAt: "2020-01-01T00:00:00Z", updatedAt: "2020-01-01T00:00:00Z"}]')" >"$pcdir/reviews-1.json"
pc_page reviews '[{"id":"PRR_100","author":{"login":"u","__typename":"User"},"state":"COMMENTED","body":"","commit":{"oid":"aaa"},"submittedAt":"2020-01-01T00:00:00Z","updatedAt":"2020-01-01T00:00:00Z"}]' >"$pcdir/reviews-2.json"
pc_page comments '[]' >"$pcdir/comments-1.json"
out="$(pc_run "$bindir")"; rc=$?
if [ "$rc" -eq 0 ] && printf '%s' "$out" | jq -e '(.reviews | length) == 101 and .reviews[100].id == "PRR_100" and .comments == []' >/dev/null; then
  echo "ok: gh-pr-comments returns every review across pages"
else echo "FAIL: gh-pr-comments paginate rc=$rc out=${out:0:300}"; fail=1; fi
# Mutant: without --paginate only the first page comes back.
pcmut="$stubdir/pcmutant"; rm -rf "$pcmut"; mkdir -p "$pcmut"; cp -a "$bindir/." "$pcmut/"
mutate_file "$bindir/gh-pr-comments" "$pcmut/gh-pr-comments" '/^  --paginate \\$/d' \
  || { echo "FAIL: gh-pr-comments mutant 'nopaginate': $mutate_err"; fail=1; }
out="$(pc_run "$pcmut")"
if ! printf '%s' "$out" | jq -e '(.reviews | length) == 101' >/dev/null 2>&1; then
  echo "ok: mutant 'nopaginate' loses the second page (the paginate case is discriminating)"
else echo "FAIL: gh-pr-comments mutant 'nopaginate' still returned 101 reviews"; fail=1; fi

# gh-pr-comments: missing / non-numeric / extra-flag arg fail (no flag passthrough).
PATH="$stubdir:$PATH" "$bindir/gh-pr-comments" >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-pr-comments missing arg fails" || { echo "FAIL: gh-pr-comments missing arg"; fail=1; }
PATH="$stubdir:$PATH" "$bindir/gh-pr-comments" 9z >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-pr-comments non-numeric fails" || { echo "FAIL: gh-pr-comments non-numeric"; fail=1; }
PATH="$stubdir:$PATH" "$bindir/gh-pr-comments" 42 --comments >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-pr-comments rejects extra flag arg" || { echo "FAIL: gh-pr-comments extra flag"; fail=1; }

# --- gh-pr-edit-body --------------------------------------------------------
# The whole argv is compared, not grepped element by element: the point of the
# wrapper is that nothing beyond `pr edit <PR> --body-file <file>` reaches gh.
# It runs from a subdirectory with a DECOY of the same name at the repo root,
# because gh's cwd moves to the root and a relative path would read the DECOY.
pedir="$stubdir/predit"; mkdir -p "$pedir/sub"
git -C "$pedir" init -q 2>/dev/null || true
pedir_real="$(cd "$pedir" && pwd -P)"
printf 'REAL\n' >"$pedir/sub/body.md"
printf 'DECOY\n' >"$pedir/body.md"

pe_run() {  # pe_run <bindir> [args...]; runs from $pedir/sub, returns the wrapper's rc
  : >"$stubdir/args"
  ( cd "$pedir/sub" && env GH_ARGS_FILE="$stubdir/args" \
      PATH="$stubdir:$PATH" "$1/gh-pr-edit-body" "${@:2}" ) >/dev/null 2>&1
}
pe_expected="$(printf '[%s]\n' pr edit 42 --body-file "$pedir_real/sub/body.md")"
pe_exact() { [ "$(cat "$stubdir/args")" = "$pe_expected" ]; }

pe_run "$bindir" 42 body.md; rc=$?
if [ "$rc" -eq 0 ] && pe_exact; then
  echo "ok: gh-pr-edit-body issues exactly gh pr edit <PR> --body-file <abs file>"
else echo "FAIL: gh-pr-edit-body rc=$rc args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# Rejections: each must fail AND leave gh uncalled.
pe_rejects() {  # pe_rejects <bindir> -> 0 iff every bad call fails without reaching gh
  local bad=0
  pe_run "$1"                       && bad=1; [ -s "$stubdir/args" ] && bad=1
  pe_run "$1" 42                    && bad=1; [ -s "$stubdir/args" ] && bad=1
  pe_run "$1" 4x2 body.md           && bad=1; [ -s "$stubdir/args" ] && bad=1
  pe_run "$1" 42 missing.md         && bad=1; [ -s "$stubdir/args" ] && bad=1
  pe_run "$1" 42 body.md --title t  && bad=1; [ -s "$stubdir/args" ] && bad=1
  return "$bad"
}
pe_rejects "$bindir" \
  && echo "ok: gh-pr-edit-body rejects missing args, a non-numeric PR, a missing file and extra args" \
  || { echo "FAIL: gh-pr-edit-body accepted a bad call args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; }

# Discrimination (evidence-over-guesswork §4). gh-pr-edit-body is a new file, so
# the NEW code is mutated: each argument check is neutralised on its own, and
# the flag handed to gh is changed. Each mutant must break the case that covers
# it. mutate_file (test/lib/mutate.sh) keeps a sed that failed, matched nothing
# or emptied the file from turning these into no-ops.
pe_mutant() {  # pe_mutant <name> <sed expression>; the mutant bindir is $stubdir/pemutant-<name>
  local d="$stubdir/pemutant-$1"
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/." "$d/"
  mutate_file "$bindir/gh-pr-edit-body" "$d/gh-pr-edit-body" "$2" \
    || { echo "FAIL: gh-pr-edit-body mutant '$1': $mutate_err"; fail=1; }
  chmod +x "$d/gh-pr-edit-body"
}
pe_mutant noargc 's|\[ \$# -eq 2 \] |true |'
pe_mutant nonumeric 's|\[\[ ! "\$pr" =~ ^\[0-9\]+\$ \]\]|false|'
pe_mutant nofile 's|\[ ! -f "\$2" \]|false|'
for m in noargc nonumeric nofile; do
  if ! pe_rejects "$stubdir/pemutant-$m"; then
    echo "ok: mutant '$m' lets a bad call reach gh (the rejection case is discriminating)"
  else echo "FAIL: gh-pr-edit-body mutant '$m' still rejected every bad call"; fail=1; fi
done

pe_mutant flag 's|pr edit "\$pr" --body-file "\$body"|pr edit "$pr" --body "$body"|'
pe_run "$stubdir/pemutant-flag" 42 body.md
if ! pe_exact && grep -qxF '[--body]' "$stubdir/args"; then
  echo "ok: changing the flag handed to gh fails the exact-argv case (it is discriminating)"
else echo "FAIL: gh-pr-edit-body flag mutant args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# --- gh-issue-mark-delegated ------------------------------------------------
# The wrapper writes labels on a real issue, so its stub must swallow the edit:
# it answers `issue view` with GH_LABELS (one name per line, i.e. what gh prints
# after the wrapper's --jq) and only records every other call. It never runs the
# real gh. The first case below doubles as the control that the edit is caught
# by this stub on the wrapper's actual path (gh_mise -> mise stub -> gh stub).
mddir="$stubdir/markdel"; mkdir -p "$mddir"
cat >"$mddir/gh" <<'STUB'
#!/usr/bin/env bash
printf '[%s]\n' "$@" >>"$GH_ARGS_FILE"
case "$1 $2" in
  "issue view") [ -z "$GH_LABELS" ] || printf '%s\n' "$GH_LABELS" ;;
  "repo view")
    # The privacy check (bin/lib/issue-repo.sh): what its --jq prints.
    [ -z "${GH_EXIT_REPO:-}" ] || { echo "gh stub: forced failure" >&2; exit "$GH_EXIT_REPO"; }
    echo "${GH_PRIVATE-true}" ;;
esac
exit 0
STUB
chmod +x "$mddir/gh"
install_mise_stub "$mddir"

md_run() {  # md_run <bindir> <labels> [args...]; returns the wrapper's rc
  : >"$mddir/args"
  : >"$mddir/mise-args"
  env GH_ARGS_FILE="$mddir/args" MISE_ARGS_FILE="$mddir/mise-args" GH_LABELS="$2" PATH="$mddir:$PATH" \
    ISSUE_REPO=example-owner/example-issues "$1/gh-issue-mark-delegated" "${@:3}" >/dev/null 2>&1
}
md_edited() { grep -qxF '[edit]' "$mddir/args"; }
# The whole log is compared: the privacy check, one read, then exactly this edit
# and nothing else. The read and the edit target the issue repo (-R), whatever
# the caller's cwd.
md_expected="$(printf '[%s]\n' repo view example-owner/example-issues --json isPrivate --jq .isPrivate \
  issue view -R example-owner/example-issues 42 --json labels --jq '.labels[].name' \
  issue edit -R example-owner/example-issues 42 --remove-label status/ready --add-label status/delegated)"

md_run "$bindir" $'bug\nstatus/ready' 42; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$mddir/args")" = "$md_expected" ]; then
  echo "ok: gh-issue-mark-delegated turns ready into delegated, and the stub catches the edit"
else echo "FAIL: gh-issue-mark-delegated rc=$rc args=$(cat "$mddir/args" 2>/dev/null)"; fail=1; fi

# Both the view and the edit must go through gh_mise (MISE_ENV=gh mise exec):
# the gh stub sits on PATH, so a bare `gh issue edit` would be caught by it and
# pass the case above, yet fail against the real token (hosts.yml).
md_via_mise() {  # 0 iff the last md_run called mise exactly three times (check, view, edit), all with MISE_ENV=gh
  [ "$(grep -cxF '[mise:MISE_ENV=gh]' "$mddir/mise-args")" -eq 3 ] \
    && grep -qxF '[mise:edit]' "$mddir/mise-args"
}
md_run "$bindir" $'bug\nstatus/ready' 42
if md_via_mise; then
  echo "ok: gh-issue-mark-delegated runs both view and edit under MISE_ENV=gh mise exec"
else echo "FAIL: gh-issue-mark-delegated mise calls=$(cat "$mddir/mise-args" 2>/dev/null)"; fail=1; fi

# gh runs in the repo holding the script (its token), not in the caller's cwd:
# run from an unrelated repo, both mise calls still name the script's toplevel.
md_other="$mddir/other"; mkdir -p "$md_other"; git -C "$md_other" init -q
md_root="$(cd "$bindir/.." && git rev-parse --show-toplevel)"
: >"$mddir/args"; : >"$mddir/mise-args"
( cd "$md_other" && env GH_ARGS_FILE="$mddir/args" MISE_ARGS_FILE="$mddir/mise-args" \
    GH_LABELS=status/ready PATH="$mddir:$PATH" ISSUE_REPO=example-owner/example-issues \
    "$bindir/gh-issue-mark-delegated" 42 ) >/dev/null 2>&1
if [ "$(grep -cxF "[mise:$md_root]" "$mddir/mise-args")" -eq 3 ]; then
  echo "ok: gh-issue-mark-delegated runs gh in its own repo, not the caller's cwd"
else echo "FAIL: gh-issue-mark-delegated cwd mise=$(cat "$mddir/mise-args")"; fail=1; fi

# Rejections: each must fail AND never issue the edit.
md_rejects() {  # md_rejects <bindir> -> 0 iff every bad call fails without an edit
  local bad=0
  md_run "$1" 'status/triage' 42                   && bad=1; md_edited && bad=1
  md_run "$1" 'status/delegated' 42                && bad=1; md_edited && bad=1
  md_run "$1" 'bug' 42                             && bad=1; md_edited && bad=1
  md_run "$1" '' 42                                && bad=1; md_edited && bad=1
  md_run "$1" $'status/triage\nstatus/ready' 42    && bad=1; md_edited && bad=1
  md_run "$1" $'status/ready\nstatus/delegated' 42  && bad=1; md_edited && bad=1
  md_run "$1" 'status/ready' 4x2                   && bad=1; [ -s "$mddir/args" ] && bad=1
  md_run "$1" 'status/ready'                       && bad=1; [ -s "$mddir/args" ] && bad=1
  md_run "$1" 'status/ready' 42 --add-label x      && bad=1; [ -s "$mddir/args" ] && bad=1
  return "$bad"
}
md_rejects "$bindir" \
  && echo "ok: gh-issue-mark-delegated rejects triage/delegated/no/multiple status labels, a non-numeric issue and bad argc" \
  || { echo "FAIL: gh-issue-mark-delegated accepted a bad call args=$(cat "$mddir/args" 2>/dev/null)"; fail=1; }

# Discrimination (evidence-over-guesswork §4): the wrapper is new, so its own
# checks are neutralised one at a time and each mutant must let a bad call
# through. mutate_file (test/lib/mutate.sh) keeps a sed that failed, matched
# nothing or emptied the file from becoming a no-op.
md_mutant() {  # md_mutant <name> <sed expression>; the mutant bindir is $mddir/mutant-<name>
  local d="$mddir/mutant-$1"
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/." "$d/"
  mutate_file "$bindir/gh-issue-mark-delegated" "$d/gh-issue-mark-delegated" "$2" \
    || { echo "FAIL: gh-issue-mark-delegated mutant '$1': $mutate_err"; fail=1; }
  chmod +x "$d/gh-issue-mark-delegated"
}
md_mutant nostatus 's|\[ "\$status" != "status/ready" \]|false|'
md_mutant nonumeric 's|\[\[ ! "\$issue" =~ ^\[0-9\]+\$ \]\]|false|'
md_mutant noargc 's|\[ \$# -eq 1 \] |true |'
md_mutant bareedit 's|gh_mise issue edit|gh issue edit|'
md_mutant firstonly 's|grep '"'"'^status/'"'"'|grep -m1 '"'"'^status/'"'"'|'
for m in nostatus nonumeric noargc firstonly; do
  if ! md_rejects "$mddir/mutant-$m"; then
    echo "ok: mutant '$m' lets a bad call through (the rejection case is discriminating)"
  else echo "FAIL: gh-issue-mark-delegated mutant '$m' still rejected every bad call"; fail=1; fi
done
md_run "$mddir/mutant-bareedit" $'bug\nstatus/ready' 42
if ! md_via_mise; then
  echo "ok: a bare gh issue edit is caught (the via-mise assertion is discriminating)"
else echo "FAIL: bareedit mutant still looked like it went through mise"; fail=1; fi
# The transition-source check specifically: without it a triage issue is edited.
md_run "$mddir/mutant-nostatus" 'status/triage' 42
if md_edited; then
  echo "ok: without the status check a status/triage issue is marked delegated (the triage case is discriminating)"
else echo "FAIL: nostatus mutant did not edit a triage issue args=$(cat "$mddir/args" 2>/dev/null)"; fail=1; fi

# The issue repo: not configured (exit 3, no gh call) and not private (exit 5,
# no issue read or edited).
md_unset() {  # md_unset <bindir>; 0 iff it exits 3 without calling gh
  : >"$mddir/args"
  env -u ISSUE_REPO GH_ARGS_FILE="$mddir/args" MISE_ARGS_FILE="$mddir/mise-args" GH_LABELS=status/ready \
    PATH="$mddir:$PATH" "$1/gh-issue-mark-delegated" 42 >/dev/null 2>&1
  local r=$?
  [ "$r" -eq 3 ] && [ ! -s "$mddir/args" ]
}
md_not_private() {  # md_not_private <bindir>; 0 iff every case exits 5 with no issue call
  local bad=0 v r
  for v in GH_PRIVATE=false GH_EXIT_REPO=1 GH_PRIVATE=maybe GH_PRIVATE=; do
    : >"$mddir/args"
    env "$v" GH_ARGS_FILE="$mddir/args" MISE_ARGS_FILE="$mddir/mise-args" GH_LABELS=status/ready \
      ISSUE_REPO=example-owner/example-issues PATH="$mddir:$PATH" \
      "$1/gh-issue-mark-delegated" 42 >/dev/null 2>&1
    r=$?
    { [ "$r" -eq 5 ] && ! grep -qxF '[issue]' "$mddir/args"; } || bad=1
  done
  return "$bad"
}
if md_unset "$bindir"; then
  echo "ok: gh-issue-mark-delegated exits 3 without a gh call when no issue repo is configured"
else echo "FAIL: gh-issue-mark-delegated unconfigured args=$(cat "$mddir/args" 2>/dev/null)"; fail=1; fi
if md_not_private "$bindir"; then
  echo "ok: gh-issue-mark-delegated exits 5 for a public, unverifiable or odd-answer issue repo, touching no issue"
else echo "FAIL: gh-issue-mark-delegated private check args=$(cat "$mddir/args" 2>/dev/null)"; fail=1; fi
md_mutant nocheck 's|^issue_repo_require_private.*$|:|'
if ! md_not_private "$mddir/mutant-nocheck"; then
  echo "ok: without the privacy check a public issue repo is edited (the exit-5 case is discriminating)"
else echo "FAIL: gh-issue-mark-delegated nocheck mutant still stopped everything"; fail=1; fi
md_cfgmut="$mddir/mutant-config"; rm -rf "$md_cfgmut"; mkdir -p "$md_cfgmut"; cp -a "$bindir/." "$md_cfgmut/"
sed 's/exit 3/:/' "$bindir/lib/issue-repo.sh" >"$md_cfgmut/lib/issue-repo.sh"
if cmp -s "$bindir/lib/issue-repo.sh" "$md_cfgmut/lib/issue-repo.sh"; then
  echo "FAIL: the exit-3 mutant is identical; the check below is a no-op"; fail=1
fi
if ! md_unset "$md_cfgmut"; then
  echo "ok: without the exit 3 an unconfigured issue repo gets through (the exit-3 case is discriminating)"
else echo "FAIL: gh-issue-mark-delegated exit-3 mutant still stopped"; fail=1; fi
md_loose="$mddir/mutant-loose"; rm -rf "$md_loose"; mkdir -p "$md_loose"; cp -a "$bindir/." "$md_loose/"
sed 's|\[ "\$last" != true \]|[ -z "$last" ]|' "$bindir/lib/issue-repo.sh" >"$md_loose/lib/issue-repo.sh"
if cmp -s "$bindir/lib/issue-repo.sh" "$md_loose/lib/issue-repo.sh"; then
  echo "FAIL: the loose-compare mutant is identical; the check below is a no-op"; fail=1
fi
if ! md_not_private "$md_loose"; then
  echo "ok: a comparison loosened to any output lets a public repo through (the exit-5 case is discriminating)"
else echo "FAIL: gh-issue-mark-delegated loose mutant still stopped everything"; fail=1; fi

# --- gh-pr-checks -----------------------------------------------------------
# gh-pr-checks consumes gh's *output*, so it needs a stub that answers each call
# with a fixture. The stub does not implement --jq, so every fixture holds what
# gh would print *after* its --jq ran: scalars for repo/sha, and for the api
# calls the projected {workflow_runs: [...]} / {statuses: [...]} objects.
# Endpoints are matched with a trailing * because the wrapper appends --jq.
checksstub="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$stubdir" "$checksstub"' EXIT
cat >"$checksstub/gh" <<'STUB'
#!/usr/bin/env bash
printf '[%s]\n' "$@" >>"$GH_ARGS_FILE"
case "$*" in
  "repo view"*)     cat "$GH_STUB_DIR/repo" ;;
  "pr view"*)       cat "$GH_STUB_DIR/sha" ;;
  *actions/runs*)   cat "$GH_STUB_DIR/runs" ;;
  *"/status"*)      cat "$GH_STUB_DIR/statuses" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$checksstub/gh"
install_mise_stub "$checksstub"

sha40='9ae7061c0c4b7b4f2b3b1f7a4d6e8c9f0a1b2c3d'
checksenv() { env GH_STUB_DIR="$1" GH_ARGS_FILE="$1/args" PATH="$checksstub:$PATH" \
  "$bindir/gh-pr-checks" "${@:2}"; }
checksfx() {  # $1 = dir, $2 = runs JSON, $3 = statuses JSON
  mkdir -p "$1"; : >"$1/args"
  echo 'knagiri/dotrc' >"$1/repo"; echo "$sha40" >"$1/sha"
  printf '%s' "$2" >"$1/runs"; printf '%s' "$3" >"$1/statuses"
}

# Case A: everything green -> has_failure false, and the Actions query filters by
# head_sha server-side while nothing touches the (403-under-fine-grained-PAT)
# check-runs endpoint.
fx="$checksstub/a"
checksfx "$fx" \
  '{"workflow_runs":[{"name":"Lint","status":"completed","conclusion":"success"},
                     {"name":"Test","status":"completed","conclusion":"skipped"}]}' \
  '{"statuses":[{"context":"ci/external","state":"success"}]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.pr == 537' >/dev/null \
  && printf '%s' "$out" | jq -e --arg s "$sha40" '.sha == $s' >/dev/null \
  && printf '%s' "$out" | jq -e '.has_failure == false and .pending_count == 0' >/dev/null \
  && printf '%s' "$out" | jq -e '.checks | length == 3' >/dev/null \
  && printf '%s' "$out" | jq -e '.summary == "3 checks: 3 success, 0 pending, 0 failure"' >/dev/null \
  && grep -qF "head_sha=$sha40" "$fx/args" \
  && ! grep -qF 'check-runs' "$fx/args"; then
  echo "ok: gh-pr-checks reports a green PR (skipped is not a failure) via actions+statuses"
else echo "FAIL: gh-pr-checks green rc=$rc out=$out"; fail=1; fi

# Case B: a failed run, a queued run, a non-enumerated-status run ("waiting",
# which is a real Actions run status but not one of the literal enum values
# is_pending used to check) and a failed commit status are all counted.
fx="$checksstub/b"
checksfx "$fx" \
  '{"workflow_runs":[{"name":"Lint","status":"completed","conclusion":"failure"},
                     {"name":"Test","status":"queued","conclusion":null},
                     {"name":"Deploy","status":"waiting","conclusion":null}]}' \
  '{"statuses":[{"context":"ci/external","state":"error"},
                {"context":"ci/slow","state":"pending"}]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.has_failure == true' >/dev/null \
  && printf '%s' "$out" | jq -e '.pending_count == 3' >/dev/null \
  && printf '%s' "$out" | jq -e '.summary == "5 checks: 0 success, 3 pending, 2 failure"' >/dev/null; then
  echo "ok: gh-pr-checks flags failures and counts pending (incl. non-enumerated 'waiting' status) across both sources"
else echo "FAIL: gh-pr-checks failure rc=$rc out=$out"; fail=1; fi

# Case C: no CI at all -> valid, empty, non-failing report.
fx="$checksstub/c"
checksfx "$fx" '{"workflow_runs":[]}' '{"statuses":[]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.checks == [] and .has_failure == false and .pending_count == 0' >/dev/null; then
  echo "ok: gh-pr-checks reports an empty, non-failing state when no CI ran"
else echo "FAIL: gh-pr-checks empty rc=$rc out=$out"; fail=1; fi

# Case D: a runs payload past MAX_ARG_STRLEN (128 KiB / 131072 B) -- the
# regression this PR fixes. The old `--argjson runs "$runs"` implementation puts
# $runs on argv as a single element; Linux caps any *single* argv element at
# MAX_ARG_STRLEN regardless of the larger ARG_MAX total, so execve fails with
# E2BIG (the shell reports "Argument list too long") once $runs alone crosses
# that line. Piping to jq's stdin (this PR's fix) never goes through execve for
# the payload, so it has no such ceiling. The fixture is built here rather than
# committed so no ~370 KB JSON blob lives in the repo; the size assertion below
# guards against the generator silently drifting under the threshold and the
# case going quiet.
fx="$checksstub/d"
mkdir -p "$fx"; : >"$fx/args"
echo 'knagiri/dotrc' >"$fx/repo"; echo "$sha40" >"$fx/sha"
jq -nc '{workflow_runs: [range(4000) | {name: "Workflow-\(.)-with-a-fairly-long-name", status: "completed", conclusion: "success"}]}' >"$fx/runs"
printf '%s' '{"statuses":[]}' >"$fx/statuses"
[ "$(wc -c <"$fx/runs")" -gt 131072 ] \
  || { echo "FAIL: gh-pr-checks Case D fixture is not past MAX_ARG_STRLEN, test would be a no-op"; fail=1; }
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.checks | length == 4000' >/dev/null \
  && printf '%s' "$out" | jq -e '.summary == "4000 checks: 4000 success, 0 pending, 0 failure"' >/dev/null; then
  echo "ok: gh-pr-checks handles a runs payload past MAX_ARG_STRLEN (128 KiB argv element cap)"
else echo "FAIL: gh-pr-checks Case D rc=$rc out=${out:0:200}"; fail=1; fi

# Case E: superseded runs -- `concurrency: cancel-in-progress` leaves the killed
# run (cancelled) next to its replacement (success) under the same head SHA, and
# the stale cancelled one used to pin has_failure to true forever. Shaped after
# the measurement that prompted the fix, including the `Go Lint and Build` /
# `Go Test` pair sharing run_numbers 5119/5120: run_number is per-workflow, so a
# global comparison would be meaningless and the grouping by workflow_id is
# load-bearing (each same-named pair below shares one workflow_id, standing in
# for "same workflow file").
fx="$checksstub/e"
checksfx "$fx" \
  '{"workflow_runs":[{"name":"Packages Tests","status":"completed","conclusion":"cancelled","run_number":9525,"workflow_id":701},
                     {"name":"Packages Tests","status":"completed","conclusion":"success","run_number":9526,"workflow_id":701},
                     {"name":"Go Lint and Build","status":"completed","conclusion":"cancelled","run_number":5119,"workflow_id":702},
                     {"name":"Go Lint and Build","status":"completed","conclusion":"success","run_number":5120,"workflow_id":702},
                     {"name":"Go Test","status":"completed","conclusion":"success","run_number":5119,"workflow_id":703},
                     {"name":"Go Test","status":"completed","conclusion":"success","run_number":5120,"workflow_id":703}]}' \
  '{"statuses":[]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.has_failure == false and .pending_count == 0' >/dev/null \
  && printf '%s' "$out" | jq -e '.summary == "6 checks: 6 success, 0 pending, 0 failure"' >/dev/null \
  && printf '%s' "$out" | jq -e '[.checks[] | select(.conclusion == "cancelled")] | length == 2 and all(.superseded)' >/dev/null \
  && printf '%s' "$out" | jq -e '[.checks[] | select(.run_number == 9526 or .run_number == 5120)] | all(.superseded | not)' >/dev/null; then
  echo "ok: gh-pr-checks does not count a cancelled run superseded by a newer completed run of the same workflow"
else echo "FAIL: gh-pr-checks superseded rc=$rc out=$out"; fail=1; fi

# Case F: a lone cancelled run still fails. A human stop or a job-level timeout
# looks exactly like this, and reading it as "passed" is the dangerous direction,
# so the exemption in case E must not generalise into an unconditional dedup.
# `Lint` carries a much higher run_number than the cancelled `E2E`: comparing
# run_numbers without grouping by workflow_id would wrongly exonerate E2E here.
fx="$checksstub/f"
checksfx "$fx" \
  '{"workflow_runs":[{"name":"E2E","status":"completed","conclusion":"cancelled","run_number":11,"workflow_id":810},
                     {"name":"Lint","status":"completed","conclusion":"success","run_number":99,"workflow_id":820}]}' \
  '{"statuses":[]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.has_failure == true' >/dev/null \
  && printf '%s' "$out" | jq -e '.summary == "2 checks: 1 success, 0 pending, 1 failure"' >/dev/null \
  && printf '%s' "$out" | jq -e '.checks | all(.superseded | not)' >/dev/null; then
  echo "ok: gh-pr-checks still counts a lone cancelled run as a failure (no unconditional dedup)"
else echo "FAIL: gh-pr-checks lone cancelled rc=$rc out=$out"; fail=1; fi

# Case G: the three ways "newer completed run of the same workflow" can fail to
# hold. All must resolve conservatively, i.e. the cancelled run keeps counting:
# - Twin: the same-workflow run shares the run_number, so neither is newer.
# - NoKey: the cancelled run has no ordering key, so nothing can be shown newer.
# - Racing: the replacement exists but has not completed, so it cannot yet
#   vouch for anything -- the gate stays shut until it does.
fx="$checksstub/g"
checksfx "$fx" \
  '{"workflow_runs":[{"name":"Twin","status":"completed","conclusion":"cancelled","run_number":7,"workflow_id":831},
                     {"name":"Twin","status":"completed","conclusion":"success","run_number":7,"workflow_id":831},
                     {"name":"NoKey","status":"completed","conclusion":"cancelled","run_number":null,"workflow_id":832},
                     {"name":"NoKey","status":"completed","conclusion":"success","run_number":8,"workflow_id":832},
                     {"name":"Racing","status":"completed","conclusion":"cancelled","run_number":3,"workflow_id":833},
                     {"name":"Racing","status":"in_progress","conclusion":null,"run_number":4,"workflow_id":833}]}' \
  '{"statuses":[]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.has_failure == true and .pending_count == 1' >/dev/null \
  && printf '%s' "$out" | jq -e '.summary == "6 checks: 2 success, 1 pending, 3 failure"' >/dev/null \
  && printf '%s' "$out" | jq -e '[.checks[] | select(.conclusion == "cancelled")] | length == 3 and all(.superseded | not)' >/dev/null; then
  echo "ok: gh-pr-checks treats an equal run_number, a missing run_number and an unfinished replacement as not superseding"
else echo "FAIL: gh-pr-checks superseded boundaries rc=$rc out=$out"; fail=1; fi

# Case H: a run with no workflow_id (the "name" field this dedup used to group
# by is nullable in GitHub's schema, and `--jq` turns any missing/nullable field
# into JSON null) must not abort the wrapper. jq's object-index operator raises
# a hard error ("Cannot index object with null") on a null key *before* the `//`
# fallback ever runs, so a naive `$newest[.workflow_id]` crashes jq with exit
# code 5 instead of falling through to -1. Regression check for that; run
# against the pre-fix jq program to confirm this actually fails there.
fx="$checksstub/h"
checksfx "$fx" \
  '{"workflow_runs":[{"name":null,"status":"completed","conclusion":"success","run_number":12,"workflow_id":null}]}' \
  '{"statuses":[]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.has_failure == false and .pending_count == 0' >/dev/null \
  && printf '%s' "$out" | jq -e '.summary == "1 checks: 1 success, 0 pending, 0 failure"' >/dev/null; then
  echo "ok: gh-pr-checks does not abort on a run with a null grouping key"
else echo "FAIL: gh-pr-checks null-key rc=$rc out=$out"; fail=1; fi

# Case I: two distinct workflow *files* sharing the same name: run_number is
# per-file, so file A's high run_number must not exonerate file B's cancelled
# run just because jq grouped them by name. workflow_id (unique per file) is
# the correct grouping key; name is not. This is the dangerous direction (a
# real cancellation read as passed), unlike Case F's isolation by different
# names -- here the names collide and only workflow_id keeps them apart.
fx="$checksstub/i"
checksfx "$fx" \
  '{"workflow_runs":[{"name":"CI","status":"completed","conclusion":"cancelled","run_number":10,"workflow_id":901},
                     {"name":"CI","status":"completed","conclusion":"success","run_number":900,"workflow_id":902}]}' \
  '{"statuses":[]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '.has_failure == true' >/dev/null \
  && printf '%s' "$out" | jq -e '.summary == "2 checks: 1 success, 0 pending, 1 failure"' >/dev/null \
  && printf '%s' "$out" | jq -e '[.checks[] | select(.conclusion == "cancelled")] | length == 1 and all(.superseded | not)' >/dev/null; then
  echo "ok: gh-pr-checks does not let a same-named different-workflow_id run supersede a real cancellation"
else echo "FAIL: gh-pr-checks same-name distinct-workflow_id rc=$rc out=$out"; fail=1; fi

# pr_checks_includes_run_id: each Actions run carries its run id (a caller opens
# the run with it), and a commit status, which has no run, carries null. The
# stub ignores --jq, so the projection is checked through the args it was sent.
fx="$checksstub/runid"
checksfx "$fx" \
  '{"workflow_runs":[{"id":101,"name":"CI","status":"completed","conclusion":"cancelled","run_number":3,"workflow_id":950}]}' \
  '{"statuses":[{"context":"ci/external","state":"success"}]}'
out=$(checksenv "$fx" 537 2>/dev/null); rc=$?
if [ "$rc" -eq 0 ] \
  && printf '%s' "$out" | jq -e '[.checks[] | select(.source == "actions")][0].id == 101' >/dev/null \
  && printf '%s' "$out" | jq -e '[.checks[] | select(.source == "status")][0].id == null' >/dev/null \
  && grep -q '{id, name, status' "$fx/args"; then
  echo "ok: gh-pr-checks includes each Actions run's id"
else echo "FAIL: gh-pr-checks run id rc=$rc out=$out"; fail=1; fi

# gh-pr-checks: missing / non-numeric / extra-flag arg fail (no flag passthrough).
PATH="$checksstub:$PATH" "$bindir/gh-pr-checks" >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-pr-checks missing arg fails" || { echo "FAIL: gh-pr-checks missing arg"; fail=1; }
PATH="$checksstub:$PATH" "$bindir/gh-pr-checks" 9z >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-pr-checks non-numeric fails" || { echo "FAIL: gh-pr-checks non-numeric"; fail=1; }
PATH="$checksstub:$PATH" "$bindir/gh-pr-checks" 42 --watch >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: gh-pr-checks rejects extra flag arg" || { echo "FAIL: gh-pr-checks extra flag"; fail=1; }

# --- gh-await-reviews -------------------------------------------------------
# gh-await-reviews consumes gh's *output* across several calls per poll (its own
# PR view, then gh-pr-checks' and gh-pr-comments' calls, then the commit
# statuses), so its stub answers each call from raw API fixtures and applies the
# caller's --jq the way gh does. A poll is counted on the PR view that asks for
# `commits` (only gh-await-reviews' own view does); poll <n> reads $AW_DIR/<n>/,
# and the last directory repeats once the polls outrun the fixtures.
#
# The script runs on its simulated clock (GH_AWAIT_REVIEWS_CLOCK_FILE): a poll's
# wait advances the clock file by GH_AWAIT_REVIEWS_POLL instead of sleeping, so
# no case waits in real time. Fixture times are written relative to $T0, the
# clock's start.
awaitstub="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$stubdir" "$checksstub" "$awaitstub"' EXIT
cat >"$awaitstub/gh" <<'STUB'
#!/usr/bin/env bash
jqexpr="" prev="" json="" query=""
for a in "$@"; do
  [ "$prev" = "--jq" ] && jqexpr="$a"
  [ "$prev" = "--json" ] && json="$a"
  case "$a" in query=*) query="$a" ;; esac
  prev="$a"
done
count="$AW_DIR/.count"
n=$(cat "$count" 2>/dev/null || echo 0)
if [ "$1 $2" = "pr view" ]; then
  case ",$json," in *,commits,*) n=$((n + 1)); printf '%s' "$n" >"$count" ;; esac
  # $AW_DIR/fail_polls: poll numbers (or "all") whose reads fail.
  case ",$json," in *,commits,*)
    if [ -f "$AW_DIR/fail_polls" ] && case " $(cat "$AW_DIR/fail_polls") " in *" all "*|*" $n "*) true ;; *) false ;; esac; then
      echo "stub: poll $n fails" >&2; exit 1
    fi ;;
  esac
fi
d="$AW_DIR/$n"
# The newest fixture at or before this poll.
[ -d "$d" ] || d="$AW_DIR/$(ls "$AW_DIR" | grep -E '^[0-9]+$' | sort -n | awk -v n="$n" '$1 <= n' | tail -1)"
case "$*" in
  "repo view"*) f="$AW_DIR/repo.json" ;;
  "pr view"*)   f="$d/pr.json"
    # gh-pr-checks asks only for headRefOid; pr_checks.json, when present, is its answer.
    [ "$json" = headRefOid ] && [ -f "$d/pr_checks.json" ] && f="$d/pr_checks.json" ;;
  *actions/runs*) f="$d/runs.json" ;;
  *"/statuses"*) f="$d/statuses.json" ;;
  *"/status"*)   f="$d/status.json" ;;
  *) case "$query" in
       *"reviews(first"*) f="$d/reviews.json" ;;
       *"comments(first"*) f="$d/comments.json" ;;
       *) echo "unexpected gh call: $*" >&2; exit 1 ;;
     esac ;;
esac
# Like gh: a string result prints raw, anything else as compact JSON.
if [ -n "$jqexpr" ]; then jq -rc "$jqexpr" "$f"; else cat "$f"; fi
STUB
chmod +x "$awaitstub/gh"
install_mise_stub "$awaitstub"

T0=1700000000
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
HEAD_OID='bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'
OLD_OID='aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'
aw_new() {  # aw_new <name> -> a fresh fixture dir in $aw
  aw="$awaitstub/$1"; rm -rf "$aw"; mkdir -p "$aw"
  printf '{"owner":{"login":"example-org"},"name":"example-repo"}' >"$aw/repo.json"
}
# aw_poll <n> <created> <runs-json> <statuses-json> <reviews-json> <comments-json> [<committed epoch>]
# Times in the JSON are already ISO strings. The head commit's committedDate is
# $T0 - 1000 unless given, so the base time comes from createdAt or --since.
aw_poll() {
  local d="$aw/$1"; mkdir -p "$d"
  jq -n --arg c "$2" --arg h "$HEAD_OID" --arg hd "$(iso "${7:-$((T0 - 1000))}")" \
    '{author: {login: "example-author"}, createdAt: $c, headRefOid: $h,
      commits: [{oid: $h, committedDate: $hd}]}' >"$d/pr.json"
  printf '{"workflow_runs":%s}' "$3" >"$d/runs.json"
  printf '{"statuses":[]}' >"$d/status.json"
  printf '%s' "$4" >"$d/statuses.json"
  jq -n --argjson n "$5" '{data: {repository: {pullRequest: {reviews: {pageInfo: {hasNextPage: false, endCursor: null}, nodes: $n}}}}}' >"$d/reviews.json"
  jq -n --argjson n "$6" '{data: {repository: {pullRequest: {comments: {pageInfo: {hasNextPage: false, endCursor: null}, nodes: $n}}}}}' >"$d/comments.json"
}
run_done='[{"id":11,"name":"CI","status":"completed","conclusion":"success","run_number":1,"workflow_id":5}]'
run_pending='[{"id":11,"name":"CI","status":"in_progress","conclusion":null,"run_number":1,"workflow_id":5}]'
run_failed='[{"id":11,"name":"CI","status":"completed","conclusion":"failure","run_number":1,"workflow_id":5}]'
comment() {  # comment <login> <type> <created epoch> [<updated epoch>]
  jq -nc --arg l "$1" --arg t "$2" --arg c "$(iso "$3")" --arg u "$(iso "${4:-$3}")" \
    '{id: "IC_\($l)", author: {login: $l, __typename: $t}, body: "x", createdAt: $c, updatedAt: $u}'
}
review() {  # review <login> <type> <commit> <epoch>
  jq -nc --arg l "$1" --arg t "$2" --arg o "$3" --arg s "$(iso "$4")" \
    '{id: "PRR_\($l)", author: {login: $l, __typename: $t}, state: "COMMENTED", body: "x", commit: {oid: $o}, submittedAt: $s, updatedAt: $s}'
}
status() {  # status <creator> <state> <updated epoch> [<id> [<context>]]
  jq -nc --arg c "$1" --arg s "$2" --arg u "$(iso "$3")" --argjson id "${4:-1}" --arg x "${5:-review}" \
    '{id: $id, context: $x, state: $s, creator: {login: $c}, updated_at: $u}'
}
# aw_run <bindir> [args...]: runs on the simulated clock with the defaults
# (N=90, Q=30, cap 600) unless the caller exported overrides; the poll is 10s.
aw_run() {
  printf '%s\n' "$T0" >"$aw/.clock"; rm -f "$aw/.count"
  env AW_DIR="$aw" GH_AWAIT_REVIEWS_CLOCK_FILE="$aw/.clock" GH_AWAIT_REVIEWS_POLL="${AW_POLL:-10}" \
    GH_AWAIT_REVIEWS_SEARCH="${AW_SEARCH:-90}" GH_AWAIT_REVIEWS_CI_ABSENT="${AW_CI_ABSENT:-90}" \
    PATH="$awaitstub:$PATH" "$1/gh-await-reviews" "${@:2}" 2>/dev/null
}
aw_polls() { cat "$aw/.count"; }
now0="$(iso "$T0")"

# Each case below is a function of the bin dir, so the mutants further down can
# rerun exactly the case that should catch them. Each returns 0 on pass and
# leaves its output in $out for the FAIL message.

# await_waits_for_runs_to_appear: no run on poll 1, pending on 2, completed on
# 3. With no search floor (N=0) it still must not return before poll 3: zero
# runs right after a push is "not registered yet", not "done".
case_runs_appear() {
  aw_new runs_appear
  aw_poll 1 "$now0" '[]' '[]' '[]' '[]'
  aw_poll 2 "$now0" "$run_pending" '[]' '[]' '[]'
  aw_poll 3 "$now0" "$run_done" '[]' '[]' '[]'
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  [ "$(aw_polls)" = 3 ] && printf '%s' "$out" | jq -e '.ci == "completed" and .timed_out == false and .head == "'"$HEAD_OID"'"' >/dev/null
}
if case_runs_appear "$bindir"; then echo "ok: gh-await-reviews waits for runs to appear and finish"
else echo "FAIL: gh-await-reviews runs appear polls=$(aw_polls) out=$out"; fail=1; fi

# await_no_ci_uses_n90: no run ever appears -> ci none once 90s have passed
# since the base time, and not before.
case_no_ci() {
  aw_new no_ci
  aw_poll 1 "$now0" '[]' '[]' '[]' '[]'
  out="$(aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.ci == "none" and .timed_out == false and .waited_seconds == 90 and .participants == []' >/dev/null
}
if case_no_ci "$bindir"; then echo "ok: gh-await-reviews treats no run within 90s as no CI, and returns no earlier"
else echo "FAIL: gh-await-reviews no CI out=$out"; fail=1; fi

# The search floor: CI is done on the first look, but a participant that first
# speaks at +70s is still waited for (N=90 keeps the search open), and its 30s
# of quiet is then waited out, past N (+100s).
case_search_floor() {
  aw_new search_floor
  aw_poll 1 "$now0" "$run_done" '[]' '[]' '[]'
  aw_poll 8 "$now0" "$run_done" '[]' '[]' "[$(comment example-reviewer Bot $((T0 + 70)))]"
  out="$(AW_CI_ABSENT=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.ci == "completed" and .waited_seconds == 100
    and .participants == [{login: "example-reviewer", signal: "activity", done: true, last_activity_at: "'"$(iso $((T0 + 70)))"'"}]' >/dev/null
}
if case_search_floor "$bindir"; then echo "ok: gh-await-reviews keeps searching for participants for N even when CI is done at once"
else echo "FAIL: gh-await-reviews search floor out=$out"; fail=1; fi

# await_status_participant: example-bot[bot]'s commit status is pending until
# +100s and success from then on; its GraphQL comment author is example-bot.
# It is one participant, by its status: it does not finish at the comment's 30s
# of quiet (+45s) but at the status's completion plus the status quiet (+110s).
case_status() {
  aw_new status
  local c; c="$(comment example-bot Bot $((T0 + 15)))"
  aw_poll 1 "$now0" "$run_done" "[$(status 'example-bot[bot]' pending "$T0" 1)]" '[]' '[]'
  aw_poll 3 "$now0" "$run_done" "[$(status 'example-bot[bot]' pending "$T0" 1)]" '[]' "[$c]"
  aw_poll 11 "$now0" "$run_done" "[$(status 'example-bot[bot]' success $((T0 + 100)) 2),$(status 'example-bot[bot]' pending "$T0" 1)]" '[]' "[$c]"
  out="$(AW_SEARCH=0 AW_CI_ABSENT=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.waited_seconds == 110 and .timed_out == false
    and (.participants | length) == 1
    and .participants[0].signal == "status" and .participants[0].done
    and .participants[0].login == "example-bot"' >/dev/null
}
if case_status "$bindir"; then echo "ok: gh-await-reviews waits for a participant's commit status, matching its REST and GraphQL logins"
else echo "FAIL: gh-await-reviews status participant out=$out"; fail=1; fi

# Commit-status edges. (1) Two contexts of one creator: success on one does not
# finish it while the other is pending (+50s), then the status quiet runs (+60s).
# (2) Activity after the statuses completed (+105s, status success at +100s)
# restarts the 10s status quiet: done at +120s's poll, not +110s. (3) The PR
# author's own pending status is not a participant.
case_status_more() {
  local c1
  aw_new status_ctx
  c1="$(status example-bot[bot] success $((T0 + 1)) 1 a)"
  aw_poll 1 "$now0" "$run_done" "[$c1,$(status example-bot[bot] pending $((T0 + 1)) 2 b)]" '[]' '[]'
  aw_poll 6 "$now0" "$run_done" "[$c1,$(status example-bot[bot] success $((T0 + 50)) 3 b),$(status example-bot[bot] pending $((T0 + 1)) 2 b)]" '[]' '[]'
  out="$(AW_SEARCH=0 AW_CI_ABSENT=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.waited_seconds == 60 and (.participants | length) == 1 and .participants[0].done' >/dev/null || return 1
  aw_new status_quiet
  aw_poll 1 "$now0" "$run_done" "[$(status example-bot[bot] success $((T0 + 100)) 2)]" '[]' "[$(comment example-bot Bot $((T0 + 105)))]"
  out="$(AW_SEARCH=0 AW_CI_ABSENT=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.waited_seconds == 120 and .participants[0].signal == "status"' >/dev/null || return 1
  aw_new status_author
  aw_poll 1 "$now0" "$run_done" "[$(status example-author pending "$T0" 1)]" '[]' '[]'
  out="$(AW_SEARCH=0 AW_CI_ABSENT=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.participants == [] and .waited_seconds == 0' >/dev/null
}
if case_status_more "$bindir"; then echo "ok: gh-await-reviews handles several status contexts, activity after statuses, and the author's own status"
else echo "FAIL: gh-await-reviews status edges out=$out"; fail=1; fi

# await_activity_participant_q30: a participant without a status is done 30s
# after its last activity (+5s -> +35s, the first poll at or past it is +40s).
case_activity() {
  aw_new activity
  aw_poll 1 "$now0" "$run_done" '[]' '[]' "[$(comment example-person User $((T0 + 5)))]"
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.waited_seconds == 40 and .participants[0].signal == "activity"
    and .last_activity_at == "'"$(iso $((T0 + 5)))"'"' >/dev/null
}
if case_activity "$bindir"; then echo "ok: gh-await-reviews waits out Q=30 after a participant's last activity"
else echo "FAIL: gh-await-reviews activity participant out=$out"; fail=1; fi

# await_ignores_activity_before_base_time: with --since $T0 - 60, a comment made and
# last edited before it is not a participant, while one made before it but
# edited after it is. The PR author's own comment never counts.
case_base_time() {
  aw_new base_time
  aw_poll 1 "$(iso $((T0 - 5000)))" "$run_done" '[]' '[]' \
    "[$(comment example-old Bot $((T0 - 100))),$(comment example-edited Bot $((T0 - 100)) $((T0 - 40))),$(comment example-author User $((T0 - 1)))]"
  out="$(AW_SEARCH=0 aw_run "$1" 42 --since "$(iso $((T0 - 60)))")" || return 1
  printf '%s' "$out" | jq -e '[.participants[].login] == ["example-edited"]
    and .base_time == "'"$(iso $((T0 - 60)))"'"' >/dev/null
}
if case_base_time "$bindir"; then echo "ok: gh-await-reviews ignores activity before the base time (edits after it count)"
else echo "FAIL: gh-await-reviews base time out=$out"; fail=1; fi

# Without --since the activity floor is the HEAD commit's committedDate: the PR
# was created at T0 - 5000, the commit is made at T0, so a comment before T0 is
# not counted (the wait base is the call time T0).
case_head_date() {
  aw_new head_date
  aw_poll 1 "$(iso $((T0 - 5000)))" '[]' '[]' '[]' "[$(comment example-old Bot $((T0 - 100)))]" "$T0"
  out="$(aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.base_time == "'"$(iso "$T0")"'" and .ci == "none" and .waited_seconds == 90
    and .participants == []' >/dev/null
}
if case_head_date "$bindir"; then echo "ok: gh-await-reviews takes the activity floor from the HEAD commit when --since is absent"
else echo "FAIL: gh-await-reviews head date out=$out"; fail=1; fi

# Without --since, a commit made 300s before the call and pushed just before it:
# poll 1 sees no run yet (not registered), poll 2 sees it pending, poll 3
# completed. The CI and search waits run from the call, not from the commit, so
# the wait does not return on poll 1 as "no CI, nobody".
case_late_push() {
  aw_new late_push
  # A comment between the commit and the call still counts: the call time does
  # not raise the activity floor.
  c50="[$(comment example-person User $((T0 - 50)))]"
  aw_poll 1 "$(iso $((T0 - 5000)))" '[]' '[]' '[]' "$c50" $((T0 - 300))
  aw_poll 2 "$(iso $((T0 - 5000)))" "$run_pending" '[]' '[]' "$c50" $((T0 - 300))
  aw_poll 3 "$(iso $((T0 - 5000)))" "$run_done" '[]' '[]' "$c50" $((T0 - 300))
  out="$(aw_run "$1" 42)" || return 1
  [ "$(aw_polls)" -ge 3 ] && printf '%s' "$out" | jq -e '.ci == "completed" and .waited_seconds == 90
    and ([.participants[].login] == ["example-person"])
    and .base_time == "'"$(iso "$T0")"'"' >/dev/null
}
if case_late_push "$bindir"; then echo "ok: gh-await-reviews without --since measures the CI and search waits from the call"
else echo "FAIL: gh-await-reviews late push polls=$(aw_polls) out=$out"; fail=1; fi

# With --since, the call time plays no part: the same fixtures, with --since at
# the commit time, judge "no CI" on poll 1 as before.
case_late_push_since() {
  aw_new late_push_since
  aw_poll 1 "$(iso $((T0 - 5000)))" '[]' '[]' '[]' '[]' $((T0 - 300))
  aw_poll 2 "$(iso $((T0 - 5000)))" "$run_pending" '[]' '[]' '[]' $((T0 - 300))
  out="$(aw_run "$1" 42 --since "$(iso $((T0 - 300)))")" || return 1
  [ "$(aw_polls)" = 1 ] && printf '%s' "$out" | jq -e '.ci == "none" and .waited_seconds == 0
    and .base_time == "'"$(iso $((T0 - 300)))"'"' >/dev/null
}
if case_late_push_since "$bindir"; then echo "ok: gh-await-reviews with --since does not measure the waits from the call"
else echo "FAIL: gh-await-reviews late push --since polls=$(aw_polls) out=$out"; fail=1; fi

# await_ignores_review_for_old_head: a review on the previous HEAD, however
# recent, is not activity on this HEAD.
case_old_head() {
  aw_new old_head
  aw_poll 1 "$now0" "$run_done" '[]' "[$(review example-bot Bot "$OLD_OID" $((T0 + 1)))]" '[]'
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.participants == [] and .last_activity_at == null and .waited_seconds == 0' >/dev/null
}
if case_old_head "$bindir"; then echo "ok: gh-await-reviews ignores a review on the previous HEAD"
else echo "FAIL: gh-await-reviews old head review out=$out"; fail=1; fi

# await_ci_failure_keeps_waiting: a failed CI does not end the wait; the
# participant's quiet is still waited out, and the failure is reported.
case_ci_failure() {
  aw_new ci_failure
  aw_poll 1 "$now0" "$run_failed" '[]' "[$(review example-bot Bot "$HEAD_OID" $((T0 + 5)))]" '[]'
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.ci == "completed" and .has_failure == true and .waited_seconds == 40
    and .participants[0].done' >/dev/null
}
if case_ci_failure "$bindir"; then echo "ok: gh-await-reviews keeps waiting for participants when CI fails"
else echo "FAIL: gh-await-reviews ci failure out=$out"; fail=1; fi

# await_global_cap_600: a status that stays pending forever ends at the 600s
# cap with timed_out, and still exits 0.
case_cap() {
  aw_new cap
  aw_poll 1 "$now0" "$run_done" "[$(status 'example-bot[bot]' pending "$T0")]" '[]' '[]'
  out="$(AW_POLL=60 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.timed_out == true and .waited_seconds == 600 and .ci == "completed"
    and .participants[0].done == false' >/dev/null
}
if case_cap "$bindir"; then echo "ok: gh-await-reviews gives up at 600s with timed_out and exit 0"
else echo "FAIL: gh-await-reviews cap out=$out"; fail=1; fi

# A push while waiting: HEAD moves to a commit made long ago, with no runs yet.
# The moment the new HEAD was seen bounds the base time, so it is not declared
# "no CI" at once.
case_head_moves() {
  aw_new head_moves
  aw_poll 1 "$now0" "$run_pending" '[]' '[]' '[]'
  aw_poll 2 "$now0" '[]' '[]' '[]' '[]'
  jq --arg h "$OLD_OID" '.headRefOid = $h | .commits[0].oid = $h' "$aw/2/pr.json" >"$aw/2/pr.tmp" && mv "$aw/2/pr.tmp" "$aw/2/pr.json"
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.head == "'"$OLD_OID"'" and .ci == "none" and .waited_seconds == 100' >/dev/null
}
if case_head_moves "$bindir"; then echo "ok: gh-await-reviews restarts the CI wait from when it sees HEAD move"
else echo "FAIL: gh-await-reviews head moves out=$out"; fail=1; fi

# A push while waiting: HEAD moves at the poll at +20s (the last poll on the old
# HEAD was +10s). A review for the new HEAD at +15s, after the push and before
# this script saw the new HEAD, still counts; the wait base moves to +20s.
case_head_moves_activity() {
  aw_new head_moves_act
  aw_poll 1 "$now0" "$run_pending" '[]' '[]' '[]'
  aw_poll 3 "$now0" "$run_done" '[]' "[$(review example-bot Bot "$OLD_OID" $((T0 + 15)))]" '[]'
  jq --arg h "$OLD_OID" '.headRefOid = $h | .commits[0].oid = $h' "$aw/3/pr.json" >"$aw/3/pr.tmp" && mv "$aw/3/pr.tmp" "$aw/3/pr.json"
  jq -n --arg h "$OLD_OID" '{headRefOid: $h}' >"$aw/3/pr_checks.json"
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.head == "'"$OLD_OID"'" and .base_time == "'"$(iso $((T0 + 20)))"'"
    and [.participants[].login] == ["example-bot"] and .last_activity_at == "'"$(iso $((T0 + 15)))"'"' >/dev/null
}
if case_head_moves_activity "$bindir"; then echo "ok: gh-await-reviews counts activity between a push and the poll that saw the new HEAD"
else echo "FAIL: gh-await-reviews head moves activity out=$out"; fail=1; fi

# A poll whose CI report is for another HEAD than the PR view (a push between the
# two reads) decides nothing: poll 1 would be done at once, so the wait must
# carry on to poll 2.
case_checks_mismatch() {
  aw_new checks_mismatch
  aw_poll 1 "$now0" "$run_done" '[]' '[]' '[]'
  jq -n --arg h "$OLD_OID" '{headRefOid: $h}' >"$aw/1/pr_checks.json"
  aw_poll 2 "$now0" "$run_done" '[]' '[]' '[]'
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  [ "$(aw_polls)" = 2 ] && printf '%s' "$out" | jq -e '.waited_seconds == 10 and .head == "'"$HEAD_OID"'" and .timed_out == false' >/dev/null
}
if case_checks_mismatch "$bindir"; then echo "ok: gh-await-reviews ignores a poll whose CI report is for another HEAD"
else echo "FAIL: gh-await-reviews checks mismatch polls=$(aw_polls) out=$out"; fail=1; fi

# A failed read is retried on the next poll; if every poll fails the cap yields
# a report with head null, still exit 0.
case_fetch_fails() {
  aw_new fetch_fail
  aw_poll 1 "$now0" "$run_done" '[]' '[]' '[]'
  printf '1' >"$aw/fail_polls"
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  [ "$(aw_polls)" = 2 ] && printf '%s' "$out" | jq -e '.waited_seconds == 10 and .head == "'"$HEAD_OID"'" and .timed_out == false' >/dev/null || return 1
  printf 'all' >"$aw/fail_polls"
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '. == {pr: 42, head: null, base_time: null, ci: "timed_out", has_failure: false,
    participants: [], timed_out: true, waited_seconds: 600, last_activity_at: null}' >/dev/null
}
if case_fetch_fails "$bindir"; then echo "ok: gh-await-reviews retries a failed read and reports head null when every read fails"
else echo "FAIL: gh-await-reviews fetch fails out=$out"; fail=1; fi

# A timestamp that does not parse is ignored instead of aborting the report.
case_bad_time() {
  aw_new bad_time
  aw_poll 1 "$now0" "$run_done" '[]' '[]' \
    '[{"id":"IC_x","author":{"login":"example-bot","__typename":"Bot"},"body":"x","createdAt":"garbage","updatedAt":"garbage"}]'
  out="$(AW_SEARCH=0 aw_run "$1" 42)" || return 1
  printf '%s' "$out" | jq -e '.pr == 42 and .participants == [] and .last_activity_at == null' >/dev/null
}
if case_bad_time "$bindir"; then echo "ok: gh-await-reviews ignores an unparseable timestamp instead of crashing"
else echo "FAIL: gh-await-reviews bad timestamp out=$out"; fail=1; fi

# await_no_bot_name_literals: the rule names no bot.
if ! rg -qi 'copilot|coderabbit' "$bindir/gh-await-reviews"; then
  echo "ok: gh-await-reviews names no review bot"
else echo "FAIL: gh-await-reviews contains a bot name: $(rg -ni 'copilot|coderabbit' "$bindir/gh-await-reviews")"; fail=1; fi

# Discrimination: each mutant removes one guard and must break the case that
# covers it.
awmut="$awaitstub/mutant"
aw_mutant() {  # aw_mutant <name> <sed expression> <case fn>
  rm -rf "${awmut:?}/$1"; mkdir -p "$awmut/$1"; cp -a "$bindir/." "$awmut/$1/"
  if ! mutate_file "$bindir/gh-await-reviews" "$awmut/$1/gh-await-reviews" "$2"; then
    echo "FAIL: gh-await-reviews mutant '$1': $mutate_err"; fail=1; return
  fi
  if "$3" "$awmut/$1"; then echo "FAIL: gh-await-reviews mutant '$1' still passes $3"; fail=1
  else echo "ok: mutant '$1' is caught by $3"; fi
}
# Zero runs read as a finished CI.
aw_mutant norunscheck 's|then (if $now - $wait_base >= $ci_absent then "none" else "waiting" end)|then "completed"|' case_runs_appear
# No search floor.
aw_mutant nosearchfloor 's|and $now - $wait_base >= $search) as $searched|) as $searched|' case_search_floor
# No [bot] normalisation: the REST and GraphQL logins become two participants.
aw_mutant nobotnorm 's/ | sub("[^"]*bot[^"]*"; "")//' case_status
# The HEAD change no longer bounds the base time.
aw_mutant noheadseen 's|new_seen="$now"; new_floor|:; new_floor|' case_head_moves

# Activity floor and wait base are separate: the wait base must not cut activity off.
aw_mutant actfloor 's/\.t >= \$act_base/.t >= $wait_base/' case_head_moves_activity
# The HEAD commit's date no longer feeds the activity floor.
aw_mutant noheaddate 's/else (\$meta.headDate | ep) end/else null end/' case_head_date
# The call time no longer bounds the wait base when --since is absent.
aw_mutant nostarted 's/(if \$since == "" then \$started else null end)/null/' case_late_push
# The call time bounds the wait base even with --since.
aw_mutant startedalways 's/(if \$since == "" then \$started else null end)/$started/' case_late_push_since
# The call time raises the activity floor too.
aw_mutant actstarted 's/(if \$act_floor != "" then (\$act_floor | tonumber) else null end) \]/(if $act_floor != "" then ($act_floor | tonumber) else null end), $started ]/' case_late_push
# A CI report for another HEAD is accepted.
aw_mutant nochecksha 's/ = "\$head" \] || {/ = "$head" ] || : || {/' case_checks_mismatch
# A failed read ends the run instead of retrying.
aw_mutant noretry 's/    && head=\$(printf/    || exit 1; head=$(printf/' case_fetch_fails

# gh-await-reviews: bad arguments fail before any gh call.
mkdir -p "$awaitstub/none"
for args in "" "9z" "42 --watch" "42 --since" "42 --since yesterday" "42 --until 2020-01-01T00:00:00Z"; do
  # shellcheck disable=SC2086  # the words of $args are the arguments
  PATH="$awaitstub:$PATH" AW_DIR="$awaitstub/none" "$bindir/gh-await-reviews" $args >/dev/null 2>&1; rc=$?
  if [ "$rc" -ne 0 ] && [ ! -e "$awaitstub/none/.count" ]; then echo "ok: gh-await-reviews rejects '$args'"
  else echo "FAIL: gh-await-reviews accepted '$args' rc=$rc"; fail=1; fi
done

# --- mise env plumbing (bin/lib/gh-mise.sh) ---------------------------------
# Every wrapper must reach gh through `MISE_ENV=gh mise exec -C <repo root> --
# gh`: the PAT lives in mise.gh.local.toml, which mise reads only under
# MISE_ENV=gh, so it stays out of every shell's (and the bg daemon's) env and is
# loaded here at call time instead. Three things are asserted: the prefix is
# there, it carries MISE_ENV=gh, and the directory it names is the repo TOPLEVEL
# rather than the caller's cwd (the wrappers are run from a subdirectory to make
# those two differ). MISE_ENV is unset on the way in so an ambient value cannot
# satisfy the check.
#
# rc is deliberately not asserted in the sweep below: gh-pr-checks and
# gh-await-reviews consume gh's *output*, which the plain recorder does not
# supply. What is under test here is the prefix, not the wrapper's own logic --
# that is covered case by case above.
miserepo="$stubdir/miserepo"
mkdir -p "$miserepo/sub"
git -C "$miserepo" init -q
miserepo_real="$(cd "$miserepo" && pwd -P)"
miseargs="$stubdir/miseargs"

# gh-issue-mark-delegated is not here: it runs gh in its own repo rather than
# the caller's, which its own section checks.
wrappers="gh-automerge gh-await-reviews gh-list-threads gh-pr-checks gh-pr-comments gh-pr-edit-body gh-reply-thread gh-resolve-thread"
printf 'body\n' >"$miserepo/sub/body.md"
wrapper_arg() {  # the arguments each wrapper's validation accepts
  case "$1" in
    gh-resolve-thread) echo 'PRRT_kwABC' ;;
    gh-pr-edit-body) echo 42 body.md ;;
    gh-reply-thread) echo PRRT_kwABC body.md ;;
    *) echo 42 ;;
  esac
}

# Runs <wrapper> from a subdirectory of $miserepo with the stubs on PATH.
# $2 (optional) overrides PATH, which the no-mise cases below need.
mise_run() {  # mise_run <bindir> <wrapper> [path]
  : >"$miseargs"; : >"$stubdir/args"; : >"$stubdir/pwd"
  local wargs; read -ra wargs <<<"$(wrapper_arg "$2")"
  ( cd "$miserepo/sub" && env -u MISE_ENV GH_ARGS_FILE="$stubdir/args" \
      MISE_ARGS_FILE="$miseargs" GH_PWD_FILE="$stubdir/pwd" \
      GH_AWAIT_REVIEWS_TIMEOUT=1 GH_AWAIT_REVIEWS_QUIET=0 \
      GH_AWAIT_REVIEWS_GRACE=0 GH_AWAIT_REVIEWS_POLL=1 \
      PATH="${3:-$stubdir:$PATH}" "$1/$2" "${wargs[@]}" ) >/dev/null 2>&1
}

# True when the recorded mise argv is exactly the `exec -C <toplevel> -- gh`
# prefix this change is about, called with MISE_ENV=gh.
went_through_mise() {
  grep -qxF '[mise:MISE_ENV=gh]' "$miseargs" \
    && grep -qxF '[mise:exec]' "$miseargs" \
    && grep -qxF '[mise:-C]' "$miseargs" \
    && grep -qxF "[mise:$miserepo_real]" "$miseargs" \
    && grep -qxF '[mise:--]' "$miseargs" \
    && grep -qxF '[mise:gh]' "$miseargs"
}

for w in $wrappers; do
  mise_run "$bindir" "$w"
  if went_through_mise; then
    echo "ok: $w reaches gh through MISE_ENV=gh mise exec -C <repo toplevel>"
  else echo "FAIL: $w mise prefix mise=$(cat "$miseargs" 2>/dev/null)"; fail=1; fi
done

# Discrimination (evidence-over-guesswork §4). gh-mise.sh is a new file, so
# running these assertions against the pre-change wrappers would only prove the
# symbol did not exist yet. Instead the NEW code is mutated, one branch at a
# time, and each mutant must break the case that covers that branch. Mutants A
# and B rewrite the single `command -v mise` condition and mutant C drops the
# MISE_ENV=gh assignment, so all stay syntactically valid; mutate_file
# (test/lib/mutate.sh) guards against the sed failing, silently matching nothing
# or emptying the file, and the checks below rotting into no-ops.
mutantdir="$stubdir/mutant"
mk_mutant() {  # mk_mutant <name> <sed expression applied to gh-mise.sh>
  rm -rf "${mutantdir:?}/${1:?}"; mkdir -p "${mutantdir:?}/${1:?}"
  cp -a "$bindir/." "$mutantdir/$1/"
  mutate_file "$bindir/lib/gh-mise.sh" "$mutantdir/$1/lib/gh-mise.sh" "$2" \
    || { echo "FAIL: mutant '$1' of gh-mise.sh: $mutate_err"; fail=1; }
}

# Mutant A: mise is never used even though it is installed. The sweep above
# must fail against it -- otherwise those assertions were passing for some
# reason other than the prefix.
mk_mutant nomise 's|command -v mise >/dev/null 2>&1|false|'
mise_run "$mutantdir/nomise" gh-pr-comments
if ! went_through_mise && grep -qxF '[graphql]' "$stubdir/args"; then
  echo "ok: forcing gh-mise.sh down its fallback branch loses the mise prefix (the sweep above is discriminating)"
else echo "FAIL: nomise mutant still recorded a mise prefix: $(cat "$miseargs" 2>/dev/null)"; fail=1; fi

# The no-mise environment for the two cases below: a PATH with the stubs but
# without mise anywhere. Stripping is iterative because mise may sit in more
# than one PATH entry. The control assertion is what keeps these cases honest:
# if mise were still reachable, "falls back" would pass vacuously.
nomise_path="$PATH"
while d="$(PATH="$nomise_path" command -v mise 2>/dev/null)"; do
  d="$(dirname "$d")"
  nomise_path="$(printf '%s' "$nomise_path" | tr ':' '\n' | grep -vxF "$d" | paste -sd: -)"
done
nomisedir="$stubdir/nomise"; mkdir -p "$nomisedir"
cp "$stubdir/gh" "$nomisedir/gh"
nomise_path="$nomisedir:$nomise_path"
if ! PATH="$nomise_path" command -v mise >/dev/null 2>&1; then
  echo "ok: the no-mise PATH really has no mise on it"
else echo "FAIL: no-mise PATH still resolves mise; the fallback cases would pass vacuously"; fail=1; fi

# With no mise installed the wrapper still runs gh -- and still runs it in the
# repo toplevel, so which repo a wrapper targets does not depend on whether
# mise happens to be installed.
mise_run "$bindir" gh-pr-comments "$nomise_path"
if grep -qxF '[graphql]' "$stubdir/args" && [ ! -s "$miseargs" ] \
  && [ "$(cat "$stubdir/pwd" 2>/dev/null)" = "$miserepo_real" ]; then
  echo "ok: with no mise on PATH the wrapper calls gh directly, still in the repo toplevel"
else echo "FAIL: no-mise fallback args=$(cat "$stubdir/args" 2>/dev/null) pwd=$(cat "$stubdir/pwd" 2>/dev/null)"; fail=1; fi

# Mutant B: the fallback branch is removed (the condition is always true), so a
# machine without mise gets `mise: command not found`. The case above must fail
# against it -- that is what shows the fallback is load-bearing rather than
# decorative.
mk_mutant alwaysmise 's|command -v mise >/dev/null 2>&1|true|'
mise_run "$mutantdir/alwaysmise" gh-pr-comments "$nomise_path"
if [ ! -s "$stubdir/args" ]; then
  echo "ok: removing the fallback breaks the wrapper when mise is absent (the case above is discriminating)"
else echo "FAIL: alwaysmise mutant still reached gh without mise: $(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# Mutant C: MISE_ENV=gh is dropped, which is exactly the pre-fix call. The sweep
# must fail against it; the prefix is otherwise intact, so this isolates the
# MISE_ENV assertion from the rest of went_through_mise.
mk_mutant nomiseenv 's|MISE_ENV=gh ||'
mise_run "$mutantdir/nomiseenv" gh-pr-comments
if ! went_through_mise && grep -qxF '[mise:exec]' "$miseargs"; then
  echo "ok: dropping MISE_ENV=gh fails the sweep while the rest of the prefix survives (the MISE_ENV check is discriminating)"
else echo "FAIL: nomiseenv mutant mise=$(cat "$miseargs" 2>/dev/null)"; fail=1; fi

# With the real mise: a repo holding both mise.local.toml and mise.gh.local.toml
# must keep the gh one out of plain `mise env` (what `mise activate` puts in a
# shell, and so in the bg daemon) while gh_mise hands it to gh. Hermetic: the
# repo is trusted via MISE_TRUSTED_CONFIG_PATHS rather than the user's trust
# store, the global config is pointed at nothing (so no user-configured tool --
# a mise-managed gh included -- shadows the stub), the config walk stops above
# the temp dir, and an ambient MISE_ENV / GH_TOKEN is removed.
realmise="$(command -v mise 2>/dev/null || true)"
if [ -z "$realmise" ]; then
  echo "skip: no real mise on PATH; the mise.gh.local.toml cases need it"
else
  rmroot="$stubdir/realmise"; rmrepo="$rmroot/repo"
  mkdir -p "$rmrepo/sub" "$rmroot/cfg"
  git -C "$rmrepo" init -q
  rmrepo_real="$(cd "$rmrepo" && pwd -P)"
  printf '[env]\nDOTRC_TEST_PLAIN = "plain-marker"\n' >"$rmrepo/mise.local.toml"
  printf '[env]\nGH_TOKEN = "tok-from-gh-env"\n' >"$rmrepo/mise.gh.local.toml"
  realmise_env() {  # realmise_env <cmd...>
    env -u MISE_ENV -u GH_TOKEN MISE_TRUSTED_CONFIG_PATHS="$rmrepo_real" \
      MISE_CEILING_PATHS="$(cd "$rmroot" && pwd -P)" \
      MISE_GLOBAL_CONFIG_FILE="$rmroot/none.toml" MISE_CONFIG_DIR="$rmroot/cfg" "$@"
  }
  # Runs the wrapper under the real mise with only the gh stub in front of it.
  realmise_run() {  # realmise_run <bindir>
    : >"$stubdir/args"; : >"$stubdir/token"
    ( cd "$rmrepo/sub" && realmise_env GH_ARGS_FILE="$stubdir/args" \
        GH_TOKEN_FILE="$stubdir/token" PATH="$nomisedir:$PATH" \
        "$1/gh-pr-comments" 42 ) >/dev/null 2>&1
  }

  # The plain-marker is the control: it proves mise read this repo's config, so
  # the token's absence is not just a config that was never loaded.
  plain_env="$(realmise_env "$realmise" env -C "$rmrepo_real/sub" 2>/dev/null)"
  if printf '%s' "$plain_env" | grep -qF 'plain-marker' \
    && ! printf '%s' "$plain_env" | grep -qF 'tok-from-gh-env'; then
    echo "ok: plain mise env loads mise.local.toml but not mise.gh.local.toml"
  else echo "FAIL: plain mise env=$plain_env"; fail=1; fi

  realmise_run "$bindir"
  if grep -qxF '[graphql]' "$stubdir/args" \
    && [ "$(cat "$stubdir/token")" = "tok-from-gh-env" ]; then
    echo "ok: gh_mise hands gh the GH_TOKEN from mise.gh.local.toml (real mise)"
  else echo "FAIL: real mise gh_mise args=$(cat "$stubdir/args" 2>/dev/null) token=$(cat "$stubdir/token" 2>/dev/null)"; fail=1; fi

  realmise_run "$mutantdir/nomiseenv"
  if grep -qxF '[graphql]' "$stubdir/args" && [ -z "$(cat "$stubdir/token")" ]; then
    echo "ok: without MISE_ENV=gh the real mise gives gh no token (the case above is discriminating)"
  else echo "FAIL: nomiseenv mutant under real mise args=$(cat "$stubdir/args" 2>/dev/null) token=$(cat "$stubdir/token" 2>/dev/null)"; fail=1; fi
fi

# --- gh-pr-create -----------------------------------------------------------
# Unlike the other wrappers this one passes every flag through: it exists only
# to put the repo's mise env in front of `gh pr create`, which my-create-pr used
# to call directly and which is what actually failed twice in a delegated agent.
# So the assertions are (a) the flags arrive untouched, (b) no flag is added,
# and (c) the two file-reading flags are absolutised before gh's cwd moves.
prcreatedir="$stubdir/prcreate"; mkdir -p "$prcreatedir/sub"
git -C "$prcreatedir" init -q 2>/dev/null || true
prcreate_real="$(cd "$prcreatedir" && pwd -P)"
printf 'REAL\n' >"$prcreatedir/sub/pr.md"
printf 'DECOY\n' >"$prcreatedir/pr.md"

prcreate_run() {  # prcreate_run <bindir> [args...]; runs from $prcreatedir/sub
  : >"$stubdir/args"
  ( cd "$prcreatedir/sub" && env GH_ARGS_FILE="$stubdir/args" \
      PATH="$stubdir:$PATH" "$1/gh-pr-create" "${@:2}" ) >/dev/null 2>&1
}

prcreate_run "$bindir" --title t --body b --base main
if grep -qxF '[pr]' "$stubdir/args" && grep -qxF '[create]' "$stubdir/args" \
  && grep -qxF '[--title]' "$stubdir/args" && grep -qxF '[t]' "$stubdir/args" \
  && grep -qxF '[--body]' "$stubdir/args" && grep -qxF '[b]' "$stubdir/args" \
  && grep -qxF '[--base]' "$stubdir/args" && grep -qxF '[main]' "$stubdir/args" \
  && [ "$(grep -c . "$stubdir/args")" -eq 8 ]; then
  echo "ok: gh-pr-create passes its flags through to gh pr create and adds none"
else echo "FAIL: gh-pr-create passthrough args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# A relative --body-file must still name the caller's file after gh's cwd moves
# to the repo root, where a DECOY of the same name sits. Both spellings, and the
# --body-file=<path> form, go through the same rewrite.
for flag in --body-file -F; do
  prcreate_run "$bindir" "$flag" pr.md
  if grep -qxF "[$prcreate_real/sub/pr.md]" "$stubdir/args"; then
    echo "ok: gh-pr-create absolutises a relative $flag value"
  else echo "FAIL: gh-pr-create $flag args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi
done

# --template is left exactly as given: gh matches it against the repo's own PR
# templates by name, so rewriting it could change what gh looks up.
prcreate_run "$bindir" --template pull_request_template.md
if grep -qxF '[pull_request_template.md]' "$stubdir/args"; then
  echo "ok: gh-pr-create leaves --template untouched (gh resolves it by name)"
else echo "FAIL: gh-pr-create --template args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi
prcreate_run "$bindir" --body-file=pr.md
if grep -qxF "[--body-file=$prcreate_real/sub/pr.md]" "$stubdir/args"; then
  echo "ok: gh-pr-create absolutises the --body-file=<path> form too"
else echo "FAIL: gh-pr-create --body-file= args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# "-" means stdin, not a path, so it must survive untouched.
prcreate_run "$bindir" --body-file -
if grep -qxF '[-]' "$stubdir/args"; then
  echo "ok: gh-pr-create leaves --body-file - alone"
else echo "FAIL: gh-pr-create stdin body args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

# gh-pr-create reaches gh through mise, like every other wrapper.
: >"$miseargs"
( cd "$prcreatedir/sub" && env -u MISE_ENV GH_ARGS_FILE="$stubdir/args" MISE_ARGS_FILE="$miseargs" \
    PATH="$stubdir:$PATH" "$bindir/gh-pr-create" --title t ) >/dev/null 2>&1
if grep -qxF '[mise:exec]' "$miseargs" && grep -qxF "[mise:$prcreate_real]" "$miseargs" \
  && grep -qxF '[mise:gh]' "$miseargs" && grep -qxF '[mise:MISE_ENV=gh]' "$miseargs"; then
  echo "ok: gh-pr-create reaches gh through MISE_ENV=gh mise exec -C <repo toplevel>"
else echo "FAIL: gh-pr-create mise prefix mise=$(cat "$miseargs" 2>/dev/null)"; fail=1; fi

# Discrimination (evidence-over-guesswork §4): with the absolutisation stripped,
# the relative --body-file reaches gh as "pr.md" -- which, from the repo root,
# is the DECOY. `cmp` keeps the check from rotting into a no-op.
prcreatemutant="$stubdir/prcreatemutant"
rm -rf "$prcreatemutant"; mkdir -p "$prcreatemutant"
cp -a "$bindir/." "$prcreatemutant/"
grep -v 'abs-path-arg@dotrc' "$bindir/gh-pr-create" >"$prcreatemutant/gh-pr-create"
chmod +x "$prcreatemutant/gh-pr-create"
if cmp -s "$bindir/gh-pr-create" "$prcreatemutant/gh-pr-create"; then
  echo "FAIL: the gh-pr-create mutant is identical; the cases above are no-ops"; fail=1
fi
prcreate_run "$prcreatemutant" --body-file pr.md
if grep -qxF '[pr.md]' "$stubdir/args"; then
  echo "ok: dropping the absolutisation hands gh the bare relative path (the cases above are discriminating)"
else echo "FAIL: gh-pr-create mutant args=$(cat "$stubdir/args" 2>/dev/null)"; fail=1; fi

exit "$fail"
