#!/usr/bin/env bash
# CI guard enforcing byte-size ceilings on always-loaded Claude rules and
# SKILL.md files to prevent context-window bloat regressions.
#
# Override RULES_DIR / SKILLS_DIR to run the check against custom directories.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert

repo="$(cd "$here/.." && pwd)"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

RULE_FILE_MAX=8192       # 8 KB per always-loaded rule
RULE_TOTAL_MAX=40960     # 40 KB combined across all always-loaded rules
SKILL_DEFAULT_MAX=20480  # 20 KB default per SKILL.md

skill_limit_for() {
  case "$1" in
    pr-review-loop)       echo 46080 ;; # 45 KB
    delegate-to-worktree) echo 30720 ;; # 30 KB
    pr-automerge)         echo 20480 ;; # 20 KB
    implement-and-review) echo 15360 ;; # 15 KB
    *)                    echo "$SKILL_DEFAULT_MAX" ;;
  esac
}

# Returns 0 iff the file opens with YAML frontmatter (--- ... ---) containing a
# `paths:` key. Files without closed frontmatter or without `paths:` return 1.
rule_has_paths_frontmatter() {
  awk '
    NR == 1 {
      sub(/\r$/, "")
      if ($0 != "---") exit
      in_fm = 1
      next
    }
    in_fm {
      sub(/\r$/, "")
      if ($0 == "---") { closed = 1; in_fm = 0; exit }
      if ($0 ~ /^[[:space:]]*paths[[:space:]]*:/) found = 1
      next
    }
    END { exit (closed && found ? 0 : 1) }
  ' "$1"
}

byte_size() {
  wc -c <"$1" | tr -d '[:space:]'
}

# check_limits <rules_dir> <skills_dir> -- prints violations, returns 1 if any.
check_limits() {
  local rdir="$1" sdir="$2" rc=0 total=0 count=0 f sz name limit

  if [ -d "$rdir" ]; then
    for f in "$rdir"/*.md; do
      [ -f "$f" ] || continue
      if rule_has_paths_frontmatter "$f"; then
        continue
      fi
      sz="$(byte_size "$f")"
      count=$((count + 1))
      total=$((total + sz))
      if [ "$sz" -gt "$RULE_FILE_MAX" ]; then
        echo "  always-loaded rule too large: $(basename "$f") (${sz} > ${RULE_FILE_MAX} bytes)"
        rc=1
      fi
    done
  fi

  if [ "$total" -gt "$RULE_TOTAL_MAX" ]; then
    echo "  always-loaded rules total too large: ${total} > ${RULE_TOTAL_MAX} bytes (${count} files)"
    rc=1
  fi

  if [ -d "$sdir" ]; then
    for f in "$sdir"/*/SKILL.md; do
      [ -f "$f" ] || continue
      name="$(basename "$(dirname "$f")")"
      limit="$(skill_limit_for "$name")"
      sz="$(byte_size "$f")"
      if [ "$sz" -gt "$limit" ]; then
        echo "  SKILL.md too large: ${name}/SKILL.md (${sz} > ${limit} bytes)"
        rc=1
      fi
    done
  fi

  return "$rc"
}

# If caller overrode RULES_DIR or SKILLS_DIR, check only those directories.
if [ -n "${RULES_DIR:-}" ] || [ -n "${SKILLS_DIR:-}" ]; then
  rdir="${RULES_DIR:-$repo/dot/claude/rules}"
  sdir="${SKILLS_DIR:-$repo/dot/claude/skills}"
  if out="$(check_limits "$rdir" "$sdir")"; then
    pass "custom context size limits"
    exit 0
  else
    echo "FAIL: custom context size limits"
    echo "$out"
    exit 1
  fi
fi

# --- 1. Real repository tree must pass ----------------------------------------
if out="$(check_limits "$repo/dot/claude/rules" "$repo/dot/claude/skills")"; then
  pass "repo always-loaded rules and SKILL.md files are within size limits"
else
  nope "repo context size limits exceeded"
  echo "$out"
fi

# --- 2. Discrimination fixtures -----------------------------------------------
make_bytes() {
  local path="$1" n="$2"
  mkdir -p "$(dirname "$path")"
  head -c "$n" </dev/zero | tr '\0' 'a' >"$path"
}

# Control fixture: everything cleanly under limits -> PASS
fx_ok="$tmp/fx_ok"
make_bytes "$fx_ok/rules/r1.md" 4000
make_bytes "$fx_ok/skills/implement-and-review/SKILL.md" 10000
make_bytes "$fx_ok/skills/other-skill/SKILL.md" 15000
if check_limits "$fx_ok/rules" "$fx_ok/skills" >/dev/null; then
  pass "control fixture passes"
else
  nope "control fixture should pass"
fi

# Fixture 1: single always-loaded rule > 8 KB -> FAIL
fx_r1="$tmp/fx_r1"
make_bytes "$fx_r1/rules/big.md" 8193
mkdir -p "$fx_r1/skills"
if out="$(check_limits "$fx_r1/rules" "$fx_r1/skills")"; then
  nope "fixture 1 (>8 KB always-loaded rule) was accepted"
else
  pass "rejects always-loaded rule > 8 KB"
fi

# Fixture 2: always-loaded rules total > 40 KB (each <= 8 KB) -> FAIL
fx_rtot="$tmp/fx_rtot"
for i in 1 2 3 4 5 6; do
  make_bytes "$fx_rtot/rules/r${i}.md" 7000
done
mkdir -p "$fx_rtot/skills"
if out="$(check_limits "$fx_rtot/rules" "$fx_rtot/skills")"; then
  nope "fixture 2 (>40 KB total always-loaded rules) was accepted"
else
  pass "rejects always-loaded rules total > 40 KB"
fi

# Fixture 3: paths:-scoped rule > 20 KB -> PASS (excluded from always-loaded)
fx_paths="$tmp/fx_paths"
mkdir -p "$fx_paths/rules" "$fx_paths/skills"
{
  printf '%s\n' '---' 'paths:' '  - "**/*.md"' '---'
  head -c 25000 </dev/zero | tr '\0' 'b'
} >"$fx_paths/rules/scoped-large.md"
make_bytes "$fx_paths/rules/small.md" 1000
if check_limits "$fx_paths/rules" "$fx_paths/skills" >/dev/null; then
  pass "excludes paths:-scoped rule > 20 KB from always-loaded limits"
else
  nope "fixture 3 (paths:-scoped rule > 20 KB) was falsely rejected"
fi

# Fixture 4a: implement-and-review SKILL.md > 15 KB -> FAIL
fx_s1="$tmp/fx_s1"
mkdir -p "$fx_s1/rules"
make_bytes "$fx_s1/skills/implement-and-review/SKILL.md" 15361
if out="$(check_limits "$fx_s1/rules" "$fx_s1/skills")"; then
  nope "fixture 4a (implement-and-review > 15 KB) was accepted"
else
  pass "rejects implement-and-review/SKILL.md > 15 KB"
fi

# Fixture 4b: other SKILL.md > 20 KB -> FAIL
fx_s2="$tmp/fx_s2"
mkdir -p "$fx_s2/rules"
make_bytes "$fx_s2/skills/custom-skill/SKILL.md" 20481
if out="$(check_limits "$fx_s2/rules" "$fx_s2/skills")"; then
  nope "fixture 4b (generic SKILL.md > 20 KB) was accepted"
else
  pass "rejects generic SKILL.md > 20 KB"
fi

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
