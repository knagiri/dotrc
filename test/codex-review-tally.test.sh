#!/usr/bin/env bash
# Tests for bin/codex-review-tally. gh and mise are PATH stubs; XDG_STATE_HOME
# points into the sandbox, so the comparison log is written there. Verdict and
# codex-output fixtures are generated here. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
bin="$here/../bin/codex-review-tally"
fail=0

work="$(mktemp -d -p /tmp)"
trap 'sandbox_cleanup; rm -rf "$work"' EXIT
stub="$work/stub"; mkdir -p "$stub"

# gh stub: `repo view` prints the repo, `pr view` the head sha (what the
# wrapper's --jq would yield). GH_FAIL=1 makes every call fail.
cat >"$stub/gh" <<'STUB'
#!/usr/bin/env bash
[ "${GH_FAIL:-0}" = 1 ] && { echo "HTTP 500" >&2; exit 1; }
[ "${GH_FAIL_PRVIEW:-0}" = 1 ] && [ "$1 $2" = "pr view" ] && { echo "HTTP 500" >&2; exit 1; }
case "$1 $2" in
  "repo view") echo "example-org/example-repo" ;;
  "pr view") echo "0123456789abcdef0123456789abcdef01234567" ;;
  *) echo "unexpected gh call: $*" >&2; exit 99 ;;
esac
STUB
cat >"$stub/mise" <<'STUB'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
cd "${dir:-.}" && exec "$@"
STUB
chmod +x "$stub/gh" "$stub/mise"

export XDG_STATE_HOME="$work/state"
log="$XDG_STATE_HOME/codex-review/compare.jsonl"

ok() { echo "ok: $1"; }
ng() { echo "FAIL: $1 (rc=$rc stdout=$(cat "$work/stdout" 2>/dev/null) stderr=$(cat "$work/stderr" 2>/dev/null))"; fail=1; }

sha=0123456789abcdef0123456789abcdef01234567
# cx_out <dir> <pr> <sha> <perspectives "a,b"> <input> <cached> <output> [<since>]: a
# codex-review success output (no findings) as <dir>/codex.json, with the
# variant of the PR's parity, a trace of 1 turn and 3 commands, and since null
# unless given.
cx_out() {
  mkdir -p "$1"
  jq -cn --argjson pr "$2" --arg sha "$3" --arg ps "$4" --argjson i "$5" --argjson c "$6" --argjson o "$7" --arg since "${8:-}" \
    '{pr: $pr, head_sha: $sha, perspectives: ($ps | split(",")), findings: [], since: (if $since == "" then null else $since end),
      usage: {input_tokens: $i, cached_input_tokens: $c, output_tokens: $o},
      variant: (if $pr % 2 == 0 then "scoped" else "baseline" end),
      trace: {turns: 1, commands: 3, files_read: null}}' >"$1/codex.json"
}
# codex ran code-reviewer and comment-analyzer; the toolkit side (below) completed
# code-reviewer and pr-test-analyzer.
cdir="$work/codex"; cx_out "$cdir" 42 "$sha" code-reviewer,comment-analyzer 100 40 7

verdict="$work/verdict.json"
cat >"$verdict" <<'EOF'
{
  "findings_to_fix": [
    {"summary": "both-1", "source": "codex:code-reviewer, pr-review-toolkit:code-reviewer, self", "severity": "high"},
    {"summary": "toolkit-1", "source": "pr-review-toolkit:code-reviewer", "severity": "medium", "specialist_severity": "Important"},
    {"summary": "codex-1", "source": "codex:code-reviewer", "severity": "low"},
    {"summary": "unpaired-tk", "source": "pr-review-toolkit:pr-test-analyzer", "severity": "medium"},
    {"summary": "unpaired-cx", "source": "codex:comment-analyzer", "severity": "low"},
    {"summary": "self-only", "source": "self", "severity": "high"},
    {"summary": "bot-only", "source": "copilot-pull-request-reviewer", "severity": "low"}
  ],
  "findings_gated": [
    {"summary": "gated-blocker", "source": "pr-review-toolkit:code-reviewer", "blocker": true, "severity": "high"},
    {"summary": "gated-rejected", "source": "codex:code-reviewer", "blocker": false, "severity": "low"},
    {"summary": "gated-rejected-both", "source": "pr-review-toolkit:code-reviewer, codex:code-reviewer", "blocker": false, "severity": "low"}
  ],
  "threads_pending": [],
  "pr_dispositions": []
}
EOF

run() {
  env PATH="$stub:$PATH" "$bin" "$@" >"$work/stdout" 2>"$work/stderr"
  rc=$?
}
last_rec() { rec="$(tail -n 1 "$log" 2>/dev/null)"; }
check() { jq -e "$1" <<<"$rec" >/dev/null 2>&1; }

run 42 "$verdict" code-reviewer,pr-test-analyzer "$cdir"
last_rec
[ "$rc" = 0 ] && check '.repo == "example-org/example-repo" and .pr == 42 and (.head_sha | length) == 40' \
  && ok "record carries repo, PR and head sha" || ng "record header"
check '.pairs == ["code-reviewer"] and .codex_failed == ["pr-test-analyzer"] and .toolkit_failed == ["comment-analyzer"]
    and .codex_perspectives == ["code-reviewer", "comment-analyzer"]' \
  && ok "the codex side completed exactly the perspectives of its one output" || ng "pairs: $rec"
check '.adopted.both == 1' && ok "mixed codex/toolkit/self source counts as both" || ng "both: $rec"
check '.adopted.toolkit_only == 2 and ([.toolkit_only_items[].summary] | sort) == ["gated-blocker", "toolkit-1"]' \
  && ok "toolkit-only items (incl. gated blocker) are adopted and listed" || ng "toolkit_only: $rec"
check '.adopted.codex_only == 1 and [.codex_only_items[].summary] == ["codex-1"]' \
  && ok "codex-only item is adopted and listed" || ng "codex_only: $rec"
check '.adopted.unpaired == 2' && ok "findings of half-failed perspectives are unpaired" || ng "unpaired: $rec"
check '.not_adopted == {"toolkit_only": 0, "codex_only": 1, "both": 1, "unpaired": 0}' \
  && ok "blocker:false gated findings are not adopted" || ng "not_adopted: $rec"
check '([.adopted[]] | add) == 6' && ok "self / bot-only findings are not counted" || ng "self/bot: $rec"
check '.codex_usage == {"input_tokens": 100, "cached_input_tokens": 40, "output_tokens": 7}' \
  && ok "codex usage is the one run's usage" || ng "usage: $rec"
check '.toolkit_only_items[] | select(.summary == "toolkit-1") | .specialist_severity == "Important"' \
  && ok "items keep severity and specialist_severity" || ng "item fields: $rec"
check '.codex_excluded == null and .codex_failure == null' && ! grep -qF 'excluded' "$work/stderr" \
  && ok "a counted output has no exclusion and no failure" || ng "counted: $rec"
# Per-perspective breakdown.
check '.adopted_by_perspective == {
    "code-reviewer": {"toolkit_only": 2, "codex_only": 1, "both": 1, "unpaired": 0},
    "pr-test-analyzer": {"toolkit_only": 0, "codex_only": 0, "both": 0, "unpaired": 1},
    "comment-analyzer": {"toolkit_only": 0, "codex_only": 0, "both": 0, "unpaired": 1}}
  and .not_adopted_by_perspective == {"code-reviewer": {"toolkit_only": 0, "codex_only": 1, "both": 1, "unpaired": 0}}' \
  && ok "adopted and not-adopted items are counted per perspective" || ng "by perspective: $rec"
check '.codex_scope == "full"' && ok "a counted output with since null is full" || ng "full scope: $rec"
check '.codex_variant == "scoped" and .codex_trace == {"turns": 1, "commands": 3, "files_read": null}' \
  && ok "a counted output gives the record its variant and trace" || ng "variant / trace: $rec"

# Argument and input errors.
run 42 "$verdict" code-simplifier "$cdir"
[ "$rc" = 1 ] && ok "unknown toolkit perspective is rejected" || ng "bad toolkit-ok"
printf 'not json' >"$work/bad.json"
run 42 "$work/bad.json" code-reviewer "$cdir"
[ "$rc" = 1 ] && ok "unparsable verdict is rejected" || ng "bad verdict"
run 42 "$verdict" code-reviewer "$work/nodir"
[ "$rc" = 1 ] && ok "missing codex dir is rejected" || ng "missing dir"
run abc "$verdict" code-reviewer "$cdir"
[ "$rc" = 1 ] && ok "non-numeric PR is rejected" || ng "bad PR"
before="$(wc -l <"$log")"
GH_FAIL=1 run 42 "$verdict" code-reviewer "$cdir"
[ "$rc" = 2 ] && [ "$(wc -l <"$log")" = "$before" ] && ok "gh failure exits 2 and appends nothing" || ng "gh failure"
before="$(wc -l <"$log")"
GH_FAIL_PRVIEW=1 run 42 "$verdict" code-reviewer "$cdir"
[ "$rc" = 2 ] && [ "$(wc -l <"$log")" = "$before" ] && ok "pr view failure alone exits 2 and appends nothing" || ng "pr view failure"
printf '%s\n' '{"findings_to_fix":[],"findings_gated":"x"}' >"$work/badshape.json"
run 42 "$work/badshape.json" code-reviewer "$cdir"
[ "$rc" = 1 ] && ok "verdict with non-array findings_gated is rejected" || ng "bad verdict shape"

# A failed codex run is still recorded, with the reason the output was not
# counted and the failure kind from codex-review's stderr.
# fail_case <name> <codex.json: none|empty> <stderr content or "NONE"> <jq check>
fail_case() {
  local d="$work/fail-$1"; rm -rf "$d"; mkdir -p "$d"
  [ "$2" = empty ] && : >"$d/codex.json"
  [ "$3" = NONE ] || printf '%s' "$3" >"$d/codex.stderr"
  local before; before="$(wc -l <"$log")"
  run 42 "$verdict" code-reviewer,pr-test-analyzer "$d"
  last_rec
  [ "$rc" = 0 ] && [ "$(wc -l <"$log")" = "$((before + 1))" ] \
    && check '.pairs == [] and .codex_perspectives == [] and .codex_failed == ["code-reviewer", "pr-test-analyzer"]
      and .codex_usage == {"input_tokens": 0, "cached_input_tokens": 0, "output_tokens": 0}' \
    && check "$4" && ok "a failed codex run is recorded: $1" || ng "fail $1: $rec"
}
quota_err="$(printf '%s\n' 'Reading additional input from stdin...' 'codex-review: failure: quota: codex exec exited 1 -- codex: out of credits')"
fail_case "quota, no stdout file" none "$quota_err" \
  '.codex_excluded == "missing" and .codex_failure == {"kind": "quota", "excerpt": "codex exec exited 1 -- codex: out of credits"}'
fail_case "quota, empty stdout file" empty "$quota_err" '.codex_excluded == "empty" and .codex_failure.kind == "quota"'
fail_case "sandbox preflight" none \
  "$(printf '%s\n' 'bwrap: setting up uid map: Permission denied' 'codex-review: failure: sandbox: the sandbox preflight (codex sandbox) exited 1; codex exec was not run -- codex: bwrap: setting up uid map: Permission denied')" \
  '.codex_failure.kind == "sandbox" and (.codex_failure.excerpt | contains("bwrap: setting up uid map: Permission denied"))'
fail_case "two failure lines, the last wins" empty \
  "$(printf '%s\n' 'codex-review: failure: auth: first' 'noise' 'codex-review: failure: timeout: codex timed out after 900s')" \
  '.codex_failure == {"kind": "timeout", "excerpt": "codex timed out after 900s"}'
fail_case "stderr without a failure line" empty "$(printf '%s\n' 'line one' 'jq: error: something')" \
  '.codex_failure == {"kind": "unclassified", "excerpt": "line one jq: error: something"}'
fail_case "a long unclassified stderr keeps its tail" empty "$(printf 'HEAD%01000dTAIL\n' 0)" \
  '.codex_failure.kind == "unclassified" and (.codex_failure.excerpt | length) == 400 and (.codex_failure.excerpt | endswith("TAIL"))'
fail_case "no stderr file" empty NONE '.codex_failure == {"kind": "no_stderr", "excerpt": ""}'
grep -qF 'codex failure: no_stderr' "$work/stderr" && ok "the failure kind is also printed on stderr" || ng "failure on stderr"
# The save is always `2>`, so an empty stderr file is the likelier case.
fail_case "an empty stderr file" empty "" '.codex_failure == {"kind": "no_stderr", "excerpt": ""}'
fail_case "a whitespace-only stderr file" none "$(printf ' \n\n')" '.codex_failure == {"kind": "no_stderr", "excerpt": ""}'
# Informational stderr lines (variant, conventions) do not count as output.
fail_case "only a variant line" none "$(printf '%s\n' 'codex-review: variant: scoped')" '.codex_failure == {"kind": "no_stderr", "excerpt": ""}'
fail_case "variant line mixed with a codex error" empty \
  "$(printf '%s\n' 'codex-review: variant: scoped' 'codex-review: conventions: 3 rules' 'jq: error: boom')" \
  '.codex_failure == {"kind": "unclassified", "excerpt": "jq: error: boom"}'
# The excerpt of a failure line is cut at 400 characters, keeping the start.
fail_case "a long failure line keeps its head" empty "$(printf 'codex-review: failure: other: HEAD%0500d\n' 0)" \
  '.codex_failure.kind == "other" and (.codex_failure.excerpt | length) == 400 and (.codex_failure.excerpt | startswith("HEAD0"))'
# A stderr that cannot be read is told from one without a failure line.
ud="$work/fail-unreadable"; rm -rf "$ud"; mkdir -p "$ud"; printf 'x\n' >"$ud/codex.stderr"; chmod 000 "$ud/codex.stderr"
if [ -r "$ud/codex.stderr" ]; then
  echo "skip: codex.stderr is readable despite chmod 000 (running as root?); unreadable case not run"
else
  run 42 "$verdict" code-reviewer "$ud"
  last_rec
  [ "$rc" = 0 ] && check '.codex_excluded == "missing" and .codex_failure == {"kind": "stderr_unreadable", "excerpt": ""}' \
    && ok "an unreadable codex.stderr is kind stderr_unreadable" || ng "unreadable stderr: $rec"
fi
chmod 644 "$ud/codex.stderr"
# A failed run takes its variant from codex-review's stderr, the last such line;
# without one (or with an unknown value) it is null. Its trace is null.
fail_case "the variant from stderr" empty \
  "$(printf '%s\n' 'codex-review: variant: baseline' 'codex-review: variant: scoped' "$quota_err")" \
  '.codex_variant == "scoped" and .codex_trace == null and .codex_failure.kind == "quota"'
fail_case "no variant line" empty "$quota_err" '.codex_variant == null and .codex_trace == null'
fail_case "an unknown variant value" empty "$(printf '%s\n' 'codex-review: variant: other' "$quota_err")" '.codex_variant == null'
# A failed run takes its scope from the last `codex-review: since:` line.
fail_case "a since sha on stderr" empty "$(printf '%s\n' 'codex-review: since: none' "codex-review: since: $sha" "$quota_err")" \
  '.codex_scope == "incremental"'
fail_case "since none on stderr" empty "$(printf '%s\n' "codex-review: since: $sha" 'codex-review: since: none' "$quota_err")" \
  '.codex_scope == "full"'
fail_case "no since line" empty "$quota_err" '.codex_scope == null'
fail_case "an unknown since value" empty "$(printf '%s\n' 'codex-review: since: later' "$quota_err")" '.codex_scope == null'
fail_case "only a since line" none "$(printf '%s\n' "codex-review: since: $sha")" \
  '.codex_scope == "incremental" and .codex_failure == {"kind": "no_stderr", "excerpt": ""}'
# Every specialist finding is unpaired when codex failed.
fail_case "findings are unpaired" none "$quota_err" '.adopted == {"toolkit_only": 0, "codex_only": 0, "both": 0, "unpaired": 6}'

# Outputs that are not what codex-review prints for this PR and head commit are
# not counted, and say why.
# out_case <name> <reason> <content of codex.json>
out_case() {
  local d="$work/out-$1"; rm -rf "$d"; mkdir -p "$d"
  printf '%s\n' "$3" >"$d/codex.json"
  run 42 "$verdict" code-reviewer "$d"
  last_rec
  # An empty output is a failed run; the other reasons are not failures without a failure line.
  local want=null; [ "$2" = empty ] && want=object
  [ "$rc" = 0 ] && check ".pairs == [] and .codex_failed == [\"code-reviewer\"] and .codex_excluded == \"$2\"
      and (.codex_failure | type) == \"$want\"" \
    && grep -qF "codex output excluded: $2" "$work/stderr" \
    && ok "codex output with $1 is $2 (codex_failure: $want)" || ng "$1: $rec"
}
# vt: the variant and trace keys of a valid output, so that each case below
# breaks only the part it names.
vt='"variant":"scoped","trace":null,"since":null'
hdr='"pr":42,"head_sha":"'"$sha"'","perspectives":["code-reviewer"]'
fnd='{"perspective":"code-reviewer","title":"t","detail":"d","severity_label":"L","file":"x","line":1,"confidence":0.5}'
out_case "another PR" pr_mismatch "$(jq -c '.pr = 41' <<<"{$hdr,\"findings\":[],\"usage\":null,$vt}")"
out_case "another head commit" head_sha_mismatch "$(jq -c '.head_sha = "ffff"' <<<"{$hdr,\"findings\":[],\"usage\":null,$vt}")"
out_case "no pr" pr_mismatch "{\"head_sha\":\"$sha\",\"perspectives\":[\"code-reviewer\"],\"findings\":[],\"usage\":null,$vt}"
out_case "non-JSON content" invalid_json 'not json at all'
out_case "only whitespace" empty ' '
out_case "a non-object value" not_object '[]'
out_case "two JSON values" multiple_values "{\"x\":1}{$hdr,\"findings\":[],\"usage\":null,$vt}"
out_case "two valid objects" multiple_values "{$hdr,\"findings\":[],\"usage\":null,$vt}{$hdr,\"findings\":[],\"usage\":null,$vt}"
out_case "the per-perspective format" schema_mismatch "{\"perspective\":\"code-reviewer\",\"pr\":42,\"head_sha\":\"$sha\",\"findings\":[],\"usage\":null,$vt}"
out_case "no perspectives" schema_mismatch "{\"pr\":42,\"head_sha\":\"$sha\",\"perspectives\":[],\"findings\":[],\"usage\":null,$vt}"
out_case "an unknown perspective" schema_mismatch "{\"pr\":42,\"head_sha\":\"$sha\",\"perspectives\":[\"code-simplifier\"],\"findings\":[],\"usage\":null,$vt}"
out_case "a repeated perspective" schema_mismatch "{\"pr\":42,\"head_sha\":\"$sha\",\"perspectives\":[\"code-reviewer\",\"code-reviewer\"],\"findings\":[],\"usage\":null,$vt}"
out_case "a finding under an unlisted perspective" schema_mismatch "{$hdr,\"findings\":[$(jq -c '.perspective = "pr-test-analyzer"' <<<"$fnd")],\"usage\":null,$vt}"
out_case "a finding without a perspective" schema_mismatch "{$hdr,\"findings\":[$(jq -c 'del(.perspective)' <<<"$fnd")],\"usage\":null,$vt}"
out_case "non-array findings" schema_mismatch "{$hdr,\"findings\":\"x\",\"usage\":null,$vt}"
out_case "a finding with an extra key" schema_mismatch "{$hdr,\"findings\":[$(jq -c '. + {extra: 1}' <<<"$fnd")],\"usage\":null,$vt}"
out_case "a non-integer line" schema_mismatch "{$hdr,\"findings\":[$(jq -c '.line = 1.5' <<<"$fnd")],\"usage\":null,$vt}"
out_case "an extra top-level key" schema_mismatch "{$hdr,\"findings\":[$fnd],\"usage\":null,$vt,\"extra\":1}"
out_case "no usage key" schema_mismatch "{$hdr,\"findings\":[$fnd],$vt}"
out_case "a string usage" schema_mismatch "{$hdr,\"findings\":[$fnd],\"usage\":\"x\",$vt}"
out_case "a string token count in usage" schema_mismatch "{$hdr,\"findings\":[$fnd],\"usage\":{\"input_tokens\":\"10\"},$vt}"
out_case "a negative token count in usage" schema_mismatch "{$hdr,\"findings\":[$fnd],\"usage\":{\"output_tokens\":-1},$vt}"
# since: present, and null or a commit id.
out_case "no since key" schema_mismatch "{$hdr,\"findings\":[],\"usage\":null,\"variant\":\"scoped\",\"trace\":null}"
out_case "a since that is not hex" schema_mismatch "{$hdr,\"findings\":[],\"usage\":null,\"variant\":\"scoped\",\"trace\":null,\"since\":\"zzzzzzz\"}"
out_case "a numeric since" schema_mismatch "{$hdr,\"findings\":[],\"usage\":null,\"variant\":\"scoped\",\"trace\":null,\"since\":1234567}"
out_case "a since too short" schema_mismatch "{$hdr,\"findings\":[],\"usage\":null,\"variant\":\"scoped\",\"trace\":null,\"since\":\"abc12\"}"
out_case "a since of 41 hex digits" schema_mismatch "{$hdr,\"findings\":[],\"usage\":null,\"variant\":\"scoped\",\"trace\":null,\"since\":\"${sha}a\"}"
# variant and trace: present, a known variant, and a trace of the documented shape.
vok="{$hdr,\"findings\":[],\"usage\":null,\"since\":null"
out_case "no variant key" schema_mismatch "$vok,\"trace\":null}"
out_case "no trace key" schema_mismatch "$vok,\"variant\":\"scoped\"}"
out_case "an unknown variant" schema_mismatch "$vok,\"variant\":\"wide\",\"trace\":null}"
out_case "a trace with an extra key" schema_mismatch "$vok,\"variant\":\"scoped\",\"trace\":{\"turns\":1,\"commands\":0,\"files_read\":null,\"x\":1}}"
out_case "a negative turn count" schema_mismatch "$vok,\"variant\":\"scoped\",\"trace\":{\"turns\":-1,\"commands\":0,\"files_read\":null}}"
out_case "a fractional command count" schema_mismatch "$vok,\"variant\":\"scoped\",\"trace\":{\"turns\":1,\"commands\":0.5,\"files_read\":null}}"
out_case "a string files_read" schema_mismatch "$vok,\"variant\":\"scoped\",\"trace\":{\"turns\":1,\"commands\":0,\"files_read\":\"x\"}}"
out_case "files_read over 200 paths" schema_mismatch \
  "$vok,\"variant\":\"scoped\",\"trace\":{\"turns\":1,\"commands\":0,\"files_read\":$(jq -cn '[range(201) | tostring]')}}"
okt="$work/ok-trace"; mkdir -p "$okt"
printf '%s\n' "$vok,\"variant\":\"baseline\",\"trace\":{\"turns\":2,\"commands\":0,\"files_read\":$(jq -cn '[range(200) | tostring]')}}" >"$okt/codex.json"
run 42 "$verdict" code-reviewer "$okt"
last_rec
[ "$rc" = 0 ] && check '.codex_excluded == null and .codex_variant == "baseline" and .codex_trace.turns == 2 and (.codex_trace.files_read | length) == 200' \
  && ok "a trace with 200 paths in files_read is counted" || ng "valid trace: $rec"
# The same exclusion with a failure line on stderr is a codex failure.
fd2="$work/out-with-failure"; rm -rf "$fd2"; mkdir -p "$fd2"
jq -c '.head_sha = "ffff"' <<<"{$hdr,\"findings\":[],\"usage\":null,$vt}" >"$fd2/codex.json"
printf '%s\n' 'codex-review: failure: other: boom' >"$fd2/codex.stderr"
run 42 "$verdict" code-reviewer "$fd2"
last_rec
check '.codex_excluded == "head_sha_mismatch" and .codex_failure == {"kind": "other", "excerpt": "boom"}' \
  && ok "an excluded output with a failure line on stderr records the failure" || ng "excluded with failure line: $rec"
# A counted output with a since is incremental, the same output without is full.
cdi="$work/codex-incr"; cx_out "$cdi" 42 "$sha" code-reviewer 1 1 1 "${sha:0:12}"
run 42 "$verdict" code-reviewer "$cdi"
last_rec
[ "$rc" = 0 ] && check '.codex_scope == "incremental" and .codex_excluded == null and .pairs == ["code-reviewer"]' \
  && ok "a counted output with a since is incremental" || ng "incremental scope: $rec"
# An upper-case hex since is accepted, like the 40-digit one.
cdu="$work/codex-upper"; cx_out "$cdu" 42 "$sha" code-reviewer 1 1 1 "$(tr 'a-f' 'A-F' <<<"$sha")"
run 42 "$verdict" code-reviewer "$cdu"
last_rec
[ "$rc" = 0 ] && check '.codex_scope == "incremental" and .codex_excluded == null' \
  && ok "an upper-case hex since is counted" || ng "upper-case since: $rec"
# An excluded codex.json (its since is not trusted) takes the scope from stderr.
fd4="$work/out-excluded-scope"; rm -rf "$fd4"; mkdir -p "$fd4"
jq -c '.head_sha = "ffff" | .since = null' "$cdi/codex.json" >"$fd4/codex.json"
printf '%s\n' "codex-review: since: $sha" >"$fd4/codex.stderr"
run 42 "$verdict" code-reviewer "$fd4"
last_rec
check '.codex_excluded == "head_sha_mismatch" and .codex_scope == "incremental"' \
  && ok "an excluded codex.json takes its scope from stderr" || ng "excluded scope from stderr: $rec"
# An excluded codex.json (its variant is not trusted) takes the variant from stderr.
fd3="$work/out-excluded-variant"; rm -rf "$fd3"; mkdir -p "$fd3"
jq -c '.head_sha = "ffff"' <<<"{$hdr,\"findings\":[],\"usage\":null,$vt}" >"$fd3/codex.json"
printf '%s\n' 'codex-review: variant: baseline' >"$fd3/codex.stderr"
run 42 "$verdict" code-reviewer "$fd3"
last_rec
check '.codex_excluded == "head_sha_mismatch" and .codex_variant == "baseline" and .codex_trace == null' \
  && ok "an excluded codex.json takes its variant from stderr" || ng "excluded variant from stderr: $rec"
# A well-formed finding with line null and usage null is counted.
okd="$work/ok-null"; mkdir -p "$okd"
printf '%s\n' "{$hdr,\"findings\":[$(jq -c '.line = null' <<<"$fnd")],\"usage\":null,$vt}" >"$okd/codex.json"
run 42 "$verdict" code-reviewer "$okd"
last_rec
[ "$rc" = 0 ] && check '.pairs == ["code-reviewer"] and .codex_excluded == null' \
  && ok "a valid output with line null and usage null is counted" || ng "valid null fields: $rec"

# A missing or non-compiling findings lib stops the run (exit 3, nothing appended)
# instead of reading every output as invalid_json. Run a copy of the script
# whose lib dir is broken in each way.
brk="$work/brk"; mkdir -p "$brk"; cp "$here/../bin/codex-review-tally" "$brk/"; cp -r "$here/../bin/lib" "$brk/lib"
before="$(wc -l <"$log")"
rm -f "$brk/lib/codex-review-findings.jq"
env PATH="$stub:$PATH" "$brk/codex-review-tally" 42 "$verdict" code-reviewer "$cdir" >"$work/stdout" 2>"$work/stderr"; rc=$?
[ "$rc" = 3 ] && [ "$(wc -l <"$log")" = "$before" ] && grep -qF 'codex-review-findings.jq' "$work/stderr" \
  && ok "a missing findings lib exits 3 and appends nothing" || ng "missing lib"
printf 'def valid_finding($ps): (;\n' >"$brk/lib/codex-review-findings.jq"
env PATH="$stub:$PATH" "$brk/codex-review-tally" 42 "$verdict" code-reviewer "$cdir" >"$work/stdout" 2>"$work/stderr"; rc=$?
[ "$rc" = 3 ] && [ "$(wc -l <"$log")" = "$before" ] && grep -qF 'codex-review-findings.jq' "$work/stderr" \
  && ok "a findings lib that does not compile exits 3 and appends nothing" || ng "broken lib"

# Classification of mixed origins (any, not all; paired origins only). code-reviewer
# and silent-failure-hunter are paired; comment-analyzer's codex side did not run.
cdir2="$work/codex2"; cx_out "$cdir2" 42 "$sha" code-reviewer,silent-failure-hunter 1 1 1
verdict2="$work/verdict2.json"
cat >"$verdict2" <<'JSON'
{"findings_to_fix": [
  {"summary": "m-a", "source": "pr-review-toolkit:code-reviewer, codex:comment-analyzer", "severity": "low"},
  {"summary": "m-b", "source": "pr-review-toolkit:comment-analyzer, codex:code-reviewer", "severity": "low"},
  {"summary": "m-c", "source": "pr-review-toolkit:code-reviewer, codex:silent-failure-hunter", "severity": "low"},
  {"summary": "m-d", "source": "pr-review-toolkit:code-reviewer, pr-review-toolkit:comment-analyzer", "severity": "low"},
  {"summary": "m-e", "source": "pr-review-toolkit:comment-analyzer, codex:comment-analyzer", "severity": "low"}
], "findings_gated": []}
JSON
run 42 "$verdict2" code-reviewer,comment-analyzer,silent-failure-hunter "$cdir2"
last_rec
check '.pairs == ["code-reviewer","silent-failure-hunter"] and .adopted == {"toolkit_only": 2, "codex_only": 1, "both": 1, "unpaired": 1}' \
  && ok "mixed paired / unpaired and cross-perspective origins are classified by paired origins (any)" || ng "mixed origins: $rec"
# Per perspective, an item counts under every perspective it names, with its overall
# bucket under a paired perspective and as unpaired under one that was not compared.
check '.adopted_by_perspective == {
    "code-reviewer": {"toolkit_only": 2, "codex_only": 1, "both": 1, "unpaired": 0},
    "comment-analyzer": {"toolkit_only": 0, "codex_only": 0, "both": 0, "unpaired": 4},
    "silent-failure-hunter": {"toolkit_only": 0, "codex_only": 0, "both": 1, "unpaired": 0}}' \
  && ok "a cross-perspective item counts under each perspective it names, unpaired under an unpaired one" || ng "cross-perspective by perspective: $rec"

# Malformed sources: trimmed names and "/" separators still count; typos and bare
# perspective names are reported, not silently bucketed or dropped.
cdir3="$work/codex3"; cx_out "$cdir3" 42 "$sha" code-reviewer 1 1 1
verdict3="$work/verdict3.json"
cat >"$verdict3" <<'JSON'
{"findings_to_fix": [
  {"summary": "s-space", "source": "codex: code-reviewer", "severity": "low"},
  {"summary": "s-typo", "source": "codex:code-reviewr, self", "severity": "low"},
  {"summary": "s-bare", "source": "silent-failure-hunter", "severity": "low"},
  {"summary": "s-slash", "source": "pr-review-toolkit:code-reviewer / codex:code-reviewer", "severity": "low"}
], "findings_gated": []}
JSON
run 42 "$verdict3" code-reviewer "$cdir3"
last_rec
check '.adopted == {"toolkit_only": 0, "codex_only": 1, "both": 1, "unpaired": 0} and .malformed == {"count": 2, "items": ["s-typo", "s-bare"]}
    and (.adopted_by_perspective | keys) == ["code-reviewer"]' \
  && grep -qF 'malformed' "$work/stderr" \
  && ok "malformed sources are reported, not bucketed; spaced and slash-separated origins count" || ng "malformed: $rec"

# An empty toolkit-ok list pairs nothing.
run 42 "$verdict" "" "$cdir"
[ "$rc" = 0 ] && jq -e '.pairs == [] and .adopted.both == 0 and .adopted.unpaired == 6' <<<"$(tail -n 1 "$log")" >/dev/null \
  && ok "empty toolkit-ok makes every specialist finding unpaired" || ng "empty toolkit-ok: $(tail -n 1 "$log")"

# Appending keeps one JSON record per line whatever the log ends with.
append_case() {  # <name> <setup: none|empty|newline|nonewline>
  rm -rf "$XDG_STATE_HOME"
  case "$2" in
    none) ;;
    empty) mkdir -p "${log%/*}"; : >"$log" ;;
    newline) mkdir -p "${log%/*}"; printf '%s\n' '{"old":1}' >"$log" ;;
    nonewline) mkdir -p "${log%/*}"; printf '%s' '{"old":1}' >"$log" ;;
  esac
  local want
  case "$2" in none|empty) want=1 ;; *) want=2 ;; esac
  run 42 "$verdict" code-reviewer "$cdir"
  if [ "$rc" = 0 ] && [ "$(wc -l <"$log")" = "$want" ] && jq -c . "$log" >/dev/null 2>&1 \
    && [ "$(jq -s length "$log")" = "$want" ]; then
    ok "append to $1 log keeps one record per line"
  else ng "append $1: $(cat "$log")"; fi
}
append_case "missing" none
append_case "empty" empty
append_case "newline-terminated" newline
append_case "unterminated" nonewline

# --summary totals every record, including one written before the per-perspective
# and failure fields existed.
rm -rf "$XDG_STATE_HOME"
cdir43="$work/codex43"; cx_out "$cdir43" 43 "$sha" code-reviewer,comment-analyzer 100 40 7
run 42 "$verdict" code-reviewer,pr-test-analyzer "$cdir"
run 43 "$verdict" code-reviewer,pr-test-analyzer "$cdir43"
fdir="$work/fail-sum"; mkdir -p "$fdir"; printf '%s\n' 'codex-review: variant: scoped' "$quota_err" >"$fdir/codex.stderr"
run 44 "$verdict" code-reviewer "$fdir"
printf '%s\n' '{"repo":"example-org/example-repo","pr":45,"adopted":{"both":1},"codex_excluded":{"code-reviewer":"missing"}}' >>"$log"
run --summary
if [ "$rc" = 0 ] && jq -e '.records == 4 and .prs == 4 and .adopted.both == 3 and .adopted.toolkit_only == 4
    and .not_adopted.codex_only == 2 and .codex_usage.output_tokens == 14
    and .toolkit_only_by_severity == {"high": 2, "medium": 2}
    and .adopted_by_perspective["code-reviewer"] == {"toolkit_only": 4, "codex_only": 2, "both": 2, "unpaired": 4}
    and .adopted_by_perspective["comment-analyzer"].unpaired == 3
    and .not_adopted_by_perspective["code-reviewer"].both == 2
    and .codex_failures_by_kind == {"quota": 1}' "$work/stdout" >/dev/null; then
  ok "--summary totals the records, per perspective and per failure kind"
else ng "--summary"; fi
# by_variant: 42 (scoped, counted) and 44 (scoped from stderr, quota failure);
# 43 (baseline) and the line without codex_variant, which counts as baseline.
if [ "$rc" = 0 ] && jq -e '(.by_variant | keys) == ["baseline", "scoped"]
    and .by_variant.scoped.records == 2 and .by_variant.baseline.records == 2
    and .by_variant.scoped.failures_by_kind == {"quota": 1} and .by_variant.baseline.failures_by_kind == {}
    and .by_variant.baseline.adopted.both == 2 and .by_variant.scoped.adopted.both == 1
    and .by_variant.scoped.adopted.unpaired == 8 and .by_variant.scoped.not_adopted.codex_only == 1
    and .by_variant.scoped.codex_usage.output_tokens == 7 and .by_variant.baseline.codex_usage.output_tokens == 7' \
    "$work/stdout" >/dev/null; then
  ok "--summary splits the totals by variant, old lines as baseline"
else ng "--summary by_variant: $(jq -c .by_variant "$work/stdout")"; fi
# Re-running a PR adds a record but not a PR.
run 42 "$verdict" code-reviewer,pr-test-analyzer "$cdir"
run --summary
[ "$rc" = 0 ] && jq -e '.records == 5 and .prs == 4' "$work/stdout" >/dev/null \
  && ok "--summary counts records and distinct PRs separately" || ng "--summary records vs prs"
# A record whose codex_variant is null counts as unknown, not as baseline.
ud46="$work/fail-unknown-variant"; mkdir -p "$ud46"; : >"$ud46/codex.json"; printf '%s\n' "$quota_err" >"$ud46/codex.stderr"
run 46 "$verdict" code-reviewer "$ud46"
run --summary
[ "$rc" = 0 ] && jq -e '.by_variant.unknown.records == 1 and .by_variant.baseline.records == 2' "$work/stdout" >/dev/null \
  && ok "--summary counts a null codex_variant as unknown" || ng "--summary unknown: $(jq -c .by_variant "$work/stdout")"
# by_scope counts records by codex_scope: the line without the key as full, null as
# unknown (44 and 46 say nothing about since); the comparison totals are unchanged.
cdi47="$work/codex47"; cx_out "$cdi47" 47 "$sha" code-reviewer 1 1 1 "$sha"
run 47 "$verdict" code-reviewer "$cdi47"
run --summary
[ "$rc" = 0 ] && jq -e '.by_scope == {"full": 4, "incremental": 1, "unknown": 2} and .records == 7 and .adopted.both == 5' "$work/stdout" >/dev/null \
  && ok "--summary counts records by scope, old lines as full, null as unknown" || ng "--summary by_scope: $(jq -c .by_scope "$work/stdout")"
# A broken log line is a distinct failure, not a jq exit code.
printf 'garbage\n' >>"$log"
run --summary
[ "$rc" = 3 ] && ok "--summary over a broken log line exits 3" || ng "--summary broken log"
rm -rf "$XDG_STATE_HOME"
run --summary
[ "$rc" = 0 ] && jq -e '.records == 0 and .prs == 0 and .adopted_by_perspective == {} and .codex_failures_by_kind == {} and .by_scope == {}' "$work/stdout" >/dev/null \
  && ok "--summary with no log reports zero" || ng "--summary empty"

exit "$fail"
