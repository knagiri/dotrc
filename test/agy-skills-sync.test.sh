#!/usr/bin/env bash
# Tests for bin/lib/agy-skills-sync.sh. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
lib="$here/../bin/lib/agy-skills-sync.sh"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

# shellcheck source=bin/lib/agy-skills-sync.sh
. "$lib"

check() {  # check <description> <0-or-1>
  if [ "$2" = 0 ]; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi
}

src="$tmp/src"
src_other="$tmp/src-other"
outside="$tmp/outside"
dst="$tmp/dst"
mkdir -p "$src" "$src_other" "$outside" "$dst"

# External targets for symlinks (both inside source skills and foreign dst links).
mkdir -p "$outside/shared-dir" "$outside/foreign-link" "$outside/user-link" "$src_other/prefix-trap"
printf 'shared file body\n' >"$outside/shared.md"
printf 'shared dir item\n' >"$outside/shared-dir/item.txt"
printf 'foreign skill\n' >"$outside/foreign-link/SKILL.md"
printf 'user link skill\n' >"$outside/user-link/SKILL.md"
printf 'prefix trap skill\n' >"$src_other/prefix-trap/SKILL.md"

# a. Basic skill with accompanying files, subdirectory, and executable script.
mkdir -p "$src/basic/sub"
printf '%s\n' '---' 'name: basic' '---' 'Basic skill.' >"$src/basic/SKILL.md"
printf 'helper content\n' >"$src/basic/helper.md"
printf '{"ok":true}\n' >"$src/basic/sub/nested.json"
printf '#!/bin/sh\necho ok\n' >"$src/basic/run.sh"
chmod 755 "$src/basic/run.sh"

# Non-skill directories and plain files under src/ must be ignored.
mkdir -p "$src/synced" "$src/.trash"
printf 'not a skill\n' >"$src/synced/foo.md"
printf 'trashed\n' >"$src/.trash/bar.md"
printf 'plain file\n' >"$src/README.md"

# Excluded skill.
mkdir -p "$src/schedule-session"
printf '%s\n' '---' 'name: schedule-session' '---' >"$src/schedule-session/SKILL.md"

# b. Legacy dotlink symlink pointing into src/ (must migrate to real copy).
mkdir -p "$src/migrated"
printf 'migrated skill\n' >"$src/migrated/SKILL.md"
printf 'migrated extra\n' >"$src/migrated/extra.md"
ln -s "$src/migrated" "$dst/migrated"

# b (foreign). Symlinks pointing outside src/ (must be skipped, never clobbered).
mkdir -p "$src/foreign-link" "$src/prefix-trap"
printf 'source foreign-link\n' >"$src/foreign-link/SKILL.md"
printf 'source prefix-trap\n' >"$src/prefix-trap/SKILL.md"
ln -s "$outside/foreign-link" "$dst/foreign-link"
ln -s "$src_other/prefix-trap" "$dst/prefix-trap"
ln -s "$outside/user-link" "$dst/user-link"
ln -s "$outside/does-not-exist" "$dst/broken-user-link"

# c. Previously generated real dir with marker (must rebuild and drop removed files).
mkdir -p "$src/rebuild" "$dst/rebuild"
printf 'updated body\n' >"$src/rebuild/SKILL.md"
printf 'current extra\n' >"$src/rebuild/current.md"
printf 'generated-by: dotrc-agy-skills-sync\n' >"$dst/rebuild/$AGY_SKILLS_GENERATED_MARKER"
printf 'old body\n' >"$dst/rebuild/SKILL.md"
printf 'obsolete\n' >"$dst/rebuild/obsolete.md"

# d. Hand-placed real directory (no marker) and regular file (must be skipped).
mkdir -p "$src/hand-dir" "$src/hand-file" "$dst/hand-dir" "$dst/custom-skill"
printf 'source hand-dir\n' >"$src/hand-dir/SKILL.md"
printf 'source hand-file\n' >"$src/hand-file/SKILL.md"
printf 'user hand-dir\n' >"$dst/hand-dir/SKILL.md"
printf 'user hand-file\n' >"$dst/hand-file"
printf 'user custom\n' >"$dst/custom-skill/SKILL.md"
printf 'user notes\n' >"$dst/notes.txt"

# Skill containing internal symlinks (file symlink and directory symlink).
mkdir -p "$src/with-links"
printf 'with-links skill\n' >"$src/with-links/SKILL.md"
ln -s "$outside/shared.md" "$src/with-links/ref.md"
ln -s "$outside/shared-dir" "$src/with-links/refdir"

# Prune targets: stale generated dir, dangling legacy symlink, excluded legacy symlink.
mkdir -p "$dst/stale-gen"
printf 'generated-by: dotrc-agy-skills-sync\n' >"$dst/stale-gen/$AGY_SKILLS_GENERATED_MARKER"
printf 'stale\n' >"$dst/stale-gen/SKILL.md"
ln -s "$src/deleted-skill" "$dst/stale-dangling"
ln -s "$src/schedule-session" "$dst/schedule-session"
# Non-target symlink pointing at src itself (not strictly under src/).
ln -s "$src/." "$dst/src-self-link"

agy_sync_skills "$src" "$dst" 2>"$tmp/err"; rc=$?
check "agy_sync_skills exits 0 on valid source tree" \
  "$(if [ "$rc" -eq 0 ]; then echo 0; else echo 1; fi)"

# Case a checks.
check "absent skill is copied recursively with marker, accompanying files, and execute bit" \
  "$(if [ -d "$dst/basic" ] && [ ! -L "$dst/basic" ] \
       && [ -f "$dst/basic/$AGY_SKILLS_GENERATED_MARKER" ] && [ ! -L "$dst/basic/$AGY_SKILLS_GENERATED_MARKER" ] \
       && [ -f "$dst/basic/SKILL.md" ] && [ ! -L "$dst/basic/SKILL.md" ] \
       && [ "$(cat "$dst/basic/helper.md")" = 'helper content' ] \
       && [ "$(cat "$dst/basic/sub/nested.json")" = '{"ok":true}' ] \
       && [ -x "$dst/basic/run.sh" ]
     then echo 0; else echo 1; fi)"

check "directories without SKILL.md and plain files in src are ignored" \
  "$(if [ ! -e "$dst/synced" ] && [ ! -e "$dst/.trash" ] && [ ! -e "$dst/README.md" ]
     then echo 0; else echo 1; fi)"

# Case b checks.
check "legacy symlink into src is migrated to a real copied directory with marker" \
  "$(if [ -d "$dst/migrated" ] && [ ! -L "$dst/migrated" ] \
       && [ -f "$dst/migrated/$AGY_SKILLS_GENERATED_MARKER" ] \
       && [ "$(cat "$dst/migrated/SKILL.md")" = 'migrated skill' ] \
       && [ "$(cat "$dst/migrated/extra.md")" = 'migrated extra' ]
     then echo 0; else echo 1; fi)"

check "foreign symlinks (including prefix-colliding path) are preserved and reported" \
  "$(if [ -L "$dst/foreign-link" ] && [ "$(readlink "$dst/foreign-link")" = "$outside/foreign-link" ] \
       && [ -L "$dst/prefix-trap" ] && [ "$(readlink "$dst/prefix-trap")" = "$src_other/prefix-trap" ] \
       && grep -qF 'foreign-link' "$tmp/err" \
       && grep -qF 'prefix-trap' "$tmp/err"
     then echo 0; else echo 1; fi)"

# Case c checks.
check "marker-carrying directory is rebuilt so updated files appear and deleted files vanish" \
  "$(if [ -d "$dst/rebuild" ] && [ ! -L "$dst/rebuild" ] \
       && [ -f "$dst/rebuild/$AGY_SKILLS_GENERATED_MARKER" ] \
       && [ "$(cat "$dst/rebuild/SKILL.md")" = 'updated body' ] \
       && [ "$(cat "$dst/rebuild/current.md")" = 'current extra' ] \
       && [ ! -e "$dst/rebuild/obsolete.md" ]
     then echo 0; else echo 1; fi)"

# Case d checks.
check "hand-placed real directory and regular file are untouched and reported" \
  "$(if [ -d "$dst/hand-dir" ] && [ ! -L "$dst/hand-dir" ] \
       && [ ! -e "$dst/hand-dir/$AGY_SKILLS_GENERATED_MARKER" ] \
       && [ "$(cat "$dst/hand-dir/SKILL.md")" = 'user hand-dir' ] \
       && [ -f "$dst/hand-file" ] && [ ! -L "$dst/hand-file" ] \
       && [ "$(cat "$dst/hand-file")" = 'user hand-file' ] \
       && grep -qF 'hand-dir' "$tmp/err" \
       && grep -qF 'hand-file' "$tmp/err"
     then echo 0; else echo 1; fi)"

# Internal symlink dereferencing.
with_links_symlinks="$(find "$dst/with-links" -type l)"
check "symlinks inside source skill directory are dereferenced into real files and directories" \
  "$(if [ -z "$with_links_symlinks" ] \
       && [ -f "$dst/with-links/ref.md" ] && [ "$(cat "$dst/with-links/ref.md")" = 'shared file body' ] \
       && [ -d "$dst/with-links/refdir" ] && [ "$(cat "$dst/with-links/refdir/item.txt")" = 'shared dir item' ]
     then echo 0; else echo 1; fi)"

# Prune and exclusion checks.
check "schedule-session is excluded and its legacy symlink is pruned" \
  "$(if [ ! -e "$dst/schedule-session" ] && [ ! -L "$dst/schedule-session" ]
     then echo 0; else echo 1; fi)"

check "stale generated directory and dangling legacy symlink are pruned" \
  "$(if [ ! -e "$dst/stale-gen" ] && [ ! -e "$dst/stale-dangling" ] && [ ! -L "$dst/stale-dangling" ]
     then echo 0; else echo 1; fi)"

check "unrelated hand-placed dirs, files, foreign symlinks, and src-self symlink are untouched by prune" \
  "$(if [ "$(cat "$dst/custom-skill/SKILL.md")" = 'user custom' ] \
       && [ "$(cat "$dst/notes.txt")" = 'user notes' ] \
       && [ -L "$dst/user-link" ] && [ "$(readlink "$dst/user-link")" = "$outside/user-link" ] \
       && [ -L "$dst/broken-user-link" ] && [ "$(readlink "$dst/broken-user-link")" = "$outside/does-not-exist" ] \
       && [ -L "$dst/src-self-link" ]
     then echo 0; else echo 1; fi)"

# Re-run idempotency and copy-failure safety (broken symlink in source skill).
fail_src="$tmp/fail-src"
fail_dst="$tmp/fail-dst"
mkdir -p "$fail_src/good" "$fail_src/broken" "$fail_dst/broken"
printf 'good skill\n' >"$fail_src/good/SKILL.md"
printf 'new broken\n' >"$fail_src/broken/SKILL.md"
ln -s "$tmp/no-such-target" "$fail_src/broken/bad-link"
printf 'generated-by: dotrc-agy-skills-sync\n' >"$fail_dst/broken/$AGY_SKILLS_GENERATED_MARKER"
printf 'previous working copy\n' >"$fail_dst/broken/SKILL.md"

agy_sync_skills "$fail_src" "$fail_dst" 2>"$tmp/fail.err"; rc_fail=$?
leftover_tmp="$(find "$fail_dst" -maxdepth 1 -name '.*.tmp.*')"
check "copy failure preserves previous generated skill, cleans up temp dir, syncs others, and returns non-zero" \
  "$(if [ "$rc_fail" -ne 0 ] \
       && [ -z "$leftover_tmp" ] \
       && [ "$(cat "$fail_dst/broken/SKILL.md")" = 'previous working copy' ] \
       && [ -f "$fail_dst/good/SKILL.md" ] \
       && grep -qF 'failed to copy' "$tmp/fail.err"
     then echo 0; else echo 1; fi)"

# Real tree smoke test: every non-excluded skill under dot/claude/skills copies with no symlinks.
real_dst="$tmp/real-dst"
agy_sync_skills "$here/../dot/claude/skills" "$real_dst" 2>"$tmp/real.err"; rc_real=$?
real_links="$(find "$real_dst" -type l)"
check "every real skill under dot/claude/skills syncs as real files with accompanying files and zero symlinks" \
  "$(if [ "$rc_real" -eq 0 ] \
       && [ -z "$real_links" ] \
       && [ -f "$real_dst/pr-review-loop/SKILL.md" ] \
       && [ -f "$real_dst/pr-review-loop/reviewer-prompt.md" ] \
       && [ -f "$real_dst/pr-review-loop/fixer-prompt.md" ] \
       && [ -f "$real_dst/pr-review-loop/$AGY_SKILLS_GENERATED_MARKER" ] \
       && [ -f "$real_dst/harness-from-feedback/evals/evals.json" ] \
       && [ -f "$real_dst/implement-and-review/SKILL.md" ] \
       && [ ! -e "$real_dst/schedule-session" ]
     then echo 0; else echo 1; fi)"

# Discrimination controls: mutate individual guards and verify each leak is caught.
mut_excl="$tmp/mut-excl.sh"
mut_deref="$tmp/mut-deref.sh"
mut_foreign="$tmp/mut-foreign.sh"
mut_marker="$tmp/mut-marker.sh"
mut_bad=0
mutate_file "$lib" "$mut_excl" 's|agy_skill_is_excluded "\$src_entry" && continue|:|' || { echo "  mut-excl: $mutate_err"; mut_bad=1; }
mutate_file "$lib" "$mut_deref" 's|cp -RLp --|cp -RPp --|' || { echo "  mut-deref: $mutate_err"; mut_bad=1; }
mutate_file "$lib" "$mut_foreign" 's|if ! agy_skill_link_under_src "\$dst" "\$src_real"; then|if false; then|' || { echo "  mut-foreign: $mutate_err"; mut_bad=1; }
mutate_file "$lib" "$mut_marker" 's|elif \[ -e "\$dst" \] && ! agy_skill_has_marker "\$dst"; then|elif false; then|' || { echo "  mut-marker: $mutate_err"; mut_bad=1; }
check "all discrimination mutants really differ from lib" "$mut_bad"

mut_dst1="$tmp/mut-dst1"
bash -c '. "$1"; agy_sync_skills "$2" "$3"' _ "$mut_excl" "$src" "$mut_dst1" 2>/dev/null
check "control: without exclusion check, schedule-session is synced" \
  "$(if [ -f "$mut_dst1/schedule-session/SKILL.md" ]; then echo 0; else echo 1; fi)"

mut_dst2="$tmp/mut-dst2"
bash -c '. "$1"; agy_sync_skills "$2" "$3"' _ "$mut_deref" "$src" "$mut_dst2" 2>/dev/null
check "control: without -L dereference, symlinks remain in destination" \
  "$(if [ -n "$(find "$mut_dst2/with-links" -type l)" ]; then echo 0; else echo 1; fi)"

mut_dst3="$tmp/mut-dst3"
mkdir -p "$mut_dst3"
ln -s "$outside/foreign-link" "$mut_dst3/foreign-link"
bash -c '. "$1"; agy_sync_skills "$2" "$3"' _ "$mut_foreign" "$src" "$mut_dst3" 2>/dev/null
check "control: without foreign-symlink guard, foreign symlink is replaced" \
  "$(if [ ! -L "$mut_dst3/foreign-link" ] && [ -d "$mut_dst3/foreign-link" ]; then echo 0; else echo 1; fi)"

mut_dst4="$tmp/mut-dst4"
mkdir -p "$mut_dst4/hand-dir"
printf 'user hand-dir\n' >"$mut_dst4/hand-dir/SKILL.md"
bash -c '. "$1"; agy_sync_skills "$2" "$3"' _ "$mut_marker" "$src" "$mut_dst4" 2>/dev/null
check "control: without marker guard, hand-placed directory is overwritten" \
  "$(if [ "$(cat "$mut_dst4/hand-dir/SKILL.md")" = 'source hand-dir' ]; then echo 0; else echo 1; fi)"

exit "$fail"
