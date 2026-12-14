# shellcheck shell=bash
#
# grant-gate.sh -- judge whether a unified diff contains a grant change.
#
#   gg_scan <diff-file> <base-oid> <head-oid> <expected-file-count> <scratch-dir>
#
# Input: <diff-file> holds the diff between two commits as GitHub's compare
# returns it with the diff media type (`compare/<base>...<head>`, Accept:
# application/vnd.github.diff). <base-oid> is the base commit named in
# `compare/<base>...<head>` (the base side's frontmatter is read there); the diff
# runs from the merge base of <base-oid> and <head-oid> to <head-oid>, whose
# frontmatter is read at <head-oid>. Both are 40-hex SHAs. <expected-file-count> is the
# number of files the caller knows the range changes, from a source other than
# the diff. <scratch-dir> is an existing writable directory for temporary files.
#
# The caller must define
#   gg_fetch_file <path> <sha>
# which prints the raw content of <path> at <sha> to stdout and returns non-0
# on failure (its stderr is kept and its first 200 bytes quoted in the reason).
# The caller may set gg_subject (default "the PR"), the name used for the change
# in the reasons that concern the whole diff.
#
# Output: gg_scan fills the array gg_reasons, one line per reason; empty means
# no grant change was found. gg_scan returns 0 whatever it finds (also for bad
# arguments, which become reasons), so the verdict is in gg_reasons alone.
# Call it as a plain statement, not under `||`/`&&`/`if`, so the caller's
# errexit stays in effect inside it.
#
# It is a grant change when the diff touches
#   - a file named settings.json / settings.local.json / managed-settings.json,
#     anywhere (the whole file: hooks and env act on what runs, not only
#     permissions);
#   - the frontmatter of a SKILL.md, an `agents/**/*.md` or a `claude/commands/**/*.md`
#     (also `.claude/commands/`): added, deleted, renamed or copied such a file
#     always counts;
#     one modified in place counts when its frontmatter at <base-oid> differs from
#     the one at <head-oid> (read with gg_fetch_file), or when either side has no
#     frontmatter that opens on line 1 and closes, because then the two cannot be
#     compared. Body-only edits of a file that has frontmatter pass.
#     Both kinds of name are matched case-insensitively (Settings.json, Agents/x.md);
#   - any path with mode 120000 (symlink) on either side, whatever its name: a link
#     named `skills/<new>` or `agents/<dir>` that points at a directory of skills or
#     agents changes what is deployed without any file name matching the above.
#     Symlinks are rare and seldom change, so over-detecting costs at most one
#     human approval.
# It fails closed: an unreadable diff or file, an empty diff, a quoted path, a
# ---/+++ line or file header it cannot parse and text before the first file
# header all count as a grant change. Other lines it does not know (index,
# similarity, ...) are skipped.
# Completeness: GitHub's docs give no guarantee for what the diff media type
# returns for a large comparison (no documented limit, truncation or error), so a
# 200 with files missing cannot be ruled out. The file blocks judged must equal
# <expected-file-count>, and that count must be below 300 (the documented cap of
# the compare `files` array, past which there is no completeness guarantee).
#
# What it does not see: it judges settings files, frontmatter and symlinks only. A change
# to the body of an allowlisted wrapper under bin/, to a --permission-mode or
# --allowedTools written inside a script, to a hook's implementation or to the
# deploy link map passes.
#
# Every function and global here starts with gg_.

gg_reasons=()
gg_subject="the PR"

# Names are matched case-insensitively: on a case-insensitive file system (macOS's
# default) a Settings.json or an Agents/x.md is the file Claude Code reads, and
# matching more than that only costs a human approval (fails closed).
# basename settings.json / settings.local.json / managed-settings.json.
gg_is_settings() { local b="${1##*/}"; [[ "${b,,}" =~ ^(managed-)?settings(\.local)?\.json$ ]]; }
# Files whose frontmatter grants tools: SKILL.md, agent and command definitions.
# `.?claude/` covers both ~/.claude/commands and dotrc's dot/claude/commands.
gg_is_fm_file() {
  local p="${1,,}"
  [[ "${p##*/}" == skill.md ]] && return 0
  [[ "$p" =~ (^|/)agents/.+\.md$ ]] && return 0
  [[ "$p" =~ (^|/)\.?claude/commands/.+\.md$ ]]
}
# Frontmatter of the file on stdin: a line 1 that ends in `---` (so a BOM or stray
# prefix still opens it; only spaces, tabs and CR may follow) through the next line
# that is `---` followed by nothing but spaces, tabs and CR. Fails closed: no
# frontmatter on line 1 (including an empty file) returns 3, an unclosed one returns 2.
gg_frontmatter() {
  awk '
    NR == 1 { l = $0; sub(/[ \t\r]+$/, "", l); if (l !~ /---$/) exit; open = 1; print; next }
    open { print; l = $0; sub(/[ \t\r]+$/, "", l); if (l == "---") { closed = 1; exit } }
    END { if (!open) exit 3; if (!closed) exit 2 }'
}

# gg_fm_at <path> <sha> -> frontmatter of <path> at <sha>; non-0 on failure, with
# the cause (the start of the fetch's stderr, or what the content lacked) left in
# "$gg_scratch/ferr".
gg_fm_at() {
  local gg_c
  gg_c="$(gg_fetch_file "$1" "$2" 2>"$gg_scratch/ferr")" || return 1
  # a here-string, not a pipe: awk stops reading at the closer (SIGPIPE + pipefail)
  gg_frontmatter <<<"$gg_c" || {
    echo "no closed frontmatter on line 1 of $1 at $2" >"$gg_scratch/ferr"; return 1
  }
}

# One file block of the diff, collected by the loop in gg_scan (whose locals
# gg_f_*, gg_nfiles, gg_base and gg_head this reads and updates).
gg_flush_file() {
  [ -n "$gg_f_hdr" ] || return 0
  gg_nfiles=$((gg_nfiles + 1))
  local old="$gg_f_old" new="$gg_f_new" rest
  if [ -z "$old" ] && [ -z "$new" ]; then
    # Only a `diff --git a/P b/P` line (mode change, empty or binary file):
    # recover P when both halves are the same, unquoted path.
    rest="${gg_f_hdr#diff --git a/}"
    if [ "${#rest}" -gt 3 ] && [ $(( (${#rest} - 3) % 2 )) -eq 0 ]; then
      local n=$(( (${#rest} - 3) / 2 ))
      [ "${rest:0:n} b/${rest:0:n}" = "$rest" ] && old="${rest:0:n}" new="$old"
    fi
  fi
  [ -n "$old" ] || [ -n "$new" ] || { gg_reasons+=("unparseable diff header: $gg_f_hdr"); return 0; }
  case "$old$new" in *'"'*) gg_reasons+=("quoted path, cannot be judged: $gg_f_hdr"); return 0 ;; esac
  local p
  for p in "$old" "$new"; do
    [ -n "$p" ] && gg_is_settings "$p" && { gg_reasons+=("$p: settings file"); return 0; }
  done
  { { [ -n "$old" ] && gg_is_fm_file "$old"; } ||
    { [ -n "$new" ] && gg_is_fm_file "$new"; }; } || return 0
  if [ "$gg_f_created" -eq 1 ] || [ -z "$old" ]; then
    gg_reasons+=("$new: new file with frontmatter"); return 0
  fi
  if [ "$gg_f_deleted" -eq 1 ] || [ -z "$new" ]; then
    gg_reasons+=("$old: deleted file with frontmatter"); return 0
  fi
  if [ "$gg_f_renamed" -eq 1 ] || [ "$old" != "$new" ]; then
    gg_reasons+=("$old -> $new: renamed / copied file with frontmatter"); return 0
  fi
  local fb fh
  if fb="$(gg_fm_at "$old" "$gg_base")" && fh="$(gg_fm_at "$new" "$gg_head")"; then
    [ "$fb" = "$fh" ] || gg_reasons+=("$new: frontmatter changed")
  else
    gg_reasons+=("$new: frontmatter could not be compared (fetch failed or no closed frontmatter)"
      "  $(head -c 200 "$gg_scratch/ferr")")
  fi
}

gg_scan() {
  gg_reasons=()
  if [ $# -ne 5 ]; then
    gg_reasons+=("gg_scan: expected 5 arguments, got $#"); return 0
  fi
  local gg_diff="$1" gg_base="$2" gg_head="$3" gg_expected="$4" gg_scratch="$5"
  [[ "$gg_base" =~ ^[0-9a-f]{40}$ && "$gg_head" =~ ^[0-9a-f]{40}$ ]] \
    || { gg_reasons+=("gg_scan: base and head must be 40-hex SHAs (got: $gg_base $gg_head)"); return 0; }
  [[ "$gg_expected" =~ ^[0-9]+$ ]] \
    || { gg_reasons+=("gg_scan: expected file count is not a number: $gg_expected"); return 0; }
  [ -d "$gg_scratch" ] && [ -w "$gg_scratch" ] \
    || { gg_reasons+=("gg_scan: scratch dir is not a writable directory: $gg_scratch"); return 0; }
  [ -f "$gg_diff" ] && [ -r "$gg_diff" ] \
    || { gg_reasons+=("could not read the diff file $gg_diff"); return 0; }

  local gg_nfiles=0 gg_in_hunk=0 gg_line
  local gg_f_hdr="" gg_f_old="" gg_f_new="" gg_f_created=0 gg_f_deleted=0 gg_f_renamed=0
  while IFS= read -r gg_line || [ -n "$gg_line" ]; do
    if [[ "$gg_line" == "diff --git "* ]]; then
      gg_flush_file
      gg_f_hdr="$gg_line" gg_f_old="" gg_f_new="" gg_f_created=0 gg_f_deleted=0 gg_f_renamed=0 gg_in_hunk=0
      continue
    fi
    [ -n "$gg_f_hdr" ] || { gg_reasons+=("unparseable diff: text before the first file header"); break; }
    [ "$gg_in_hunk" -eq 1 ] && continue
    case "$gg_line" in
      "old mode 120000"|"new mode 120000"|"new file mode 120000"|"deleted file mode 120000"|\
      "index "*" 120000")
        # whatever the path: see "any path with mode 120000" in the header
        gg_reasons+=("symlink (mode 120000): $gg_f_hdr") ;;
    esac
    case "$gg_line" in
      "@@ "*)              gg_in_hunk=1 ;;
      "new file mode "*)   gg_f_created=1 ;;
      "deleted file mode "*) gg_f_deleted=1 ;;
      "rename from "*)     gg_f_renamed=1; gg_f_old="${gg_line#rename from }" ;;
      "rename to "*)       gg_f_renamed=1; gg_f_new="${gg_line#rename to }" ;;
      "copy from "*)       gg_f_renamed=1; gg_f_old="${gg_line#copy from }" ;;
      "copy to "*)         gg_f_renamed=1; gg_f_new="${gg_line#copy to }" ;;
      "--- /dev/null")     gg_f_created=1 ;;
      "+++ /dev/null")     gg_f_deleted=1 ;;
      "--- a/"*)           gg_f_old="${gg_line#--- a/}"; gg_f_old="${gg_f_old%$'\t'}" ;;
      "+++ b/"*)           gg_f_new="${gg_line#+++ b/}"; gg_f_new="${gg_f_new%$'\t'}" ;;
      "--- "*|"+++ "*)     gg_reasons+=("unparseable diff line: $gg_line") ;;
    esac
  done <"$gg_diff"
  gg_flush_file
  [ "$gg_nfiles" -gt 0 ] || gg_reasons+=("the diff of $gg_subject has no file (empty or unparseable)")
  # Completeness (see the header).
  [ "$gg_nfiles" -eq "$gg_expected" ] \
    || gg_reasons+=("the diff holds $gg_nfiles file(s) but $gg_subject changes $gg_expected; it may be truncated")
  [ "$gg_expected" -lt 300 ] \
    || gg_reasons+=("$gg_subject changes $gg_expected files (300 or more); the diff cannot be shown to be complete")
  return 0
}
