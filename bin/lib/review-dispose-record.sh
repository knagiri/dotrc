# shellcheck shell=bash
#
# review-dispose-record.sh -- the "レビュー指摘への対応" section of a PR body that
# bin/review-dispose maintains, and the text rules for what goes into the PR.
#
# Sourced. Needs bash and jq. Pure text functions: nothing here calls gh or
# touches the findings list.
#
# The section (the only part of the body the script ever rewrites):
#
#   <!-- review-dispose:begin -->
#   ## レビュー指摘への対応
#
#   - <!-- rd:{"id":"F3","pr":"<node id>","updatedAt":"<ISO8601>","state":"rejected"} --> <text>
#   ...
#   <!-- review-dispose:end -->
#
# - Everything outside the last `end` marker and the last `begin` marker before
#   it is never changed. With no `begin` before the last `end` (no markers, or
#   an unclosed `begin` quoted in the body), the section is appended at the end
#   of the body, after a blank line; the text around a quoted marker is kept.
#   The script appends the section at the end, so an unclosed `begin` quoted
#   before or after the section does not hide it. Text a person or bot wrote
#   outside the markers is never read as a record.
# - One line per item. A line is a record only when it starts with
#   `- <!-- rd:` followed by a JSON object and ` -->`. The object holds the
#   findings-list id (`F<n>`), the GitHub node id of the review or comment
#   (pr.id), the pr.updatedAt the disposition was made at, and the state
#   (fixed | stale | rejected | deferred). The rest of the line is text for
#   people: `<sources>（<kind>）: <summary> — <label>[: <reason>]`. A line
#   whose JSON does not parse is not a record.
# - An item that already has a line is replaced in place of its old line (the
#   id is the key), so a second run never doubles a line. Lines are ordered by
#   the number in the id.
# - The text of a line is one line (whitespace runs collapse to one space), has
#   `<`, `>` and `&` escaped (so the text cannot close the section or start a
#   record), and has every @mention neutralised (below).
# - A disposition that was filed as an issue says only `issue 起票済み`; the
#   issue's number and URL never enter the body (the issue repo is private and a
#   number in a public PR body would link to another issue).
#
# Mentions: rdr_neutralize_mentions wraps every `@name` (and `@org/team`) in a
# code span, `` `@name` ``. GitHub notifies nobody for text inside a code span.
# A `@` that follows a letter, digit, `_` or `-` (an email address) is left
# alone because GitHub does not read it as a mention either. Everything the
# review script writes to the PR (replies and the body) that came from a
# reviewer or a bot goes through it. Backticks in the text are turned into `'`
# first: a backtick next to a mention would otherwise close or open a code span
# around it and leave the mention live.

RDR_BEGIN='<!-- review-dispose:begin -->'
RDR_END='<!-- review-dispose:end -->'
RDR_HEADING='## レビュー指摘への対応'

# rdr_neutralize_mentions -- stdin to stdout, every @mention in a code span.
rdr_neutralize_mentions() {
  jq -Rsj 'gsub("`"; "\u0027") | gsub("(?<![A-Za-z0-9_-])@(?<n>[A-Za-z0-9][A-Za-z0-9_-]*(/[A-Za-z0-9_-]+)?)"; "`@\(.n)`")'
}

# rdr_text -- stdin to stdout: one line, html-escaped, mentions neutralised.
rdr_text() {
  jq -Rsj 'gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "")
           | gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")' | rdr_neutralize_mentions
}

# rdr_line <id> <pr-node-id> <updatedAt> <state> <text> -- print one record line.
# <text> is used as given; the caller passes it through rdr_text.
rdr_line() {
  printf -- '- <!-- rd:%s --> %s\n' \
    "$(jq -nc --arg id "$1" --arg pr "$2" --arg t "$3" --arg s "$4" \
        '{id: $id, pr: $pr, updatedAt: $t, state: $s}')" "$5"
}

# rdr_split <body-file> -- split the body at the section (the last `end` and
# the last `begin` before it); returns 1 when the file cannot be read. Sets
# rdr_pre, rdr_inner, rdr_post and rdr_has (1 when a complete section exists).
# The text is taken byte for byte: a trailing newline survives.
rdr_split() {
  local body pre_end
  body="$(cat -- "$1" && printf x)" || { echo "review-dispose-record: cannot read $1" >&2; return 1; }
  body="${body%x}"
  rdr_pre="$body"; rdr_inner=""; rdr_post=""; rdr_has=0
  case "$body" in
    *"$RDR_END"*)
      pre_end="${body%"$RDR_END"*}"
      case "$pre_end" in
        *"$RDR_BEGIN"*)
          rdr_pre="${pre_end%"$RDR_BEGIN"*}"
          rdr_inner="${pre_end##*"$RDR_BEGIN"}"
          rdr_post="${body##*"$RDR_END"}"
          rdr_has=1 ;;
      esac ;;
  esac
}

# rdr_read <body-file> -- print the records of the section as a JSON array
# [{id, pr, updatedAt, state}], in body order. No section: [].
rdr_read() {
  rdr_split "$1" || return 1
  printf '%s' "$rdr_inner" | jq -Rs '
    split("\n")
    | map(select(startswith("- <!-- rd:"))
          | (try (capture("^- <!-- rd:(?<j>\\{.*?\\}) -->").j | fromjson) catch null))
    | map(select(type == "object" and (.id | type) == "string"))'
}

# rdr_upsert <body-file> <lines-file> -- print the body with the lines of
# <lines-file> (record lines) merged into the section.
rdr_upsert() {
  local merged block
  rdr_split "$1" || return 1
  merged="$(jq -rn --rawfile old <(printf '%s' "$rdr_inner") --rawfile new "$2" '
    def lines: split("\n") | map(select(startswith("- <!-- rd:")));
    def rid: try (capture("^- <!-- rd:(?<j>\\{.*?\\}) -->").j | fromjson | .id) catch null;
    def num: (ltrimstr("F") | tonumber? // 0);
    ($new | lines | map({id: rid, line: .}) | map(select(.id != null))) as $n
    | ($old | lines | map({id: rid, line: .}) | map(select(.id != null))
       | map(select(.id as $i | ($n | map(.id) | index($i)) == null))) as $o
    | ($o + $n) | sort_by(.id | num) | map(.line) | join("\n")')" || return 1
  block="$RDR_BEGIN"$'\n'"$RDR_HEADING"$'\n\n'"$merged"$'\n'"$RDR_END"
  if [ "$rdr_has" = 1 ]; then
    printf '%s%s%s' "$rdr_pre" "$block" "$rdr_post"
  elif [ -z "$rdr_pre" ]; then
    printf '%s\n' "$block"
  else
    printf '%s\n\n%s\n' "$rdr_pre" "$block"
  fi
}
