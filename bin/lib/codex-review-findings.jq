# jq definitions for the findings codex returns (bin/lib/codex-review-schema.json),
# loaded with `jq -L <this dir> 'include "codex-review-findings"; ...'`.
#
# valid_finding: true iff the input is one finding with exactly the schema's
#   keys and types (line is a finite integer or null, confidence a finite number).
# valid_findings: true iff the input is an array of valid findings.

def valid_finding:
  type == "object"
  and (keys == ["confidence", "detail", "file", "line", "severity_label", "title"])
  and (.title | type) == "string" and (.detail | type) == "string"
  and (.severity_label | type) == "string" and (.file | type) == "string"
  and (.line | . == null or (type == "number" and (isinfinite or isnan | not) and . == floor))
  and (.confidence | type == "number" and (isinfinite or isnan | not));

def valid_findings:
  type == "array" and all(.[]; valid_finding);
