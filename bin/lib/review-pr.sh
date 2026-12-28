# shellcheck shell=bash
#
# review-pr.sh -- what the review flow reads off a pull request.
#
# Sourced by the review-* scripts. Needs jq.

# rp_last_seen <pr-author-login> -- print the PR's `last_seen` as JSON.
#
# Reads the JSON of bin/gh-pr-comments ({reviews, comments}) on stdin. Prints
# the latest creation or edit time of a review or a comment that someone other
# than the PR's author wrote, as a JSON string holding the ISO-8601 time GitHub
# gave (UTC, so strings compare in time order), or `null` when there is none.
# A review counts at max(submittedAt, updatedAt), a comment at
# max(createdAt, updatedAt): an edited walkthrough moves it. Commit status and
# check times are not part of the input, so they are not part of the value.
#
# Authors are compared by login lower-cased with a trailing `[bot]` removed, on
# both sides: GraphQL logins of bots carry no suffix, `gh pr view` and the REST
# API may. An author whose login is null (a deleted account) is not the PR's
# author. No text of a body is read; only author logins, states, comment
# counts and times.
#
# An approval without an inline comment is never part of the value: a review
# whose state is APPROVED and whose commentCount is 0 (a missing commentCount
# does not count as 0). Whoever approved (a person or a bot), whatever the body
# says and whichever commit it was made on. An approval says the PR may be
# merged; it is not something to read and act on, and one requested after the
# record was written would otherwise always make last_seen newer than the
# record. A push after the record is stopped by comparing heads, so the commit
# of the approval is not looked at. An approval with an inline comment may hold
# a finding and is counted. The verdict rests on the state and the count only,
# not on the body, the login or author.type, so it does not depend on
# notification wording or bot names.
#
# Returns 1 with a message on stderr when the input is not exactly one JSON
# object of the expected shape (empty input and several values included).
rp_last_seen() {
  [ $# -eq 1 ] && [ -n "$1" ] || { echo "review-pr: rp_last_seen needs the PR author (and nothing else)" >&2; return 1; }
  local author="$1"
  jq -cn --arg author "$author" '
    def norm: (. // "") | ascii_downcase | sub("\\[bot\\]$"; "");
    def theirs: ((.author.login // null) == null) or ((.author.login | norm) != ($author | norm));
    def ts(a; b): [a, b] | map(select(. != null)) | max;
    def plain_approval: .state == "APPROVED" and .commentCount == 0;
    ([inputs] | if length == 1 then .[0] else error("expected one JSON value") end) as $d
    | ( [ ($d.reviews[]  | select(theirs and (plain_approval | not)) | ts(.submittedAt; .updatedAt)),
          ($d.comments[] | select(theirs)                             | ts(.createdAt; .updatedAt)) ]
        | map(select(. != null)) | max ) // null
  ' || { echo "review-pr: rp_last_seen could not read the comments JSON" >&2; return 1; }
}

# rp_human_threads <pr-author-login> -- say how many unresolved threads are a
# person's to answer, and whether every thread was read.
#
# Reads the JSON array of bin/gh-list-threads on stdin and prints one JSON
# object {people, truncated}. people is the number of such threads. An
# unresolved thread (isResolved not true) counts when any of its comments has
# an author who is neither a Bot (author.__typename "Bot") nor the PR's author,
# or when it has 30 comments or more. The first rule covers a thread a person
# started and a thread a Bot started that a person joined. A thread only the
# PR's author and Bots wrote in does not count: the author is the one the flow
# acts for, and its replies are posted with the author's token. The second rule
# is there because gh-list-threads returns the first 30 comments of a thread,
# so a person may be past them. truncated is true when the input holds 100
# threads or more: gh-list-threads returns the first 100, so a person's thread
# may be among those not returned. A caller stops on it as on people > 0 (a
# thread that was not read is not passed), but it is not added to people, which
# counts only the threads that were read. A resolved thread never counts. A
# review or a comment that is not in a thread (the body of an approval, a
# standalone comment) is not part of the input, so it never counts.
#
# A null author (a deleted account) is a person. Logins are compared lower-cased
# with a trailing `[bot]` removed, as in rp_last_seen. No body is read.
#
# Returns 1 with a message on stderr when the input is not exactly one JSON
# array of threads, each an object whose comments.nodes is an array (a missing
# or null one is not read as "no comments": a thread that cannot be read is not
# passed).
rp_human_threads() {
  [ $# -eq 1 ] && [ -n "$1" ] || { echo "review-pr: rp_human_threads needs the PR author (and nothing else)" >&2; return 1; }
  jq -n --arg author "$1" '
    def norm: (. // "") | ascii_downcase | sub("\\[bot\\]$"; "");
    def person: ((.author.__typename // "") != "Bot")
                and (((.author.login // null) == null) or ((.author.login | norm) != ($author | norm)));
    ([inputs] | if length == 1 and (.[0] | type) == "array" then .[0] else error("expected one JSON array") end)
    | (if all(.[]; type == "object" and ((.comments.nodes | type) == "array")) then . else error("a thread without comments.nodes") end)
    | {people: ([ .[] | select(.isResolved != true)
                  | .comments.nodes as $n
                  | select(($n | length) >= 30 or any($n[]; person)) ] | length),
       truncated: (length >= 100)}
  ' || { echo "review-pr: rp_human_threads could not read the threads JSON" >&2; return 1; }
}
