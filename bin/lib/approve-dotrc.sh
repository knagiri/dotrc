# shellcheck shell=bash
#
# approve-dotrc.sh -- aap_check_dotrc <nwo> <sha>: which changed paths of a
# range touch what, in knagiri/dotrc, only a human approves.
#
# The targets:
#   - under bin/lib/ or githooks/; bin/deploy.sh; dot/gemini-config/hooks.json
#   - what runs without anyone approving it, or changes what an allowlisted
#     command runs: under rc/ (sourced by every bash, whose aliases, functions
#     and PATH an agent's shell picks up), under dot/git/ (the config
#     allowlisted git subcommands read: pager, external diff, ...), under
#     dot/systemd-user/ (units started by timers), dot/tmux.conf
#   - the command names granted by every settings file under dot/
#     (`Bash(<cmd> ...)` and `command(<cmd> ...)` in permissions.allow) and
#     called by its hooks (and by every hooks.json under dot/), and the
#     `.../bin/<cmd>` an Exec*= line of a dot/*.service unit runs: bin/<cmd>,
#     the file a symlink bin/<cmd> resolves to (when it resolves inside the
#     checkout), and for a bin/<cmd> that is built rather than tracked, the
#     src/<dir>/ whose Makefile names bin/<cmd>
#   - deploy's link map: bin/deploy.sh links each entry of dot/ and each entry
#     of some dot/<dir>/ by name, so when a changed path is under dot/, the
#     entry names of dot/ and of each dot/<dir>/ holding a changed path must be
#     the same at the base and at <sha>
# Each changed path is matched on both sides of a rename, and case-insensitively:
# on a case-insensitive file system (macOS's default) Bin/lib/x and bin/lib/x name
# the same file, and Dot/x is an entry of dot/, so such a path is a target as well (a path
# under Dot/ is a reason of its own, since the link map below is listed on the
# exact names). Matching more only costs a human approval. That a changed path
# is itself a symlink is not judged here (grant-gate.sh's gg_scan sees it); the
# file a tracked symlink bin/<cmd> resolves to is a target, as listed above.
#
# Input, set by the caller before the call:
#   aap_root     a checkout whose HEAD, index and working tree are the base
#                commit of the range: the settings, hooks, units, Makefiles and
#                symlinks are read there, and so are the base's dot/ entries
#   aap_scratch  an existing writable directory; $aap_scratch/paths holds the
#                changed paths (filename and previous_filename of every file of
#                the range, NUL-separated), as gra_check_paths of
#                bin/lib/gh-request-approval.sh writes them
#   aap_die      a function: aap_die <message> prints it and exits non-0
#   gh_mise      a function that runs gh (the head's dot/ entries are read with
#                `gh_mise api repos/<nwo>/contents/<dir>?ref=<sha>`)
#   grant-gate.sh  sourced (gg_is_settings tells which files under dot/ are
#                settings files)
#   pipefail       enabled (a failing git ls-tree in aap_names_at_base is seen
#                through its pipe)
# Requires git, jq, realpath and readlink.
#
# Output: aap_check_dotrc fills aap_reasons (one line per reason; empty means
# none of the targets is touched) and, index for index, aap_reason_paths (the
# changed path the reason is about, or `<dir>/` for a link-map reason). It
# returns 0 whatever it finds. A dot/<dir> it cannot list at the base becomes a
# reason (attributed to `<dir>/`); any other failure to read or list stops it
# through aap_die.

aap_reasons=()
aap_reason_paths=()
# set by the caller (see the header)
aap_root="${aap_root:-}"
aap_scratch="${aap_scratch:-}"

aap_add() { aap_reason_paths+=("$1"); aap_reasons+=("$2"); }  # <path> <reason>

# aap_command_names <file> -- the command names a settings / hooks file under
# dot/ grants or calls, one per line. Fails on a file jq cannot read.
aap_command_names() {
  jq -r --arg hooks_file "$([[ "${1##*/}" == hooks.json ]] && echo 1 || echo 0)" '
    def name: sub("^\\s+"; "") | (split(" ")[0] // "") | (split(":")[0] // "")
      | (split("/") | last // "");
    (if $hooks_file == "1" then [] else
       [(.permissions.allow // [])[] | strings
        | capture("^(Bash|command)\\((?<c>[^)]*)\\)") | .c | name] end)
    + [(if $hooks_file == "1" then . else (.hooks // {}) end)
       | .. | objects | .command? | strings | name]
    | .[] | select(length > 0)' "$1"
}

# aap_targets -- the targets of gate 7 that are read from the checkout, one per
# line: "exact <path>" or "prefix <dir>/".
aap_targets() {
  local f name mode real mk rc
  printf '%s\n' 'prefix bin/lib/' 'prefix githooks/' 'exact bin/deploy.sh' \
    'exact dot/gemini-config/hooks.json'
  printf '%s\n' 'prefix rc/' 'prefix dot/git/' 'prefix dot/systemd-user/' 'exact dot/tmux.conf'
  # Listings go to files first: a process substitution's exit status is never
  # seen, so a failing listing would just yield fewer targets.
  git -C "$aap_root" ls-files -z -- dot >"$aap_scratch/ls-dot" || aap_die "git ls-files dot failed"
  git -C "$aap_root" ls-files -z -- 'dot/*.service' >"$aap_scratch/ls-service" \
    || aap_die "git ls-files dot/*.service failed"
  git -C "$aap_root" ls-files -z -- 'src/*/Makefile' >"$aap_scratch/ls-makefile" \
    || aap_die "git ls-files src/*/Makefile failed"
  while IFS= read -r -d '' f; do
    case "${f##*/}" in
      hooks.json) ;;
      *) gg_is_settings "$f" || continue ;;
    esac
    aap_command_names "$aap_root/$f" >>"$aap_scratch/names" \
      || aap_die "cannot read the command names of $f"
  done <"$aap_scratch/ls-dot"
  # what systemd units run: every .../bin/<cmd> on an Exec*= line (grep rc 1 is
  # no match; a read error is rc 2 and refuses)
  while IFS= read -r -d '' f; do
    { grep -E '^[[:space:]]*Exec[A-Za-z]*=' "$aap_root/$f" || [ $? -eq 1 ]; } \
      | { grep -oE '/bin/[A-Za-z0-9_.-]+' || [ $? -eq 1 ]; } | sed 's|^/bin/||' >>"$aap_scratch/names" \
      || aap_die "cannot read the Exec lines of $f"
  done <"$aap_scratch/ls-service"
  sort -u "$aap_scratch/names" >"$aap_scratch/names-sorted" || aap_die "cannot sort the command names"
  while IFS= read -r name; do
    [[ "$name" =~ ^[A-Za-z0-9_.-]+$ && "$name" != . && "$name" != .. ]] \
      || aap_die "unexpected command name '$name' in the settings/hooks/units; cannot protect it"
    mode="$(git -C "$aap_root" ls-files -s -- "bin/$name")" || aap_die "git ls-files bin/$name failed"
    if [ -n "$mode" ]; then
      echo "exact bin/$name"
      if [ "${mode%% *}" = 120000 ]; then
        real="$(realpath -m --relative-to="$aap_root" "$(readlink -f "$aap_root/bin/$name")")" \
          || aap_die "cannot resolve the symlink bin/$name"
        case "$real" in ../*|/*) ;; *) echo "exact $real" ;; esac
      fi
    else
      # Not tracked: a binary built from src/ (gitignored) or no file at all.
      while IFS= read -r -d '' mk; do
        rc=0
        grep -qE "/bin/${name//./\\.}([^A-Za-z0-9_.-]|$)" "$aap_root/$mk" || rc=$?
        case "$rc" in
          0) echo "prefix ${mk%/Makefile}/" ;;
          1) ;;
          *) aap_die "cannot read $mk" ;;
        esac
      done <"$aap_scratch/ls-makefile"
    fi
  done <"$aap_scratch/names-sorted"
}

# aap_names_at_head <nwo> <dir> <sha> -- the entry names of <dir> at <sha>, sorted.
aap_names_at_head() {
  local out enc
  enc="$(jq -rn --arg p "$2" '$p | split("/") | map(@uri) | join("/")')" || aap_die "cannot encode $2"
  out="$(gh_mise api "repos/$1/contents/$enc?ref=$3" --hostname github.com)" \
    || aap_die "gh api contents/$2?ref=$3 failed (absent at $3?)"
  jq -er 'if type != "array" or length >= 1000 then error("not a complete directory listing")
          else .[] | .name | strings end' <<<"$out" | LC_ALL=C sort \
    || aap_die "unexpected contents/$2?ref=$3 response"
}

# aap_names_at_base <dir> -- the entry names of <dir> in the checkout's HEAD, sorted.
aap_names_at_base() {
  git -C "$aap_root" ls-tree --name-only -z "HEAD:$1" | tr '\0' '\n' | LC_ALL=C sort
}

# aap_check_dotrc <nwo> <sha> -- the targets over the paths in
# $aap_scratch/paths; see the header.
aap_check_dotrc() {
  local nwo="$1" sha="$2" p kind t d
  local dirs=()
  aap_reasons=()
  aap_reason_paths=()
  : >"$aap_scratch/names"
  aap_targets >"$aap_scratch/targets"
  # $aap_scratch/paths is the validated list gra_check_paths wrote (filename and
  # previous_filename of every file, NUL-separated)
  while IFS= read -r -d '' p; do
    # case-insensitively (see the header)
    while read -r kind t; do
      case "$kind" in
        exact) if [ "${p,,}" = "${t,,}" ]; then aap_add "$p" "$p is protected"; fi ;;
        prefix) if [[ "${p,,}" == "${t,,}"* ]]; then aap_add "$p" "$p is under $t, which is protected"; fi ;;
      esac
    done <"$aap_scratch/targets"
    case "$p" in
      dot/*/*) d="${p#dot/}"; dirs+=("dot/${d%%/*}") ;;
    esac
    case "$p" in
      dot/*) dirs+=(dot) ;;
      *) if [[ "${p,,}" == dot/* ]]; then
           aap_add "$p" "$p is under dot/ but for the case of its first component; on a case-insensitive file system it lands in dot/ and may change deploy's link map"
         fi ;;
    esac
  done <"$aap_scratch/paths"

  # deploy's link map: entry names of dot/ and of each touched dot/<dir>/
  if [ "${#dirs[@]}" -ne 0 ]; then
    printf '%s\n' "${dirs[@]}" | LC_ALL=C sort -u >"$aap_scratch/dirs" || aap_die "cannot sort the dot/ dirs"
    while IFS= read -r d; do
      aap_names_at_base "$d" >"$aap_scratch/base-names" \
        || { aap_add "$d/" "$d: cannot list it at the base (absent or unreadable); deploy's link map may change"; continue; }
      aap_names_at_head "$nwo" "$d" "$sha" >"$aap_scratch/head-names"
      cmp -s "$aap_scratch/base-names" "$aap_scratch/head-names" \
        || aap_add "$d/" "$d/: its entries differ between the base and $sha; deploy's link map changes"
    done <"$aap_scratch/dirs"
  fi
}
