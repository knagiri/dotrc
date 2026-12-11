# jq validator for the clustering plan of bin/issue-crawl
# (bin/lib/issue-crawl-cluster-schema.json), loaded with:
#   jq -L <this dir> 'include "issue-crawl-plan"; plan_errors($token; $groups; $obs)'
#
# plan_errors(token; groups; obs) is applied to the plan and returns an array
# of strings, one per violation; an empty array means every operation may be
# written. Arguments:
#   token   the random token the prompt ends with: a plan that does not echo it
#           was made from a truncated prompt
#   groups  the candidate groups, each {number, state, delegated, subs}, where
#           subs is the full list of its sub-issue numbers
#   obs     the recent observations, each {number, parent} (parent: number|null)
#
# Rules (a plan is all or nothing):
#   - attach / create name unparented recent observations, none twice in the
#     plan; create takes at least 2
#   - every group named is a candidate; a group/delegated group may only receive
#     new observations (attach), never be a merge source / target or have its
#     body replaced
#   - merge moves every sub-issue of an OPEN source into a different target;
#     a merge source appears in no other operation, and no group is merged twice
#   - set_body only for a group the plan changes (attach or merge target), once
#   - title: one line, no control character, 1-120 characters
#   - body (create / merge / set_body): the two required headings, no control
#     character but newline and tab, at most 10000 characters
#   - fields an operation does not use are 0 / [] / ""

def _int: type == "number" and . == floor and . > 0;
def _ctrl: test("[\u0000-\u0008\u000b-\u001f\u007f]");
def _title_ok:
  type == "string" and length >= 1 and length <= 120
  and (test("[\n\r]") | not) and (_ctrl | not) and (test("^\\s*$") | not);
def _body_ok:
  type == "string" and length <= 10000 and (_ctrl | not)
  and test("(^|\n)## 共通する根本原因[ \t]*(\n|$)")
  and test("(^|\n)## 束ねた理由[ \t]*(\n|$)");

def _shape_errors($i):
  . as $o
  | ["group", "source_group", "target_group"] as $nums
  | if ($o | type) != "object" then ["op \($i): not an object"]
    else
      ( if ([$nums[] as $k | $o[$k] | type == "number" and . == floor and . >= 0] | all)
           and ($o.observations | type == "array" and all(.[]; _int))
           and ($o.title | type == "string") and ($o.body | type == "string")
        then [] else ["op \($i): malformed fields"] end )
      + ( {attach: ["group", "observations"], create: ["observations", "title", "body"],
           merge: ["source_group", "target_group", "body"], set_body: ["group", "body"]}[$o.op | tostring] as $used
          | if $used == null then ["op \($i): unknown op \($o.op | tojson)"]
            else [ ($nums + ["observations", "title", "body"])[] as $k
                   | select(($used | index($k)) == null)
                   | select($o[$k] != 0 and $o[$k] != [] and $o[$k] != "")
                   | "op \($i) (\($o.op)): \($k) must be empty" ]
            end )
    end;

def plan_errors($token; $groups; $obs):
  . as $plan
  | ($groups | map({key: (.number | tostring), value: .}) | from_entries) as $g
  | ($obs | map({key: (.number | tostring), value: .}) | from_entries) as $ob
  | if ($plan | type) != "object" or ($plan.operations | type) != "array" then ["plan: not {operations: [...]}"]
    elif $plan.input_end != $token then ["plan: input_end does not echo the token (truncated prompt?)"]
    else
      ($plan.operations | to_entries) as $ops
      | ($ops | map(.value.op)) as $kinds
      | [ $ops[] | .key as $i | .value | _shape_errors($i)[] ] as $shape
      | if $shape != [] then $shape
        else
          ([$ops[] | .value | select(.op == "merge") | .source_group]) as $sources
          | ([$ops[] | .value | select(.op == "merge") | .target_group]) as $targets
          | ([$ops[] | .value | select(.op == "attach") | .group]) as $attached
          | ([$ops[] | .value | select(.op == "attach" or .op == "create") | .observations[]]) as $assigned
          | [ $ops[] | .key as $i | .value as $o
              | ( if $o.op == "attach" or $o.op == "set_body" then
                    ( if $g[$o.group | tostring] == null then "op \($i) (\($o.op)): group #\($o.group) is not a candidate" else empty end ),
                    ( if $o.op == "set_body" and ($g[$o.group | tostring].delegated // false) then "op \($i) (set_body): group #\($o.group) is delegated" else empty end ),
                    ( if ($sources | index($o.group)) != null then "op \($i) (\($o.op)): group #\($o.group) is a merge source" else empty end )
                  else empty end ),
                ( if $o.op == "attach" or $o.op == "create" then
                    ( if ($o.observations | length) == 0 then "op \($i) (\($o.op)): no observation" else empty end ),
                    ( if $o.op == "create" and ($o.observations | length) < 2 then "op \($i) (create): fewer than 2 observations" else empty end ),
                    ( $o.observations[]
                      | if $ob[tostring] == null then "op \($i) (\($o.op)): observation #\(.) is not a recent observation"
                        elif $ob[tostring].parent != null then "op \($i) (\($o.op)): observation #\(.) already has a parent"
                        else empty end )
                  else empty end ),
                ( if $o.op == "create" and ($o.title | _title_ok | not) then "op \($i) (create): bad title" else empty end ),
                ( if ($o.op == "create" or $o.op == "merge" or $o.op == "set_body") and ($o.body | _body_ok | not)
                  then "op \($i) (\($o.op)): body lacks the required headings or holds a control character or is too long" else empty end ),
                ( if $o.op == "merge" then
                    ($g[$o.source_group | tostring]) as $s | ($g[$o.target_group | tostring]) as $t
                    | ( if $s == null then "op \($i) (merge): source #\($o.source_group) is not a candidate"
                        elif $s.state != "OPEN" then "op \($i) (merge): source #\($o.source_group) is not open"
                        elif $s.delegated then "op \($i) (merge): source #\($o.source_group) is delegated"
                        else empty end ),
                      ( if $t == null then "op \($i) (merge): target #\($o.target_group) is not a candidate"
                        elif $t.delegated then "op \($i) (merge): target #\($o.target_group) is delegated"
                        else empty end ),
                      ( if $o.source_group == $o.target_group then "op \($i) (merge): source and target are the same" else empty end ),
                      ( if ($targets | index($o.source_group)) != null or ($attached | index($o.source_group)) != null
                        then "op \($i) (merge): source #\($o.source_group) is also changed by another operation" else empty end ),
                      ( if ($sources | index($o.target_group)) != null then "op \($i) (merge): target #\($o.target_group) is itself a merge source" else empty end )
                  else empty end ),
                ( if $o.op == "set_body" and ($attached | index($o.group)) == null and ($targets | index($o.group)) == null
                  then "op \($i) (set_body): group #\($o.group) is not changed by this plan" else empty end )
            ]
          + [ $sources | group_by(.)[] | select(length > 1) | "plan: group #\(.[0]) is merged more than once" ]
          + [ [$ops[] | .value | select(.op == "set_body") | .group] | group_by(.)[] | select(length > 1) | "plan: group #\(.[0]) has more than one set_body" ]
          + [ $assigned | group_by(.)[] | select(length > 1) | "plan: observation #\(.[0]) is assigned more than once" ]
        end
    end;
