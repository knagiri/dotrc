#!/usr/bin/env bash
# Tests for the grant gate of bin/gh-automerge: a PR whose diff changes a
# settings file or the frontmatter of a SKILL.md / agent definition must not be
# merged (exit 5, nothing issued), and an unreadable diff must stop it too.
# gh and mise are PATH stubs; the gh stub never forwards to the real gh, and
# `pr merge` only appends its argv to a log. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
bindir="$here/../bin"
fail=0
RUN_ENV=()
RUN_ARGS=()  # extra arguments after the PR number (e.g. the head SHA)

work="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$work"' EXIT
stub="$work/stub"; mkdir -p "$stub"

BASE=1111111111111111111111111111111111111111
HEAD=2222222222222222222222222222222222222222

# gh stub. The PR is described by files under $GH_FIX:
#   diff            -- what `api repos/{owner}/{repo}/compare/<base>...<head>` prints with the diff
#                      media type (GH_DIFF_FAIL=1: print it, exit 1). Any other range is a 404,
#                      so a diff that is not taken between the tip and $GH_HEAD cannot be read;
#                      each compare endpoint is appended to $GH_API_LOG.
#   files/<sha>/<path> -- what `api repos/{owner}/{repo}/contents/<path>?ref=<sha>`
#                      returns; a missing file is a 404
# `pr view` prints what the wrapper's --jq would produce: the "<baseRefName> <head> <changedFiles>"
# line (GH_BASEREF, default main; GH_VIEW_FAIL=1: the call fails).
# `api repos/{owner}/{repo}/git/ref/heads/<baseRefName>` prints the tip sha, $GH_TIP (default
# $GH_BASE, which is what every other fixture treats as the base side); only heads/$GH_BASEREF
# exists, any other ref is a 404 (GH_REF_FAIL=1: it fails). Each ref endpoint is appended to
# $GH_REF_LOG. The PR's baseRefOid is not printed at all: the wrapper must not use it.
# `api repos/{owner}/{repo}/rules/branches/<baseRefName>?per_page=100` prints $GH_RULES (default: one
# pull_request rule with count 1 and dismiss true); GH_RULES_FAIL=1: the call fails. Only that exact
# endpoint for $GH_BASEREF exists; each call is appended to $GH_RULES_LOG.
# `pr merge` appends its argv to $GH_MERGE_LOG and succeeds
# (one `[arg]` per line, so each call starts with `[pr]`).
cat >"$stub/gh" <<'STUB'
#!/usr/bin/env bash
[ -z "${GH_CALL_LOG:-}" ] || echo "$*" >>"$GH_CALL_LOG"
DEFAULT_RULES='[{"type":"deletion"},{"type":"pull_request","parameters":{"required_approving_review_count":1,"dismiss_stale_reviews_on_push":true}},{"type":"required_status_checks"}]'
case "$1 $2" in
  "pr view")
    [ "${GH_VIEW_FAIL:-0}" = 1 ] && { echo "HTTP 500" >&2; exit 1; }
    # changedFiles: GH_CHANGED, else the number of file blocks in the fixture diff
    echo "${GH_BASEREF-main} $GH_HEAD ${GH_CHANGED-$(grep -c '^diff --git ' "$GH_FIX/diff")}"
    exit 0 ;;
  "pr merge")
    printf '[%s]\n' "$@" >>"$GH_MERGE_LOG"
    # GH_AUTO_CLEAN=1: refuse --auto the way GitHub does for a clean PR.
    if [ "${GH_AUTO_CLEAN:-0}" = 1 ] && [[ " $* " == *" --auto "* ]]; then
      echo "Pull request is in clean status" >&2; exit 1
    fi
    exit 0 ;;
esac
if [ "$1" = api ]; then
  case "$2" in
    repos/\{owner\}/\{repo\}/rules/branches/*)
      echo "$2" >>"$GH_RULES_LOG"
      [ "${GH_RULES_FAIL:-0}" = 1 ] && { echo "HTTP 500" >&2; exit 1; }
      [ "$2" = "repos/{owner}/{repo}/rules/branches/${GH_BASEREF-main}?per_page=100" ] \
        || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
      printf '%s\n' "${GH_RULES-$DEFAULT_RULES}"; exit 0 ;;
    repos/\{owner\}/\{repo\}/git/ref/*)
      echo "$2" >>"$GH_REF_LOG"
      [ "${GH_REF_FAIL:-0}" = 1 ] && { echo "HTTP 500" >&2; exit 1; }
      [ "$2" = "repos/{owner}/{repo}/git/ref/heads/${GH_BASEREF-main}" ] \
        || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
      echo "${GH_TIP-$GH_BASE}"; exit 0 ;;
    repos/\{owner\}/\{repo\}/compare/*)
      echo "$2" >>"$GH_API_LOG"
      [ "$2" = "repos/{owner}/{repo}/compare/${GH_TIP-$GH_BASE}...$GH_HEAD" ] \
        || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
      cat "$GH_FIX/diff"; [ "${GH_DIFF_FAIL:-0}" = 1 ] && { echo "HTTP 502" >&2; exit 1; }; exit 0 ;;
  esac
  ep="$2"; ep="${ep#repos/\{owner\}/\{repo\}/contents/}"
  path="${ep%%\?ref=*}"; sha="${ep##*\?ref=}"
  [ -z "${GH_CONTENTS_LOG:-}" ] || echo "$ep" >>"$GH_CONTENTS_LOG"
  # the path arrives percent-encoded; decoded, so a file is found whether or not the caller encoded it
  path="$(printf '%b' "${path//%/\\x}")"
  f="$GH_FIX/files/$sha/$path"
  [ -f "$f" ] && { cat "$f"; exit 0; }
  echo "gh: Not Found (HTTP 404)" >&2; exit 1
fi
echo "gh stub: unexpected call: $*" >&2
exit 1
STUB
# Stands in for `mise exec -C <dir> -- <cmd>` so the real mise is never reached.
cat >"$stub/mise" <<'STUB'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
cd "${dir:-.}" && exec "$@"
STUB
chmod +x "$stub/gh" "$stub/mise"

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
# diff header): the body-only change makes the wrapper fetch both sides.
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

# the diff read fails after printing a harmless-looking partial diff, so only the
# exit status of the diff read can stop it.
cp -r "$fix/unrelated" "$fix/diff_fail"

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

# ---- runner -----------------------------------------------------------------
run() {  # run <bindir> <fixture> -> sets rc, out (stderr), merge log in $work/merges
  # RUN_ENV (an array of VAR=value) adds to the stub's environment for one check.
  : >"$work/merges"; : >"$work/api"; : >"$work/ref"; : >"$work/rules"
  out="$(env GH_RULES_LOG="$work/rules" GH_FIX="$fix/$2" GH_REF_LOG="$work/ref" GH_BASE="$BASE" GH_HEAD="$HEAD" GH_MERGE_LOG="$work/merges" \
    GH_API_LOG="$work/api" GH_DIFF_FAIL="$([ "$2" = diff_fail ] && echo 1 || echo 0)" "${RUN_ENV[@]}" \
    PATH="$stub:$PATH" "$1/gh-automerge" 42 ${RUN_ARGS[@]+"${RUN_ARGS[@]}"} 2>&1 >/dev/null)"
  rc=$?
}
merged() { [ -s "$work/merges" ]; }

# stopped <bindir> <fixture> <text expected on stderr>
stopped() {
  run "$1" "$2"
  [ "$rc" -eq 5 ] && ! merged && grep -qF -- "$3" <<<"$out" \
    && grep -qF 'wait for a human to approve' <<<"$out"
}
# passed <bindir> <fixture>: merged once, with the head pinned
passed() {
  run "$1" "$2"
  [ "$rc" -eq 0 ] && merged && grep -qxF '[--auto]' "$work/merges" \
    && grep -qxF '[--match-head-commit]' "$work/merges" && grep -qxF "[$HEAD]" "$work/merges"
}

# The clean-status fallback (direct merge) must pin the head too: two merge
# calls, the second without --auto, each with --match-head-commit <head>.
check_fallback_pin() {
  : >"$work/merges"; : >"$work/api"; : >"$work/ref"; : >"$work/rules"
  out="$(env GH_RULES_LOG="$work/rules" GH_FIX="$fix/unrelated" GH_REF_LOG="$work/ref" GH_BASE="$BASE" GH_HEAD="$HEAD" GH_MERGE_LOG="$work/merges" GH_API_LOG="$work/api" \
    GH_AUTO_CLEAN=1 PATH="$stub:$PATH" "$1/gh-automerge" 42 2>&1 >/dev/null)"
  rc=$?
  [ "$rc" -eq 0 ] && [ "$(grep -cxF '[pr]' "$work/merges")" -eq 2 ] \
    && [ "$(grep -cxF '[--auto]' "$work/merges")" -eq 1 ] \
    && [ "$(grep -cxF '[--match-head-commit]' "$work/merges")" -eq 2 ] \
    && [ "$(grep -cxF "[$HEAD]" "$work/merges")" -eq 2 ]
}
check_settings()      { stopped "$1" settings dot/claude/settings.json; }
check_allowed_tools() { stopped "$1" allowed_tools "$skill: frontmatter changed"; }
check_new_skill()     { stopped "$1" new_skill "$skill: new file"; }
check_body_only()     { passed "$1" body_only; }
check_unrelated()     { passed "$1" unrelated; }
check_diff_fail()     { stopped "$1" diff_fail "could not read the diff"; }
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
check_big_body()      { passed "$1" big_body; }
check_deleted_skill() { stopped "$1" deleted_skill "$skill: deleted file with frontmatter"; }
# Stops, whatever the reason: for the mutants that remove every guard of one case.
check_deleted_skill_stops() { run "$1" deleted_skill; [ "$rc" -eq 5 ] && ! merged; }
check_mode_settings() { stopped "$1" mode_settings "dot/claude/settings.json: settings file"; }
check_mode_readme()   { passed "$1" mode_readme; }
check_binary()        { passed "$1" binary; }
check_quoted()        { stopped "$1" quoted "quoted path"; }
check_weird_line()    { stopped "$1" weird_line "unparseable diff line"; }
check_preamble()      { stopped "$1" preamble "text before the first file header"; }
check_hunk_dash()     { passed "$1" hunk_dash; }
check_view_fail() {
  RUN_ENV=(GH_VIEW_FAIL=1); stopped "$1" unrelated "could not read the base branch and head commit"
  local r=$?; RUN_ENV=(); return $r
}
check_view_null() {
  RUN_ENV=(GH_HEAD=null); stopped "$1" unrelated "unexpected head commit"
  local r=$?; RUN_ENV=(); return $r
}
# The base is the tip of the base branch, resolved by name. Here the base advanced past
# the commit the other fixtures call BASE (GH_TIP differs); the frontmatter is read at
# the tip, and the fixture has files only under the tip's sha for the base side.
TIP=3333333333333333333333333333333333333333
cp -r "$fix/allowed_tools" "$fix/moved_base"
mv "$fix/moved_base/files/$BASE" "$fix/moved_base/files/$TIP"
check_moved_base() {
  RUN_ENV=(GH_TIP="$TIP"); stopped "$1" moved_base "$skill: frontmatter changed" \
    && [ "$(cat "$work/api")" = "repos/{owner}/{repo}/compare/$TIP...$HEAD" ] \
    && [ "$(cat "$work/ref")" = "repos/{owner}/{repo}/git/ref/heads/main" ]
  local r=$?; RUN_ENV=(); return $r
}
# A branch name with a slash goes into the ref path as it is.
check_slash_base() {
  RUN_ENV=(GH_BASEREF=feature/foo); passed "$1" unrelated \
    && [ "$(cat "$work/ref")" = "repos/{owner}/{repo}/git/ref/heads/feature/foo" ]
  local r=$?; RUN_ENV=(); return $r
}
check_bad_branch() {
  RUN_ENV=(GH_BASEREF='a;b'); stopped "$1" unrelated "unexpected base branch name"
  local r=$?; RUN_ENV=(); return $r
}
check_ref_fail() {
  RUN_ENV=(GH_REF_FAIL=1); stopped "$1" unrelated "could not read the tip of base branch"
  local r=$?; RUN_ENV=(); return $r
}
check_tip_null() {
  RUN_ENV=(GH_TIP=null); stopped "$1" unrelated "unexpected tip of base branch"
  local r=$?; RUN_ENV=(); return $r
}
# The diff lacks a file the PR changes (a truncated diff): the count must stop it.
check_truncated() {
  RUN_ENV=(GH_CHANGED=2); stopped "$1" unrelated "may be truncated"
  local r=$?; RUN_ENV=(); return $r
}
check_changed_nan() {
  RUN_ENV=(GH_CHANGED=null); stopped "$1" unrelated "unexpected changed file count"
  local r=$?; RUN_ENV=(); return $r
}
# Each path segment of a fetched file is percent-encoded.
check_enc_path() {
  : >"$work/contents"; RUN_ENV=(GH_CONTENTS_LOG="$work/contents"); passed "$1" enc_path \
    && grep -qxF "dot/claude/skills/a%20b%23c/SKILL.md?ref=$BASE" "$work/contents" \
    && grep -qxF "dot/claude/skills/a%20b%23c/SKILL.md?ref=$HEAD" "$work/contents"
  local r=$?; RUN_ENV=(); return $r
}
# gg_scan's own argument checks, called directly (a bad argument becomes a reason).
gg_reasons_of() {  # gg_reasons_of <lib> <gg_scan args...> -> the reasons, one per line
  # <lib> is the real lib or a mutant's copy, so the path is not constant.
  # shellcheck source=bin/lib/grant-gate.sh disable=SC2154
  ( set +u; . "$1"; shift; gg_fetch_file() { return 1; }; gg_scan "$@" 2>&1; printf '%s\n' "${gg_reasons[@]}" )
}
check_gg_args() {
  local lib="$1/lib/grant-gate.sh" good="$fix/unrelated/diff" r r1
  local nonhex; nonhex="$(printf '%040d' 0 | tr 0 g)"
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" 1 "$work")"; [ -z "$r" ] || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" 1 "$work" extra)"; grep -qF 'expected 5 arguments' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD")"; grep -qF 'expected 5 arguments' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "${BASE:0:39}" "$HEAD" 1 "$work")"; grep -qF 'must be 40-hex' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$nonhex" "$HEAD" 1 "$work")"; grep -qF 'must be 40-hex' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$nonhex" 1 "$work")"; grep -qF 'must be 40-hex' <<<"$r" || return 1
  r="$(gg_reasons_of "$lib" "$good" "$BASE" "$HEAD" x "$work")"; grep -qF 'not a number' <<<"$r" || return 1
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
check_changed_300() {
  RUN_ENV=(GH_CHANGED=300); stopped "$1" unrelated "300 or more"
  local r=$?; RUN_ENV=(); return $r
}
# The diff is read between the SHAs that get pinned (the stub 404s any other range).
check_compare_range() {
  passed "$1" unrelated && [ "$(cat "$work/api")" = "repos/{owner}/{repo}/compare/$BASE...$HEAD" ]
}


# ---- branch rules check (exit 7) and <SHA> (exit 6) -------------------------
pr_rule() {  # pr_rule <count json> <dismiss json> -> one pull_request rule
  printf '{"type":"pull_request","parameters":{"required_approving_review_count":%s,"dismiss_stale_reviews_on_push":%s}}' "$1" "$2"
}
# refused7 <bindir> <GH_RULES json> [stderr text]: exit 7, nothing merged, no grant-gate read
refused7() {
  RUN_ENV=(GH_RULES="$2"); run "$1" unrelated
  local r=0
  { [ "$rc" -eq 7 ] && ! merged && [ ! -s "$work/api" ] && [ ! -s "$work/ref" ] \
    && grep -qF 'left for a human' <<<"$out" && grep -qF -- "${3:-}" <<<"$out"; } || r=1
  RUN_ENV=(); return $r
}
passed_rules() { RUN_ENV=(GH_RULES="$2"); passed "$1" unrelated; local r=$?; RUN_ENV=(); return $r; }
check_rules_default() {
  passed "$1" unrelated && [ "$(cat "$work/rules")" = "repos/{owner}/{repo}/rules/branches/main?per_page=100" ]
}
check_rules_count0()   { refused7 "$1" "[$(pr_rule 0 true)]" 'required_approving_review_count=0'; }
check_rules_nodismiss() { refused7 "$1" "[$(pr_rule 1 false)]" 'dismiss_stale_reviews_on_push=false'; }
check_rules_norule()   { refused7 "$1" '[{"type":"deletion"}]'; }
check_rules_empty()    { refused7 "$1" '[]'; }
check_rules_strictest() {  # the strictest of several pull_request rules counts
  passed_rules "$1" "[$(pr_rule 0 false),$(pr_rule 1 true)]" && passed_rules "$1" "[$(pr_rule 1 true),$(pr_rule 0 false)]" \
    && passed_rules "$1" "[$(pr_rule 2 false),$(pr_rule 1 true)]"
}
check_rules_lax_combo() {  # no single rule is strict on both, and neither is the max: still refused
  refused7 "$1" "[$(pr_rule 0 true),$(pr_rule 0 false)]" && refused7 "$1" "[$(pr_rule 1 false),$(pr_rule 0 false)]" \
    && refused7 "$1" "[$(pr_rule 0 false),$(pr_rule 0 false)]"
}
check_rules_split() {  # count from one rule, dismiss from another: the strictest of each counts
  passed_rules "$1" "[$(pr_rule 1 false),$(pr_rule 0 true)]"
}
check_rules_fail() {
  RUN_ENV=(GH_RULES_FAIL=1); run "$1" unrelated; local r=0
  { [ "$rc" -eq 7 ] && ! merged && grep -qF 'could not read the rules' <<<"$out"; } || r=1
  RUN_ENV=(); return $r
}
check_rules_shape() {
  refused7 "$1" '{"type":"pull_request"}' && refused7 "$1" 'not json' 'well-formed' && refused7 "$1" '' \
    && refused7 "$1" '"x"' && refused7 "$1" '[1,"a",null]' \
    && refused7 "$1" '[{"type":"pull_request"}]' \
    && refused7 "$1" '[{"type":"pull_request","parameters":{"dismiss_stale_reviews_on_push":true}}]' \
    && refused7 "$1" '[{"type":"pull_request","parameters":{"required_approving_review_count":1}}]' \
    && refused7 "$1" '[{"type":"pull_request","parameters":null}]' \
    && refused7 "$1" "{\"a\":$(pr_rule 1 true)}"  # an object holding a good rule is still not an array
}
check_rules_types() {
  refused7 "$1" "[$(pr_rule '"1"' true)]" 'well-formed' && refused7 "$1" "[$(pr_rule 1.5 true)]" \
    && refused7 "$1" "[$(pr_rule null true)]" && refused7 "$1" "[$(pr_rule 1 '"true"')]" \
    && refused7 "$1" "[$(pr_rule 1 null)]" && refused7 "$1" "[$(pr_rule 1 1)]" \
    && refused7 "$1" "[$(pr_rule -1 true)]" \
    && refused7 "$1" "[$(pr_rule 1 true),$(pr_rule '"x"' true)]"  # one malformed rule among good ones
}
check_rules_100() {
  local pad=""; for _ in $(seq 1 99); do pad="$pad{\"type\":\"deletion\"},"; done
  refused7 "$1" "[${pad}$(pr_rule 1 true)]" || return 1  # 100 elements
  pad=""; for _ in $(seq 1 98); do pad="$pad{\"type\":\"deletion\"},"; done
  passed_rules "$1" "[${pad}$(pr_rule 1 true)]"
}
check_rules_bypass() {  # real rules/branches items carry no bypass field; an unexpected extra one changes nothing
  passed_rules "$1" "[$(pr_rule 1 true | sed 's/^{/{"current_user_can_bypass":"always",/')]" \
    && refused7 "$1" "[$(pr_rule 0 true | sed 's/^{/{"current_user_can_bypass":"never",/')]"
}
check_rules_slash() {  # the rules read uses the base branch name
  RUN_ENV=(GH_BASEREF=feature/foo); passed "$1" unrelated \
    && [ "$(cat "$work/rules")" = "repos/{owner}/{repo}/rules/branches/feature/foo?per_page=100" ]
  local r=$?; RUN_ENV=(); return $r
}
check_rules_order() {  # rules refusal comes before the grant gate: a settings change under lax rules is 7, not 5
  RUN_ENV=(GH_RULES="[$(pr_rule 0 false)]"); run "$1" settings; local r=0
  [ "$rc" -eq 7 ] && ! merged || r=1; RUN_ENV=(); return $r
}
check_rules_then_gate() {  # strict rules: the grant gate still applies
  stopped "$1" settings dot/claude/settings.json
}
check_sha_equal() {
  RUN_ARGS=("$HEAD"); passed "$1" unrelated && grep -qxF "[$HEAD]" "$work/merges"
  local r=$?; RUN_ARGS=(); return $r
}
check_sha_diff() {
  RUN_ARGS=("$(printf '%040d' 0 | tr 0 a)"); run "$1" unrelated; local r=0
  { [ "$rc" -eq 6 ] && ! merged && [ ! -s "$work/rules" ] && [ ! -s "$work/api" ] \
    && grep -qF 'not the given' <<<"$out"; } || r=1
  RUN_ARGS=(); return $r
}
check_sha_lax_rules() {  # <SHA> does not relax the rules check; it is refused before the grant gate
  RUN_ARGS=("$HEAD"); RUN_ENV=(GH_RULES="[$(pr_rule 0 false)]"); run "$1" unrelated; local r=0
  { [ "$rc" -eq 7 ] && ! merged && [ ! -s "$work/api" ] && [ ! -s "$work/ref" ]; } || r=1
  if [ "$r" -eq 0 ]; then  # strict rules, grant-changing PR: the gate stops it with <SHA> too
    RUN_ENV=(); run "$1" settings
    { [ "$rc" -eq 5 ] && ! merged; } || r=1
  fi
  RUN_ARGS=(); RUN_ENV=(); return $r
}
check_sha_bad() {  # rejected before any gh call (the stub would log a rules call)
  local a
  for a in "${HEAD:0:39}" "${HEAD}a" "--admin" "$(printf '%040d' 0 | tr 0 A)" "$(printf '%040d' 0 | tr 0 g)"; do
    RUN_ARGS=("$a"); run "$1" unrelated
    { [ "$rc" -eq 1 ] && ! merged && [ ! -s "$work/rules" ] && [ ! -s "$work/api" ]; } || { RUN_ARGS=(); return 1; }
  done
  RUN_ARGS=(); return 0
}
check_disable_extra() {  # --disable takes exactly one argument; rejected before any gh call
  : >"$work/calls"; : >"$work/rules"; : >"$work/merges"
  out="$(env GH_CALL_LOG="$work/calls" GH_RULES_LOG="$work/rules" GH_MERGE_LOG="$work/merges" PATH="$stub:$PATH" \
    "$1/gh-automerge" --disable 42 "$HEAD" 2>&1 >/dev/null)"
  rc=$?
  [ "$rc" -eq 1 ] && [ ! -s "$work/calls" ] && ! merged
}

# Control: the gh the wrapper reaches is the stub, and the merge call lands in
# its log (so the mutants below cannot reach a real merge).
if [ "$(PATH="$stub:$PATH" command -v gh)" = "$stub/gh" ] && check_unrelated "$bindir"; then
  echo "ok: control: gh resolves to the stub and the merge call is captured by it"
else echo "FAIL: control: gh=$(PATH="$stub:$PATH" command -v gh) rc=$rc out=$out"; fail=1; fi

for c in settings allowed_tools new_skill body_only unrelated diff_fail agent empty fallback_pin \
  cmd_fm agent_sub blank_first symlink symlink_other multi rename_settings rename_skill copy_skill head_404 \
  settings_names big_body deleted_skill mode_settings mode_readme binary quoted weird_line \
  preamble hunk_dash enc_path gg_args view_fail view_null moved_base slash_base bad_branch ref_fail tip_null compare_range truncated changed_nan changed_300 \
  rules_default rules_count0 rules_nodismiss rules_norule rules_empty rules_strictest rules_lax_combo rules_split \
  rules_fail rules_shape rules_types rules_100 rules_bypass rules_slash rules_order rules_then_gate \
  sha_equal sha_diff sha_lax_rules sha_bad disable_extra; do
  if "check_$c" "$bindir"; then echo "ok: gh-automerge gate: $c"
  else echo "FAIL: gh-automerge gate: $c rc=$rc out=$out merges=$(cat "$work/merges")"; fail=1; fi
done

# ---- discrimination (evidence-over-guesswork §4) ----------------------------
# The gate is new code, so each condition is broken one at a time and the
# fixture covering it must fail. `cmp` catches a sed that matched nothing.
# The gate's verdict lives in bin/lib/grant-gate.sh, so a mutant names the file it
# breaks with -f <path under bin/> (default gh-automerge); the whole bin/ is copied,
# so gh-automerge sources the mutated lib.
mutant() {  # mutant [-f <path under bin/>] <name> <check fn> <sed expression>...
  local target=gh-automerge
  if [ "$1" = -f ]; then target="$2"; shift 2; fi
  local name="$1" check="$2" d="$work/mutant-$1"; shift 2
  local args=() e
  for e in "$@"; do args+=(-e "$e"); done
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/." "$d/"
  sed "${args[@]}" "$bindir/$target" >"$d/$target"
  if cmp -s "$bindir/$target" "$d/$target"; then
    echo "FAIL: mutant '$name' is identical; the check is a no-op"; fail=1
  elif ! bash -n "$d/$target" 2>/dev/null; then
    echo "FAIL: mutant '$name' does not parse; it would be caught for the wrong reason"; fail=1
  elif ! "$check" "$d"; then echo "ok: mutant '$name' is caught by $check"
  else echo "FAIL: mutant '$name' still passes $check"; fail=1; fi
}
mutant -f lib/grant-gate.sh nosettings check_settings 's/^gg_is_settings() { .*/gg_is_settings() { false; }/'
mutant -f lib/grant-gate.sh nofmfile check_allowed_tools 's/^  \[\[ "\${b,,}" == skill.md \]\] && return 0/  false/'
mutant -f lib/grant-gate.sh nofmfile_agent check_agent 's#^  \[\[ "\$p" =~ (^|/)agents/\.+\\\.md\$ \]\] && return 0#  :#'
mutant -f lib/grant-gate.sh nocompare check_allowed_tools 's/\[ "\$fb" = "\$fh" \] ||/true ||/'
# Extraction that finds nothing and still succeeds (two edits: awk's exit 3 on a file
# without frontmatter would otherwise stop it for another reason).
mutant -f lib/grant-gate.sh nofmextract check_allowed_tools 's/^    NR == 1 { l = \$0;/    NR == 1 { exit 0; l = $0;/' \
  's/END { if (!open) exit 3; if (!closed) exit 2 }/END { }/'
mutant noencode check_enc_path 's/ map(@uri) |//'
# gg_scan's argument checks, each replaced by a no-op (a check split over two lines
# keeps its second line, which then runs after `true ||`)
mutant -f lib/grant-gate.sh noargcount check_gg_args 's/^  if \[ \$# -ne 5 \]; then/  if false; then/'
mutant -f lib/grant-gate.sh nobasehex check_gg_args 's/\[\[ "\$gg_base" =~ \^\[0-9a-f\]{40}\$ \&\& /[[ /'
mutant -f lib/grant-gate.sh noheadhex check_gg_args 's/ \&\& "\$gg_head" =~ \^\[0-9a-f\]{40}\$ \]\]/ ]]/'
mutant -f lib/grant-gate.sh noexpectednum check_gg_args 's/^  \[\[ "\$gg_expected" =~ \^\[0-9\]+\$ \]\] \\$/  true \\/'
mutant -f lib/grant-gate.sh noscratchcheck check_gg_args 's/^  \[ -d "\$gg_scratch" \] && \[ -w "\$gg_scratch" \] \\$/  true \\/'
mutant -f lib/grant-gate.sh noscratchw check_gg_args 's/ \&\& \[ -w "\$gg_scratch" \]//'
mutant -f lib/grant-gate.sh nodiffcheck check_gg_args 's/^  \[ -f "\$gg_diff" \] && \[ -r "\$gg_diff" \] \\$/  true \\/'
mutant -f lib/grant-gate.sh nodiffr check_gg_args 's/ \&\& \[ -r "\$gg_diff" \]//'
# the wrapper's own call of gg_scan, and its use of the reasons
mutant noscancall check_settings 's/^gg_scan "\$tmp\/diff" .*/:/'
mutant norefuse check_settings 's/^\[ "\${#gg_reasons\[@\]}" -eq 0 \] || gate_refuse "\${gg_reasons\[@\]}"$/true/'
mutant nodifffail check_diff_fail 's/|| gate_refuse "could not read the diff/|| true "could not read the diff/'
mutant -f lib/grant-gate.sh noempty check_empty 's/^  \[ "\$gg_nfiles" -gt 0 \] ||/  true ||/'
mutant exit1 check_settings 's/^  exit 5$/  exit 1/'
mutant nopin check_unrelated 's/ --match-head-commit "\$head_oid" "\$pr" 2>/ "$pr" 2>/'
mutant nopin_fallback check_fallback_pin 's/^gh_mise pr merge --merge --match-head-commit "\$head_oid" "\$pr"$/gh_mise pr merge --merge "$pr"/'
# A new SKILL.md is stopped three ways: the created-file branch, the
# path-mismatch branch (the old path is empty) and the base-side fetch failing
# (fail closed). Breaking one leaves the PR stopped for another reason, which
# only the reason text tells apart; all three together must let it merge.
mutant -f lib/grant-gate.sh nocreated check_new_skill \
  's/^  if \[ "\$gg_f_created" -eq 1 \] || \[ -z "\$old" \]; then/  if false; then/'
check_new_skill_stops() { run "$1" new_skill; [ "$rc" -eq 5 ] && ! merged; }
mutant -f lib/grant-gate.sh nonewfile check_new_skill_stops \
  's/^  if \[ "\$gg_f_created" -eq 1 \] || \[ -z "\$old" \]; then/  if false; then/' \
  's/^  if \[ "\$gg_f_renamed" -eq 1 \] || \[ "\$old" != "\$new" \]; then/  if false; then/' \
  's/^    gg_reasons+=("\$new: frontmatter could not be compared/    true || gg_reasons+=("$new: frontmatter could not be compared/'

# ---- mutants for the cases a review round added -----------------------------
# `claude/commands` without the dot (this repo's dot/claude/ layout) and agents in a subdirectory.
mutant -f lib/grant-gate.sh nocmd_nodot check_cmd_fm 's#\.?claude/commands#.claude/commands#'
mutant -f lib/grant-gate.sh noagent_subdir check_agent_sub 's#agents/\.+\\\.md#agents/[^/]+\\.md#'
# Frontmatter not found must not read as "equal". Not-found is stopped twice in awk (no
# line 1 opener, then never closed), so both go.
mutant -f lib/grant-gate.sh nofm_failclosed check_blank_first 's/END { if (!open) exit 3; if (!closed) exit 2 }/END { }/'
mutant -f lib/grant-gate.sh nosymlink check_symlink 's/gg_reasons+=("symlink (mode 120000): \$gg_f_hdr") ;;/: ;;/'
mutant -f lib/grant-gate.sh nosymlink_other check_symlink_other 's/gg_reasons+=("symlink (mode 120000): \$gg_f_hdr") ;;/: ;;/'
mutant -f lib/grant-gate.sh noflush_on_header check_multi 's/^      gg_flush_file$/      :/'
mutant -f lib/grant-gate.sh norename_to check_rename_settings 's/^      "rename to "\*) .*/      "rename to "*)       : ;;/'
mutant -f lib/grant-gate.sh norename_to_skill check_rename_skill 's/^      "rename to "\*) .*/      "rename to "*)       : ;;/'
mutant -f lib/grant-gate.sh nocopy_to check_copy_skill 's/^      "copy to "\*) .*/      "copy to "*)         : ;;/'
mutant -f lib/grant-gate.sh nocompare_reason check_head_404 \
  's/^    gg_reasons+=("\$new: frontmatter could not be compared/    true || gg_reasons+=("$new: frontmatter could not be compared/'
mutant -f lib/grant-gate.sh narrow_settings check_settings_names \
  's/^gg_is_settings() { .*/gg_is_settings() { [[ "${1##*\/}" =~ ^settings\\.json$ ]]; }/'
# The old shape, a pipe into awk, is hit by SIGPIPE on big_body (see the fixture's comment).
mutant -f lib/grant-gate.sh pipe_into_awk check_big_body "s/gg_frontmatter <<<\"\\\$gg_c\"/printf '%s' \"\\\$gg_c\" | gg_frontmatter/"
mutant -f lib/grant-gate.sh nodeleted check_deleted_skill \
  's/^  if \[ "\$gg_f_deleted" -eq 1 \] || \[ -z "\$new" \]; then/  if false; then/'
# A deleted file is stopped by the deleted branch, the path mismatch and the failing
# head-side fetch; only removing all three lets it merge.
mutant -f lib/grant-gate.sh nodeleted_all check_deleted_skill_stops \
  's/^  if \[ "\$gg_f_deleted" -eq 1 \] || \[ -z "\$new" \]; then/  if false; then/' \
  's/^  if \[ "\$gg_f_renamed" -eq 1 \] || \[ "\$old" != "\$new" \]; then/  if false; then/' \
  's/^    gg_reasons+=("\$new: frontmatter could not be compared/    true || gg_reasons+=("$new: frontmatter could not be compared/'
mutant -f lib/grant-gate.sh nohdr_recover check_mode_settings \
  's/^      \[ "\${rest:0:n} b\/\${rest:0:n}" = "\$rest" \] && old=/      false \&\& old=/'
mutant -f lib/grant-gate.sh noquoted check_quoted 's/^  case "\$old\$new" in .*/  :/'
mutant -f lib/grant-gate.sh nounparseable check_weird_line 's/^      "--- "\*|"+++ "\*) *gg_reasons+=.*/      "--- "*|"+++ "*)     : ;;/'
mutant -f lib/grant-gate.sh nopreamble check_preamble 's/^    \[ -n "\$gg_f_hdr" \] || { gg_reasons+=.*/    :/'
mutant -f lib/grant-gate.sh nohunk check_hunk_dash 's/^    \[ "\$gg_in_hunk" -eq 1 \] && continue/    :/'
mutant noviewfail check_view_fail 's/|| gate_refuse "could not read the base branch and head commit/|| true "could not read the base branch and head commit/'
mutant nooid check_view_null 's/^\[\[ "\${head_oid:-}" =~ .* \\$/true \\/'
mutant -f lib/grant-gate.sh nocount check_truncated 's/^  \[ "\$gg_nfiles" -eq "\$gg_expected" \] *\\$/  true \\/'
mutant -f lib/grant-gate.sh nocap300 check_changed_300 's/^  \[ "\$gg_expected" -lt 300 \] *\\$/  true \\/'
mutant nonumeric check_changed_nan 's/^\[\[ "\${changed_files:-}" =~ \^\[0-9\]+\$ \]\] *\\$/true \\/'
mutant twodot_compare check_compare_range 's#compare/\$base_oid\.\.\.\$head_oid#compare/$base_oid..$head_oid#'
mutant swapped_compare check_compare_range 's#compare/\$base_oid\.\.\.\$head_oid#compare/$head_oid...$base_oid#'

# The base side is the base branch's tip: a base taken from anywhere else (here a fixed
# sha, as a stale baseRefOid would be) is caught by the moved base.
mutant stale_base check_moved_base 's#^base_oid="\$(gh_mise api .*#base_oid="1111111111111111111111111111111111111111" \\#'
mutant wrong_ref check_slash_base 's#git/ref/heads/\$base_ref#git/ref/heads/main#'
mutant noref_fail check_ref_fail 's/|| gate_refuse "could not read the tip of base branch/|| true "could not read the tip of base branch/'
mutant notip_check check_tip_null 's/^\[\[ "\$base_oid" =~ .* \\$/true \\/'
mutant nobranch_check check_bad_branch 's/^\[\[ "\${base_ref:-}" =~ .* \\$/true \\/'

# ---- mutants for the branch rules check and <SHA> ---------------------------
mutant norulesfail check_rules_fail 's/|| rules_refuse "could not read the rules of base branch/|| true "could not read the rules of base branch/'
mutant nocountcheck check_rules_count0 's/^{ \[ "\$rules_count" -ge 1 \] \&\& /{ true \&\& /'
mutant nodismisscheck check_rules_nodismiss 's/ \&\& \[ "\$rules_dismiss" = true \]; }/; }/'
mutant countge0 check_rules_count0 's/\[ "\$rules_count" -ge 1 \]/[ "$rules_count" -ge 0 ]/'
mutant nomax check_rules_strictest 's/\[\$p\[\]\.parameters\.required_approving_review_count\] | max/[$p[0].parameters.required_approving_review_count] | max/'
mutant noany check_rules_split 's/\[\$p\[\]\.parameters\.dismiss_stale_reviews_on_push\] | any/[$p[0].parameters.dismiss_stale_reviews_on_push] | any/'
mutant minnotmax check_rules_strictest 's/\] | max)/] | min)/'
mutant noarraycheck check_rules_shape 's/if (type != "array") or (length >= 100) then empty/if (length >= 100) then empty/'
mutant no100check check_rules_100 's/ or (length >= 100)//'
mutant nonorule check_rules_norule 's/if (\$p | length) == 0 then empty/if (\$p | length) == 0 then "1 true"/'
mutant noboolcheck check_rules_types 's/ == "boolean"/ != "x"/'
mutant nonumcheck check_rules_types 's/ | type == "number"/ | type != "x"/'
mutant rulesexit1 check_rules_count0 's/^  exit 7$/  exit 1/'
mutant rulesbase check_rules_slash 's#rules/branches/\$base_ref?#rules/branches/main?#'
mutant noshaeq check_sha_diff 's/\[ "\$head_oid" != "\$want_sha" \]/false/'
mutant shalaxrules check_sha_lax_rules 's/^{ \[ "\$rules_count" -ge 1 \]/[ -n "$want_sha" ] || { [ "$rules_count" -ge 1 ]/'
mutant norulesguard check_rules_shape 's/^\[\[ "\$rules_seen" =~ .* \\$/true \\/'
mutant shaexit1 check_sha_diff 's/^  exit 6$/  exit 1/'
mutant shaignored check_sha_diff 's/^  want_sha="\$2"$/  :/'
mutant noshacheck check_sha_bad 's/\[\[ ! "\$2" =~ \^\[0-9a-f\]{40}\$ \]\]/false/'
mutant disableextra check_disable_extra 's/--disable) disable=1; shift; \[ \$# -eq 1 \] || usage 1 ;;/--disable) disable=1; shift ;;/'

exit "$fail"
