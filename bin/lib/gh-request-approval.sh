# shellcheck shell=bash
#
# gh-request-approval.sh -- gra_main <PR-number> <head-SHA> | --enabled
#
# For a PR whose head is <SHA>: check the gates, then start the repo's approve
# workflow. It stops there: it neither waits for the approval nor merges.
# --enabled only reports whether the repo's settings exist and are usable.
#
# Prerequisites: bin/lib/gh-mise.sh is sourced; jq and git are on PATH; the
# caller has set gra_config_root (a plain shell variable, not read from the
# environment): the directory holding <OWNER>/<NAME>/{paths,workflow}.
#
# Every failure goes through gra_die, which prints the reason to stderr and exits
# with its code: 1 unexpected (arguments, gh failure or output), 3 settings
# unusable, 4 a gate refused, 5 the head is not <SHA>, 6 the workflow did not
# start.

gra_me=gh-request-approval
gra_config_root=""
# set by gra_main once the repo is known to be on github.com: every gh call that
# names a repo or takes an endpoint carries it, so a gh default host (GH_HOST, a
# hosts.yml with several hosts) cannot send the call elsewhere.
gra_host=""

gra_die() { echo "$gra_me: $2" >&2; exit "$1"; }

gra_usage() {
  {
    echo "usage: $gra_me <PR-number> <head-SHA>"
    echo "       $gra_me --enabled"
    echo "settings: ${gra_config_root:-<unset>}/<OWNER>/<NAME>/{paths,workflow}"
  } >&2
  exit "${1:-1}"
}

# gra_human_review_state <owner> <name> <pr> -- prints "<unresolved threads
# started by a non-Bot> <latest CHANGES_REQUESTED reviews by anyone>" (a deleted
# author counts as human; a Bot's CHANGES_REQUESTED counts too: whether it blocks
# the merge depends on the ruleset and on the reviewer's permissions, so the
# author is not looked at and the request is refused conservatively), or "more 0"
# when either list needs a second page: refused rather than paginated.
gra_human_review_state() {
  local out
  # shellcheck disable=SC2016  # $owner etc. are GraphQL variables
  out="$(gh_mise api graphql --hostname "$gra_host" \
    -f query='query($owner:String!,$name:String!,$pr:Int!){
      repository(owner:$owner,name:$name){ pullRequest(number:$pr){
        reviewThreads(first:100){ pageInfo{ hasNextPage }
          nodes{ isResolved comments(first:1){ nodes{ author{ __typename } } } } }
        latestOpinionatedReviews(first:100){ pageInfo{ hasNextPage }
          nodes{ state author{ __typename } } } } } }' \
    -f owner="$1" -f name="$2" -F pr="$3")" \
    || gra_die 1 "gh api graphql (review threads of #$3) failed"
  # The shape is checked before it is counted: a missing flag or a null node
  # must not read as "nothing to refuse".
  jq -er '.data.repository.pullRequest as $p
      | $p.reviewThreads as $t | $p.latestOpinionatedReviews as $r
      | if ([$t.pageInfo.hasNextPage, $r.pageInfo.hasNextPage] | all(type == "boolean") | not)
           or (($t.nodes | type) != "array") or (($r.nodes | type) != "array")
           or (all($r.nodes[]; type == "object" and ((.state | type) == "string")) | not)
           or (all($t.nodes[]; type == "object" and ((.isResolved | type) == "boolean")) | not)
        then error("unexpected review state shape")
        elif $t.pageInfo.hasNextPage or $r.pageInfo.hasNextPage then "more 0"
        else ([$t.nodes[] | select(.isResolved | not)
               | select((.comments.nodes[0].author.__typename // "") != "Bot")] | length) as $tn
             | ([$r.nodes[] | select(.state == "CHANGES_REQUESTED")] | length) as $rn
             | "\($tn) \($rn)"
        end' <<<"$out" \
    || gra_die 1 "unexpected review threads response for #$3"
}

gra_check_human_reviews() {  # <owner> <name> <pr>
  local out n r
  # not read <<<"$(...)": that would swallow gra_human_review_state's exit
  out="$(gra_human_review_state "$@")" || exit $?
  read -r n r <<<"$out"
  [ "$n" != more ] || gra_die 4 "#$3 has more than 100 review threads or reviews; refusing to judge a truncated list"
  [ "$n" -eq 0 ] || gra_die 4 "#$3 has $n unresolved review thread(s) started by a human"
  [ "$r" -eq 0 ] || gra_die 4 "#$3 has $r CHANGES_REQUESTED review(s)"
}

# gra_check_paths <nwo> <base branch> <sha> <paths file> <scratch dir> --
# at least one and fewer than 100 files changed from the merge base of the base
# branch and <sha> to <sha> (three-dot compare; both sides of a rename), all
# allowed by <paths file> (.gitignore format), and none is under the root
# .github/, .codex/ or .githooks/, under a .claude/ or .agents/ at any depth, is
# the root .mcp.json or a root or docs/ CODEOWNERS, or starts with ':' (git would
# read it as pathspec magic). Dies with 4 on a refusal.
# <paths file> has gitignore semantics: a negation cannot re-include a file
# under an excluded parent directory (`src/` then `!src/x` still allows src/x);
# write `src/*` for the negation to take effect.
gra_check_paths() {
  local nwo="$1" base="$2" sha="$3" list="$4" scratch="$5"
  local base_sha files_json nfiles p rc src _line pat checked expected

  [ -r "$list" ] || gra_die 3 "cannot read $list"
  rc=0
  grep -qvE '^([[:space:]]*|#.*)$' "$list" 2>/dev/null || rc=$?
  case "$rc" in
    0) ;;
    1) gra_die 4 "$list has no patterns; no path is allowed" ;;
    *) gra_die 3 "cannot read $list" ;;
  esac

  # The base is resolved to a commit through the branches endpoint first: given
  # a bare name, compare would also resolve a tag of the same name.
  base_sha="$(gh_mise api "repos/$nwo/branches/$base" --hostname "$gra_host" --jq .commit.sha)" \
    || gra_die 1 "gh api branches/$base failed"
  [[ "$base_sha" =~ ^[0-9a-f]{40}$ ]] || gra_die 1 "unexpected branches/$base response: $base_sha"
  files_json="$(gh_mise api "repos/$nwo/compare/$base_sha...$sha" --hostname "$gra_host")" \
    || gra_die 1 "gh api compare/$base_sha...$sha failed"
  # Every entry needs a name and a known status, and a rename or copy its previous name: a missing
  # one would drop that path from the list that gets judged.
  nfiles="$(jq 'if (.files | type) != "array" then error("no files array")
      elif all(.files[]; ((.filename | type) == "string" and (.filename | length) > 0)
          and ((.status | type) == "string" and (.status | IN("added", "removed", "modified", "renamed", "copied", "changed", "unchanged")))
          and ((.status == "renamed" or .status == "copied")
               and (((.previous_filename | type) == "string" and (.previous_filename | length) > 0) | not) | not))
        then .files | length
      else error("bad file entry") end' <<<"$files_json")" \
    || gra_die 1 "unexpected compare/$base_sha...$sha response"
  # compare lists at most 300 files; refusing well below that means a list it
  # truncated can never pass unchecked.
  [ "$nfiles" -lt 100 ] || gra_die 4 "$sha changes 100 or more files; refusing to judge a truncated list"
  [ "$nfiles" -gt 0 ] || gra_die 4 "$sha changes no files"

  # NUL-separated so any byte in a path survives.
  jq -j '.files[] | (.filename, "\u0000"), (.previous_filename // empty | (., "\u0000"))' \
    <<<"$files_json" >"$scratch/paths" || gra_die 1 "unexpected compare/$base_sha...$sha response"

  while IFS= read -r -d '' p; do
    case "${p,,}" in
      :*) gra_die 4 "$p starts with ':', which git would read as pathspec magic" ;;
      codeowners|docs/codeowners) gra_die 4 "$p is a CODEOWNERS file, which is never approved this way" ;;
      .mcp.json) gra_die 4 "$p is the root .mcp.json, which is never approved this way" ;;
    esac
    # The leading and trailing '/' make a directory match only at a path
    # component boundary: */.claude/* catches a/b/.claude/x but not foo.claude/x.
    case "/${p,,}/" in
      /.github/*) gra_die 4 "$p is under .github/, which is never approved this way" ;;
      /.codex/*) gra_die 4 "$p is under .codex/, which is never approved this way" ;;
      /.githooks/*) gra_die 4 "$p is under .githooks/, which is never approved this way" ;;
      */.claude/*) gra_die 4 "$p is under .claude/, which is never approved this way" ;;
      # .claude/ may be a symlink into .agents/ (e.g. .claude/skills -> .agents/skills).
      */.agents/*) gra_die 4 "$p is under .agents/, which is never approved this way" ;;
    esac
  done <"$scratch/paths"

  # git evaluates the list as the info/exclude of an empty scratch repo, with no
  # config of the caller, user or system taking part. "Ignored" reads as
  # "allowed"; a path whose last matching pattern is a negation, or that
  # matches nothing, is refused.
  gra_scratch_git() {
    env -i PATH="$PATH" HOME="$scratch" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
      git -c core.excludesFile=/dev/null -c core.ignoreCase=false "$@"
  }
  gra_scratch_git init -q "$scratch/repo" || gra_die 1 "git init failed in the scratch dir"
  # A git without a template dir does not create info/.
  mkdir -p "$scratch/repo/.git/info" || gra_die 1 "cannot create info/ in the scratch repo"
  cp "$list" "$scratch/repo/.git/info/exclude" || {
    [ -r "$list" ] || gra_die 3 "cannot read $list"
    gra_die 1 "cannot write $scratch/repo/.git/info/exclude"
  }
  # The files git reads and writes are prepared above, apart from git itself, so
  # that a failing redirection cannot pass for git's own exit code 1 below.
  : >"$scratch/verdict" || gra_die 1 "cannot create $scratch/verdict"
  [ -r "$scratch/paths" ] || gra_die 1 "cannot read $scratch/paths"

  rc=0
  gra_scratch_git -C "$scratch/repo" check-ignore --no-index --stdin -z -v -n \
    <"$scratch/paths" >"$scratch/verdict" || rc=$?
  # With -v, 0 is also returned for a path that only a negation pattern matched,
  # so 0/1 does not judge anything: either way the records are read below, and a
  # negation or a non-match is refused there. Only a code above 1 is git failing.
  [ "$rc" -le 1 ] || gra_die 1 "git check-ignore failed ($rc); cannot judge the paths"

  # -z -v -n prints four fields per path: source, line number, pattern, path.
  checked=0
  while IFS= read -r -d '' src && IFS= read -r -d '' _line \
    && IFS= read -r -d '' pat && IFS= read -r -d '' p; do
    checked=$((checked + 1))
    if [ -z "$src" ] || [ -z "$pat" ]; then
      gra_die 4 "$p is not in the path list $list"
    fi
    case "$pat" in
      '!'*) gra_die 4 "$p is excluded by '$pat' in $list" ;;
    esac
  done <"$scratch/verdict"
  expected="$(tr -cd '\0' <"$scratch/paths" | wc -c)"
  [ "$checked" -eq "$expected" ] \
    || gra_die 4 "git check-ignore judged $checked of $expected paths; refusing"
}

# gra_check_pr_gate <nwo> <pr> <token login> <default branch> <sha> -- the PR is
# OPEN, its author is the token's own login, it is not from a fork, its base is
# the default branch (each refused with 4) and its head is <sha> (refused with 5,
# before any compare is read).
gra_check_pr_gate() {
  local nwo="$1" pr="$2" me_login="$3" default_branch="$4" sha="$5"
  local pr_out author cross base state pr_head
  pr_out="$(gh_mise pr view "$pr" -R "$gra_host/$nwo" --json author,isCrossRepository,baseRefName,state,headRefOid \
    --jq '(.author.login // ""), (.isCrossRepository | tostring), (.baseRefName // ""), (.state // ""), (.headRefOid // "")')" \
    || gra_die 1 "gh pr view #$pr failed"
  { read -r author; read -r cross; read -r base; read -r state; read -r pr_head; } <<<"$pr_out" || true
  [ -n "$state" ] || gra_die 1 "unexpected gh pr view output for #$pr"
  [ "$state" = OPEN ] || gra_die 4 "#$pr is ${state:-in an unknown state}, not OPEN"
  [ "$author" = "$me_login" ] || gra_die 4 "#$pr is by '$author', not by the token's login $me_login"
  [ "$cross" = false ] || gra_die 4 "#$pr comes from a fork (isCrossRepository: $cross)"
  [ "$base" = "$default_branch" ] || gra_die 4 "#$pr targets '$base', not the default branch '$default_branch'"
  # A head that is not <sha> from the start needs no compare. The head is read
  # again after the paths (gra_main), which catches a push during the compare.
  [[ "$pr_head" =~ ^[0-9a-f]{40}$ ]] || gra_die 1 "unexpected headRefOid for #$pr: ${pr_head:-<empty>}"
  [ "$pr_head" = "$sha" ] || gra_die 5 "#$pr head is $pr_head, not $sha"
}

gra_main() {
  local enabled_only=0 pr="" sha="" root repo_out nwo default_branch dir workflow paths_file
  local me_login head scratch url host rc p

  case "${1:-}" in
    -h|--help) [ $# -eq 1 ] || gra_usage 1; gra_usage 0 ;;
    --enabled) [ $# -eq 1 ] || gra_usage 1; enabled_only=1 ;;
    *)
      [ $# -eq 2 ] || gra_usage 1
      pr="$1"; sha="$2"
      [[ "$pr" =~ ^[0-9]+$ ]] || gra_die 1 "PR number must be numeric (got: $pr)"
      [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || gra_die 1 "SHA must be 40 lower-case hex digits (got: $sha)"
      ;;
  esac
  [ -n "$gra_config_root" ] || gra_die 1 "gra_config_root is not set"

  # --- 1. repo -------------------------------------------------------------
  # gh runs in the main working tree, so mise reads the config of the main
  # checkout, its ancestor directories and the global one, never a linked
  # worktree's own; see gh_mise_main_root.
  root="$(gh_mise_main_root)" || gra_die 1 "cannot resolve the main working tree for $PWD (not a checkout, a submodule/bare/separate git dir, or git failed)"
  gh_mise_use "$root"
  # Without mise gh_mise runs a bare gh, which never reads the main checkout's
  # mise.gh.local.toml: the personal PAT would be dropped without a word and the
  # calls would go out with hosts.yml.
  if [ -e "$root/mise.gh.local.toml" ] && ! command -v mise >/dev/null 2>&1; then
    gra_die 1 "$root/mise.gh.local.toml exists but mise is not on PATH; put mise in one of the fixed PATH directories (\$HOME/.local/bin, /usr/local/bin, /usr/bin, /bin)"
  fi
  repo_out="$(gh_mise repo view --json nameWithOwner,defaultBranchRef,url \
    --jq '.nameWithOwner, (.defaultBranchRef.name // ""), (.url // "")')" \
    || gra_die 1 "gh repo view failed"
  { read -r nwo; read -r default_branch; read -r url; } <<<"$repo_out" || true
  [[ "${nwo:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || gra_die 1 "gh repo view returned no usable repository (got: ${nwo:-})"
  case "/$nwo/" in */./*|*/../*) gra_die 1 "repository name has a . or .. component: $nwo" ;; esac
  [ -n "$default_branch" ] || gra_die 1 "gh repo view returned no default branch for $nwo"
  # Narrow on purpose, as for a base branch in gh-automerge: it ends up in a URL
  # path and a ref.
  [[ "$default_branch" =~ ^[A-Za-z0-9._][A-Za-z0-9._/-]*$ && "$default_branch" != *..* ]] \
    || gra_die 1 "unexpected default branch name: $default_branch"
  # Only github.com is supported; checked before the settings are looked up.
  [[ "$url" =~ ^https://([^/]+)/ ]] || gra_die 1 "gh repo view returned no usable url for $nwo (got: ${url:-<empty>})"
  host="${BASH_REMATCH[1]}"
  [ "$host" = github.com ] || gra_die 1 "$host is not github.com; only github.com repos are supported"
  gra_host="$host"

  # --- 2. settings ---------------------------------------------------------
  dir="$gra_config_root/$nwo"
  workflow="$dir/workflow"; paths_file="$dir/paths"
  if [ -d "$dir" ]; then
    [ -r "$dir" ] && [ -x "$dir" ] || gra_die 3 "cannot read $dir"
  elif [ -e "$dir" ]; then
    gra_die 3 "$dir is not a directory"
  elif [ -L "$dir" ]; then
    gra_die 3 "$dir is a broken symlink"
  else
    # Not there, or not reachable: a parent without the search permission makes
    # an existing directory look absent, which must not read as "not enabled".
    for p in "$gra_config_root" "$gra_config_root/${nwo%%/*}"; do
      if [ -d "$p" ] && [ ! -x "$p" ]; then gra_die 3 "cannot search $p"; fi
    done
  fi
  if [ ! -e "$workflow" ] || [ ! -e "$paths_file" ]; then
    for p in "$workflow" "$paths_file"; do
      if [ -L "$p" ] && [ ! -e "$p" ]; then gra_die 3 "$p is a broken symlink"; fi
    done
    gra_die 4 "$nwo is not enabled: $dir needs both 'workflow' and 'paths'"
  fi
  [ -f "$workflow" ] && [ -r "$workflow" ] || gra_die 3 "cannot read $workflow"
  [ -f "$paths_file" ] && [ -r "$paths_file" ] || gra_die 3 "cannot read $paths_file"
  # 1 is "no line left" (judged below); 2 and above is grep failing to read.
  rc=0
  workflow="$(grep -vE '^[[:space:]]*(#.*)?$' "$workflow")" || rc=$?
  [ "$rc" -le 1 ] || gra_die 3 "cannot read $dir/workflow"
  [[ "$workflow" =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*\.ya?ml$ ]] \
    || gra_die 3 "$dir/workflow must hold one workflow file name (got: ${workflow:-<empty>})"
  if [ "$enabled_only" -eq 1 ]; then
    echo "$gra_me: $nwo is enabled (workflow $workflow)" >&2
    exit 0
  fi

  # --- 3. PR gates ---------------------------------------------------------
  me_login="$(gh_mise api user --hostname "$gra_host" --jq .login)" || gra_die 1 "gh api user failed"
  [ -n "$me_login" ] || gra_die 1 "gh api user returned no login"
  gra_check_pr_gate "$nwo" "$pr" "$me_login" "$default_branch" "$sha"
  gra_check_human_reviews "${nwo%%/*}" "${nwo#*/}" "$pr"
  scratch="$(mktemp -d)" || gra_die 1 "mktemp -d failed"
  # shellcheck disable=SC2064  # expand now: $scratch is local
  trap "rm -rf '$scratch'" EXIT
  gra_check_paths "$nwo" "$default_branch" "$sha" "$paths_file" "$scratch"

  # --- 4. head -------------------------------------------------------------
  head="$(gh_mise pr view "$pr" -R "$gra_host/$nwo" --json headRefOid --jq '.headRefOid // ""')" \
    || gra_die 1 "gh pr view #$pr failed"
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || gra_die 1 "unexpected headRefOid for #$pr: ${head:-<empty>}"
  [ "$head" = "$sha" ] || gra_die 5 "#$pr head is ${head:-unknown}, not $sha"

  # --- 5. approve workflow -------------------------------------------------
  # Fully qualified ref: a bare name is also resolved as a tag, and a same-named
  # tag (which a pusher can create) would supply the workflow file and its secrets.
  gh_mise workflow run "$workflow" -R "$gra_host/$nwo" --ref "refs/heads/$default_branch" -f pr="$pr" -f head_sha="$sha" \
    || gra_die 6 "starting $workflow for #$pr failed"
  echo "$gra_me: dispatched $workflow for #$pr at $sha" >&2
}
