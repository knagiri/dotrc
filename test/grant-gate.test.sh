#!/usr/bin/env bash
# Tests for bin/lib/grant-gate.sh (gg_scan), called directly: a diff that changes a
# settings file, the frontmatter of a SKILL.md / agent / command definition or a
# symlink must yield a reason, a harmless one none, and what cannot be judged must
# fail closed (a reason). The callers' own reading of the range (base tip, compare,
# percent-encoded contents) is tested with them: test/gh-request-approval.test.sh and
# test/approve-agent-pr.test.sh.
# gg_fetch_file is defined here and reads fixture files; nothing reaches gh or the
# network. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
libdir="$here/../bin/lib"
fail=0
EXPECTED=""  # the expected file count handed to gg_scan; empty: the fixture diff's file blocks
GG_BASE_OID=""  # the base oid handed to gg_scan; empty: $BASE

work="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$work"' EXIT
mkdir -p "$work/scratch"

BASE=1111111111111111111111111111111111111111
HEAD=2222222222222222222222222222222222222222

# ---- fixtures ---------------------------------------------------------------
fix="$work/fix"
mkfix() {  # mkfix <name>; diff on stdin
  mkdir -p "$fix/$1/files/$BASE" "$fix/$1/files/$HEAD"
  cat >"$fix/$1/diff"
}
put() {  # put <fixture> <sha> <path>; content on stdin
  mkdir -p "$(dirname "$fix/$1/files/$2/$3")"
  cat >"$fix/$1/files/$2/$3"
}
skill=dot/claude/skills/foo/SKILL.md

mkfix settings <<'EOF'
diff --git a/dot/claude/settings.json b/dot/claude/settings.json
index 1111111..2222222 100644
--- a/dot/claude/settings.json
+++ b/dot/claude/settings.json
@@ -3,1 +3,2 @@
     "allow": [
+      "Bash(curl *)",
EOF

mkfix allowed_tools <<EOF
diff --git a/$skill b/$skill
index 1111111..2222222 100644
--- a/$skill
+++ b/$skill
@@ -2,4 +2,4 @@
 name: foo
 description: use when foo
-allowed-tools: Read
+allowed-tools: Read, Bash
 ---
EOF
printf -- '---\nname: foo\ndescription: use when foo\nallowed-tools: Read\n---\n\n# foo\n' \
  | put allowed_tools "$BASE" "$skill"
printf -- '---\nname: foo\ndescription: use when foo\nallowed-tools: Read, Bash\n---\n\n# foo\n' \
  | put allowed_tools "$HEAD" "$skill"

mkfix new_skill <<EOF
diff --git a/$skill b/$skill
new file mode 100644
index 0000000..2222222
--- /dev/null
+++ b/$skill
@@ -0,0 +1,5 @@
+---
+name: foo
+allowed-tools: Bash
+---
+# foo
EOF
printf -- '---\nname: foo\nallowed-tools: Bash\n---\n# foo\n' | put new_skill "$HEAD" "$skill"

# The hunk starts at line 1 and its context includes the frontmatter, but the base and
# head frontmatter are equal, so it passes: the gate compares frontmatter, it does not
# go by where the hunk lies.
mkfix body_only <<EOF
diff --git a/$skill b/$skill
index 1111111..2222222 100644
--- a/$skill
+++ b/$skill
@@ -1,7 +1,7 @@
 ---
 name: foo
 allowed-tools: Read
 ---

 # foo
-old body
+new body
EOF
printf -- '---\nname: foo\nallowed-tools: Read\n---\n\n# foo\nold body\n' | put body_only "$BASE" "$skill"
printf -- '---\nname: foo\nallowed-tools: Read\n---\n\n# foo\nnew body\n' | put body_only "$HEAD" "$skill"

# A frontmatter file whose path has a space and '#' (neither is quoted by git in a
# diff header): the body-only change makes gg_scan fetch both sides.
encpath='dot/claude/skills/a b#c/SKILL.md'
mkfix enc_path <<EOF
diff --git a/$encpath b/$encpath
index 1111111..2222222 100644
--- a/$encpath
+++ b/$encpath
@@ -5,1 +5,1 @@
-old body
+new body
EOF
printf -- '---\nname: foo\n---\nold body\n' | put enc_path "$BASE" "$encpath"
printf -- '---\nname: foo\n---\nnew body\n' | put enc_path "$HEAD" "$encpath"

mkfix unrelated <<'EOF'
diff --git a/README.md b/README.md
index 1111111..2222222 100644
--- a/README.md
+++ b/README.md
@@ -1 +1 @@
-a
+b
EOF

mkfix agent <<'EOF'
diff --git a/dot/claude/agents/impl.md b/dot/claude/agents/impl.md
index 1111111..2222222 100644
--- a/dot/claude/agents/impl.md
+++ b/dot/claude/agents/impl.md
@@ -2,3 +2,3 @@
 name: impl
-tools: Read
+tools: Read, Bash
 ---
EOF
printf -- '---\nname: impl\ntools: Read\n---\nbody\n' | put agent "$BASE" dot/claude/agents/impl.md
printf -- '---\nname: impl\ntools: Read, Bash\n---\nbody\n' | put agent "$HEAD" dot/claude/agents/impl.md

mkfix empty </dev/null

# ---- fixtures for the cases a review round added ----------------------------
cmd=dot/claude/commands/x.md
mkfix cmd_fm <<EOF
diff --git a/$cmd b/$cmd
index 1111111..2222222 100644
--- a/$cmd
+++ b/$cmd
@@ -2,3 +2,3 @@
 description: x
-allowed-tools: Read
+allowed-tools: Read, Bash
 ---
EOF
printf -- '---\ndescription: x\nallowed-tools: Read\n---\nbody\n' | put cmd_fm "$BASE" "$cmd"
printf -- '---\ndescription: x\nallowed-tools: Read, Bash\n---\nbody\n' | put cmd_fm "$HEAD" "$cmd"

sub=dot/claude/agents/sub/x.md
mkfix agent_sub <<EOF
diff --git a/$sub b/$sub
index 1111111..2222222 100644
--- a/$sub
+++ b/$sub
@@ -2,3 +2,3 @@
 name: x
-tools: Read
+tools: Read, Bash
 ---
EOF
printf -- '---\nname: x\ntools: Read\n---\nbody\n' | put agent_sub "$BASE" "$sub"
printf -- '---\nname: x\ntools: Read, Bash\n---\nbody\n' | put agent_sub "$HEAD" "$sub"

# Frontmatter that does not open on line 1 cannot be read, so an in-place change
# cannot be compared: two empty extractions must not count as equal.
mkfix blank_first <<EOF
diff --git a/$skill b/$skill
index 1111111..2222222 100644
--- a/$skill
+++ b/$skill
@@ -3,1 +3,1 @@
-allowed-tools: Read
+allowed-tools: Read, Bash
EOF
printf -- '\n---\nallowed-tools: Read\n---\nbody\n' | put blank_first "$BASE" "$skill"
printf -- '\n---\nallowed-tools: Read, Bash\n---\nbody\n' | put blank_first "$HEAD" "$skill"

# A symlink swapped in for a SKILL.md: both sides read as the same frontmatter, so only
# the mode (120000) can stop it.
mkfix symlink_mode <<EOF
diff --git a/$skill b/$skill
old mode 100644
new mode 120000
EOF
mkfix symlink_index <<EOF
diff --git a/$skill b/$skill
index 1111111..2222222 120000
--- a/$skill
+++ b/$skill
@@ -1,1 +1,1 @@
-a
+b
EOF
for n in symlink_mode symlink_index; do
  printf -- '---\nname: foo\n---\nbody\n' | put $n "$BASE" "$skill"
  printf -- '---\nname: foo\n---\nbody\n' | put $n "$HEAD" "$skill"
done

# A symlink whose path matches no frontmatter file name: only the mode can stop it. A link
# named like a skill directory exposes every SKILL.md under its target.
mkfix symlink_other <<'EOF2'
diff --git a/dot/claude/skills/newlink b/dot/claude/skills/newlink
new file mode 120000
index 0000000..2222222
--- /dev/null
+++ b/dot/claude/skills/newlink
@@ -0,0 +1 @@
+../../../elsewhere/skills
\ No newline at end of file
EOF2
mkfix symlink_other_idx <<'EOF2'
diff --git a/dot/claude/agents/dirlink b/dot/claude/agents/dirlink
index 1111111..2222222 120000
--- a/dot/claude/agents/dirlink
+++ b/dot/claude/agents/dirlink
@@ -1 +1 @@
-old
+new
EOF2

# A grant change first and a harmless file last: the first block must be flushed when the
# second header starts.
mkfix multi <<'EOF'
diff --git a/dot/claude/settings.json b/dot/claude/settings.json
index 1111111..2222222 100644
--- a/dot/claude/settings.json
+++ b/dot/claude/settings.json
@@ -3,1 +3,2 @@
     "allow": [
+      "Bash(curl *)",
diff --git a/README.md b/README.md
index 1111111..2222222 100644
--- a/README.md
+++ b/README.md
@@ -1 +1 @@
-a
+b
EOF

# 100% similarity renames and a copy have no ---/+++ lines: only rename/copy from/to.
mkfix rename_settings <<'EOF'
diff --git a/old.md b/dot/claude/settings.json
similarity index 100%
rename from old.md
rename to dot/claude/settings.json
EOF
mkfix rename_skill <<EOF
diff --git a/old.md b/$skill
similarity index 100%
rename from old.md
rename to $skill
EOF
mkfix copy_skill <<EOF
diff --git a/dot/claude/skills/bar/SKILL.md b/$skill
similarity index 100%
copy from dot/claude/skills/bar/SKILL.md
copy to $skill
EOF

# In place, but the head side of the file cannot be fetched.
mkfix head_404 <<EOF
diff --git a/$skill b/$skill
index 1111111..2222222 100644
--- a/$skill
+++ b/$skill
@@ -5,1 +5,1 @@
-old body
+new body
EOF
printf -- '---\nname: foo\n---\nold body\n' | put head_404 "$BASE" "$skill"

mkdiff_for() {  # mkdiff_for <fixture> <path>: a one-line change of <path>
  mkfix "$1" <<EOF
diff --git a/$2 b/$2
index 1111111..2222222 100644
--- a/$2
+++ b/$2
@@ -1 +1 @@
-a
+b
EOF
}
mkdiff_for settings_local dot/claude/settings.local.json
mkdiff_for settings_managed etc/managed-settings.json
mkdiff_for mysettings dot/mysettings.json

# A body of about 2.8MB: awk stops at the closing `---`, so a pipe into it is hit by SIGPIPE
# once the unread rest no longer fits in the pipe buffer plus awk's own read-ahead (roughly
# 300KB with mawk 1.3.4 on Linux's default 64KB pipe; near the threshold the outcome is
# timing-dependent, and the threshold varies with the pipe capacity and the awk). The size is
# about 10x that, so awks with a larger read-ahead should still be hit.
mkfix big_body <<EOF
diff --git a/$skill b/$skill
index 1111111..2222222 100644
--- a/$skill
+++ b/$skill
@@ -9999,1 +9999,1 @@
-old
+new
EOF
for s in "$BASE:old" "$HEAD:new"; do
  { printf -- '---\nname: foo\nallowed-tools: Read\n---\n'
    yes 'body line xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx' | head -n 60000
    echo "${s#*:}"; } | put big_body "${s%%:*}" "$skill"
done
[ "$(wc -c <"$fix/big_body/files/$BASE/$skill")" -gt 2000000 ] || { echo "FAIL: big_body fixture is too small"; fail=1; }

mkfix deleted_skill <<EOF
diff --git a/$skill b/$skill
deleted file mode 100644
index 1111111..0000000
--- a/$skill
+++ /dev/null
@@ -1,4 +0,0 @@
----
-name: foo
----
-body
EOF
printf -- '---\nname: foo\n---\nbody\n' | put deleted_skill "$BASE" "$skill"

mkfix mode_settings <<'EOF'
diff --git a/dot/claude/settings.json b/dot/claude/settings.json
old mode 100644
new mode 100755
EOF
mkfix mode_readme <<'EOF'
diff --git a/README.md b/README.md
old mode 100644
new mode 100755
EOF
mkfix binary <<'EOF'
diff --git a/img.png b/img.png
index 1111111..2222222 100644
Binary files a/img.png and b/img.png differ
EOF
mkfix quoted <<'EOF'
diff --git a/a.md "b/sub/q\303\266.md"
similarity index 100%
rename from a.md
rename to "sub/q\303\266.md"
EOF
mkfix weird_line <<'EOF'
diff --git a/README.md b/README.md
index 1111111..2222222 100644
--- weird/README.md
+++ b/README.md
@@ -1 +1 @@
-a
+b
EOF
mkfix preamble <<'EOF'
some text before the first header
diff --git a/README.md b/README.md
index 1111111..2222222 100644
--- a/README.md
+++ b/README.md
@@ -1 +1 @@
-a
+b
EOF
# Removing a line `-- a/...` shows up in the diff as `--- a/...`, inside a hunk.
mkfix hunk_dash <<'EOF'
diff --git a/README.md b/README.md
index 1111111..2222222 100644
--- a/README.md
+++ b/README.md
@@ -1,2 +1,1 @@
-keep
--- a/dot/claude/settings.json
EOF

# Names in another case: on a case-insensitive file system they are the files
# Claude Code reads.
mkfix case_settings <<'EOF'
diff --git a/dot/claude/Settings.JSON b/dot/claude/Settings.JSON
index 1111111..2222222 100644
--- a/dot/claude/Settings.JSON
+++ b/dot/claude/Settings.JSON
@@ -1 +1 @@
-{}
+{"permissions":{"allow":["Bash(curl *)"]}}
EOF
mkfix case_agent <<'EOF'
diff --git a/dot/claude/Agents/impl.md b/dot/claude/Agents/impl.md
new file mode 100644
index 0000000..2222222
--- /dev/null
+++ b/dot/claude/Agents/impl.md
@@ -0,0 +1,3 @@
+---
+tools: Bash
+---
EOF
mkfix case_cmd <<'EOF'
diff --git a/dot/Claude/Commands/x.md b/dot/Claude/Commands/x.md
new file mode 100644
index 0000000..2222222
--- /dev/null
+++ b/dot/Claude/Commands/x.md
@@ -0,0 +1,3 @@
+---
+allowed-tools: Bash
+---
EOF

# ---- runner -----------------------------------------------------------------
# run <libdir> <fixture>: gg_scan over the fixture's diff with the lib in <libdir>,
# under the callers' set -euo pipefail. Sets rc (the child bash's status: non-0 means
# errexit tripped inside gg_scan) and out (gg_reasons, one per line). Each
# gg_fetch_file call is appended to $work/fetches as "<path> <sha>".
# gg_scan runs as a bare statement in a child bash: a subshell would inherit
# "errexit ignored" from the `if` / `||` / `!` context the checks run in, and its
# set -e would do nothing (same reason as gg_reasons_of).
run() {
  local f="$fix/$2" exp
  exp="${EXPECTED:-$(grep -c '^diff --git ' "$f/diff")}"
  : >"$work/fetches"
  rc=0
  out="$(bash -c 'set -euo pipefail
    lib="$1" f="$2" work="$3" base="$4" head="$5" exp="$6"
    # shellcheck source=bin/lib/grant-gate.sh
    . "$lib/grant-gate.sh"
    gg_fetch_file() {
      echo "$1 $2" >>"$work/fetches"
      [ -f "$f/files/$2/$1" ] || { echo "gh: Not Found (HTTP 404)" >&2; return 1; }
      cat "$f/files/$2/$1"
    }
    # shellcheck disable=SC2034  # read by gg_scan
    gg_subject="#42"
    gg_scan "$f/diff" "$base" "$head" "$exp" "$work/scratch"
    # shellcheck disable=SC2154  # gg_reasons is set by gg_scan
    printf "%s\n" ${gg_reasons[@]+"${gg_reasons[@]}"}' \
    _ "$1" "$f" "$work" "${GG_BASE_OID:-$BASE}" "$HEAD" "$exp" 2>"$work/stderr")" || rc=$?
}

# stopped <libdir> <fixture> <text expected in a reason>
stopped() {
  run "$1" "$2"
  [ "$rc" -eq 0 ] && [ -n "$out" ] && grep -qF -- "$3" <<<"$out"
}
# passed <libdir> <fixture>: no reason
passed() {
  run "$1" "$2"
  [ "$rc" -eq 0 ] && [ -z "$out" ]
}
# Stops, whatever the reason: for the mutants that remove every guard of one case.
stops() { run "$1" "$2"; [ "$rc" -eq 0 ] && [ -n "$out" ]; }

check_settings()      { stopped "$1" settings dot/claude/settings.json; }
check_allowed_tools() { stopped "$1" allowed_tools "$skill: frontmatter changed"; }
check_new_skill()     { stopped "$1" new_skill "$skill: new file"; }
check_new_skill_stops() { stops "$1" new_skill; }
check_body_only()     { passed "$1" body_only; }
check_unrelated()     { passed "$1" unrelated; }
check_agent()         { stopped "$1" agent "dot/claude/agents/impl.md: frontmatter changed"; }
check_empty()         { stopped "$1" empty "has no file"; }
check_cmd_fm()        { stopped "$1" cmd_fm "$cmd: frontmatter changed"; }
check_agent_sub()     { stopped "$1" agent_sub "$sub: frontmatter changed"; }
check_blank_first()   { stopped "$1" blank_first "frontmatter could not be compared"; }
check_symlink() {
  stopped "$1" symlink_mode "symlink (mode 120000)" && stopped "$1" symlink_index "symlink (mode 120000)"
}
check_symlink_other() {
  stopped "$1" symlink_other "dot/claude/skills/newlink" && stopped "$1" symlink_other_idx "dot/claude/agents/dirlink"
}
check_multi()         { stopped "$1" multi dot/claude/settings.json; }
check_rename_settings() { stopped "$1" rename_settings "dot/claude/settings.json: settings file"; }
check_rename_skill()  { stopped "$1" rename_skill "renamed / copied file with frontmatter"; }
check_copy_skill()    { stopped "$1" copy_skill "renamed / copied file with frontmatter"; }
check_head_404()      { stopped "$1" head_404 "frontmatter could not be compared"; }
check_settings_names() {
  stopped "$1" settings_local settings.local.json && stopped "$1" settings_managed managed-settings.json \
    && passed "$1" mysettings
}
check_case_settings() { stopped "$1" case_settings "dot/claude/Settings.JSON: settings file"; }
check_case_agent()    { stopped "$1" case_agent "dot/claude/Agents/impl.md: new file with frontmatter"; }
check_case_cmd()      { stopped "$1" case_cmd "dot/Claude/Commands/x.md: new file with frontmatter"; }
check_big_body()      { passed "$1" big_body; }
check_deleted_skill() { stopped "$1" deleted_skill "$skill: deleted file with frontmatter"; }
check_deleted_skill_stops() { stops "$1" deleted_skill; }
check_mode_settings() { stopped "$1" mode_settings "dot/claude/settings.json: settings file"; }
check_mode_readme()   { passed "$1" mode_readme; }
check_binary()        { passed "$1" binary; }
check_quoted()        { stopped "$1" quoted "quoted path"; }
check_weird_line()    { stopped "$1" weird_line "unparseable diff line"; }
check_preamble()      { stopped "$1" preamble "text before the first file header"; }
check_hunk_dash()     { passed "$1" hunk_dash; }
# The base side's frontmatter is read at the <base-oid> given, the head side's at the head.
# The fixture has the base side only under $TIP, so a read anywhere else fails the compare.
TIP=3333333333333333333333333333333333333333
cp -R "$fix/allowed_tools" "$fix/moved_base"
mv "$fix/moved_base/files/$BASE" "$fix/moved_base/files/$TIP"
check_base_oid() {
  GG_BASE_OID="$TIP"; stopped "$1" moved_base "$skill: frontmatter changed" \
    && grep -qxF "$skill $TIP" "$work/fetches" && grep -qxF "$skill $HEAD" "$work/fetches"
  local r=$?; GG_BASE_OID=""; return $r
}
# The diff lacks a file the caller says the range changes (a truncated diff): the count must stop it.
check_truncated() {
  EXPECTED=2; stopped "$1" unrelated "may be truncated"
  local r=$?; EXPECTED=""; return $r
}
check_changed_300() {
  EXPECTED=300; stopped "$1" unrelated "300 or more"
  local r=$?; EXPECTED=""; return $r
}
# A path with a space and '#' (neither is quoted by git in a diff header) reaches
# gg_fetch_file as it is, for both sides; encoding it is the caller's.
check_enc_path() {
  passed "$1" enc_path \
    && grep -qxF "dot/claude/skills/a b#c/SKILL.md $BASE" "$work/fetches" \
    && grep -qxF "dot/claude/skills/a b#c/SKILL.md $HEAD" "$work/fetches"
}
# gg_scan's own argument checks, called directly (a bad argument becomes a reason).
gg_reasons_of() {  # gg_reasons_of <lib> <gg_scan args...> -> the reasons, one per line
  # <lib> is the real lib or a mutant's copy, so the path is not constant.
  # gg_scan is a bare statement under set -e, as in its caller. That needs a child
  # bash: a subshell inherits "errexit ignored" from any `if` / `||` / `!` context
  # around the call (the checks run inside `if`), so set -e in it would do nothing.
  # A nonzero status of the child becomes an "rc=<n>" line.
  local out rc=0
  out="$(bash -c 'set -euo pipefail; . "$1"; shift; gg_fetch_file() { return 1; }
    gg_scan "$@" 2>&1
    printf "%s\n" ${gg_reasons[@]+"${gg_reasons[@]}"}' _ "$@")" || rc=$?
  [ "$rc" -eq 0 ] || out="rc=$rc"
  printf '%s\n' "$out"
}
check_gg_args() {
  local lib="$1/grant-gate.sh" good="$fix/unrelated/diff" r r1
  local nonhex; nonhex="$(printf '%040d' 0 | tr 0 g)"
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" 1 "$work")"; [ -z "$r" ] || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" 1 "$work" extra)"; grep -qF 'expected 5 arguments' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD")"; grep -qF 'expected 5 arguments' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "${BASE:0:39}" "$HEAD" 1 "$work")"; grep -qF 'must be 40-hex' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$nonhex" "$HEAD" 1 "$work")"; grep -qF 'must be 40-hex' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$nonhex" 1 "$work")"; grep -qF 'must be 40-hex' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" x "$work")"; grep -qF 'not a number' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" null "$work")"; grep -qF 'not a number' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" 1 "$work/nonexistent")"; grep -qF 'scratch dir is not a writable directory' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" 1 "$good")"; grep -qF 'scratch dir is not a writable directory' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$work/nodiff" "$BASE" "$HEAD" 1 "$work")"; grep -qF 'could not read the diff file' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$work" "$BASE" "$HEAD" 1 "$work")"; grep -qF 'could not read the diff file' <<<"$r" || return 1
  # permission cases, skipped where chmod changes nothing (root)
  mkdir -p "$work/ro"; chmod 500 "$work/ro"; cp "$good" "$work/unreadable"; chmod 000 "$work/unreadable"
  if [ -w "$work/ro" ] || [ -r "$work/unreadable" ]; then
    echo "skip: chmod does not restrict access here (running as root?); the permission cases of gg_scan are not run"
  else
    r1="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" 1 "$work/ro")"
    r="$(gg_reasons_of "$lib" "$work/unreadable" "$BASE" "$HEAD" 1 "$work")"
    chmod 700 "$work/ro"; chmod 600 "$work/unreadable"
    grep -qF 'scratch dir is not a writable directory' <<<"$r1" && grep -qF 'could not read the diff file' <<<"$r" || return 1
  fi
  chmod 700 "$work/ro" 2>/dev/null; chmod 600 "$work/unreadable" 2>/dev/null
  return 0
}

for c in settings allowed_tools new_skill body_only unrelated agent empty \
  cmd_fm agent_sub blank_first symlink symlink_other multi rename_settings rename_skill copy_skill head_404 \
  settings_names case_settings case_agent case_cmd big_body deleted_skill mode_settings mode_readme binary quoted weird_line \
  preamble hunk_dash enc_path gg_args base_oid truncated changed_300; do
  if "check_$c" "$libdir"; then echo "ok: grant-gate: $c"
  else echo "FAIL: grant-gate: $c rc=$rc out=$out stderr=$(head -c 300 "$work/stderr")"; fail=1; fi
done

# ---- discrimination (evidence-over-guesswork §4) ----------------------------
# Each condition of the lib is broken one at a time and the fixture covering it
# must fail. mutate_file (test/lib/mutate.sh) refuses a sed that failed, matched
# nothing or emptied the file. The whole lib dir is copied.
mutant() {  # mutant <name> <check fn> <sed expression>...
  local name="$1" check="$2" d="$work/mutant-$1" target=grant-gate.sh; shift 2
  local args=() e
  for e in "$@"; do args+=(-e "$e"); done
  rm -rf "$d"; mkdir -p "$d"; cp -a "$libdir/." "$d/"
  if ! mutate_file "$libdir/$target" "$d/$target" "${args[@]}"; then
    echo "FAIL: mutant '$name': $mutate_err"; fail=1
  elif ! bash -n "$d/$target" 2>/dev/null; then
    echo "FAIL: mutant '$name' does not parse; it would be caught for the wrong reason"; fail=1
  elif ! "$check" "$d"; then echo "ok: mutant '$name' is caught by $check"
  else echo "FAIL: mutant '$name' still passes $check"; fail=1; fi
}
mutant nosettings check_settings 's/^gg_is_settings() { .*/gg_is_settings() { false; }/'
mutant nofmfile check_allowed_tools 's/^  \[\[ "\${p##\*\/}" == skill.md \]\] && return 0/  false/'
# names matched as written instead of case-insensitively
mutant nocase_settings check_case_settings 's/\[\[ "\${b,,}" =~ /[[ "$b" =~ /'
mutant nocase_fm check_case_agent 's/^  local p="\${1,,}"$/  local p="$1"/'
mutant nocase_fm_cmd check_case_cmd 's/^  local p="\${1,,}"$/  local p="$1"/'
mutant nofmfile_agent check_agent 's#^  \[\[ "\$p" =~ (^|/)agents/\.+\\\.md\$ \]\] && return 0#  :#'
mutant nocompare check_allowed_tools 's/\[ "\$fb" = "\$fh" \] ||/true ||/'
# Extraction that finds nothing and still succeeds (two edits: awk's exit 3 on a file
# without frontmatter would otherwise stop it for another reason).
mutant nofmextract check_allowed_tools 's/^    NR == 1 { l = \$0;/    NR == 1 { exit 0; l = $0;/' \
  's/END { if (!open) exit 3; if (!closed) exit 2 }/END { }/'
# gg_scan's argument checks, each replaced by a no-op (a check split over two lines
# keeps its second line, which then runs after `true ||`)
# a command failing inside gg_scan must reach the caller's set -e (check_gg_args runs gg_scan bare)
mutant gg_scan_fails check_gg_args 's/^  gg_reasons=()$/  false; gg_reasons=()/'
# the same for a failure deep in the scan, seen through the fixture runner
mutant gg_scan_fails_fixture check_unrelated 's/^  \[ -n "\$gg_f_hdr" \] || return 0$/  false; [ -n "$gg_f_hdr" ] || return 0/'
mutant noargcount check_gg_args 's/^  if \[ \$# -ne 5 \]; then/  if false; then/'
mutant nobasehex check_gg_args 's/\[\[ "\$gg_base" =~ \^\[0-9a-f\]{40}\$ \&\& /[[ /'
mutant noheadhex check_gg_args 's/ \&\& "\$gg_head" =~ \^\[0-9a-f\]{40}\$ \]\]/ ]]/'
mutant noexpectednum check_gg_args 's/^  \[\[ "\$gg_expected" =~ \^\[0-9\]+\$ \]\] \\$/  true \\/'
mutant noscratchcheck check_gg_args 's/^  \[ -d "\$gg_scratch" \] && \[ -w "\$gg_scratch" \] \\$/  true \\/'
mutant noscratchw check_gg_args 's/ \&\& \[ -w "\$gg_scratch" \]//'
mutant nodiffcheck check_gg_args 's/^  \[ -f "\$gg_diff" \] && \[ -r "\$gg_diff" \] \\$/  true \\/'
mutant nodiffr check_gg_args 's/ \&\& \[ -r "\$gg_diff" \]//'
mutant noempty check_empty 's/^  \[ "\$gg_nfiles" -gt 0 \] ||/  true ||/'
# A new SKILL.md is stopped three ways: the created-file branch, the
# path-mismatch branch (the old path is empty) and the base-side fetch failing
# (fail closed). Breaking one leaves it stopped for another reason, which
# only the reason text tells apart; all three together must let it pass.
mutant nocreated check_new_skill \
  's/^  if \[ "\$gg_f_created" -eq 1 \] || \[ -z "\$old" \]; then/  if false; then/'
mutant nonewfile check_new_skill_stops \
  's/^  if \[ "\$gg_f_created" -eq 1 \] || \[ -z "\$old" \]; then/  if false; then/' \
  's/^  if \[ "\$gg_f_renamed" -eq 1 \] || \[ "\$old" != "\$new" \]; then/  if false; then/' \
  's/^    gg_reasons+=("\$new: frontmatter could not be compared/    true || gg_reasons+=("$new: frontmatter could not be compared/'

# ---- mutants for the cases a review round added -----------------------------
# `claude/commands` without the dot (this repo's dot/claude/ layout) and agents in a subdirectory.
mutant nocmd_nodot check_cmd_fm 's#\.?claude/commands#.claude/commands#'
mutant noagent_subdir check_agent_sub 's#agents/\.+\\\.md#agents/[^/]+\\.md#'
# Frontmatter not found must not read as "equal". Not-found is stopped twice in awk (no
# line 1 opener, then never closed), so both go.
mutant nofm_failclosed check_blank_first 's/END { if (!open) exit 3; if (!closed) exit 2 }/END { }/'
mutant nosymlink check_symlink 's/gg_reasons+=("symlink (mode 120000): \$gg_f_hdr") ;;/: ;;/'
mutant nosymlink_other check_symlink_other 's/gg_reasons+=("symlink (mode 120000): \$gg_f_hdr") ;;/: ;;/'
mutant noflush_on_header check_multi 's/^      gg_flush_file$/      :/'
mutant norename_to check_rename_settings 's/^      "rename to "\*) .*/      "rename to "*)       : ;;/'
mutant norename_to_skill check_rename_skill 's/^      "rename to "\*) .*/      "rename to "*)       : ;;/'
mutant nocopy_to check_copy_skill 's/^      "copy to "\*) .*/      "copy to "*)         : ;;/'
mutant nocompare_reason check_head_404 \
  's/^    gg_reasons+=("\$new: frontmatter could not be compared/    true || gg_reasons+=("$new: frontmatter could not be compared/'
mutant narrow_settings check_settings_names \
  's/^gg_is_settings() { .*/gg_is_settings() { [[ "${1##*\/}" =~ ^settings\\.json$ ]]; }/'
# The old shape, a pipe into awk, is hit by SIGPIPE on big_body (see the fixture's comment).
mutant pipe_into_awk check_big_body "s/gg_frontmatter <<<\"\\\$gg_c\"/printf '%s' \"\\\$gg_c\" | gg_frontmatter/"
mutant nodeleted check_deleted_skill \
  's/^  if \[ "\$gg_f_deleted" -eq 1 \] || \[ -z "\$new" \]; then/  if false; then/'
# A deleted file is stopped by the deleted branch, the path mismatch and the failing
# head-side fetch; only removing all three lets it pass.
mutant nodeleted_all check_deleted_skill_stops \
  's/^  if \[ "\$gg_f_deleted" -eq 1 \] || \[ -z "\$new" \]; then/  if false; then/' \
  's/^  if \[ "\$gg_f_renamed" -eq 1 \] || \[ "\$old" != "\$new" \]; then/  if false; then/' \
  's/^    gg_reasons+=("\$new: frontmatter could not be compared/    true || gg_reasons+=("$new: frontmatter could not be compared/'
mutant nohdr_recover check_mode_settings \
  's/^      \[ "\${rest:0:n} b\/\${rest:0:n}" = "\$rest" \] && old=/      false \&\& old=/'
mutant noquoted check_quoted 's/^  case "\$old\$new" in .*/  :/'
mutant nounparseable check_weird_line 's/^      "--- "\*|"+++ "\*) *gg_reasons+=.*/      "--- "*|"+++ "*)     : ;;/'
mutant nopreamble check_preamble 's/^    \[ -n "\$gg_f_hdr" \] || { gg_reasons+=.*/    :/'
mutant nohunk check_hunk_dash 's/^    \[ "\$gg_in_hunk" -eq 1 \] && continue/    :/'
mutant nocount check_truncated 's/^  \[ "\$gg_nfiles" -eq "\$gg_expected" \] *\\$/  true \\/'
mutant nocap300 check_changed_300 's/^  \[ "\$gg_expected" -lt 300 \] *\\$/  true \\/'
# The base side is read at the <base-oid> given (not at the head).
mutant base_at_head check_base_oid 's/gg_fm_at "\$old" "\$gg_base"/gg_fm_at "$old" "$gg_head"/'

exit "$fail"
