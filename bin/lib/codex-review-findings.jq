# jq definitions for the findings codex returns (bin/lib/codex-review-schema.json),
# loaded with `jq -L <this dir> 'include "codex-review-findings"; ...'`.
#
# valid_finding($ps): true iff the input is one finding with exactly the schema's
#   keys and types (line is a finite integer or null, confidence a finite number)
#   and its perspective is one of the strings in the array $ps.
# valid_findings($ps): true iff the input is an array of such findings.

def valid_finding($ps):
  type == "object"
  and (keys == ["confidence", "detail", "file", "line", "perspective", "severity_label", "title"])
  and (.perspective | type == "string" and IN($ps[]))
  and (.title | type) == "string" and (.detail | type) == "string"
  and (.severity_label | type) == "string" and (.file | type) == "string"
  and (.line | . == null or (type == "number" and (isinfinite or isnan | not) and . == floor))
  and (.confidence | type == "number" and (isinfinite or isnan | not));

def valid_findings($ps):
  type == "array" and all(.[]; valid_finding($ps));
