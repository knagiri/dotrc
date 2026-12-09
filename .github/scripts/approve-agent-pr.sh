#!/usr/bin/env bash
set -euo pipefail
shopt -s inherit_errexit

# approve-agent-pr.sh -- judge one PR of this repo and, when every gate passes,
# approve its head as the GitHub App whose token is in GH_TOKEN.
#
# Run from a checkout of the default branch (the job checks out the dispatched
# ref, which gate 1 requires to be refs/heads/<default>). Everything it sources
# comes from that checkout; nothing of the PR head is checked out or run: the
# PR is read only through the REST API.
#
# Input, all from the environment (the job passes the contexts explicitly):
#   AAP_PR        the PR number (the dispatch input `pr`)
#   AAP_HEAD_SHA  the head the caller judged (the dispatch input `head_sha`)
#   AAP_REF       github.ref
#   AAP_ACTOR     github.triggering_actor
#   AAP_REPO      github.repository (OWNER/NAME)
#   GH_TOKEN      the token gh uses for every call (reads and the review)
#
# Gates, numbered for reference (the code orders them as 1, 2, the PR's state,
# author, head repo and base, 4's first head check, 3's human reviews, then 5,
# the base-commit check, 6, 7, and 4's checks right before and after the review);
# the first one that refuses stops the run with a non-zero exit (1, or 4
# from the checks of bin/lib/gh-request-approval.sh) and its reason on stderr,
# and nothing is approved:
#   1. AAP_REF is refs/heads/main and main is the repo's default branch
#   2. AAP_ACTOR is in aap_allowed_actors and is the PR's author
#   3. the PR is open, not from a fork (its head repo is this repo) and its base
#      is the default branch; no unresolved review thread started by a human and
#      no CHANGES_REQUESTED review (gra_check_human_reviews of
#      bin/lib/gh-request-approval.sh, run as is)
#   4. the PR head is AAP_HEAD_SHA (read here, again right before the review,
#      and once more after it: a head that moved after the review gets the
#      review dismissed and the run fails)
#   5. the protected paths of bin/gh-request-approval (gra_check_paths in
#      bin/lib/gh-request-approval.sh, run as is) over the files changed from
#      the merge base of the default branch's tip and AAP_HEAD_SHA to
#      AAP_HEAD_SHA; that tip must be the checked-out commit, so the targets of
#      gate 7 are read from the same commit the range starts from
#   6. bin/lib/grant-gate.sh's gg_scan over the diff of the same range
#      (gra_check_content, run as is)
#   7. targets of this repo (aap_check_dotrc), each matched against both sides
#      of every changed path:
#        - under bin/lib/ or githooks/; bin/deploy.sh; dot/gemini-config/hooks.json
#        - what runs without anyone approving it, or changes what an allowlisted
#          command runs: under rc/ (sourced by every bash, whose aliases,
#          functions and PATH an agent's shell picks up), under dot/git/ (the
#          config allowlisted git subcommands read: pager, external diff, ...),
#          under dot/systemd-user/ (units started by timers), dot/tmux.conf
#        - the command names granted by every settings file under dot/
#          (`Bash(<cmd> ...)` and `command(<cmd> ...)` in permissions.allow) and
#          called by its hooks (and by every hooks.json under dot/), and the
#          `.../bin/<cmd>` an Exec*= line of a dot/*.service unit runs: bin/<cmd>,
#          the file a symlink bin/<cmd> resolves to (when it resolves inside the
#          checkout), and for a bin/<cmd> that is
#          built rather than tracked, the src/<dir>/ whose Makefile names
#          bin/<cmd>
#        - deploy's link map: bin/deploy.sh links each entry of dot/ and each
#          entry of some dot/<dir>/ by name, so when a changed path is under
#          dot/, the entry names of dot/ and of each dot/<dir>/ holding a changed
#          path must be the same at the base and at AAP_HEAD_SHA
#        - symlinks are gg_scan's (gate 6)
#   8. completeness: gate 5 refuses 100 or more files and gg_scan refuses a
#      diff whose file count is not the compare's; gate 7 reads the file list
#      gate 5 validated
# Then: POST a review with commit_id=AAP_HEAD_SHA and event=APPROVE.
#
# Requires bash, git, gh and jq on PATH.

aap_me=approve-agent-pr
# Who may start this workflow; also has to be the PR's author.
aap_allowed_actors=(knagiri)

aap_die() { echo "$aap_me: $*" >&2; exit 1; }

aap_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)" \
  || aap_die "cannot resolve the checkout root"

# shellcheck source=bin/lib/grant-gate.sh
. "$aap_root/bin/lib/grant-gate.sh"
# shellcheck source=bin/lib/gh-request-approval.sh
. "$aap_root/bin/lib/gh-request-approval.sh"
# gh-request-approval.sh calls gh through gh_mise (bin/lib/gh-mise.sh), which
# runs it under mise in a local checkout. Here the token is GH_TOKEN and gh is
# called as is.
gh_mise() { gh "$@"; }
# shellcheck disable=SC2034  # read by gra_die
gra_me="$aap_me"

# aap_read_pr <nwo> <pr> -- five lines: state, author, head repo, base ref, head
# SHA (the head repo is empty when it is gone, as for a deleted fork).
aap_read_pr() {
  local out
  out="$(gh api "repos/$1/pulls/$2" --hostname github.com)" || aap_die "gh api pulls/$2 failed"
  jq -er 'if (.state | type) != "string" or (.user.login | type) != "string"
              or (.base.ref | type) != "string" or (.head.sha | type) != "string"
           then error("unexpected pull request shape") else
             .state, .user.login, (.head.repo.full_name // ""), .base.ref, .head.sha end' \
    <<<"$out" || aap_die "unexpected pulls/$2 response"
}

# aap_head <nwo> <pr> -- the PR's head SHA now.
aap_head() {
  local h
  h="$(aap_read_pr "$1" "$2" | tail -n 1)"
  [[ "$h" =~ ^[0-9a-f]{40}$ ]] || aap_die "unexpected head SHA for #$2: $h"
  printf '%s\n' "$h"
}

# aap_command_names <file> -- the command names a settings / hooks file under
# dot/ grants or calls, one per line. Fails on a file jq cannot read.
aap_command_names() {
  jq -r --arg hooks_file "$([[ "${1##*/}" == hooks.json ]] && echo 1 || echo 0)" '
    def name: sub("^\\s+"; "") | (split(" ")[0] // "") | (split(":")[0] // "")
      | (split("/") | last // "");
    (if $hooks_file == "1" then [] else
       [(.permissions.allow // [])[] | strings
        | capture("^(Bash|command)\\((?<c>[^)]*)\\)") | .c | name] end)
    + [(if $hooks_file == "1" then . else (.hooks // {}) end)
       | .. | objects | .command? | strings | name]
    | .[] | select(length > 0)' "$1"
}

# aap_targets -- the targets of gate 7 that are read from the checkout, one per
# line: "exact <path>" or "prefix <dir>/".
aap_targets() {
  local f name mode real mk rc
  printf '%s\n' 'prefix bin/lib/' 'prefix githooks/' 'exact bin/deploy.sh' \
    'exact dot/gemini-config/hooks.json'
  printf '%s\n' 'prefix rc/' 'prefix dot/git/' 'prefix dot/systemd-user/' 'exact dot/tmux.conf'
  # Listings go to files first: a process substitution's exit status is never
  # seen, so a failing listing would just yield fewer targets.
  git -C "$aap_root" ls-files -z -- dot >"$aap_scratch/ls-dot" || aap_die "git ls-files dot failed"
  git -C "$aap_root" ls-files -z -- 'dot/*.service' >"$aap_scratch/ls-service" \
    || aap_die "git ls-files dot/*.service failed"
  git -C "$aap_root" ls-files -z -- 'src/*/Makefile' >"$aap_scratch/ls-makefile" \
    || aap_die "git ls-files src/*/Makefile failed"
  while IFS= read -r -d '' f; do
    case "${f##*/}" in
      hooks.json) ;;
      *) gg_is_settings "$f" || continue ;;
    esac
    aap_command_names "$aap_root/$f" >>"$aap_scratch/names" \
      || aap_die "cannot read the command names of $f"
  done <"$aap_scratch/ls-dot"
  # what systemd units run: every .../bin/<cmd> on an Exec*= line (grep rc 1 is
  # no match; a read error is rc 2 and refuses)
  while IFS= read -r -d '' f; do
    { grep -E '^[[:space:]]*Exec[A-Za-z]*=' "$aap_root/$f" || [ $? -eq 1 ]; } \
      | { grep -oE '/bin/[A-Za-z0-9_.-]+' || [ $? -eq 1 ]; } | sed 's|^/bin/||' >>"$aap_scratch/names" \
      || aap_die "cannot read the Exec lines of $f"
  done <"$aap_scratch/ls-service"
  sort -u "$aap_scratch/names" >"$aap_scratch/names-sorted" || aap_die "cannot sort the command names"
  while IFS= read -r name; do
    [[ "$name" =~ ^[A-Za-z0-9_.-]+$ && "$name" != . && "$name" != .. ]] \
      || aap_die "unexpected command name '$name' in the settings/hooks/units; cannot protect it"
    mode="$(git -C "$aap_root" ls-files -s -- "bin/$name")" || aap_die "git ls-files bin/$name failed"
    if [ -n "$mode" ]; then
      echo "exact bin/$name"
      if [ "${mode%% *}" = 120000 ]; then
        real="$(realpath -m --relative-to="$aap_root" "$(readlink -f "$aap_root/bin/$name")")" \
          || aap_die "cannot resolve the symlink bin/$name"
        case "$real" in ../*|/*) ;; *) echo "exact $real" ;; esac
      fi
    else
      # Not tracked: a binary built from src/ (gitignored) or no file at all.
      while IFS= read -r -d '' mk; do
        rc=0
        grep -qE "/bin/${name//./\\.}([^A-Za-z0-9_.-]|$)" "$aap_root/$mk" || rc=$?
        case "$rc" in
          0) echo "prefix ${mk%/Makefile}/" ;;
          1) ;;
          *) aap_die "cannot read $mk" ;;
        esac
      done <"$aap_scratch/ls-makefile"
    fi
  done <"$aap_scratch/names-sorted"
}

# aap_dismiss <nwo> <pr> <review id> <message> -- dismiss one review of the PR.
aap_dismiss() {
  gh api -X PUT "repos/$1/pulls/$2/reviews/$3/dismissals" --hostname github.com \
    -f message="$4" -f event=DISMISS >/dev/null
}

# aap_names_at_head <nwo> <dir> <sha> -- the entry names of <dir> at <sha>, sorted.
aap_names_at_head() {
  local out enc
  enc="$(jq -rn --arg p "$2" '$p | split("/") | map(@uri) | join("/")')" || aap_die "cannot encode $2"
  out="$(gh api "repos/$1/contents/$enc?ref=$3" --hostname github.com)" \
    || aap_die "gh api contents/$2?ref=$3 failed (absent at $3?)"
  jq -er 'if type != "array" or length >= 1000 then error("not a complete directory listing")
          else .[] | .name | strings end' <<<"$out" | LC_ALL=C sort \
    || aap_die "unexpected contents/$2?ref=$3 response"
}

# aap_names_at_base <dir> -- the entry names of <dir> in the checkout's HEAD, sorted.
aap_names_at_base() {
  git -C "$aap_root" ls-tree --name-only -z "HEAD:$1" | tr '\0' '\n' | LC_ALL=C sort
}

# aap_check_dotrc <nwo> <sha> -- gate 7 over the range gra_check_paths judged.
aap_check_dotrc() {
  local nwo="$1" sha="$2" p kind t d
  local reasons=() dirs=()
  : >"$aap_scratch/names"
  aap_targets >"$aap_scratch/targets"
  # $aap_scratch/paths is the validated list gra_check_paths wrote (filename and
  # previous_filename of every file, NUL-separated)
  while IFS= read -r -d '' p; do
    while read -r kind t; do
      case "$kind" in
        exact) if [ "$p" = "$t" ]; then reasons+=("$p is protected"); fi ;;
        prefix) if [[ "$p" == "$t"* ]]; then reasons+=("$p is under $t, which is protected"); fi ;;
      esac
    done <"$aap_scratch/targets"
    case "$p" in
      dot/*/*) d="${p#dot/}"; dirs+=("dot/${d%%/*}") ;;
    esac
    case "$p" in dot/*) dirs+=(dot) ;; esac
  done <"$aap_scratch/paths"

  # deploy's link map: entry names of dot/ and of each touched dot/<dir>/
  if [ "${#dirs[@]}" -ne 0 ]; then
    printf '%s\n' "${dirs[@]}" | LC_ALL=C sort -u >"$aap_scratch/dirs" || aap_die "cannot sort the dot/ dirs"
    while IFS= read -r d; do
      aap_names_at_base "$d" >"$aap_scratch/base-names" \
        || { reasons+=("$d: cannot list it at the base (absent or unreadable); deploy's link map may change"); continue; }
      aap_names_at_head "$nwo" "$d" "$sha" >"$aap_scratch/head-names"
      cmp -s "$aap_scratch/base-names" "$aap_scratch/head-names" \
        || reasons+=("$d/: its entries differ between the base and $sha; deploy's link map changes")
    done <"$aap_scratch/dirs"
  fi

  if [ "${#reasons[@]}" -ne 0 ]; then
    { echo "$aap_me: #$AAP_PR touches what only a human approves:"; printf '  %s\n' "${reasons[@]}"; } >&2
    exit 1
  fi
}

# shellcheck disable=SC2154  # gra_base_sha is set by gra_check_paths
aap_main() {
  local pr="${AAP_PR:-}" sha="${AAP_HEAD_SHA:-}" ref="${AAP_REF:-}" actor="${AAP_ACTOR:-}"
  local nwo="${AAP_REPO:-}" default_branch state author head_repo base_ref head a ok pr_fields=()
  local review review_id

  [[ "$pr" =~ ^[1-9][0-9]*$ ]] || aap_die "pr must be a PR number (got: $pr)"
  [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || aap_die "head_sha must be 40 lower-case hex digits (got: $sha)"
  [[ "$nwo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || aap_die "unexpected repository: $nwo"
  case "/$nwo/" in */./*|*/../*) aap_die "repository name has a . or .. component: $nwo" ;; esac
  # shellcheck disable=SC2034  # read by gh-request-approval.sh
  gra_host=github.com
  # shellcheck disable=SC2034
  gra_nwo="$nwo"

  # --- 1. ref ----------------------------------------------------------------
  [ "$ref" = refs/heads/main ] || aap_die "started on $ref, not refs/heads/main"
  default_branch="$(gh api "repos/$nwo" --hostname github.com --jq .default_branch)" \
    || aap_die "gh api repos/$nwo failed"
  [ "$default_branch" = main ] || aap_die "the default branch is '$default_branch', not main"

  # --- 2. actor ---------------------------------------------------------------
  ok=0
  for a in "${aap_allowed_actors[@]}"; do
    if [ "$actor" = "$a" ]; then ok=1; fi
  done
  [ "$ok" -eq 1 ] || aap_die "started by '$actor', who is not allowed to request an approval"

  # --- 3 and 4. the PR --------------------------------------------------------
  mapfile -t pr_fields < <(aap_read_pr "$nwo" "$pr"; echo "rc=$?")
  [ "${#pr_fields[@]}" -eq 6 ] && [ "${pr_fields[5]}" = rc=0 ] || aap_die "reading #$pr failed"
  state="${pr_fields[0]}" author="${pr_fields[1]}" head_repo="${pr_fields[2]}"
  base_ref="${pr_fields[3]}" head="${pr_fields[4]}"
  [ "$state" = open ] || aap_die "#$pr is $state, not open"
  [ "$author" = "$actor" ] || aap_die "#$pr is by '$author', not by '$actor' who started this run"
  [ "$head_repo" = "$nwo" ] || aap_die "#$pr comes from another repository ($head_repo)"
  [ "$base_ref" = "$default_branch" ] || aap_die "#$pr targets '$base_ref', not '$default_branch'"
  [ "$head" = "$sha" ] || aap_die "#$pr head is $head, not $sha"
  gra_check_human_reviews "${nwo%%/*}" "${nwo#*/}" "$pr"

  aap_scratch="$(mktemp -d)" || aap_die "mktemp -d failed"
  # shellcheck disable=SC2064  # expand now
  trap "rm -rf '$aap_scratch'" EXIT

  # --- 5. protected paths (as gh-request-approval) ----------------------------
  gra_check_paths "$nwo" "$default_branch" "$sha" "$aap_scratch"
  [ "$gra_base_sha" = "$(git -C "$aap_root" rev-parse HEAD)" ] \
    || aap_die "$default_branch is at $gra_base_sha, not at the checked-out commit; start the workflow again"
  # --- 6. content grant detection (as gh-request-approval) --------------------
  gra_check_content "$nwo" "$pr" "$sha" "$aap_scratch"
  # --- 7. this repo's targets -------------------------------------------------
  aap_check_dotrc "$nwo" "$sha"

  # --- approve ----------------------------------------------------------------
  head="$(aap_head "$nwo" "$pr")"
  [ "$head" = "$sha" ] || aap_die "#$pr head moved to $head while it was judged; not approving"
  review="$(gh api -X POST "repos/$nwo/pulls/$pr/reviews" --hostname github.com \
    -f commit_id="$sha" -f event=APPROVE \
    -f body="Approved by the approve workflow: every gate passed for $sha.")" \
    || aap_die "posting the review on #$pr failed; an approval may have been recorded: check #$pr and dismiss it by hand"
  if ! review_id="$(jq -er --arg s "$sha" \
    'select(.state == "APPROVED" and .commit_id == $s) | .id | numbers' <<<"$review")"; then
    # not an approval of $sha; if the response still names a review, dismiss it
    if review_id="$(jq -er '.id | numbers' <<<"$review" 2>/dev/null)" \
      && aap_dismiss "$nwo" "$pr" "$review_id" "The review response was not an approval of $sha."; then
      aap_die "unexpected review response for #$pr (not an approval of $sha); review $review_id dismissed: $review"
    fi
    aap_die "unexpected review response for #$pr (not an approval of $sha); an approval may be on the PR: check it and dismiss it by hand: $review"
  fi

  # A push between the read above and the review would leave an approval on a
  # PR whose head was never judged; a failed read cannot rule that out either.
  if ! head="$(aap_head "$nwo" "$pr")" || [ "$head" != "$sha" ]; then
    aap_dismiss "$nwo" "$pr" "$review_id" "The head is no longer $sha (or could not be read) after the approval." \
      || aap_die "#$pr head is ${head:-unknown}, not $sha, and dismissing review $review_id FAILED; dismiss it by hand"
    aap_die "#$pr head is ${head:-unknown}, not $sha, after the approval; review $review_id dismissed"
  fi
  echo "$aap_me: approved #$pr at $sha (review $review_id)" >&2
}

aap_main
