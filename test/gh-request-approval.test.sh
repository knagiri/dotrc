#!/usr/bin/env bash
# Tests for bin/gh-request-approval and bin/lib/gh-request-approval.sh (with
# bin/lib/grant-gate.sh, whose own cases are in test/gh-automerge.test.sh).
#
# The logic (bin/lib/gh-request-approval.sh) is run directly with a gh stub
# that plays one PR from files under $state and appends every call to a log.
# The stub never runs the real gh, so no test can start a workflow or merge on
# a real repository. Settings live in a scratch dir (gra_config_root).
#
# The entry (bin/gh-request-approval) is run for real, but only along paths that
# stop before gh: outside a checkout and with -h. Those show the caller's
# environment (HOME, XDG_CONFIG_HOME, a PATH prefix) does not reach it.
# No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
bindir="$here/../bin"
fail=0

tmp="$(mktemp -d)" || { echo 'FAIL: mktemp -d failed'; exit 1; }
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT
tmp="$(cd "$tmp" && pwd -P)" || { echo 'FAIL: cannot resolve tmp'; exit 1; }

sha="$(printf '%040d' 0 | tr 0 a)"
other_sha="$(printf '%040d' 0 | tr 0 b)"
base_sha="$(printf '%040d' 0 | tr 0 c)"
nwo=example-org/example-repo
no_threads='{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[]},"latestOpinionatedReviews":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}}'
thread_json() {  # thread_json <isResolved> <__typename of the first comment's author>
  jq -cn --argjson r "$1" --arg t "$2" \
    '{data:{repository:{pullRequest:{reviewThreads:{pageInfo:{hasNextPage:false},
      nodes:[{isResolved:$r, comments:{nodes:[{author:{__typename:$t}}]}}]},
      latestOpinionatedReviews:{pageInfo:{hasNextPage:false},nodes:[]}}}}}'
}
review_json() {  # review_json <state> <author __typename, or "null" for a deleted author>
  jq -cn --arg s "$1" --arg t "$2" --argjson ns "$no_threads" \
    '$ns | .data.repository.pullRequest.latestOpinionatedReviews.nodes
       = [{state:$s, author:(if $t == "null" then null else {__typename:$t} end)}]'
}

# A main checkout with a linked worktree inside it (dotrc's layout); the logic
# runs from the worktree and must anchor gh at the main checkout.
main="$tmp/main"
git init -q -b main "$main"
git -C "$main" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
git -C "$main" worktree add -q -b wt "$main/.worktrees/wt" 2>/dev/null
wt="$main/.worktrees/wt"

stubdir="$tmp/stub"; mkdir -p "$stubdir"
state="$tmp/state"
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GRA_LOG"
jqexpr=""; prev=""
for a in "$@"; do [ "$prev" = --jq ] && jqexpr="$a"; prev="$a"; done
emit() { if [ -n "$jqexpr" ]; then jq -r "$jqexpr" <<<"$1"; else printf '%s\n' "$1"; fi; }
# pop <file>: the first line; it is consumed unless it is the last one left.
pop() {
  local f="$GRA_STATE/$1" first
  first="$(head -n1 "$f")"
  if [ "$(wc -l <"$f")" -gt 1 ]; then tail -n +2 "$f" >"$f.next" && mv "$f.next" "$f"; fi
  printf '%s\n' "$first"
}
case "$1 $2" in
  "repo view") emit "$(cat "$GRA_STATE/repo.json")" ;;
  "api user") emit "{\"login\":\"$(cat "$GRA_STATE/login")\"}" ;;
  "api graphql")
    # the query must ask for each thread's first comment (its author decides who
    # started the thread); a query that does not is a different request
    case "$*" in *'comments(first:1)'*) ;; *) echo "gh stub: graphql query lacks comments(first:1)" >&2; exit 99 ;; esac
    pop threads; exit "$(cat "$GRA_STATE/threads_rc")" ;;
  "api repos/"*/branches/*) emit "{\"commit\":{\"sha\":\"$(cat "$GRA_STATE/branch_sha")\"}}" ;;
  "api repos/"*compare/*)
    # head_after_compare: the PR's head moves while the compare is being read
    [ ! -f "$GRA_STATE/head_after_compare" ] || cp "$GRA_STATE/head_after_compare" "$GRA_STATE/head"
    case "$*" in
      *"Accept: application/vnd.github.diff"*)
        # head_after_diff: the PR's head moves while the diff is being read
        [ ! -f "$GRA_STATE/head_after_diff" ] || cp "$GRA_STATE/head_after_diff" "$GRA_STATE/head"
        # diff_rc: the read fails after printing a harmless-looking diff, so only
        # its exit status can stop it
        cat "$GRA_STATE/diff"; exit "$(cat "$GRA_STATE/diff_rc")" ;;
      *) jq -c '{files: .}' "$GRA_STATE/files.json" ;;
    esac ;;
  "api repos/"*/contents/*)
    # contents/<path>?ref=<sha> -> files/<sha>/<path>; a missing file is a 404
    # (the path arrives percent-encoded; decoded here, so a file is found whether or not the caller encoded it)
    ep="${2#repos/*/*/contents/}"; dp="${ep%%\?ref=*}"; dp="$(printf '%b' "${dp//%/\\x}")"
    f="$GRA_STATE/files/${ep##*\?ref=}/$dp"
    [ -f "$f" ] && { cat "$f"; exit 0; }
    echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  "pr view")
    case "$*" in
      # the last read, of the head alone
      *"--json headRefOid "*) emit "$(jq -cn --arg h "$(cat "$GRA_STATE/head")" '{headRefOid: $h}')" ;;
      # the gate read: the queued PR fields, and the head as the PR has it now
      *) emit "$(pop gate1 | jq -c --arg h "$(cat "$GRA_STATE/head")" '. + {headRefOid: $h}')" ;;
    esac ;;
  "workflow run") exit "$(cat "$GRA_STATE/workflow_rc")" ;;
  # Succeeds, so a logic that merged after starting the workflow would still
  # exit 0; only the log shows it.
  "pr merge") exit 0 ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
STUB
chmod +x "$stubdir/gh"
# Stands in for `mise exec -C <dir> -- <cmd...>`: records <dir>, runs the command there.
cat >"$stubdir/mise" <<'STUB'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
printf '%s\n' "$dir" >>"$GRA_MISE_LOG"
cd "${dir:-.}" && exec "$@"
STUB
chmod +x "$stubdir/mise"

cfg="$tmp/cfg"
conf="$cfg/$nwo"
diff_block() {  # diff_block <path> -> a one-line in-place change of <path>
  printf '%s\n' "diff --git a/$1 b/$1" 'index 1111111..2222222 100644' "--- a/$1" "+++ b/$1" \
    '@@ -1 +1 @@' '-a' '+b'
}
# files_of <path>... -> files.json with one "modified" entry each, and a diff
# with one block each (what the compare returns for the same range)
files_of() {
  printf '%s\n' "$@" | jq -R . | jq -s 'map({filename: ., status: "modified"})' >"$state/files.json"
  local p; : >"$state/diff"
  for p in "$@"; do diff_block "$p" >>"$state/diff"; done
}
put() {  # put <sha> <path>; content on stdin, served by contents/<path>?ref=<sha>
  mkdir -p "$(dirname "$state/files/$1/$2")"; cat >"$state/files/$1/$2"
}
reset_state() {
  rm -rf "$state" "$cfg"; mkdir -p "$state" "$conf"
  printf 'approve.yml\n' >"$conf/workflow"
  echo 0 >"$state/diff_rc"
  printf '%s\n' "{\"nameWithOwner\":\"$nwo\",\"defaultBranchRef\":{\"name\":\"main\"},\"url\":\"https://github.com/$nwo\"}" >"$state/repo.json"
  echo example-bot >"$state/login"
  printf '%s\n' '{"author":{"login":"example-bot"},"isCrossRepository":false,"baseRefName":"main","state":"OPEN"}' >"$state/gate1"
  echo "$sha" >"$state/head"
  echo "$base_sha" >"$state/branch_sha"
  printf '%s\n' "$no_threads" >"$state/threads"
  echo 0 >"$state/workflow_rc"
  echo 0 >"$state/threads_rc"
  files_of docs/a.md
}
# pr_set <jq filter>: applies it to every queued PR-gate response (the PR fields gate 1 reads).
pr_set() { jq -c "$1" "$state/gate1" >"$state/gate1.next" && mv "$state/gate1.next" "$state/gate1"; }

# gra <libdir> -- <args...>: runs gra_main from the worktree; rc in $rc, stderr in $tmp/err.
# timeout: a mutant that loops must not hang the suite.
gra_path=""  # set to run with another PATH (ck_nomise)
gra() {
  local ld="$1"; shift; [ "$1" = -- ] && shift
  : >"$tmp/log"; : >"$tmp/mise.log"
  rc=0
  (cd "$wt" && timeout 20 env GRA_LOG="$tmp/log" GRA_MISE_LOG="$tmp/mise.log" GRA_STATE="$state" \
    PATH="${gra_path:-$stubdir:$PATH}" bash -c '
      set -euo pipefail
      . "$1/gh-mise.sh"; . "$1/grant-gate.sh"; . "$1/gh-request-approval.sh"
      gra_config_root="$2"
      shift 2; gra_main "$@"' _ "$ld" "$cfg" "$@") >/dev/null 2>"$tmp/err" || rc=$?
}
called() { grep -q "^$1" "$tmp/log"; }
started() { called 'workflow run'; }

# --- control: the stub is what the workflow run reaches ----------------------
# Before any mutant runs, show that on the logic's real path the side effect
# lands in the stub's log with exactly the intended argv, through mise anchored
# at the main checkout.
reset_state
gra "$bindir/lib" -- 42 "$sha"
if [ "$rc" -eq 0 ] \
  && [ "$(grep '^workflow run' "$tmp/log")" = "workflow run approve.yml -R github.com/$nwo --ref refs/heads/main -f pr=42 -f head_sha=$sha" ] \
  && ! grep -q -- '--admin' "$tmp/log" \
  && grep -qFx "api repos/$nwo/branches/main --hostname github.com --jq .commit.sha" "$tmp/log" \
  && grep -qFx "api repos/$nwo/compare/$base_sha...$sha --hostname github.com" "$tmp/log" \
  && grep -qFx "api repos/$nwo/compare/$base_sha...$sha --hostname github.com -H Accept: application/vnd.github.diff" "$tmp/log" \
  && [ "$(PATH="$stubdir:$PATH" command -v gh)" = "$stubdir/gh" ]; then
  echo "ok: control: gh resolves to the stub; the happy path starts the workflow through it, pinned to -R <host>/<nwo>, --hostname, the default branch ref and the SHA, no --admin; the compare and its diff are base-commit...SHA"
else echo "FAIL: happy path rc=$rc log=$(cat "$tmp/log") err=$(cat "$tmp/err")"; fail=1; fi

# A PATH without mise: the tools the logic and the stub use, linked one by one
# (never the directory they live in, which may hold mise), plus the gh stub.
nomisebin="$tmp/nomise-bin"; ghonly="$tmp/ghonly"; mkdir -p "$nomisebin" "$ghonly"
for t in bash env git jq grep tr wc mktemp rm cp mkdir mv cat head tail dirname basename timeout sort; do
  tp="$(command -v "$t")" && [ -x "$tp" ] && ln -sf "$tp" "$nomisebin/$t"
done
ln -sf "$stubdir/gh" "$ghonly/gh"
[ ! -e "$nomisebin/mise" ] || { echo "FAIL: the no-mise PATH has a mise"; fail=1; }

# --- checks, as functions so mutants can rerun them ---------------------------
# Each returns 0 when the logic behaves as specified.

ck_mainroot() {  # every gh call runs in the main checkout, never the worktree
  reset_state; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 0 ] && [ -s "$tmp/mise.log" ] && [ "$(sort -u "$tmp/mise.log")" = "$main" ] || return 1
  # and no gh call bypasses mise: each gh invocation (the gh stub logs one line
  # per call) was started by exactly one mise invocation
  # (the GraphQL query spans lines, so the calls are counted by their subcommand)
  [ "$(grep -cE '^(repo|api|pr|workflow) ' "$tmp/log")" -eq "$(wc -l <"$tmp/mise.log")" ]
}
ck_args() {  # malformed calls stop with 1 before any gh call
  local a
  for a in "" "42" "4x $sha" "42 ${sha:0:39}" "42 ${sha^^}" "42 $sha extra" \
           "--enabled extra" "--admin 42 $sha" "42 $sha --admin"; do
    reset_state
    # shellcheck disable=SC2086
    gra "$1" -- $a; [ "$rc" -eq 1 ] && [ ! -s "$tmp/log" ] || return 1
  done
}
ck_enabled() {  # --enabled: 0 with the workflow file, 4 without, 3 unusable; never touches the PR
  reset_state; gra "$1" -- --enabled
  [ "$rc" -eq 0 ] && [ "$(grep -vc '^repo view' "$tmp/log")" -eq 0 ] || return 1
  reset_state; rm "$conf/workflow"; gra "$1" -- --enabled; [ "$rc" -eq 4 ] || return 1
  reset_state; rm -r "$conf"; gra "$1" -- --enabled; [ "$rc" -eq 4 ] || return 1
  local w
  for w in "" "approve" "a b.yml" "../x.yml" "-approve.yml" $'a.yml\nb.yml'; do
    reset_state; printf '%s\n' "$w" >"$conf/workflow"; gra "$1" -- --enabled
    [ "$rc" -eq 3 ] || return 1
  done
  # A directory without permissions is skipped where chmod 000 changes nothing
  # (root), as in test/dotrc-config.test.sh.
  reset_state; chmod 000 "$conf"
  if [ -r "$conf" ] || [ -x "$conf" ]; then
    chmod 700 "$conf"
    echo "skip: $conf is accessible despite chmod 000 (running as root?); the unreadable-directory cases are not run"
  else
    gra "$1" -- --enabled; local r3=$rc; chmod 700 "$conf"
    [ "$r3" -eq 3 ] || return 1
    # a parent that cannot be searched makes the directory look absent: not "not enabled" (4)
    reset_state; chmod 000 "$cfg/example-org"; gra "$1" -- --enabled; local r4=$rc; chmod 700 "$cfg/example-org"
    [ "$r4" -eq 3 ] || return 1
  fi
  # a broken symlink is neither "missing" (4) nor usable
  reset_state; rm "$conf/workflow"; ln -s "$tmp/nowhere" "$conf/workflow"; gra "$1" -- --enabled
  [ "$rc" -eq 3 ] || return 1
  reset_state; rm -r "$conf"; ln -s "$tmp/nowhere" "$conf"; gra "$1" -- --enabled
  [ "$rc" -eq 3 ] || return 1
  reset_state; rm "$conf/workflow"; mkdir "$conf/workflow"; gra "$1" -- --enabled
  [ "$rc" -eq 3 ] || return 1
  # the repo's settings path is a regular file, not a directory
  reset_state; rm -r "$conf"; : >"$conf"; gra "$1" -- --enabled
  [ "$rc" -eq 3 ] && grep -q 'is not a directory' "$tmp/err" || return 1
  # an unreadable workflow file (skipped where chmod 000 changes nothing, as above)
  reset_state; chmod 000 "$conf/workflow"
  if [ -r "$conf/workflow" ]; then
    chmod 600 "$conf/workflow"
    echo "skip: $conf/workflow is readable despite chmod 000 (running as root?); the unreadable-file case is not run"
  else
    gra "$1" -- --enabled; local r5=$rc; chmod 600 "$conf/workflow"
    [ "$r5" -eq 3 ] && grep -q 'cannot read' "$tmp/err" || return 1
  fi
  # a leftover file other than `workflow` plays no part
  reset_state; printf 'nothing/\n' >"$conf/paths"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 0 ] && started || return 1
  reset_state; printf '# the approve workflow\n\napprove.yaml\n' >"$conf/workflow"
  gra "$1" -- --enabled; [ "$rc" -eq 0 ]
}
ck_notenabled() {  # a repo without settings never gets a workflow run
  reset_state; rm -r "$conf"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 4 ] && ! started || return 1
  reset_state; rm "$conf/workflow"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 4 ] && ! started && grep -q 'is not enabled' "$tmp/err"
}
ck_pr_gate() {  # state / author / fork / base -> 4 before the workflow
  local f
  for f in '.state = "CLOSED"' '.state = "MERGED"' '.author.login = "someone"' \
           '.isCrossRepository = true' '.baseRefName = "release"'; do
    reset_state; pr_set "$f"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 4 ] && ! started || return 1
  done
}
ck_human() {  # human threads / CHANGES_REQUESTED -> 4; bot ones and resolved ones pass
  local t
  for t in "$(thread_json false User)" "$(review_json CHANGES_REQUESTED User)" \
           "$(review_json CHANGES_REQUESTED null)" "$(review_json CHANGES_REQUESTED Bot)" \
           "$(jq -c '.data.repository.pullRequest.reviewThreads.nodes = [{isResolved:false,comments:{nodes:[{author:null}]}}]' <<<"$no_threads")" \
           "$(jq -c '.data.repository.pullRequest.reviewThreads.nodes = [{isResolved:false,comments:{nodes:[]}}]' <<<"$no_threads")" \
           "$(jq -c '.data.repository.pullRequest.latestOpinionatedReviews.pageInfo.hasNextPage = true' <<<"$no_threads")" \
           "$(jq -c '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage = true' <<<"$no_threads")"; do
    reset_state; printf '%s\n' "$t" >"$state/threads"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 4 ] && ! started || return 1
  done
  for t in "$(thread_json false Bot)" "$(thread_json true User)" "$(review_json APPROVED Bot)"; do
    reset_state; printf '%s\n' "$t" >"$state/threads"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 0 ] || return 1
  done
}
diff_read() { called "api repos/.*/compare/.*vnd.github.diff"; }
ck_paths() {  # a changed file under a protected path -> 4, before the diff is read
  local p
  for p in .github/workflows/ci.yml .GitHub/x docs/.claude/settings.json .claude/settings.json \
           a/b/.claude/x CODEOWNERS docs/CODEOWNERS docs/codeowners \
           .codex/config.toml .githooks/pre-commit .mcp.json .MCP.json \
           .agents/skills/x/SKILL.md a/b/.agents/x; do
    reset_state; files_of docs/a.md "$p"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 4 ] && ! started && ! diff_read && grep -q 'never approved this way' "$tmp/err" || return 1
  done
  # a rename out of a protected path is refused too
  for p in .claude/x .agents/x .codex/x .githooks/x .mcp.json; do
    reset_state
    jq -n --arg o "$p" '[{filename: "docs/b.md", previous_filename: $o, status: "renamed"}]' >"$state/files.json"
    gra "$1" -- 42 "$sha"; [ "$rc" -eq 4 ] && ! started && ! diff_read || return 1
  done
  # look-alikes are not refused: the directories match only at a component
  # boundary, and .codex/ .githooks/ .mcp.json only at the root
  reset_state
  files_of foo.claude/x a/foo.claude/y foo.agents/x a/foo.agents/y docs/.codex/x docs/.githooks/x docs/.mcp.json .codexrc
  gra "$1" -- 42 "$sha"; [ "$rc" -eq 0 ] && started || return 1
  for p in ':/docs/x' ':(top)docs/y'; do
    reset_state; files_of "$p"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 4 ] && ! started && grep -q 'pathspec magic' "$tmp/err" || return 1
  done
  # no file, or 100 and more: refused from the compare's list, before the diff
  # (whose own count check would refuse them too, for another reason)
  reset_state; printf '[]\n' >"$state/files.json"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 4 ] && ! started && ! diff_read || return 1
  reset_state; jq -n '[range(100) | {filename: "docs/f\(.).md", status: "added"}]' >"$state/files.json"
  gra "$1" -- 42 "$sha"; [ "$rc" -eq 4 ] && ! started && ! diff_read || return 1
  # an ordinary rename passes: one compare entry, one diff block
  reset_state
  jq -n '[{filename: "docs/b.md", previous_filename: "src/b.md", status: "renamed"}]' >"$state/files.json"
  printf '%s\n' 'diff --git a/src/b.md b/docs/b.md' 'similarity index 100%' \
    'rename from src/b.md' 'rename to docs/b.md' >"$state/diff"
  gra "$1" -- 42 "$sha"; [ "$rc" -eq 0 ] && started || return 1
  reset_state; files_of docs/a/b/c.md docs/x.md; gra "$1" -- 42 "$sha"; [ "$rc" -eq 0 ] && started
}

# --- content grant detection (bin/lib/grant-gate.sh on the same range) --------
skill=dot/claude/skills/foo/SKILL.md
refused_grant() {  # refused_grant <text expected on stderr>: 4, no workflow, the reason shown
  [ "$rc" -eq 4 ] && ! started && grep -qF 'contains a grant change' "$tmp/err" && grep -qF -- "$1" "$tmp/err"
}
ck_content_settings() {  # a settings file outside the protected paths
  reset_state; files_of docs/a.md dot/claude/settings.json; gra "$1" -- 42 "$sha"
  refused_grant 'dot/claude/settings.json: settings file'
}
ck_content_frontmatter() {  # a frontmatter change refuses; a body-only change passes, both sides read at base / SHA
  reset_state; files_of "$skill"
  printf -- '---\nname: foo\nallowed-tools: Read\n---\nbody\n' | put "$base_sha" "$skill"
  printf -- '---\nname: foo\nallowed-tools: Read, Bash\n---\nbody\n' | put "$sha" "$skill"
  gra "$1" -- 42 "$sha"; refused_grant "$skill: frontmatter changed" || return 1
  reset_state; files_of "$skill"
  printf -- '---\nname: foo\nallowed-tools: Read\n---\nold body\n' | put "$base_sha" "$skill"
  printf -- '---\nname: foo\nallowed-tools: Read\n---\nnew body\n' | put "$sha" "$skill"
  gra "$1" -- 42 "$sha"
  [ "$rc" -eq 0 ] && started \
    && grep -qFx "api repos/$nwo/contents/$skill?ref=$base_sha --hostname github.com -H Accept: application/vnd.github.raw" "$tmp/log" \
    && grep -qFx "api repos/$nwo/contents/$skill?ref=$sha --hostname github.com -H Accept: application/vnd.github.raw" "$tmp/log"
}
ck_content_fetch_fail() {  # a side that cannot be fetched cannot be compared -> 4
  reset_state; files_of "$skill"
  printf -- '---\nname: foo\n---\nbody\n' | put "$base_sha" "$skill"
  gra "$1" -- 42 "$sha"; refused_grant 'frontmatter could not be compared'
}
ck_content_symlink() {  # a symlink, whatever its name
  reset_state
  jq -n '[{filename: "docs/link", status: "added"}]' >"$state/files.json"
  printf '%s\n' 'diff --git a/docs/link b/docs/link' 'new file mode 120000' 'index 0000000..2222222' \
    '--- /dev/null' '+++ b/docs/link' '@@ -0,0 +1 @@' '+../elsewhere' >"$state/diff"
  gra "$1" -- 42 "$sha"; refused_grant 'symlink (mode 120000)'
}
ck_content_encoding() {  # a path with a space and '#' is fetched percent-encoded, per segment
  local sp='dot/claude/skills/a b#c/SKILL.md'
  reset_state; files_of "$sp"
  printf -- '---\nname: foo\n---\nold\n' | put "$base_sha" "$sp"
  printf -- '---\nname: foo\n---\nnew\n' | put "$sha" "$sp"
  gra "$1" -- 42 "$sha"
  [ "$rc" -eq 0 ] && started \
    && grep -qF "contents/dot/claude/skills/a%20b%23c/SKILL.md?ref=$base_sha " "$tmp/log" \
    && grep -qF "contents/dot/claude/skills/a%20b%23c/SKILL.md?ref=$sha " "$tmp/log"
}
ck_graphql_fail() {  # a failing graphql call with a well-formed body -> 1, no workflow
  reset_state; echo 1 >"$state/threads_rc"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 1 ] && ! started && grep -q 'review threads of #42) failed' "$tmp/err"
}
ck_content_count() {  # the diff must hold as many files as the compare lists
  reset_state; files_of docs/a.md docs/b.md; diff_block docs/a.md >"$state/diff"
  gra "$1" -- 42 "$sha"; refused_grant 'may be truncated' || return 1
  reset_state; : >"$state/diff"; gra "$1" -- 42 "$sha"; refused_grant 'has no file'
}
ck_diff_fail() {  # a failed diff read -> 1, nothing dispatched (the partial diff it printed is harmless)
  reset_state; echo 1 >"$state/diff_rc"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 1 ] && ! started && grep -q '(diff) failed' "$tmp/err"
}
ck_head() {  # head is not the SHA -> 5 before the workflow; no 40-hex head -> 1
  # a head that differs from the start stops at the gate: no branch or compare is read
  reset_state; echo "$other_sha" >"$state/head"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 5 ] && ! started && ! called 'api repos/' || return 1
  # the head is right at the gate and moves while the compare is read: it is
  # read once more after the paths
  reset_state; echo "$other_sha" >"$state/head_after_compare"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 5 ] && called 'api repos/.*/compare/' && ! started || return 1
  # ... or while the diff is read: the last read comes after the content check
  reset_state; echo "$other_sha" >"$state/head_after_diff"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 5 ] && diff_read && ! started || return 1
  local h
  for h in "" "main" "${sha:0:39}"; do
    reset_state; printf '%s\n' "$h" >"$state/head"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 1 ] && ! started && ! called 'api repos/' || return 1
  done
}
ck_workflow_fail() {  # a failed workflow start -> 6
  reset_state; echo 1 >"$state/workflow_rc"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 6 ] && started
}
ck_stops() {  # after the workflow starts nothing else is called: no merge, no wait
  reset_state; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 0 ] && [ "$(grep -c '^workflow run' "$tmp/log")" -eq 1 ] \
    && [ "$(tail -n1 "$tmp/log")" = "workflow run approve.yml -R github.com/$nwo --ref refs/heads/main -f pr=42 -f head_sha=$sha" ] \
    && ! called 'pr merge' && ! grep -q '/reviews' "$tmp/log"
}

ck_calls() {  # owner/name/pr reach the graphql query; every call is pinned to the repo and the host
  reset_state; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 0 ] && grep -qF -- "-f owner=example-org -f name=example-repo -F pr=42" "$tmp/log" \
    && [ "$(grep -c '^pr view' "$tmp/log")" -gt 0 ] \
    && [ -z "$(grep -E '^(pr view|workflow run)' "$tmp/log" | grep -vF -- "-R github.com/$nwo ")" ] \
    && [ "$(grep -c '^api ' "$tmp/log")" -eq 5 ] \
    && [ -z "$(grep '^api ' "$tmp/log" | grep -vE -- '--hostname github\.com( |$)')" ]
}
ck_compare_pin() {  # the compare and its diff are base-commit...SHA; a branch response that is no commit is refused
  reset_state; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 0 ] && grep -qFx "api repos/$nwo/branches/main --hostname github.com --jq .commit.sha" "$tmp/log" \
    && grep -qFx "api repos/$nwo/compare/$base_sha...$sha --hostname github.com" "$tmp/log" \
    && grep -qFx "api repos/$nwo/compare/$base_sha...$sha --hostname github.com -H Accept: application/vnd.github.diff" "$tmp/log" \
    || return 1
  reset_state; echo main >"$state/branch_sha"; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 1 ] && ! called 'api repos/.*/compare/' && ! started
}
ck_login() {  # no token login and a deleted PR author must not match each other
  reset_state; echo >"$state/login"; pr_set '.author = null'; gra "$1" -- 42 "$sha"
  [ "$rc" -eq 1 ] && ! started
}
ck_repoview() {  # an unusable repo view -> 1 before anything else
  local j
  for j in "{\"nameWithOwner\":\"example-org/..\",\"defaultBranchRef\":{\"name\":\"main\"},\"url\":\"https://github.com/example-org/..\"}" \
           "{\"nameWithOwner\":\"$nwo\",\"defaultBranchRef\":null,\"url\":\"https://github.com/$nwo\"}"; do
    reset_state; printf '%s\n' "$j" >"$state/repo.json"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 1 ] && ! started || return 1
  done
}
ck_repohost() {  # a repo not on github.com -> 1 before the settings are looked up
  local u
  for u in "https://ghe.example.invalid/$nwo" "ghe.example.invalid/$nwo" ""; do
    reset_state
    jq -c --arg u "$u" '.url = $u' "$state/repo.json" >"$state/r" && mv "$state/r" "$state/repo.json"
    gra "$1" -- 42 "$sha"
    [ "$rc" -eq 1 ] && ! started && [ "$(grep -vc '^repo view' "$tmp/log")" -eq 0 ] || return 1
    # not even --enabled, and not behind a missing settings dir (4)
    rm -r "$conf"; gra "$1" -- --enabled; [ "$rc" -eq 1 ] || return 1
  done
  reset_state; jq -c '.url = "https://ghe.example.invalid/x"' "$state/repo.json" >"$state/r" \
    && mv "$state/r" "$state/repo.json"; gra "$1" -- 42 "$sha"
  grep -q 'ghe.example.invalid is not github.com' "$tmp/err"
}
ck_defaultbranch() {  # a default branch name outside the narrow form -> 1, no URL built from it
  local b
  for b in 'release#1' 'a..b' '-x' 'a b'; do
    reset_state
    jq -c --arg b "$b" '.defaultBranchRef.name = $b' "$state/repo.json" >"$state/r" && mv "$state/r" "$state/repo.json"
    pr_set ".baseRefName = \"$b\""
    gra "$1" -- 42 "$sha"
    [ "$rc" -eq 1 ] && ! called 'api repos/' && ! started || return 1
  done
}
ck_compare_shape() {  # a compare entry without a name (or a rename without the old one) -> 1
  local f
  for f in '[{"status":"modified"}]' '[{"filename":"","status":"modified"}]' '[{"filename":7,"status":"modified"}]' \
           '[{"filename":"docs/a.md","status":"renamed"}]' '[{"filename":"docs/a.md","status":"copied","previous_filename":""}]' \
           '[{"filename":"docs/a.md","status":"modified"},null]' \
           '[{"filename":"docs/a.md"}]' '[{"filename":"docs/a.md","status":null}]' \
           '[{"filename":"docs/a.md","status":7}]' '[{"filename":"docs/a.md","status":"weird"}]'; do
    reset_state; printf '%s\n' "$f" >"$state/files.json"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 1 ] && ! started || return 1
  done
}
ck_defaultbranch_other() {  # a default branch that is not main: read, compared against and dispatched on as it is
  reset_state
  jq -c '.defaultBranchRef.name = "release/stable"' "$state/repo.json" >"$state/r" && mv "$state/r" "$state/repo.json"
  pr_set '.baseRefName = "release/stable"'
  gra "$1" -- 42 "$sha"
  [ "$rc" -eq 0 ] && grep -qFx "api repos/$nwo/branches/release/stable --hostname github.com --jq .commit.sha" "$tmp/log" \
    && [ "$(grep '^workflow run' "$tmp/log")" = "workflow run approve.yml -R github.com/$nwo --ref refs/heads/release/stable -f pr=42 -f head_sha=$sha" ]
}
ck_nomise() {  # mise.gh.local.toml in the main checkout and no mise on PATH -> 1 before any gh call; without the file a bare gh is fine
  reset_state; printf '[env]\nGH_TOKEN = "x"\n' >"$main/mise.gh.local.toml"
  gra_path="$nomisebin:$ghonly"; gra "$1" -- 42 "$sha"; local r1=$rc; gra_path=""
  rm -f "$main/mise.gh.local.toml"
  [ "$r1" -eq 1 ] && [ ! -s "$tmp/log" ] && grep -q 'mise is not on PATH' "$tmp/err" || return 1
  reset_state; gra_path="$nomisebin:$ghonly"; gra "$1" -- 42 "$sha"; gra_path=""
  [ "$rc" -eq 0 ] && started
}
ck_pr_short() {  # a pr view output without a state line is unexpected output -> 1, no workflow
  reset_state; printf '%s\n' '{"author":{"login":"example-bot"}}' >"$state/gate1"
  gra "$1" -- 42 "$sha"
  [ "$rc" -eq 1 ] && ! started
}
ck_graphql_null() {  # a null pullRequest or a malformed connection is no review state -> 1, no workflow
  local t
  for t in '{"data":{"repository":{"pullRequest":null}}}' \
           "$(jq -c 'del(.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage)' <<<"$no_threads")" \
           "$(jq -c 'del(.data.repository.pullRequest.latestOpinionatedReviews.pageInfo.hasNextPage)' <<<"$no_threads")" \
           "$(jq -c '.data.repository.pullRequest.latestOpinionatedReviews.nodes = [null]' <<<"$no_threads")" \
           "$(jq -c '.data.repository.pullRequest.latestOpinionatedReviews.nodes = [{author:{__typename:"User"}}]' <<<"$no_threads")" \
           "$(jq -c '.data.repository.pullRequest.reviewThreads.nodes = [null]' <<<"$no_threads")" \
           "$(jq -c '.data.repository.pullRequest.reviewThreads.nodes = [{comments:{nodes:[]}}]' <<<"$no_threads")" \
           "$(jq -c '.data.repository.pullRequest.reviewThreads.nodes = null' <<<"$no_threads")"; do
    reset_state; printf '%s\n' "$t" >"$state/threads"; gra "$1" -- 42 "$sha"
    [ "$rc" -eq 1 ] && ! started || return 1
  done
}
checks="ck_mainroot ck_args ck_enabled ck_notenabled ck_pr_gate ck_human ck_paths ck_content_settings ck_content_frontmatter ck_content_fetch_fail ck_content_symlink ck_content_encoding ck_graphql_fail ck_content_count ck_diff_fail ck_head ck_workflow_fail ck_stops ck_calls ck_compare_pin ck_login ck_repoview ck_graphql_null ck_pr_short ck_repohost ck_defaultbranch ck_compare_shape ck_defaultbranch_other ck_nomise"
for c in $checks; do
  if "$c" "$bindir/lib"; then echo "ok: $c"
  else echo "FAIL: $c rc=$rc log=$(cat "$tmp/log") err=$(cat "$tmp/err")"; fail=1; fi
done

# --- discrimination (evidence-over-guesswork §4) -------------------------------
# The lib is new, so its checks are mutated one at a time; each mutant must
# break the check that covers it. `cmp` keeps a sed that matched nothing from
# a mutant a no-op, and `bash -n` one that no longer parses from passing for the
# wrong reason. Every mutant still runs only against the stub. Called in the
# current shell (not in $(...)) so that `fail=1` sticks.
mutant() {  # mutant <name> <sed expression>; the mutant's lib dir is $tmp/mutant-<name>
  local d="$tmp/mutant-$1"
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/lib/." "$d/"
  sed "$2" "$bindir/lib/gh-request-approval.sh" >"$d/gh-request-approval.sh"
  if cmp -s "$bindir/lib/gh-request-approval.sh" "$d/gh-request-approval.sh"; then
    echo "FAIL: mutant '$1' is identical; the check is a no-op"; fail=1; return 1
  fi
  bash -n "$d/gh-request-approval.sh" || { echo "FAIL: mutant '$1' does not parse"; fail=1; return 1; }
}
expect_broken() {  # expect_broken <name> <sed> <check>
  mutant "$1" "$2" || return 0
  if ! "$3" "$tmp/mutant-$1"; then echo "ok: mutant '$1' breaks $3"
  else echo "FAIL: mutant '$1' still passes $3"; fail=1; fi
}
expect_broken reporoot 's|root="$(gh_mise_main_root)"|root="$(gh_mise_repo_root)"|' ck_mainroot
expect_broken noargsha 's|\[\[ "\$sha" =~ ^\[0-9a-f\]{40}\$ \]\] \|\||true \|\||' ck_args
expect_broken noenabledexit '/echo "\$gra_me: \$nwo is enabled/{n;s|exit 0|:|}' ck_enabled
expect_broken nowfcheck 's|\[\[ "\$workflow" =~ ^\[A-Za-z0-9_\]\[A-Za-z0-9_.-\]\*\\.ya?ml\$ \]\]|true|' ck_enabled
expect_broken wfdashfirst 's|\[A-Za-z0-9_\]\[A-Za-z0-9_.-\]\*\\.ya?ml|[A-Za-z0-9_.-]+\\.ya?ml|' ck_enabled
expect_broken noworkflowfile 's|if \[ ! -e "\$workflow" \]; then|if false; then|' ck_notenabled
expect_broken noshort 's|^  \[ -n "\$state" \] \|\| gra_die 1 "unexpected gh pr view output for #\$pr"$|  true|' ck_pr_short
expect_broken nostate 's|\[ "\$state" = OPEN \] \|\| gra_die 4 "#\$pr is|true \|\| gra_die 4 "#$pr is|' ck_pr_gate
expect_broken noauthor 's|\[ "\$author" = "\$me_login" \]|true|' ck_pr_gate
expect_broken nocross 's|\[ "\$cross" = false \]|true|' ck_pr_gate
expect_broken nobase 's|\[ "\$base" = "\$default_branch" \]|true|' ck_pr_gate
expect_broken nothreads 's|\[ "\$n" -eq 0 \] \|\||true \|\||' ck_human
expect_broken noreviews 's|\[ "\$r" -eq 0 \] \|\||true \|\||' ck_human
expect_broken nodotgithub 's|/.github/\*) gra_die 4|/.nothing/*) gra_die 4|' ck_paths
expect_broken nodotclaude 's|\*/.claude/\*) gra_die 4|*/.nothing/*) gra_die 4|' ck_paths
expect_broken noprevname 's|, (.previous_filename // empty \| (., "\\u0000"))||' ck_paths
expect_broken nocap 's|\[ "\$nfiles" -lt 100 \]|true|' ck_paths
expect_broken nohead 's|\[ "\$head" = "\$sha" \] \|\| gra_die 5 "#\$pr head is|true \|\| gra_die 5 "#$pr head is|' ck_head
expect_broken noworkflowrc 's|\|\| gra_die 6|\|\| true|' ck_workflow_fail
expect_broken nocolon 's|^      :\*) gra_die 4|      :nothing*) gra_die 4|' ck_paths
expect_broken nodotcodex 's|/.codex/\*) gra_die 4|/.nothing/*) gra_die 4|' ck_paths
expect_broken nodotgithooks 's|/.githooks/\*) gra_die 4|/.nothing/*) gra_die 4|' ck_paths
expect_broken nomcpjson 's|^      .mcp.json) gra_die 4|      .nothing) gra_die 4|' ck_paths
expect_broken nodotagents 's|\*/.agents/\*) gra_die 4|*/.nothing/*) gra_die 4|' ck_paths
expect_broken agentssuffix 's|\*/.agents/\*) gra_die 4|*.agents/*) gra_die 4|' ck_paths
expect_broken claudesuffix 's|\*/.claude/\*) gra_die 4|*.claude/*) gra_die 4|' ck_paths
expect_broken codexanydepth 's|/.codex/\*) gra_die 4|*/.codex/*) gra_die 4|' ck_paths
expect_broken mcpanydepth 's|^      .mcp.json) gra_die 4|      .mcp.json\|*/.mcp.json) gra_die 4|' ck_paths
expect_broken nocodeowners 's/^      codeowners|docs\/codeowners) gra_die 4/      codeowners-nothing) gra_die 4/' ck_paths
expect_broken nodocscodeowners 's/codeowners|docs\/codeowners) gra_die 4/codeowners) gra_die 4/' ck_paths
expect_broken nozerofiles 's|\[ "\$nfiles" -gt 0 \]|true|' ck_paths
expect_broken nobotcr 's|select(.state == "CHANGES_REQUESTED")\]|select(.state == "CHANGES_REQUESTED" and .author.__typename != "Bot")]|' ck_human
expect_broken nocompareban 's|api "repos/\$nwo/compare/\$base_sha\.\.\.\$sha"|api "repos/$nwo/compare/$base...$sha"|' ck_compare_pin
expect_broken nobasehex 's|\[\[ "\$base_sha" =~ ^\[0-9a-f\]{40}\$ \]\] \|\||true \|\||' ck_compare_pin
expect_broken norinpr 's|gh_mise pr view "\$pr" -R "\$gra_host/\$nwo" --json headRefOid|gh_mise pr view "$pr" --json headRefOid|' ck_calls
expect_broken norgate 's|gh_mise pr view "\$pr" -R "\$gra_host/\$nwo" --json author|gh_mise pr view "$pr" --json author|' ck_calls
expect_broken norhostrun 's|workflow run "\$workflow" -R "\$gra_host/\$nwo"|workflow run "$workflow" -R "$nwo"|' ck_calls
expect_broken norhostpr 's|-R "\$gra_host/\$nwo"|-R "$nwo"|g' ck_calls
expect_broken nohostname 's| --hostname "\$gra_host"||g' ck_calls
expect_broken nohostnamegraphql 's|api graphql --hostname "\$gra_host"|api graphql|' ck_calls
expect_broken nohostnameuser 's|api user --hostname "\$gra_host"|api user|' ck_calls
expect_broken nohostnamebranch 's|"repos/\$nwo/branches/\$base" --hostname "\$gra_host"|"repos/$nwo/branches/$base"|' ck_calls
expect_broken nohostnamecompare 's|compare/\$base_sha...\$sha" --hostname "\$gra_host"|compare/$base_sha...$sha"|' ck_calls
# A logic that goes on after the workflow start (merging, or polling reviews)
# must break ck_stops; the stub accepts the merge, so only the log can show it.
expect_broken mergesafter '/echo "\$gra_me: dispatched \$workflow for/a\  gh_mise pr merge "$pr" -R "$nwo" --auto --merge --match-head-commit "$sha"' ck_stops
expect_broken pollsafter '/echo "\$gra_me: dispatched \$workflow for/a\  gh_mise api "repos/$nwo/pulls/$pr/reviews" || true' ck_stops
expect_broken nologin 's|\[ -n "\$me_login" \] \|\| gra_die 1|true \|\| gra_die 1|' ck_login
expect_broken nodotdot 's,|\*/\.\./\*) gra_die,|*/.nothing/*) gra_die,' ck_repoview
expect_broken nohost 's|\[ "\$host" = github.com \]|true|' ck_repohost
expect_broken nobranchname 's|\|\| gra_die 1 "unexpected default branch name|\|\| true "unexpected default branch name|' ck_defaultbranch
expect_broken nofilecheck 's#else error("bad file entry") end#else .files | length end#' ck_compare_shape
expect_broken nostatuscheck 's#^ *and ((\.status | type) == "string" and (\.status | IN(.*$#          and true#' ck_compare_shape
expect_broken nocommentsquery 's|comments(first:1)|comments(last:1)|' ck_human
expect_broken maindefault 's|refs/heads/\$default_branch|refs/heads/main|' ck_defaultbranch_other
expect_broken nomisecheck 's|if \[ -e "\$root/mise.gh.local.toml" \]|if false|' ck_nomise
expect_broken nobrokenfile 's|if \[ -L "\$workflow" \]; then gra_die 3|if false; then gra_die 3|' ck_enabled
expect_broken nobrokendir 's|elif \[ -L "\$dir" \]; then|elif false; then|' ck_enabled
expect_broken nosearchparent 's|if \[ -d "\$p" \] && \[ ! -x "\$p" \]; then|if false; then|' ck_enabled
expect_broken nodirisfile 's|elif \[ -e "\$dir" \]; then|elif false; then|' ck_enabled
# the unreadable workflow is also stopped by grep's own failure and the name check
# below it (a triple guard), so the first guard's exit code is what is mutated
expect_broken noreadablewf 's|gra_die 3 "cannot read \$workflow"|gra_die 7 "cannot read $workflow"|' ck_enabled
expect_broken nodeletedauthor 's|__typename // "") != "Bot"|__typename // "Bot") != "Bot"|' ck_human
expect_broken nographqlrc 's,|| gra_die 1 "gh api graphql (review threads of #\$3) failed",|| true,' ck_graphql_fail
expect_broken noencode 's/ map(@uri) |//' ck_content_encoding
expect_broken noshapecheck 's#error("unexpected review state shape")#"0 0"#' ck_graphql_null
# the head is read before the paths and not again: the move during the compare goes unseen
expect_broken headbeforepaths '/^  head="\$(gh_mise pr view/,/gra_die 5/d;/^  gra_check_paths "\$nwo"/i\  head="$(gh_mise pr view "$pr" -R "$nwo" --json headRefOid --jq .headRefOid)"; [ "$head" = "$sha" ] || gra_die 5 moved' ck_head
# the hex form is checked at the gate and again at the last read: both go
expect_broken noheadhex 's|\[\[ "\$head" =~ ^\[0-9a-f\]{40}\$ \]\]|true|;s|\[\[ "\$pr_head" =~ ^\[0-9a-f\]{40}\$ \]\]|true|' ck_head
expect_broken noearlyhead 's/^  \[ "\$pr_head" = "\$sha" \] || gra_die 5 .*$/  true/' ck_head
# --- the content grant detection (new in this wrapper) ---
expect_broken nocontent 's|^  gra_check_content "\$nwo"|  : gra_check_content "$nwo"|' ck_content_settings
expect_broken contentexit 's|^    exit 4$|    exit 0|' ck_content_settings
expect_broken nodiffrc 's#|| gra_die 1 "gh api compare/\$gra_base_sha...\$sha (diff) failed"#|| true#' ck_diff_fail
expect_broken nodiffmedia "s|-H 'Accept: application/vnd.github.diff' >|>|" ck_compare_pin
expect_broken diffrange 's|"repos/\$nwo/compare/\$gra_base_sha...\$sha" --hostname|"repos/$nwo/compare/$sha" --hostname|' ck_compare_pin
expect_broken nohostnamediff 's|compare/\$gra_base_sha...\$sha" --hostname "\$gra_host"|compare/$gra_base_sha...$sha"|' ck_calls
expect_broken expectedcount 's|"\$sha" "\$gra_nfiles" "\$scratch"|"$sha" 1 "$scratch"|' ck_content_count
expect_broken fmbase 's|gg_scan "\$scratch/diff" "\$gra_base_sha" "\$sha"|gg_scan "$scratch/diff" "$sha" "$sha"|' ck_content_frontmatter
expect_broken nohostnamecontents 's|ref=\$2" --hostname "\$gra_host" \\$|ref=$2" \\|' ck_content_frontmatter
# the head is read again before the diff and not after: the move during the diff goes unseen
expect_broken headbeforecontent '/^  head="\$(gh_mise pr view/,/gra_die 5/d;/^  gra_check_content "\$nwo"/i\  head="$(gh_mise pr view "$pr" -R "$gra_host/$nwo" --json headRefOid --jq .headRefOid)"; [ "$head" = "$sha" ] || gra_die 5 moved' ck_head
# an empty default branch is stopped twice (not empty, then the name form): both go
expect_broken nodefaultbranch 's|\[ -n "\$default_branch" \] \|\| gra_die 1|true \|\| gra_die 1|;s|\|\| gra_die 1 "unexpected default branch name|\|\| true "unexpected default branch name|' ck_repoview

# --- token resolution with the real mise --------------------------------------
# The logic resolves the token at the main checkout: its mise.gh.local.toml PAT
# when there is one, otherwise no GH_TOKEN (gh falls to hosts.yml) -- and a
# GH_TOKEN planted in the worktree's tracked mise.toml never reaches gh. The
# stub writes `ran:<GH_TOKEN>`, so a gh that never ran cannot pass as "no token".
# Hermetic as in gh-wrappers.test.sh: trust via MISE_TRUSTED_CONFIG_PATHS, no
# global config, the config walk stops at $tmp, ambient MISE_ENV / GH_* removed.
realmise="$(command -v mise 2>/dev/null || true)"
if [ -z "$realmise" ]; then
  echo "skip: no real mise on PATH; the token-resolution cases need it"
else
  tokdir="$tmp/tokstub"; mkdir -p "$tokdir" "$tmp/misecfg"
  cat >"$tokdir/gh" <<'STUB'
#!/usr/bin/env bash
printf 'ran:%s\n' "${GH_TOKEN:-}" >"$GRA_TOKEN_FILE"
case "$1 $2" in
  "repo view") printf 'example-org/example-repo\nmain\nhttps://github.com/example-org/example-repo\n' ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
STUB
  chmod +x "$tokdir/gh"
  printf '[env]\nGH_TOKEN = "tok-from-worktree"\n' >"$wt/mise.toml"
  token_run() {  # token_run -> the stub's `ran:<GH_TOKEN>` line, empty if gh never ran
    : >"$tmp/token"; reset_state
    (cd "$wt" && env -u MISE_ENV -u GH_TOKEN -u GITHUB_TOKEN \
      MISE_TRUSTED_CONFIG_PATHS="$tmp" MISE_CEILING_PATHS="$tmp" \
      MISE_GLOBAL_CONFIG_FILE="$tmp/none.toml" MISE_CONFIG_DIR="$tmp/misecfg" \
      GRA_TOKEN_FILE="$tmp/token" PATH="$tokdir:$PATH" bash -c '
        . "$1/gh-mise.sh"; . "$1/grant-gate.sh"; . "$1/gh-request-approval.sh"
        gra_config_root="$2"; gra_main --enabled' _ "$bindir/lib" "$cfg") >/dev/null 2>"$tmp/err"
    cat "$tmp/token"
  }
  printf '[env]\nGH_TOKEN = "tok-personal"\n' >"$main/mise.gh.local.toml"
  t="$(token_run)"
  [ "$t" = ran:tok-personal ] \
    && echo "ok: with mise.gh.local.toml in the main checkout gh gets its PAT, not the worktree's GH_TOKEN" \
    || { echo "FAIL: personal-PAT case token=$t err=$(cat "$tmp/err")"; fail=1; }
  rm "$main/mise.gh.local.toml"
  t="$(token_run)"
  [ "$t" = ran: ] \
    && echo "ok: without mise.gh.local.toml gh runs with no GH_TOKEN (hosts.yml), not the worktree's" \
    || { echo "FAIL: hosts.yml case token=$t err=$(cat "$tmp/err")"; fail=1; }
  rm "$wt/mise.toml"
fi

# --- the entry: the caller's environment does not reach the logic ------------
# Run for real, only along paths that end before any gh call: -h (prints the
# settings location and exits) and --enabled outside a checkout (exits 1 at
# gh_mise_main_root, which calls git). The caller's PATH carries a git that
# records its calls, so a PATH that leaks shows up in the log.
real_home="$(getent passwd "$(id -u)" | cut -d: -f6)"
leak="$tmp/leak"; mkdir -p "$leak" "$tmp/nogit"
# The entry cases run where gh_mise_main_root fails, so that they stop before any
# gh call. If $tmp/nogit were inside a checkout the entry would go on to a real
# gh: the cases are then refused outright.
nogit_ok=1
if env -u GIT_DIR -u GIT_WORK_TREE git -C "$tmp/nogit" rev-parse --git-dir >/dev/null 2>&1; then
  echo "FAIL: $tmp/nogit is inside a git checkout; the entry cases are not run (they could reach a real gh)"
  fail=1; nogit_ok=0
fi
printf '#!/usr/bin/env bash\necho "LEAKED git $*" >>"%s"\nexit 1\n' "$tmp/leak.log" >"$leak/git"
cp "$leak/git" "$leak/gh"; cp "$leak/git" "$leak/mise"
chmod +x "$leak/git" "$leak/gh" "$leak/mise"
entry() {  # entry <bin dir> <args...>; rc in $rc, stderr in $tmp/err
  local bd="$1"; shift
  : >"$tmp/leak.log"; rc=0
  [ "$nogit_ok" = 1 ] || { rc=99; echo "nogit is inside a checkout" >"$tmp/err"; return 0; }
  (cd "$tmp/nogit" && env HOME="$tmp/fakehome" XDG_CONFIG_HOME="$tmp/xdg" PATH="$leak:$PATH" \
    GH_TOKEN=leaked GIT_DIR="$main/.git" MISE_ENV=gh "$bd/gh-request-approval" "$@") \
    >/dev/null 2>"$tmp/err" || rc=$?
}
ck_entry_help() {  # -h names the settings under getent's HOME, not $HOME or XDG_CONFIG_HOME
  entry "$1" -h
  [ "$rc" -eq 0 ] && grep -qF "settings: $real_home/.config/dotrc/bot-approve/" "$tmp/err" \
    && ! grep -qF "$tmp" "$tmp/err"
}
ck_entry_path() {  # the logic runs the system git, not the caller's PATH; GIT_DIR does not select a repo
  entry "$1" --enabled
  [ "$rc" -eq 1 ] && grep -q 'cannot resolve the main working tree' "$tmp/err" && [ ! -s "$tmp/leak.log" ]
}
ck_entry_forged() {  # a forged marker with any other exported variable is refused before anything runs
  : >"$tmp/leak.log"; rc=0
  (cd "$tmp/nogit" && env -i DOTRC_GH_REQUEST_APPROVAL_CLEAN=1 HOME="$real_home" PATH="$real_home/.local/bin:/usr/local/bin:/usr/bin:/bin" \
    EXTRA=1 "$1/gh-request-approval" -h) >/dev/null 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 1 ] && grep -q 'EXTRA is set despite DOTRC_GH_REQUEST_APPROVAL_CLEAN' "$tmp/err"
}
ck_entry_forged_homepath() {  # a forged marker with HOME alone, or PATH alone, changed is refused
  local fixed="$real_home/.local/bin:/usr/local/bin:/usr/bin:/bin" h
  [ "$nogit_ok" = 1 ] || return 1
  mkdir -p "$tmp/otherhome" "$tmp/otherpath"
  for h in "HOME=$tmp/otherhome PATH=$fixed" "HOME=$real_home PATH=$tmp/otherpath:$fixed"; do
    : >"$tmp/leak.log"; rc=0
    # shellcheck disable=SC2086
    (cd "$tmp/nogit" && env -i DOTRC_GH_REQUEST_APPROVAL_CLEAN=1 $h "$1/gh-request-approval" -h) \
      >/dev/null 2>"$tmp/err" || rc=$?
    [ "$rc" -eq 1 ] && grep -q 'HOME or PATH differs' "$tmp/err" || return 1
  done
}
ck_entry_args() {  # every argument reaches the logic through the re-exec: -h with an extra one is a usage error
  entry "$1" -h extra
  [ "$rc" -eq 1 ] && grep -q '^usage:' "$tmp/err"
}
ck_entry_bashhooks() {  # an exported function (even with a forged marker) and BASH_ENV never run in either bash
  local fixed="$real_home/.local/bin:/usr/local/bin:/usr/bin:/bin"
  : >"$tmp/leak.log"; rc=0
  (cd "$tmp/nogit" && env -i DOTRC_GH_REQUEST_APPROVAL_CLEAN=1 HOME="$real_home" PATH="$fixed" \
    "BASH_FUNC_dirname%%=() { echo LEAKED dirname >>\"$tmp/leak.log\"; }" \
    "$1/gh-request-approval" -h) >/dev/null 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] && [ ! -s "$tmp/leak.log" ] || return 1
  printf 'echo LEAKED BASH_ENV >>"%s"\n' "$tmp/leak.log" >"$tmp/bashenv"
  : >"$tmp/leak.log"; rc=0
  (cd "$tmp/nogit" && env BASH_ENV="$tmp/bashenv" "$1/gh-request-approval" -h) >/dev/null 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] && [ ! -s "$tmp/leak.log" ]
}
for c in ck_entry_help ck_entry_path ck_entry_forged ck_entry_forged_homepath ck_entry_args ck_entry_bashhooks; do
  if "$c" "$bindir"; then echo "ok: $c"
  else echo "FAIL: $c rc=$rc err=$(cat "$tmp/err") leak=$(cat "$tmp/leak.log" 2>/dev/null)"; fail=1; fi
done

entry_mutant() {  # entry_mutant <name> <sed expression>; the mutant's bin dir is $tmp/emutant-<name>
  local d="$tmp/emutant-$1"
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/." "$d/"
  sed "$2" "$bindir/gh-request-approval" >"$d/gh-request-approval"
  chmod +x "$d/gh-request-approval"
  if cmp -s "$bindir/gh-request-approval" "$d/gh-request-approval"; then
    echo "FAIL: entry mutant '$1' is identical; the check is a no-op"; fail=1
  fi
  bash -n "$d/gh-request-approval" || { echo "FAIL: entry mutant '$1' does not parse"; fail=1; }
}
entry_mutant nopriv '1s|^#!/bin/bash -p$|#!/usr/bin/env bash|'; d="$tmp/emutant-nopriv"
if ! ck_entry_bashhooks "$d"; then
  echo "ok: entry mutant 'nopriv' runs an exported function or BASH_ENV (ck_entry_bashhooks is discriminating)"
else echo "FAIL: entry mutant 'nopriv' still passed ck_entry_bashhooks"; fail=1; fi
# Without the re-exec the caller's HOME and PATH stay. The dirty-environment
# loop would refuse them (a double guard with the re-exec), so the mutant removes
# both; what is left is the comparison with the clean HOME and PATH, which
# refuses them with exit 1 -- that is what fails ck_entry_help (expects 0) and
# ck_entry_path (expects the git failure, not this refusal).
entry_mutant noreexec '/^if \[ "\${!marker:-}" != 1 \]; then/,/^done$/d'; d="$tmp/emutant-noreexec"
if ! ck_entry_help "$d" && ! ck_entry_path "$d"; then
  echo "ok: entry mutant 'noreexec' leaves the caller's HOME and PATH to the clean-value comparison, which refuses them (ck_entry_help and ck_entry_path are discriminating)"
else echo "FAIL: entry mutant 'noreexec' still passed the entry checks"; fail=1; fi
entry_mutant noenvi 's|exec /usr/bin/env -i |exec /usr/bin/env |'; d="$tmp/emutant-noenvi"
if ! ck_entry_help "$d"; then
  echo "ok: entry mutant 'noenvi' is refused by the dirty-environment check (ck_entry_help is discriminating)"
else echo "FAIL: entry mutant 'noenvi' still passed ck_entry_help"; fail=1; fi
# the whole `*)` arm of the case goes, so the loop accepts every variable
entry_mutant nodirtycheck 's|^    \*) echo "gh-request-approval: \$v is set despite.*|    *) ;;|'; d="$tmp/emutant-nodirtycheck"
if ! ck_entry_forged "$d"; then
  echo "ok: entry mutant 'nodirtycheck' runs with a forged marker (ck_entry_forged is discriminating)"
else echo "FAIL: entry mutant 'nodirtycheck' still refused the forged marker"; fail=1; fi
# the HOME / PATH comparison alone stops a forged marker that only changed those
entry_mutant nohomepath '/^\[ "\$HOME" = "\$home" \] && \[ "\$PATH" = "\$fixed_path" \] \\$/,/differs from the clean values/d'; d="$tmp/emutant-nohomepath"
if ! ck_entry_forged_homepath "$d"; then
  echo "ok: entry mutant 'nohomepath' accepts a forged marker with only HOME or PATH changed (ck_entry_forged_homepath is discriminating)"
else echo "FAIL: entry mutant 'nohomepath' still refused a changed HOME or PATH"; fail=1; fi
entry_mutant noargfwd 's|"\$self" "\$@"|"$self" "$1"|'; d="$tmp/emutant-noargfwd"
if ! ck_entry_args "$d"; then
  echo "ok: entry mutant 'noargfwd' drops the arguments after the first (ck_entry_args is discriminating)"
else echo "FAIL: entry mutant 'noargfwd' still passed ck_entry_args"; fail=1; fi

exit "$fail"
