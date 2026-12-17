# shellcheck shell=bash
#
# review-pr.sh -- what the review flow reads off a pull request.
#
# Sourced by the review-* scripts. Needs jq.

# rp_last_seen <pr-author-login> [<head>] -- print the PR's `last_seen` as JSON.
#
# Reads the JSON of bin/gh-pr-comments ({reviews, comments}) on stdin. Prints
# the latest creation or edit time of a review or a comment that someone other
# than the PR's author wrote, as a JSON string holding the ISO-8601 time GitHub
# gave (UTC, so strings compare in time order), or `null` when there is none. A review counts
# at max(submittedAt, updatedAt), a comment at max(createdAt, updatedAt): an
# edited walkthrough moves it. Commit status and check times are not part of the
# input, so they are not part of the value.
#
# Authors are compared by login lower-cased with a trailing `[bot]` removed, on
# both sides: GraphQL logins of bots carry no suffix, `gh pr view` and the REST
# API may. An author whose login is null (a deleted account) is not the PR's
# author. No text of a body is read; only authors, types, states, commits,
# counts and times.
#
# With <head> (40 hex digits) a review is left out of the value when all of
#   - its commit is <head>,
#   - its state is APPROVED,
#   - its author.type is Bot,
#   - it carries no inline comment (commentCount is 0; a missing commentCount
#     does not count as 0).
# That is the approval the approve workflow gives a head that every gate passed:
# an approval requested after the record was written would otherwise always make
# `last_seen` newer than the record. The body is not looked at: telling the
# workflow's review apart by its wording would make the verdict depend on
# notification text, and an inline comment (a finding) is still counted. The
# login is not looked at either. A person's approval is not left out (the type
# is User); neither is an approval of an older head.
#
# Returns 1 with a message on stderr when the input is not the expected JSON.
rp_last_seen() {
  local author="${1:-}" head="${2:-}"
  [ -n "$author" ] || { echo "review-pr: rp_last_seen needs the PR author" >&2; return 1; }
  jq -c --arg author "$author" --arg head "$head" '
    def norm: (. // "") | ascii_downcase | sub("\\[bot\\]$"; "");
    def theirs: ((.author.login // null) != null) and ((.author.login | norm) != ($author | norm));
    def ts(a; b): [a, b] | map(select(. != null)) | max;
    def approval_for_head:
      $head != "" and .state == "APPROVED" and .author.type == "Bot"
      and .commit == $head and .commentCount == 0;
    ( [ (.reviews[]  | select(theirs and (approval_for_head | not)) | ts(.submittedAt; .updatedAt)),
        (.comments[] | select(theirs)                               | ts(.createdAt; .updatedAt)) ]
      | map(select(. != null)) | max ) // null
  ' || { echo "review-pr: rp_last_seen could not read the comments JSON" >&2; return 1; }
}
