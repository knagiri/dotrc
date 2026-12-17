# shellcheck shell=bash
#
# review-list.sh -- the findings list and the two convergence records of the
# review flow, kept per worktree and per branch.
#
# Sourced by the review-* scripts. Every function works on the checkout of the
# cwd and needs git and jq. On failure a function prints `review-list: ...` to
# stderr and returns non-0 without having changed any file.
#
# Where the state lives: rl_dir is
#   git rev-parse --path-format=absolute --git-path dotrc-review/<branch>
# with <branch> percent-encoded (jq @uri, so `feature/foo` becomes
# `feature%2Ffoo` and cannot meet `feature-foo`). `dotrc-review` is not one of
# the paths git shares between worktrees, so each linked worktree gets its own
# directory under its own git dir: nothing lives in the working tree (nothing to
# commit by accident) and two worktrees never read each other's list. A
# detached HEAD has no branch and is refused.
#
# Files under rl_dir:
#   list.json          the findings list: {items: [<item>...]}
#   local-record.json  the local convergence record {head, base, approve_gate}
#   pr-record.json     the PR convergence record {pr, head, base, last_seen, approve_gate}
#   waited-head        the HEAD gh-await-reviews last finished waiting on
# Callers may keep their own state files next to these (rl_dir prints the
# directory).
#
# An item:
#   {id, sources: [<string>...], location, summary, fix, severity, category,
#    state, reason, changed_at_review, issue, pr}
# - id: `F<n>`, assigned by rl_add_items and never reused.
# - sources: where the finding came from (`specialist:<perspective>`,
#   `reviewer`, `bot:<login>`, `ci:<run id>` ...). One problem reported by two
#   sources is one item with two sources.
# - severity: high | medium | low | null. category: correctness | security |
#   other | null (correctness and security are what is still fixed once the
#   review narrows; see bin/review-local-state).
# - state: one of
#     unsorted     not sorted yet; the next reviewer sorts it
#     to_fix       the fixer fixes it; one it could not fix stays with a reason
#     fixed        fixed; `fix` keeps the full instruction so the next reviewer
#                  can re-check its premise
#     rejected     not fixed, on purpose; never reopened by a reviewer
#     deferred     left for later and recorded in the PR body; never reopened
#                  by a reviewer
#     stale        already fixed by the diff (a bot's finding gets a reply and
#                  is resolved); never reopened by a reviewer
#     human        waits for a person; leaves this state only with a reason
#     not_finding  not a finding (a walkthrough, a "no issues" summary)
#   rejected, deferred, stale and not_finding are final for rl_apply: only
#   rl_reopen_if_updated (the bot edited what it posted) moves them back.
# - issue: {title, body} written by the reviewer for a deferred item that
#   should become an issue; null otherwise.
# - pr: null for an item that is not on the PR. For a bot's review, comment,
#   thread or a CI failure:
#     {id, kind: "review"|"comment"|"thread"|"ci", updatedAt,
#      progress: {issue, reply, resolve, body}}
#   id is the GitHub node id (the thread id for a thread, the run id for CI).
#   progress records which steps of the disposition have been carried out on
#   the PR (issue: the filed issue's URL or null; the others booleans), so a
#   retry after a failed API call never files or replies twice.
# The list never holds the text of a bot's review or comment: what a third
# party wrote is read by the reviewer from the PR, never copied into a file a
# subagent is handed as input.

rl_err() { echo "review-list: $*" >&2; }

# rl_dir -- print the state directory of the current branch, creating it.
rl_dir() {
  local branch enc dir
  branch="$(git symbolic-ref --quiet --short HEAD)" \
    || { rl_err "HEAD is detached; the review state is kept per branch"; return 1; }
  enc="$(jq -rn --arg b "$branch" '$b | @uri')" || return 1
  dir="$(git rev-parse --path-format=absolute --git-path "dotrc-review/$enc")" || return 1
  mkdir -p "$dir" || { rl_err "cannot create $dir"; return 1; }
  printf '%s\n' "$dir"
}

rl_list_path()         { local d; d="$(rl_dir)" || return 1; printf '%s\n' "$d/list.json"; }
rl_local_record_path() { local d; d="$(rl_dir)" || return 1; printf '%s\n' "$d/local-record.json"; }
rl_pr_record_path()    { local d; d="$(rl_dir)" || return 1; printf '%s\n' "$d/pr-record.json"; }
rl_waited_head_path()  { local d; d="$(rl_dir)" || return 1; printf '%s\n' "$d/waited-head"; }

# rl_write <path> -- replace <path> with stdin, which must be exactly one JSON
# value, atomically. An empty stdin is refused: jq exits 0 on empty input, which
# would otherwise leave a 0-byte file in place of the list.
rl_write() {
  local tmp
  tmp="$(mktemp "$1.XXXXXX")" || { rl_err "mktemp next to $1 failed"; return 1; }
  if ! jq -s 'if length == 1 then .[0] else error("expected one JSON value") end' >"$tmp"; then
    rm -f "$tmp"; rl_err "refusing to write non-JSON to $1"; return 1
  fi
  mv -f "$tmp" "$1" || { rm -f "$tmp"; rl_err "cannot write $1"; return 1; }
}

# rl_list -- print the list; an absent list is an empty one.
rl_list() {
  local p
  p="$(rl_list_path)" || return 1
  if [ -f "$p" ]; then
    jq -e 'type == "object" and (.items | type == "array")' "$p" >/dev/null \
      || { rl_err "$p is not a findings list"; return 1; }
    jq . "$p"
  else
    printf '{"items":[]}\n'
  fi
}

# Normalises one input item to the full shape. Used by rl_add_items.
rl_jq_defs='
def norm_item:
  {id: (.id // null),
   sources: ((.sources // []) | map(tostring) | unique),
   location: (.location // null), summary: (.summary // null), fix: (.fix // null),
   severity: (.severity // null), category: (.category // null),
   state: (.state // "unsorted"), reason: (.reason // null),
   changed_at_review: (.changed_at_review // null), issue: (.issue // null),
   pr: (if .pr == null then null
        else {id: .pr.id, kind: (.pr.kind // null), updatedAt: (.pr.updatedAt // null),
              progress: ({issue: null, reply: false, resolve: false, body: false} + (.pr.progress // {}))}
        end)};
def states: ["unsorted","to_fix","fixed","rejected","deferred","stale","human","not_finding"];
def final_states: ["rejected","deferred","stale","not_finding"];
def next_id: ((map(.id | ltrimstr("F") | tonumber? // 0) | max // 0) + 1 | "F\(.)");
'

# rl_add_items <json-array> -- add items to the list and print the ids they
# ended up under, one per input item, as a JSON array.
# - An input item whose `id` names an existing item is the same problem from
#   another source: its sources are added to that item and nothing else
#   changes. Whether two reports are the same problem is decided by the caller
#   naming the id; nothing here guesses from similar text.
# - An input item whose pr.id is already on an item is the same GitHub object
#   seen again and is skipped (rl_reopen_if_updated handles an edit).
# - Any other item is new: it gets the next `F<n>` and state `unsorted` unless
#   it says otherwise. An `id` that names no existing item is refused.
rl_add_items() {
  local p cur out
  p="$(rl_list_path)" || return 1
  cur="$(rl_list)" || return 1
  out="$(jq -n --argjson cur "$cur" --argjson add "$1" "$rl_jq_defs"'
    if ($add | type) != "array" then error("rl_add_items: input is not an array") else . end
    | reduce $add[] as $raw ({list: $cur, ids: []};
        ($raw | norm_item) as $it
        | if $it.id != null then
            (.list.items | map(.id) | index($it.id)) as $i
            | if $i == null then error("rl_add_items: no item \($it.id) to merge into") else . end
            | .list.items[$i].sources = ((.list.items[$i].sources + $it.sources) | unique)
            | .ids += [$it.id]
          elif $it.pr != null and any(.list.items[]; .pr != null and .pr.id == $it.pr.id) then
            .ids += [first(.list.items[] | select(.pr != null and .pr.id == $it.pr.id) | .id)]
          else
            (if (states | index($it.state)) == null then error("rl_add_items: unknown state \($it.state)") else . end)
            | (.list.items | next_id) as $id
            | .list.items += [$it | .id = $id]
            | .ids += [$id]
          end)')" || { rl_err "rl_add_items: bad input"; return 1; }
  jq '.list' <<<"$out" | rl_write "$p" || return 1
  jq -c '.ids' <<<"$out"
}

# rl_apply <json> -- apply state changes and print {applied, refused}.
# <json> is {review: <N>, changes: [{id, state?, reason?, fix?, severity?,
# category?, location?, summary?, issue?}]}. A field left out keeps its value.
# A change is refused (and the item left as it was) when:
# - the id names no item, or the state is not one of the eight;
# - the item is in a final state (rejected / deferred / stale / not_finding):
#   a sorted item is not reopened by a later reviewer;
# - the item is `human` and the change moves it elsewhere without a reason:
#   a person's question is closed only with the grounds written down;
# - it rejects or defers a high-severity item without a reason;
# - it moves an item back to `unsorted` (only a bot's edit does that);
# - the item is in a final state and the change alters any field of it (a change
#   that alters nothing is applied and changes nothing).
# `fix` is never cleared: a fixed item keeps the instruction it was fixed by.
# changed_at_review is set to <N> on every applied change of state.
# Exit 1 (nothing written) only when <json> itself is malformed.
rl_apply() {
  local p cur out
  p="$(rl_list_path)" || return 1
  cur="$(rl_list)" || return 1
  out="$(jq -n --argjson cur "$cur" --argjson in "$1" "$rl_jq_defs"'
    def blank: . == null or (tostring | test("^\\s*$"));
    if ($in | type) != "object" or ($in.changes | type) != "array" then error("rl_apply: input must be {review, changes: [...]}") else . end
    | reduce $in.changes[] as $c ({list: $cur, applied: [], refused: []};
        (.list.items | map(.id) | index($c.id)) as $i
        | (if $i == null then null else .list.items[$i] end) as $it
        | ($c.state // ($it.state // null)) as $to
        | (if $it == null then "no such item"
           elif (states | index($to)) == null then "unknown state \($to)"
           elif (final_states | index($it.state)) != null then
             (if $to != $it.state then "\($it.state) is final; not reopened"
              elif ($c | del(.id, .state) | to_entries | any(.value != $it[.key] and (.key != "fix" or (.value | blank | not)))) then "\($it.state) is final; its fields are not changed"
              else null end)
           elif $to == $it.state then null
           elif $to == "unsorted" then "an item is not moved back to unsorted"
           elif $it.state == "human" and ($c.reason | blank) then "leaving human needs a reason"
           elif ($to == "rejected" or $to == "deferred") and (($c.severity // $it.severity) == "high")
                and ((if $c | has("reason") then $c.reason else $it.reason end) | blank)
             then "rejecting or deferring a high-severity item needs a reason"
           else null end) as $why
        | if $why != null then .refused += [{id: $c.id, reason: $why}]
          else
            .list.items[$i] |= (
              (if $c | has("reason") then .reason = $c.reason else . end)
              | (if ($c.fix | blank) | not then .fix = $c.fix else . end)
              | reduce ("severity","category","location","summary","issue") as $k (.;
                  if $c | has($k) then .[$k] = $c[$k] else . end)
              | (if $to != .state then .state = $to | .changed_at_review = ($in.review // null) else . end))
            | .applied += [$c.id]
          end)')" || { rl_err "rl_apply: bad input"; return 1; }
  jq '.list' <<<"$out" | rl_write "$p" || return 1
  jq -c '{applied, refused}' <<<"$out"
}

# rl_reopen_if_updated <pr-node-id> <updatedAt> -- the bot edited what it
# posted (a walkthrough rewritten on each push): move the item holding that
# GitHub object back to `unsorted` and record the new time. Prints `reopened`,
# `unchanged` (not newer) or `absent` (no item holds that id). Times are
# compared as instants, so `...Z` and fractional seconds both work.
rl_reopen_if_updated() {
  local p cur out
  p="$(rl_list_path)" || return 1
  cur="$(rl_list)" || return 1
  out="$(jq -n --argjson cur "$cur" --arg id "$1" --arg t "$2" '
    def ep: sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601;
    (try ($t | ep) catch error("rl_reopen_if_updated: bad time \($t)")) as $new
    | ($cur.items | map(.pr != null and .pr.id == $id) | index(true)) as $i
    | if $i == null then {list: $cur, result: "absent"}
      elif (try ($cur.items[$i].pr.updatedAt | ep) catch null) as $old | ($old == null) or ($old < $new) then
        {list: ($cur | .items[$i].state = "unsorted" | .items[$i].pr.updatedAt = $t
                     | .items[$i].pr.progress = {issue: .items[$i].pr.progress.issue, reply: false, resolve: false, body: false}),
         result: "reopened"}
      else {list: $cur, result: "unchanged"} end')" || { rl_err "rl_reopen_if_updated failed"; return 1; }
  if [ "$(jq -r '.result' <<<"$out")" = reopened ]; then
    jq '.list' <<<"$out" | rl_write "$p" || return 1
  fi
  jq -r '.result' <<<"$out"
}

# rl_set_progress <item-id> <json-object> -- merge <json-object> into the
# item's pr.progress (e.g. '{"reply": true}') and write the list at once, so a
# step done on the PR is on disk before the next one is tried.
rl_set_progress() {
  local p cur out
  p="$(rl_list_path)" || return 1
  cur="$(rl_list)" || return 1
  out="$(jq --arg id "$1" --argjson pg "$2" '
    (.items | map(.id) | index($id)) as $i
    | if $i == null or .items[$i].pr == null then error("rl_set_progress: \($id) is not a PR item") else . end
    | .items[$i].pr.progress += $pg' <<<"$cur")" || { rl_err "rl_set_progress: $1 is not a PR item or bad progress"; return 1; }
  printf '%s\n' "$out" | rl_write "$p"
}

# rl_base_name <ref> -- print the branch name a base ref stands for, with
# `refs/heads/`, `refs/remotes/origin/` and `origin/` stripped, so a base
# given as `origin/main` and a PR's baseRefName `main` compare equal.
rl_base_name() {
  local r="$1"
  r="${r#refs/heads/}"
  r="${r#refs/remotes/origin/}"
  r="${r#origin/}"
  printf '%s\n' "$r"
}

# rl_local_record_valid <base> -- true when the local convergence record
# exists and names the current HEAD and <base> (compared by rl_base_name).
# A record for another HEAD is stale: a commit after the review was not
# reviewed. Any error reads as not valid.
rl_local_record_valid() {
  local p head
  p="$(rl_local_record_path)" || return 1
  [ -f "$p" ] || return 1
  head="$(git rev-parse --verify -q HEAD)" || return 1
  jq -e --arg h "$head" --arg b "$(rl_base_name "$1")" \
    'type == "object" and .head == $h and .base == $b' "$p" >/dev/null 2>&1
}
