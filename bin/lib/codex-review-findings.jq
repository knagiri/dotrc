# jq definitions for the findings codex returns (bin/lib/codex-review-schema.json),
# loaded with `jq -L <this dir> 'include "codex-review-findings"; ...'`.
#
# valid_finding: true iff the input is one finding with exactly the schema's
#   keys and types (line may be null).
# valid_findings: true iff the input is an array of valid findings.

def valid_finding:
  type == "object"
  and (keys == ["confidence", "detail", "file", "line", "severity_label", "title"])
  and (.title | type) == "string" and (.detail | type) == "string"
  and (.severity_label | type) == "string" and (.file | type) == "string"
  and ((.line | type) == "number" or .line == null)
  and (.confidence | type) == "number";

def valid_findings:
  type == "array" and all(.[]; valid_finding);
