# shellcheck shell=bash
#
# gh-request-approval.sh -- gra_main <PR-number> <head-SHA> | --enabled | --preview <head-SHA>
#
# For a PR whose head is <SHA>: check the gates, then start the repo's approve
# workflow. It stops there: it neither waits for the approval nor merges.
# --enabled only reports whether the repo's settings file exists and is usable.
# --preview lists which changed paths of a pushed <SHA> need a human's approval
# (see bin/gh-request-approval).
#
# Prerequisites: bin/lib/gh-mise.sh, bin/lib/grant-gate.sh and
# bin/lib/approve-dotrc.sh are sourced; jq, git, realpath and readlink are on PATH; the
# caller has set gra_config_root (a plain shell variable, not read from the
# environment): the directory holding <OWNER>/<NAME>/workflow.
# Defines gg_fetch_file for grant-gate.sh.
#
# Every failure prints its reason to stderr and exits with one of these codes:
# 1 unexpected (arguments, gh failure or output), 3 settings unusable, 4 a gate
# refused, 5 the head is not <SHA>, 6 the workflow did not start.

gra_me=gh-request-approval
gra_config_root=""
# set by gra_main once the repo is known to be on github.com: every gh call that
# names a repo or takes an endpoint carries it, so a gh default host (GH_HOST, a
# hosts.yml with several hosts) cannot send the call elsewhere.
gra_host=""
# set by gra_main: the repo as `gh repo view` names it (OWNER/NAME).
gra_nwo=""
# set by gra_list_paths: the default branch's tip (the range runs from its merge
# base with <sha>), and the number of files the compare lists for that range.
gra_base_sha=""
gra_nfiles=""

gra_die() { echo "$gra_me: $2" >&2; exit "$1"; }

gra_usage() {
  {
    echo "usage: $gra_me <PR-number> <head-SHA>"
    echo "       $gra_me --enabled"
    echo "       $gra_me --preview <head-SHA>"
    echo "settings: ${gra_config_root:-<unset>}/<OWNER>/<NAME>/workflow"
  } >&2
  exit "${1:-1}"
}

# gg_fetch_file <path> <sha> -- raw content of <path> at <sha> in gra_nwo, for
# grant-gate.sh. Each path segment is percent-encoded.
gg_fetch_file() {
  local enc
  enc="$(jq -rn --arg p "$1" '$p | split("/") | map(@uri) | join("/")')" || return 1
  gh_mise api "repos/$gra_nwo/contents/$enc?ref=$2" --hostname "$gra_host" \
    -H 'Accept: application/vnd.github.raw'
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

# gra_path_reason <path> -- prints why <path> is never approved this way (it is
# under the root .github/, .codex/ or .githooks/, under a .claude/ or .agents/
# at any depth, is the root .mcp.json or a root or docs/ CODEOWNERS, or starts
# with ':'; all case-insensitive), or nothing.
gra_path_reason() {
  local p="$1"
  case "${p,,}" in
    :*) echo "$p starts with ':', which git would read as pathspec magic"; return ;;
    codeowners|docs/codeowners) echo "$p is a CODEOWNERS file, which is never approved this way"; return ;;
    .mcp.json) echo "$p is the root .mcp.json, which is never approved this way"; return ;;
  esac
  # The leading and trailing '/' make a directory match only at a path
  # component boundary: */.claude/* catches a/b/.claude/x but not foo.claude/x.
  case "/${p,,}/" in
    /.github/*) echo "$p is under .github/, which is never approved this way" ;;
    /.codex/*) echo "$p is under .codex/, which is never approved this way" ;;
    /.githooks/*) echo "$p is under .githooks/, which is never approved this way" ;;
    */.claude/*) echo "$p is under .claude/, which is never approved this way" ;;
    # .claude/ may be a symlink into .agents/ (e.g. .claude/skills -> .agents/skills).
    */.agents/*) echo "$p is under .agents/, which is never approved this way" ;;
  esac
}

# gra_check_paths <nwo> <base branch> <sha> <scratch dir> -- gra_list_paths,
# then no path has a gra_path_reason. Dies with 4 on a refusal. (gra_list_paths
# sets gra_base_sha and gra_nfiles.)
gra_check_paths() {
  local p r
  gra_list_paths "$1" "$2" "$3" "$4" 4
  while IFS= read -r -d '' p; do
    r="$(gra_path_reason "$p")" || gra_die 1 "judging the path $p failed"
    [ -z "$r" ] || gra_die 4 "$r"
  done <"$4/paths"
}

# gra_list_paths <nwo> <base branch> <sha> <scratch dir> <rc> -- writes to
# <scratch dir>/paths (NUL-separated) the files changed from the merge base of
# the base branch and <sha> to <sha> (three-dot compare; both sides of a
# rename). Dies with <rc> unless there are at least one and fewer than 100.
# Sets gra_base_sha and gra_nfiles.
gra_list_paths() {
  local nwo="$1" base="$2" sha="$3" scratch="$4" limit_rc="$5"
  local base_sha files_json nfiles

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
  [ "$nfiles" -lt 100 ] || gra_die "$limit_rc" "$sha changes 100 or more files; refusing to judge a truncated list"
  [ "$nfiles" -gt 0 ] || gra_die "$limit_rc" "$sha changes no files"

  # NUL-separated so any byte in a path survives.
  jq -j '.files[] | (.filename, "\u0000"), (.previous_filename // empty | (., "\u0000"))' \
    <<<"$files_json" >"$scratch/paths" || gra_die 1 "unexpected compare/$base_sha...$sha response"

  gra_base_sha="$base_sha"
  gra_nfiles="$nfiles"
}

# gra_scan_content <nwo> <subject> <sha> <scratch dir> -- runs grant-gate.sh's
# gg_scan over the diff of the range gra_list_paths listed (same base commit,
# same <sha>), with the compare's file count as the expected count; the verdict
# is in gg_reasons. A failed diff read dies with 1 (as every failed gh read here).
gra_scan_content() {
  local nwo="$1" subject="$2" sha="$3" scratch="$4"
  gh_mise api "repos/$nwo/compare/$gra_base_sha...$sha" --hostname "$gra_host" \
    -H 'Accept: application/vnd.github.diff' >"$scratch/diff" \
    || gra_die 1 "gh api compare/$gra_base_sha...$sha (diff) failed"
  # shellcheck disable=SC2034  # read by gg_scan (grant-gate.sh)
  gg_subject="$subject"
  gg_scan "$scratch/diff" "$gra_base_sha" "$sha" "$gra_nfiles" "$scratch"
}

# gra_check_content <nwo> <pr> <sha> <scratch dir> -- gra_scan_content finds no
# grant change. A grant change, or a file the check could not fetch, dies with 4.
gra_check_content() {
  local nwo="$1" pr="$2" sha="$3" scratch="$4"
  gra_scan_content "$nwo" "#$pr" "$sha" "$scratch"
  # shellcheck disable=SC2154  # gg_reasons is set by gg_scan (grant-gate.sh)
  if [ "${#gg_reasons[@]}" -ne 0 ]; then
    {
      echo "$gra_me: #$pr contains a grant change; not requesting an approval -- it needs a human's"
      printf '  %s\n' "${gg_reasons[@]}"
    } >&2
    exit 4
  fi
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
  # again after the content check (gra_main), which catches a push during the reads.
  [[ "$pr_head" =~ ^[0-9a-f]{40}$ ]] || gra_die 1 "unexpected headRefOid for #$pr: ${pr_head:-<empty>}"
  [ "$pr_head" = "$sha" ] || gra_die 5 "#$pr head is $pr_head, not $sha"
}

# gra_preview_add <path> <reason> -- records a reason for <path> (gra_preview).
gra_preview_add() {
  if [ -z "${gra_pv_why[$1]+set}" ]; then
    gra_pv_order+=("$1"); gra_pv_why[$1]="$2"
  else
    gra_pv_why[$1]+="; $2"
  fi
}

# gra_preview_attribute <reason> -- prints, NUL-separated, the changed paths
# (from gra_pv_paths) a gg_scan reason names: "<path>: ...", "<old> -> <new>:
# ..." (both) and "symlink (mode 120000): diff --git a/<old> b/<new>" (both).
# A reason of another form names none.
gra_preview_attribute() {
  local r="$1" p sym="symlink (mode 120000): diff --git a/"
  for p in "${gra_pv_paths[@]}"; do
    if [[ "$r" == "$p: "* || "$r" == "$p -> "* || "$r" == *" -> $p: "* \
          || "$r" == "$sym$p b/"* || ( "$r" == "$sym"* && "$r" == *" b/$p" ) ]]; then
      printf '%s\0' "$p"
    fi
  done
}

# gra_preview <main root> <nwo> <default branch> <sha> -- the judgment of
# --preview (see bin/gh-request-approval); exits 0, 4 or 1.
gra_preview() {
  local root="$1" nwo="$2" default_branch="$3" sha="$4"
  local scratch p r i n unattributed=() scope_note=""
  [ "$nwo" = knagiri/dotrc ] || scope_note=" (by the protected paths and grant-gate only; no repo-specific targets were judged)"
  declare -gA gra_pv_why=()
  gra_pv_order=() gra_pv_paths=()

  scratch="$(mktemp -d)" || gra_die 1 "mktemp -d failed"
  # shellcheck disable=SC2064  # expand now: $scratch is local
  trap "rm -rf '$scratch'" EXIT
  # A list it cannot judge in full (100 files or more, or none) is "cannot judge".
  gra_list_paths "$nwo" "$default_branch" "$sha" "$scratch" 1
  while IFS= read -r -d '' p; do
    # one line per path on stdout, "<path><TAB><reasons>"
    [[ "$p" != *[$'\t\n']* ]] || gra_die 1 "a changed path holds a tab or a newline; it cannot be listed one per line"
    gra_pv_paths+=("$p")
    r="$(gra_path_reason "$p")" || gra_die 1 "judging the path $p failed"
    [ -z "$r" ] || gra_preview_add "$p" "$r"
  done <"$scratch/paths"

  gra_scan_content "$nwo" "$sha" "$sha" "$scratch"
  for r in "${gg_reasons[@]}"; do
    # an indented line continues the reason before it (an error excerpt)
    # (it cannot go on a one-line-per-path stdout, so it goes to stderr)
    if [[ "$r" == "  "* ]]; then printf '%s\n' "$r" >&2; continue; fi
    n=0
    while IFS= read -r -d '' p; do
      gra_preview_add "$p" "$r"; n=$((n + 1))
    done < <(gra_preview_attribute "$r")
    [ "$n" -gt 0 ] || unattributed+=("$r")
  done

  if [ "$nwo" = knagiri/dotrc ]; then
    # The targets are read from the default branch's tip (gra_base_sha; the
    # range runs from its merge base with <sha>), never from a working tree: a clone of the local repository
    # at that commit, which has to be there already (fetched).
    git -C "$root" cat-file -e "$gra_base_sha^{commit}" 2>/dev/null \
      || gra_die 1 "$default_branch's tip $gra_base_sha is not in the local repository; run git fetch origin and try again"
    git clone -q --shared --no-checkout "$root" "$scratch/base" \
      && git -C "$scratch/base" reset -q "$gra_base_sha" \
      && git -C "$scratch/base" checkout-index -a -f \
      || gra_die 1 "cannot check out $gra_base_sha in a scratch clone"
    # shellcheck disable=SC2034  # read by approve-dotrc.sh
    aap_root="$scratch/base"
    aap_scratch="$scratch/aap"
    mkdir "$aap_scratch" && cp "$scratch/paths" "$aap_scratch/paths" || gra_die 1 "cannot prepare $aap_scratch"
    aap_die() { gra_die 1 "$*"; }
    aap_check_dotrc "$nwo" "$sha"
    # shellcheck disable=SC2154  # set by aap_check_dotrc (approve-dotrc.sh)
    for i in "${!aap_reasons[@]}"; do
      gra_preview_add "${aap_reason_paths[$i]}" "${aap_reasons[$i]}"
    done
  fi

  for p in "${gra_pv_order[@]}"; do
    printf '%s\t%s\n' "$p" "${gra_pv_why[$p]}"
  done
  if [ "${#unattributed[@]}" -ne 0 ]; then
    { echo "$gra_me: cannot judge $sha file by file:"; printf '  %s\n' "${unattributed[@]}"; } >&2
    exit 1
  fi
  if [ "${#gra_pv_order[@]}" -ne 0 ]; then
    echo "$gra_me: ${#gra_pv_order[@]} path(s) of $sha need a human's approval$scope_note" >&2
    exit 4
  fi
  echo "$gra_me: nothing in $sha needs a human's approval$scope_note" >&2
  exit 0
}

gra_main() {
  local enabled_only=0 preview=0 pr="" sha="" root repo_out nwo default_branch dir workflow
  local me_login head scratch url host rc p

  case "${1:-}" in
    -h|--help) [ $# -eq 1 ] || gra_usage 1; gra_usage 0 ;;
    --enabled) [ $# -eq 1 ] || gra_usage 1; enabled_only=1 ;;
    --preview)
      [ $# -eq 2 ] || gra_usage 1
      sha="$2"; preview=1
      [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || gra_die 1 "SHA must be 40 lower-case hex digits (got: $sha)"
      ;;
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
  gra_nwo="$nwo"
  if [ "$preview" -eq 1 ]; then
    gra_preview "$root" "$nwo" "$default_branch" "$sha"
  fi

  # --- 2. settings ---------------------------------------------------------
  dir="$gra_config_root/$nwo"
  workflow="$dir/workflow"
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
  if [ ! -e "$workflow" ]; then
    if [ -L "$workflow" ]; then gra_die 3 "$workflow is a broken symlink"; fi
    gra_die 4 "$nwo is not enabled: $dir needs a 'workflow' file"
  fi
  [ -f "$workflow" ] && [ -r "$workflow" ] || gra_die 3 "cannot read $workflow"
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
  gra_check_paths "$nwo" "$default_branch" "$sha" "$scratch"
  gra_check_content "$nwo" "$pr" "$sha" "$scratch"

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
