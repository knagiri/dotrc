#!/usr/bin/env bash
# Tests for bin/lib/agy-rules-sync.sh. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
lib="$here/../bin/lib/agy-rules-sync.sh"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

# shellcheck source=bin/lib/agy-rules-sync.sh
. "$lib"

check() {  # check <description> <0-or-1>
  if [ "$2" = 0 ]; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi
}

src="$tmp/src"; dst="$tmp/dst"
mkdir -p "$src" "$dst"

cat >"$src/always.md" <<'EOF'
## Always Rule

Always applies.
EOF

cat >"$src/scoped.md" <<'EOF'
---
paths:
  - "**/test/**"
  - "**/*.test.*"
---

## Scoped "Quoted" Rule

Body line.
EOF

printf '## Claude only\n' >"$src/claude-settings.md"
printf '## Bash only\n' >"$src/bash-command-constraints.md"

# Pre-existing user files in dst must never be overwritten or pruned.
printf 'user custom rule\n' >"$dst/custom.md"
printf 'user collides\n' >"$dst/always-keep.md"
printf '## User Collides\n' >"$src/always-keep.md"
ln -s "$tmp/elsewhere.md" "$dst/user-link.md"
printf '## User Link\n' >"$src/user-link.md"

# Stale generated file from an earlier run must be pruned.
printf '%s\n' '---' 'trigger: always_on' '---' "$AGY_RULES_GENERATED_MARKER" 'old' >"$dst/stale.md"

agy_sync_rules "$src" "$dst" 2>"$tmp/err"

check "always-on rule gets trigger: always_on frontmatter and keeps body" \
  "$(if [ -f "$dst/always.md" ] \
       && grep -qxF 'trigger: always_on' "$dst/always.md" \
       && grep -qxF '## Always Rule' "$dst/always.md" \
       && grep -qxF "$AGY_RULES_GENERATED_MARKER" "$dst/always.md"
     then echo 0; else echo 1; fi)"

check "scoped rule gets trigger: model_decision with escaped heading and paths, and strips old paths block" \
  "$(if [ -f "$dst/scoped.md" ] \
       && grep -qxF 'trigger: model_decision' "$dst/scoped.md" \
       && grep -qF 'description: "Scoped \"Quoted\" Rule (適用対象: **/test/**, **/*.test.*)"' "$dst/scoped.md" \
       && ! grep -qxF 'paths:' "$dst/scoped.md" \
       && grep -qxF 'Body line.' "$dst/scoped.md"
     then echo 0; else echo 1; fi)"

check "Claude-only rules are excluded" \
  "$(if [ ! -e "$dst/claude-settings.md" ] && [ ! -e "$dst/bash-command-constraints.md" ]
     then echo 0; else echo 1; fi)"

check "stale generated rule is pruned" \
  "$(if [ ! -e "$dst/stale.md" ]; then echo 0; else echo 1; fi)"

check "unrelated hand-written file in dst is untouched" \
  "$(if [ "$(cat "$dst/custom.md")" = 'user custom rule' ]; then echo 0; else echo 1; fi)"

check "same-named hand-written file and symlink in dst are skipped and reported" \
  "$(if [ "$(cat "$dst/always-keep.md")" = 'user collides' ] \
       && [ -L "$dst/user-link.md" ] \
       && grep -qF 'always-keep.md' "$tmp/err" \
       && grep -qF 'user-link.md' "$tmp/err"
     then echo 0; else echo 1; fi)"

# Re-running updates a generated rule idempotently.
printf '## Always Rule\n\nUpdated body.\n' >"$src/always.md"
agy_sync_rules "$src" "$dst" 2>/dev/null
check "re-run updates generated file cleanly" \
  "$(if grep -qxF 'Updated body.' "$dst/always.md" && ! grep -qxF 'Always applies.' "$dst/always.md"
     then echo 0; else echo 1; fi)"

# Real tree smoke test: every non-excluded rule in dot/claude/rules renders with trigger:.
real_dst="$tmp/real-dst"
agy_sync_rules "$here/../dot/claude/rules" "$real_dst" 2>"$tmp/real.err"
bad_real=0
for f in "$real_dst"/*.md; do
  [ -f "$f" ] || { bad_real=1; continue; }
  grep -qE '^trigger: (always_on|model_decision)$' "$f" || bad_real=1
done
check "every real rule under dot/claude/rules renders with a valid Antigravity trigger" \
  "$(if [ "$bad_real" -eq 0 ] && [ ! -e "$real_dst/claude-settings.md" ] && [ -f "$real_dst/session-scope.md" ]
     then echo 0; else echo 1; fi)"

# Discrimination control: drop the exclusion check and confirm claude-settings.md leaks.
mut="$tmp/agy-rules-mut.sh"
sed 's|agy_rule_is_excluded "\$f" && continue|:|' "$lib" >"$mut"
check "mutant really differs from lib" \
  "$(if ! cmp -s "$lib" "$mut"; then echo 0; else echo 1; fi)"
mut_dst="$tmp/mut-dst"
bash -c '. "$1"; agy_sync_rules "$2" "$3"' _ "$mut" "$src" "$mut_dst" 2>/dev/null
check "control: without exclusion check, claude-settings.md is generated" \
  "$(if [ -f "$mut_dst/claude-settings.md" ]; then echo 0; else echo 1; fi)"

exit "$fail"
