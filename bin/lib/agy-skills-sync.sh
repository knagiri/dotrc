# shellcheck shell=bash
#
# agy-skills-sync.sh -- project shared skills (dot/claude/skills/<name>/) into
# Antigravity's skills directory (~/.gemini/config/skills/) as real directory
# copies rather than symlinks.
#
# Why copies instead of symlinks:
# - Antigravity CLI injects skill metadata at startup even through symlinks,
#   but when `read_file` later lazy-loads `~/.gemini/config/skills/<name>/SKILL.md`,
#   it denies access whenever a path under `~/.gemini/config/skills/` resolves
#   through a symlink to a target outside that directory:
#     Permission denied for read_file(<dotrc>/dot/claude/skills/<name>/SKILL.md).
#     Matches hardcoded system protection boundary rule.
# - Measured behavior:
#   - Directory symlink (`~/.gemini/config/skills/<name>` -> external dir): ERROR
#   - Real directory with file symlink (`SKILL.md` -> external file): ERROR
#   - Real directory with copied regular files: DONE
#   - `agents/` / `AGENTS.md` / `hooks.json` symlinks are unaffected and remain
#     symlinks.
#
# Sync rules:
# - Only subdirectories under `<src-dir>` that contain a regular `SKILL.md`
#   file are synced; helper directories without `SKILL.md` are ignored.
# - Claude-only skills (`schedule-session`) are excluded.
# - Each generated skill directory carries a marker file (`.dotrc-agy-generated`)
#   at its root so re-runs can rebuild or prune dotrc-managed copies without
#   touching hand-placed directories, files, or foreign symlinks.
# - Destination entry handling:
#   a. Absent: copy into a temporary sibling directory, write the marker, and
#      move into place.
#   b. Symlink into `<src-dir>` (legacy `dotlink` deployment): replace with a
#      real copied directory. A symlink pointing outside `<src-dir>` is treated
#      as hand-placed, warned on stderr, and skipped.
#   c. Real directory with marker: rebuild from scratch so files deleted from
#      source do not linger in the destination.
#   d. Real directory without marker, or non-symlink regular file/other entry:
#      treated as hand-placed, warned on stderr, and skipped.
# - Recursive copy dereferences symlinks inside source skill directories (`-L`)
#   so no symlink remains in the destination, and preserves permissions (`-p`).
# - Prune removes stale marker-carrying real directories and stale/dangling
#   symlinks pointing into `<src-dir>` whose source skill was removed or
#   excluded. Hand-placed entries are never touched.

AGY_SKILLS_GENERATED_MARKER='.dotrc-agy-generated'

agy_skill_is_excluded() {
  case "$(basename "$1")" in
    schedule-session) return 0 ;;
    *) return 1 ;;
  esac
}

# agy_skill_has_marker <dir> -- return 0 iff <dir> is a real directory with our
# regular (non-symlink) generated marker file at its root.
agy_skill_has_marker() {
  local dir="$1"
  [ -d "$dir" ] && [ ! -L "$dir" ] \
    && [ -f "${dir}/${AGY_SKILLS_GENERATED_MARKER}" ] \
    && [ ! -L "${dir}/${AGY_SKILLS_GENERATED_MARKER}" ]
}

# agy_skill_link_under_src <link> <src-real> -- return 0 iff <link> is a
# symlink whose target lies strictly under <src-real> (works for dangling
# symlinks as long as the parent directory exists).
agy_skill_link_under_src() {
  local link="$1" src_real="$2" raw cand parent base parent_real resolved src_prefix
  [ -L "$link" ] || return 1
  raw="$(readlink "$link")" || return 1
  case "$raw" in
    /*) cand="$raw" ;;
    *) cand="$(dirname "$link")/${raw}" ;;
  esac
  while [ "$cand" != "/" ] && [ "${cand%/}" != "$cand" ]; do
    cand="${cand%/}"
  done
  base="$(basename "$cand")"
  if [ "$base" = "." ] || [ "$base" = ".." ] || [ "$cand" = "/" ]; then
    resolved="$(CDPATH='' cd -P -- "$cand" 2>/dev/null && pwd -P)" || return 1
  else
    parent="$(dirname "$cand")"
    parent_real="$(CDPATH='' cd -P -- "$parent" 2>/dev/null && pwd -P)" || return 1
    resolved="${parent_real}/${base}"
  fi
  src_prefix="${src_real%/}/"
  case "$resolved" in
    "${src_prefix}"*) return 0 ;;
    *) return 1 ;;
  esac
}

# agy_install_skill_dir <src-skill-dir> <dst-skill-dir> <dst-root> <name>
# Copy <src-skill-dir> into a temporary directory beside <dst-skill-dir>,
# dereferencing symlinks and preserving permissions, write the generated
# marker, then replace <dst-skill-dir>. Returns 0 on success, 1 on failure
# without losing an existing <dst-skill-dir>.
agy_install_skill_dir() {
  local src_entry="$1" dst="$2" dst_dir="$3" name="$4" tmp_dir backup_dir=""
  tmp_dir="$(mktemp -d "${dst_dir}/.${name}.tmp.XXXXXX")" || {
    echo "agy-skills-sync: failed to create temp dir for $dst" >&2
    return 1
  }
  if ! cp -RLp -- "${src_entry}/." "$tmp_dir" \
      || ! chmod u+w "$tmp_dir" \
      || ! printf '%s\n' 'generated-by: dotrc-agy-skills-sync' >"${tmp_dir}/${AGY_SKILLS_GENERATED_MARKER}"; then
    rm -rf -- "$tmp_dir"
    echo "agy-skills-sync: failed to copy $src_entry to $dst; skipped" >&2
    return 1
  fi
  if [ -L "$dst" ] || [ -e "$dst" ]; then
    backup_dir="$(mktemp -d "${dst_dir}/.${name}.bak.XXXXXX")" || {
      rm -rf -- "$tmp_dir"
      echo "agy-skills-sync: failed to create backup dir for $dst" >&2
      return 1
    }
    if ! mv -- "$dst" "${backup_dir}/old"; then
      rm -rf -- "$tmp_dir"
      rmdir -- "$backup_dir" 2>/dev/null || rm -rf -- "$backup_dir"
      echo "agy-skills-sync: failed to back up previous $dst" >&2
      return 1
    fi
  fi
  if ! mv -- "$tmp_dir" "$dst"; then
    rm -rf -- "$tmp_dir"
    if [ -n "$backup_dir" ]; then
      if mv -- "${backup_dir}/old" "$dst"; then
        rmdir -- "$backup_dir" 2>/dev/null || rm -rf -- "$backup_dir"
      else
        echo "agy-skills-sync: failed to restore backup for $dst from ${backup_dir}/old" >&2
      fi
    fi
    echo "agy-skills-sync: failed to move $tmp_dir to $dst" >&2
    return 1
  fi
  if [ -n "$backup_dir" ]; then
    if ! rm -rf -- "$backup_dir"; then
      echo "agy-skills-sync: failed to remove backup $backup_dir" >&2
      return 1
    fi
  fi
  return 0
}

# agy_sync_skills <src-dir> <dst-dir>
agy_sync_skills() {
  local src_dir="$1" dst_dir="$2" src_real src_entry name dst keep_list="" rc=0
  [ "$src_dir" = "/" ] || src_dir="${src_dir%/}"
  [ "$dst_dir" = "/" ] || dst_dir="${dst_dir%/}"
  [ -d "$src_dir" ] || return 0
  if ! src_real="$(CDPATH='' cd -P -- "$src_dir" 2>/dev/null && pwd -P)"; then
    echo "agy-skills-sync: failed to resolve source dir $src_dir" >&2
    return 1
  fi
  if ! mkdir -p -- "$dst_dir"; then
    echo "agy-skills-sync: failed to create $dst_dir" >&2
    return 1
  fi

  for src_entry in "$src_dir"/*; do
    [ -d "$src_entry" ] && [ -f "${src_entry}/SKILL.md" ] || continue
    agy_skill_is_excluded "$src_entry" && continue
    name="$(basename "$src_entry")"
    dst="${dst_dir}/${name}"

    if [ -L "$dst" ]; then
      if ! agy_skill_link_under_src "$dst" "$src_real"; then
        echo "agy-skills-sync: $dst is a symlink outside $src_dir; skipped" >&2
        continue
      fi
    elif [ -e "$dst" ] && ! agy_skill_has_marker "$dst"; then
      echo "agy-skills-sync: $dst exists and was not generated by dotrc; skipped" >&2
      continue
    fi

    keep_list="${keep_list}${name}"$'\n'
    if ! agy_install_skill_dir "$src_entry" "$dst" "$dst_dir" "$name"; then
      rc=1
    fi
  done

  # Prune previously generated skill directories and legacy symlinks into
  # src_dir whose source skill was removed or excluded.
  for dst in "$dst_dir"/*; do
    [ -e "$dst" ] || [ -L "$dst" ] || continue
    name="$(basename "$dst")"
    if printf '%s' "$keep_list" | grep -qFx -- "$name"; then
      continue
    fi
    if [ -L "$dst" ]; then
      if agy_skill_link_under_src "$dst" "$src_real"; then
        if ! rm -f -- "$dst"; then
          echo "agy-skills-sync: failed to prune $dst" >&2
          rc=1
        fi
      fi
    elif agy_skill_has_marker "$dst"; then
      if ! rm -rf -- "$dst"; then
        echo "agy-skills-sync: failed to prune $dst" >&2
        rc=1
      fi
    fi
  done

  return "$rc"
}
