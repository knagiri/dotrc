#!/usr/bin/env bash
# Tests for bin/dotrc-config-template, key coverage across bin/, and default
# value consistency against bin/lib/agent-role.sh and bin/agent-quota.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert

repo="$(cd "$here/.." && pwd)"
sut="$repo/bin/dotrc-config-template"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

# --- 1. CLI contract & template format ---------------------------------------
tpl="$tmp/template.txt"
err="$tmp/stderr.txt"
if "$sut" >"$tpl" 2>"$err" && [ -s "$tpl" ] && [ ! -s "$err" ]; then
  pass "dotrc-config-template exits 0 with non-empty stdout and empty stderr"
else
  nope "dotrc-config-template exits 0 with non-empty stdout and empty stderr (err=$(cat "$err"))"
fi

help_out="$("$sut" --help 2>"$err")"; rc_help=$?
help_short="$("$sut" -h 2>"$err")"; rc_h=$?
if [ "$rc_help" -eq 0 ] && [ "$rc_h" -eq 0 ] && [ "$help_out" = "$help_short" ] \
   && [[ "$help_out" == *"usage: dotrc-config-template"* ]]; then
  pass "-h and --help exit 0 with usage on stdout"
else
  nope "-h and --help exit 0 with usage on stdout"
fi

if ! "$sut" --bogus >/dev/null 2>"$err" && [ -s "$err" ] \
   && ! "$sut" --help extra >/dev/null 2>"$err" && [ -s "$err" ]; then
  pass "unknown or extra arguments exit non-zero with diagnostic on stderr"
else
  nope "unknown or extra arguments exit non-zero with diagnostic on stderr"
fi

if ! grep -qE '^[[:space:]]*[^#[:space:]]' "$tpl"; then
  pass "template has no active (uncommented) lines"
else
  nope "template has active (uncommented) lines"
fi

if grep -qx '# ISSUE_REPO=' "$tpl" \
   && grep -qF 'OWNER/NAME' "$tpl" \
   && grep -qF '# --- Issue repository' "$tpl" \
   && grep -qF '# --- Agent role & model routing' "$tpl" \
   && grep -qF '# --- Agent quota thresholds' "$tpl"; then
  pass "template has all 3 sections and empty '# ISSUE_REPO=' with OWNER/NAME guidance"
else
  nope "template missing expected sections or empty '# ISSUE_REPO='"
fi

# --- 2. Key coverage helper (drift prevention) -------------------------------
# Extracts every dotrc_config key referenced under <bin_dir> and compares the
# sorted set against `# KEY=...` lines in <tpl_file>.
check_key_coverage() {
  local bin_dir="$1" tpl_file="$2"
  local expected_file="$tmp/expected_keys.txt"
  local actual_file="$tmp/actual_keys.txt"
  local raw_actual="$tmp/raw_actual_keys.txt"
  local dyn_file="$tmp/dynamic_calls.txt"
  : >"$expected_file"
  : >"$dyn_file"

  local f line rest key_tok
  while IFS= read -r -d '' f; do
    # Skip dotrc-config.sh itself (defines dotrc_config and documents its syntax)
    # and binary build artifacts (agent-queue / claude-queue).
    case "$f" in
      "$bin_dir/lib/dotrc-config.sh"|"$bin_dir/agent-queue"|"$bin_dir/claude-queue") continue ;;
    esac
    [ -f "$f" ] || continue
    while IFS= read -r line; do
      # Skip comment lines.
      case "${line#"${line%%[![:space:]]*}"}" in ''|'#'*) continue ;; esac
      if [[ "$line" =~ dotrc_config[[:space:]]+([^[:space:]\)\;]+) ]]; then
        key_tok="${BASH_REMATCH[1]}"
        # Strip surrounding quotes if present.
        rest="${key_tok#\"}"
        rest="${rest%\"}"
        rest="${rest#\'}"
        rest="${rest%\'}"
        if [[ "$rest" =~ ^[A-Z_][A-Z0-9_]*$ ]]; then
          printf '%s\n' "$rest" >>"$expected_file"
        else
          printf '%s:%s\n' "${f#"$bin_dir/"}" "$rest" >>"$dyn_file"
        fi
      fi
    done <"$f"
  done < <(find "$bin_dir" -maxdepth 2 -type f -print0)

  # Only the two known dynamic dotrc_config call sites in lib/agent-role.sh are
  # expected; any new dynamic call elsewhere fails the check loudly.
  local unexpected_dyn=""
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      'lib/agent-role.sh:AGENT_ROLE_${role}') ;;
      'lib/agent-role.sh:AGENT_MODEL_${agent^^}_${spec^^}') ;;
      *) unexpected_dyn+="${line}"$'\n' ;;
    esac
  done <"$dyn_file"
  if [ -n "$unexpected_dyn" ]; then
    echo "unexpected dynamic dotrc_config call(s):" >&2
    printf '%s' "$unexpected_dyn" >&2
    return 1
  fi

  # Expand dynamic keys from lib/agent-role.sh's single-source tables.
  bash -c '
    . "$1"
    for entry in "${_AGENT_ROLE_DEFAULTS[@]}"; do
      printf "AGENT_ROLE_%s\n" "${entry%%:*}"
    done
    for entry in "${_AGENT_MODEL_DEFAULTS[@]}"; do
      IFS=":" read -r agent tier _ <<<"$entry"
      printf "AGENT_MODEL_%s_%s\n" "${agent^^}" "${tier^^}"
    done
  ' _ "$bin_dir/lib/agent-role.sh" >>"$expected_file"

  sort -u "$expected_file" -o "$expected_file"

  # Extract `# KEY=...` lines from template.
  sed -nE 's/^#[[:space:]]*([A-Z_][A-Z0-9_]*)=.*$/\1/p' "$tpl_file" >"$raw_actual"
  sort "$raw_actual" >"$actual_file"
  if [ "$(wc -l <"$actual_file")" -ne "$(sort -u "$actual_file" | wc -l)" ]; then
    echo "duplicate keys in template" >&2
    return 1
  fi

  if ! diff -u "$expected_file" "$actual_file" >&2; then
    return 1
  fi
  return 0
}

if check_key_coverage "$repo/bin" "$tpl" 2>"$err"; then
  pass "template covers every dotrc_config key under bin/ with no missing, extra, or duplicate keys"
else
  nope "key coverage failed: $(cat "$err")"
fi

# --- 3. Default value consistency helper -------------------------------------
check_default_consistency() {
  local bin_dir="$1" tpl_file="$2"
  local empty_home="$tmp/empty_home"
  mkdir -p "$empty_home"
  rm -rf "${empty_home:?}/.config"

  env \
    -u XDG_CONFIG_HOME -u ISSUE_REPO -u AGENT_DEFAULT \
    -u AGENT_ROLE_DELEGATE -u AGENT_ROLE_REVIEW -u AGENT_ROLE_SECOND_OPINION \
    -u AGENT_ROLE_CRAWL -u AGENT_ROLE_SPINOFF \
    -u AGENT_MODEL_CLAUDE_ULTRA -u AGENT_MODEL_CLAUDE_HEAVY \
    -u AGENT_MODEL_CLAUDE_STANDARD -u AGENT_MODEL_CLAUDE_LIGHT \
    -u AGENT_MODEL_AGY_ULTRA -u AGENT_MODEL_AGY_HEAVY \
    -u AGENT_MODEL_AGY_STANDARD -u AGENT_MODEL_AGY_LIGHT \
    -u AGENT_QUOTA_WEEKLY_HIGH_PCT -u AGENT_QUOTA_WEEKLY_PACE_MARGIN \
    -u AGENT_QUOTA_WEEKLY_PACE_MIN_ELAPSED -u AGENT_QUOTA_WEEKLY_PACE_MIN_USED \
    -u AGENT_QUOTA_STALE_HOURS \
    HOME="$empty_home" \
    bash -c '
      set -u
      bin_dir="$1"
      tpl_file="$2"
      . "$bin_dir/lib/dotrc-config.sh"
      . "$bin_dir/lib/agent-role.sh"
      . "$bin_dir/lib/agent-quota-config.sh"

      checked=0
      while IFS= read -r line; do
        if [[ "$line" =~ ^#[[:space:]]*([A-Z_][A-Z0-9_]*)=(.*)$ ]]; then
          k="${BASH_REMATCH[1]}"
          v="${BASH_REMATCH[2]}"
          checked=$((checked + 1))
          case "$k" in
            ISSUE_REPO)
              if [ -n "$v" ]; then
                echo "ISSUE_REPO template value must be empty, got: $v" >&2
                exit 1
              fi
              rc=0; dotrc_config ISSUE_REPO >/dev/null 2>&1 || rc=$?
              if [ "$rc" -ne 1 ]; then
                echo "ISSUE_REPO without config expected rc=1, got $rc" >&2
                exit 1
              fi
              ;;
            AGENT_DEFAULT)
              actual="$(agent_default_agent)" || exit 1
              if [ "$v" != "$actual" ]; then
                echo "$k mismatch: template=$v actual=$actual" >&2
                exit 1
              fi
              ;;
            AGENT_ROLE_*)
              role="${k#AGENT_ROLE_}"
              actual="$(agent_role_default "$role")" || exit 1
              if [ "$v" != "$actual" ]; then
                echo "$k mismatch: template=$v actual=$actual" >&2
                exit 1
              fi
              ;;
            AGENT_MODEL_*)
              rest="${k#AGENT_MODEL_}"
              agent="${rest%%_*}"
              tier="${rest#*_}"
              actual="$(agent_resolve_model "${agent,,}" "${tier,,}")" || exit 1
              if [ "$v" != "$actual" ]; then
                echo "$k mismatch: template=$v actual=$actual" >&2
                exit 1
              fi
              ;;
            AGENT_QUOTA_*)
              actual="$(agent_quota_default "$k")" || exit 1
              if [ "$v" != "$actual" ]; then
                echo "$k mismatch: template=$v actual=$actual" >&2
                exit 1
              fi
              ;;
            *)
              echo "unhandled key in default consistency check: $k" >&2
              exit 1
              ;;
          esac
        fi
      done <"$tpl_file"
      [ "$checked" -gt 0 ] || { echo "no keys checked" >&2; exit 1; }
    ' _ "$bin_dir" "$tpl_file"
}

if check_default_consistency "$repo/bin" "$tpl" 2>"$err"; then
  pass "every template '# KEY=default' matches runtime builtin defaults"
else
  nope "default consistency failed: $(cat "$err")"
fi

# Verify bin/agent-quota resolves every threshold through agent_quota_default
# (no hardcoded numeric defaults) and exercises its live weekly-high threshold
# matching the template value.
if ! grep -E 'dotrc_config[[:space:]]+AGENT_QUOTA_[A-Z0-9_]+[[:space:]]+[0-9]' "$repo/bin/agent-quota" >/dev/null; then
  pass "bin/agent-quota has no hardcoded numeric defaults in dotrc_config calls"
else
  nope "bin/agent-quota still contains hardcoded numeric defaults"
fi

tpl_high="$(sed -nE 's/^# AGENT_QUOTA_WEEKLY_HIGH_PCT=(.+)$/\1/p' "$tpl")"
if [ -n "$tpl_high" ]; then
  q_state="$tmp/q_state"; mkdir -p "$q_state"
  now_ep=1796731200  # 2026-12-08T12:00:00Z
  printf '{"ts":"2026-12-08T11:30:00Z","host":"h","source":"claude","bucket":"claude-7d","used_pct":%s,"resets_at":null}\n' \
    "$((tpl_high - 1))" >"$q_state/quota-history.jsonl"
  rc_below=0
  env -u AGENT_QUOTA_WEEKLY_HIGH_PCT -u AGENT_QUOTA_STALE_HOURS \
    AGENT_QUOTA_STATE_DIR="$q_state" AGENT_QUOTA_NOW="$now_ep" \
    "$repo/bin/agent-quota" check --dry-run --exit-code >/dev/null 2>&1 || rc_below=$?
  printf '{"ts":"2026-12-08T11:30:00Z","host":"h","source":"claude","bucket":"claude-7d","used_pct":%s,"resets_at":null}\n' \
    "$tpl_high" >"$q_state/quota-history.jsonl"
  rc_at=0
  env -u AGENT_QUOTA_WEEKLY_HIGH_PCT -u AGENT_QUOTA_STALE_HOURS \
    AGENT_QUOTA_STATE_DIR="$q_state" AGENT_QUOTA_NOW="$now_ep" \
    "$repo/bin/agent-quota" check --dry-run --exit-code >/dev/null 2>&1 || rc_at=$?
  if [ "$rc_below" -eq 0 ] && [ "$rc_at" -eq 2 ]; then
    pass "live agent-quota check boundary matches template AGENT_QUOTA_WEEKLY_HIGH_PCT=$tpl_high"
  else
    nope "live agent-quota check boundary mismatch (rc_below=$rc_below rc_at=$rc_at)"
  fi
else
  nope "could not extract AGENT_QUOTA_WEEKLY_HIGH_PCT from template"
fi

# --- 4. Using template as actual config file ---------------------------------
cfg="$HOME/.config/dotrc/config"
mkdir -p "${cfg%/*}"

# Uncommenting `# ISSUE_REPO=` with a value is actually read by dotrc_config.
sed 's|^# ISSUE_REPO=$|ISSUE_REPO=example-org/example-repo|' "$tpl" >"$cfg"
issue_val="$(env -u ISSUE_REPO bash -c '. "$1"; dotrc_config ISSUE_REPO' _ "$repo/bin/lib/dotrc-config.sh" 2>/dev/null)"
if [ "$issue_val" = "example-org/example-repo" ]; then
  pass "uncommenting '# ISSUE_REPO=' with a value is read from config"
else
  nope "uncommenting '# ISSUE_REPO=' with a value yielded: $issue_val"
fi

# Accidentally uncommenting `# ISSUE_REPO=` without adding a value still counts as unset.
sed 's|^# ISSUE_REPO=$|ISSUE_REPO=|' "$tpl" >"$cfg"
rc_empty_issue=0
env -u ISSUE_REPO bash -c '. "$1"; dotrc_config ISSUE_REPO' _ "$repo/bin/lib/dotrc-config.sh" >/dev/null 2>&1 || rc_empty_issue=$?
if [ "$rc_empty_issue" -eq 1 ]; then
  pass "uncommenting '# ISSUE_REPO=' without a value still fails as unset (rc=1)"
else
  nope "uncommenting '# ISSUE_REPO=' without a value returned rc=$rc_empty_issue"
fi

# Uncommenting and setting AGENT_DEFAULT overrides builtin default.
sed 's|^# AGENT_DEFAULT=claude$|AGENT_DEFAULT=agy|' "$tpl" >"$cfg"
overridden="$(env -u AGENT_DEFAULT bash -c '. "$1"; agent_default_agent' _ "$repo/bin/lib/agent-role.sh" 2>/dev/null)"
if [ "$overridden" = "agy" ]; then
  pass "uncommenting and editing a template line overrides the builtin default"
else
  nope "uncommenting AGENT_DEFAULT=agy yielded: $overridden"
fi
rm -f "$cfg"

# --- 5. Discrimination controls (test-discrimination.md) ---------------------
# Control A: dropping a key from template output makes key coverage fail.
tpl_missing="$tmp/tpl_missing.txt"
grep -v '^# AGENT_QUOTA_STALE_HOURS=' "$tpl" >"$tpl_missing"
if cmp -s "$tpl" "$tpl_missing"; then
  nope "control A mutant did not differ"
elif ! check_key_coverage "$repo/bin" "$tpl_missing" >/dev/null 2>&1; then
  pass "control A: dropping a key from template fails key coverage check"
else
  nope "control A: key coverage did not catch missing key"
fi

# Control B: adding a new dotrc_config caller under bin/ makes key coverage fail.
fake_bin="$tmp/fake_bin"
mkdir -p "$fake_bin/lib"
for f in "$repo/bin"/*; do
  [ -f "$f" ] || continue
  case "${f##*/}" in agent-queue|claude-queue) continue ;; esac
  cp "$f" "$fake_bin/"
done
cp "$repo/bin/lib"/*.sh "$fake_bin/lib/"
if ! check_key_coverage "$fake_bin" "$tpl" 2>"$err"; then
  nope "control B baseline failed before adding new-tool: $(cat "$err")"
else
  printf '#!/usr/bin/env bash\nval="$(dotrc_config NEW_UNTRACKED_KEY default)"\n' >"$fake_bin/new-tool"
  if ! check_key_coverage "$fake_bin" "$tpl" 2>"$err" && grep -qxF -- '-NEW_UNTRACKED_KEY' "$err"; then
    pass "control B: adding an un-templated dotrc_config caller fails key coverage check"
  else
    nope "control B: key coverage did not catch new caller (err=$(cat "$err"))"
  fi
fi
rm -f "$fake_bin/new-tool"

# Control C: mutating a default value in template output makes consistency fail.
tpl_wrong="$tmp/tpl_wrong.txt"
sed 's|^# AGENT_MODEL_CLAUDE_HEAVY=opus$|# AGENT_MODEL_CLAUDE_HEAVY=wrong|' "$tpl" >"$tpl_wrong"
if cmp -s "$tpl" "$tpl_wrong"; then
  nope "control C mutant did not differ"
elif ! check_default_consistency "$repo/bin" "$tpl_wrong" >/dev/null 2>&1; then
  pass "control C: drifted default value in template fails consistency check"
else
  nope "control C: default consistency did not catch drifted value"
fi

# Control D: mutating the single-source tables updates both runtime & template.
sed "s|'claude:heavy:opus'|'claude:heavy:sonnet'|" "$fake_bin/lib/agent-role.sh" >"$tmp/agent-role-mut.sh"
sed "s|'AGENT_QUOTA_WEEKLY_HIGH_PCT:80:|'AGENT_QUOTA_WEEKLY_HIGH_PCT:85:|" "$fake_bin/lib/agent-quota-config.sh" >"$tmp/agent-quota-mut.sh"
if cmp -s "$fake_bin/lib/agent-role.sh" "$tmp/agent-role-mut.sh" \
   || cmp -s "$fake_bin/lib/agent-quota-config.sh" "$tmp/agent-quota-mut.sh"; then
  nope "control D mutants did not differ"
else
  mv "$tmp/agent-role-mut.sh" "$fake_bin/lib/agent-role.sh"
  mv "$tmp/agent-quota-mut.sh" "$fake_bin/lib/agent-quota-config.sh"
  mut_tpl="$tmp/mut_tpl.txt"
  "$fake_bin/dotrc-config-template" >"$mut_tpl"
  if grep -qx '# AGENT_MODEL_CLAUDE_HEAVY=sonnet' "$mut_tpl" \
     && grep -qx '# AGENT_QUOTA_WEEKLY_HIGH_PCT=85' "$mut_tpl" \
     && check_default_consistency "$fake_bin" "$mut_tpl" 2>/dev/null; then
    pass "control D: mutating single-source definitions updates both template and runtime defaults together"
  else
    nope "control D: single-source mutation did not stay consistent"
  fi
fi

exit "$fail"
