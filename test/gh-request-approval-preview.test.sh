#!/usr/bin/env bash
# Tests for `gh-request-approval --preview <SHA>` (gra_preview in
# bin/lib/gh-request-approval.sh, with bin/lib/grant-gate.sh and
# bin/lib/approve-dotrc.sh).
#
# The logic is run directly from a linked worktree of a fixture repo, with a gh
# stub that plays one compare from files under $state and appends every call to
# a log, and a mise stub that runs the command where it is told. The stub never
# runs the real gh, so no test can reach a real repository. The fixture's
# commits are what the default branch's tip resolves to (branch_sha), so the
# dotrc targets are read from them.
# No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
bindir="$here/../bin"
fail=0

tmp="$(mktemp -d)" || { echo 'FAIL: mktemp -d failed'; exit 1; }
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT
tmp="$(cd "$tmp" && pwd -P)" || { echo 'FAIL: cannot resolve tmp'; exit 1; }

sha="$(printf '%040d' 0 | tr 0 a)"
absent_sha="$(printf '%040d' 0 | tr 0 b)"
TAB=$'\t'

# --- the fixture: a main checkout (the default branch) and a linked worktree --
main="$tmp/main"
mkfile() { mkdir -p "$(dirname "$main/$1")"; printf '%s\n' "${2:-x}" >"$main/$1"; }
commit() { git -C "$main" add -A && git -C "$main" -c user.name=t -c user.email=t@example.invalid commit -q -m "$1"; }
git init -q -b main "$main"
mkfile dot/claude/settings.json '{"permissions":{"allow":["Bash(wrap *)"]}}'
mkfile dot/claude/rules/a.md
mkfile dot/nvim/init.lua
for f in wrap plain; do mkfile "bin/$f"; done
mkfile docs/a.md
commit init
tip1="$(git -C "$main" rev-parse HEAD)"
# a later commit on the default branch grants plain too
mkfile dot/claude/settings.json '{"permissions":{"allow":["Bash(wrap *)","Bash(plain *)"]}}'
commit grant-plain
tip2="$(git -C "$main" rev-parse HEAD)"
git -C "$main" worktree add -q -b wt "$main/.worktrees/wt" 2>/dev/null
wt="$main/.worktrees/wt"

stubdir="$tmp/stub"; mkdir -p "$stubdir"
state="$tmp/state"
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GRA_LOG"
jqexpr=""; prev=""
for a in "$@"; do [ "$prev" = --jq ] && jqexpr="$a"; prev="$a"; done
emit() { if [ -n "$jqexpr" ]; then jq -r "$jqexpr" <<<"$1"; else printf '%s\n' "$1"; fi; }
S="$GRA_STATE"
case "$1 $2" in
  "repo view") emit "$(cat "$S/repo.json")" ;;
  "api repos/"*/branches/*) emit "{\"commit\":{\"sha\":\"$(cat "$S/branch_sha")\"}}" ;;
  "api repos/"*compare/*)
    case "$*" in
      *"Accept: application/vnd.github.diff"*) cat "$S/diff" ;;
      *) jq -c '{files: .}' "$S/files.json" ;;
    esac ;;
  "api repos/"*/contents/*)
    # contents/<path>?ref=<sha>: raw -> files/<sha>/<path>, else a directory
    # listing dirs/<sha>/<path>.json; a missing one is a 404
    ep="${2#repos/*/*/contents/}"; p="${ep%%\?ref=*}"; p="$(printf '%b' "${p//%/\\x}")"; ref="${ep##*\?ref=}"
    case "$*" in
      *"Accept: application/vnd.github.raw"*) f="$S/files/$ref/$p" ;;
      *) f="$S/dirs/$ref/$p.json" ;;
    esac
    [ -f "$f" ] && { cat "$f"; exit 0; }
    echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
STUB
chmod +x "$stubdir/gh"
cat >"$stubdir/mise" <<'STUB'
#!/usr/bin/env bash
dir=""
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
cd "${dir:-.}" && exec "$@"
STUB
chmod +x "$stubdir/mise"

diff_block() {  # diff_block <path> -> a one-line in-place change of <path>
  printf '%s\n' "diff --git a/$1 b/$1" 'index 1111111..2222222 100644' "--- a/$1" "+++ b/$1" \
    '@@ -1 +1 @@' '-a' '+b'
}
files_of() {  # files_of <path>... -> one "modified" entry and one diff block each
  printf '%s\n' "$@" | jq -R . | jq -s 'map({filename: ., status: "modified"})' >"$state/files.json"
  local p; : >"$state/diff"
  for p in "$@"; do diff_block "$p" >>"$state/diff"; done
}
added() {  # added <path> -> the same, as a new file
  jq -n --arg p "$1" '[{filename: $p, status: "added"}]' >"$state/files.json"
  printf '%s\n' "diff --git a/$1 b/$1" 'new file mode 100644' 'index 0000000..2222222' \
    '--- /dev/null' "+++ b/$1" '@@ -0,0 +1 @@' '+b' >"$state/diff"
}
renamed() {  # renamed <from> <to>
  jq -n --arg f "$1" --arg t "$2" '[{filename: $t, previous_filename: $f, status: "renamed"}]' >"$state/files.json"
  printf '%s\n' "diff --git a/$1 b/$2" 'similarity index 100%' "rename from $1" "rename to $2" >"$state/diff"
}
listing() {  # listing <commit> <dir> [<extra name>...] -> contents/<dir>?ref=$sha
  local c="$1" d="$2"; shift 2
  mkdir -p "$(dirname "$state/dirs/$sha/$d")"
  { git -C "$main" ls-tree --name-only "$c:$d"; printf '%s\n' "$@"; } | sed '/^$/d' \
    | jq -R '{name: .}' | jq -s . >"$state/dirs/$sha/$d.json"
}
repo_is() {
  printf '%s\n' "{\"nameWithOwner\":\"$1\",\"defaultBranchRef\":{\"name\":\"main\"},\"url\":\"https://github.com/$1\"}" >"$state/repo.json"
}
reset_state() {  # reset_state <nameWithOwner> <default branch's tip>
  rm -rf "$state"; mkdir -p "$state"
  repo_is "$1"
  echo "$2" >"$state/branch_sha"
  local d; for d in dot dot/claude dot/claude/rules dot/nvim; do listing "$2" "$d"; done
  files_of docs/a.md
}

# pv <libdir> [args...]: runs `gra_main --preview $sha` (or the args) from the
# worktree; rc in $rc, stdout in $tmp/out, stderr in $tmp/err.
pv() {
  local ld="$1"; shift
  [ $# -gt 0 ] || set -- --preview "$sha"
  : >"$tmp/log"
  rc=0
  (cd "$wt" && timeout 30 env GRA_LOG="$tmp/log" GRA_STATE="$state" PATH="$stubdir:$PATH" bash -c '
      set -euo pipefail
      . "$1/gh-mise.sh"; . "$1/grant-gate.sh"; . "$1/approve-dotrc.sh"; . "$1/gh-request-approval.sh"
      gra_config_root="$2/no-settings"
      shift 2; gra_main "$@"' _ "$ld" "$tmp" "$@") >"$tmp/out" 2>"$tmp/err" || rc=$?
}
# out_is <line>...: stdout is exactly these lines
out_is() { [ "$(cat "$tmp/out")" = "$(printf '%s\n' "$@")" ]; }

# --- control: the preview reaches only the stub, and only reads ----------------
reset_state example-org/example-repo "$tip1"
pv "$bindir/lib"
if [ "$rc" -eq 0 ] && [ ! -s "$tmp/out" ] \
  && grep -qFx "api repos/example-org/example-repo/compare/$tip1...$sha --hostname github.com" "$tmp/log" \
  && [ "$(PATH="$stubdir:$PATH" command -v gh)" = "$stubdir/gh" ]; then
  echo "ok: control: gh resolves to the stub; a range that needs no human exits 0 with nothing on stdout"
else echo "FAIL: control rc=$rc out=$(cat "$tmp/out") log=$(cat "$tmp/log") err=$(cat "$tmp/err")"; fail=1; fi

# --- checks, as functions so mutants can rerun them ---------------------------

ck_no_pr() {  # needs no PR or settings, reads no PR gate, starts nothing
  reset_state example-org/example-repo "$tip1"; files_of .github/x.yml; pv "$1"
  [ "$rc" -eq 4 ] && [ "$(cut -f1 "$tmp/out")" = .github/x.yml ] && ! grep -qE '^(pr |workflow |api user|api graphql|api -X)' "$tmp/log"
}
ck_args() {  # a malformed SHA or a missing one stops before any gh call
  local a
  for a in "--preview" "--preview ${sha:0:39}" "--preview ${sha^^}" "--preview $sha extra"; do
    reset_state example-org/example-repo "$tip1"
    # shellcheck disable=SC2086  # split on purpose
    pv "$1" $a
    [ "$rc" -eq 1 ] && [ ! -s "$tmp/log" ] || { echo "  (args: $a)"; return 1; }
  done
}
ck_paths() {  # protected paths, one line each with the reason; others not listed
  reset_state example-org/example-repo "$tip1"; files_of .github/x.yml docs/a.md a/.claude/b.md; pv "$1"
  [ "$rc" -eq 4 ] && out_is ".github/x.yml$TAB.github/x.yml is under .github/, which is never approved this way" \
    "a/.claude/b.md${TAB}a/.claude/b.md is under .claude/, which is never approved this way"
}
ck_content() {  # a grant change names its file
  reset_state example-org/example-repo "$tip1"; files_of docs/a.md conf/settings.json; pv "$1"
  [ "$rc" -eq 4 ] && out_is "conf/settings.json${TAB}conf/settings.json: settings file"
}
ck_join() {  # several reasons for one path: one line, joined by "; "
  reset_state example-org/example-repo "$tip1"; files_of .claude/settings.json; pv "$1"
  [ "$rc" -eq 4 ] && out_is ".claude/settings.json$TAB.claude/settings.json is under .claude/, which is never approved this way; .claude/settings.json: settings file"
}
ck_rename() {  # a renamed file with frontmatter: both sides are listed
  reset_state example-org/example-repo "$tip1"; renamed skills/x/SKILL.md skills/y/SKILL.md; pv "$1"
  [ "$rc" -eq 4 ] && [ "$(cut -f1 "$tmp/out" | sort)" = "$(printf '%s\n' skills/x/SKILL.md skills/y/SKILL.md)" ]
}
ck_symlink() {  # a symlink is listed under its path
  reset_state example-org/example-repo "$tip1"; files_of docs/link
  printf '%s\n' 'diff --git a/docs/link b/docs/link' 'new file mode 120000' 'index 0000000..1111111' \
    '--- /dev/null' '+++ b/docs/link' '@@ -0,0 +1 @@' '+target' >"$state/diff"
  pv "$1"; [ "$rc" -eq 4 ] && [ "$(cut -f1 "$tmp/out")" = docs/link ]
}
ck_unattributed() {  # a reason that names no path: cannot judge (1)
  reset_state example-org/example-repo "$tip1"; files_of docs/a.md docs/b.md; diff_block docs/a.md >"$state/diff"
  pv "$1"; [ "$rc" -eq 1 ] && grep -q 'cannot judge' "$tmp/err" && grep -q 'may be truncated' "$tmp/err"
}
ck_limits() {  # 100 files or more, or none: cannot judge (1)
  # shellcheck disable=SC2046
  reset_state example-org/example-repo "$tip1"; files_of $(seq -f 'docs/%g.md' 1 100); pv "$1"
  [ "$rc" -eq 1 ] || return 1
  reset_state example-org/example-repo "$tip1"; echo '[]' >"$state/files.json"; : >"$state/diff"; pv "$1"
  [ "$rc" -eq 1 ]
}
ck_tab() {  # a path that cannot be printed one per line: cannot judge (1)
  reset_state example-org/example-repo "$tip1"; files_of "docs/a${TAB}b.md"; pv "$1"
  [ "$rc" -eq 1 ] && [ ! -s "$tmp/out" ]
}
ck_nondotrc() {  # another repo: dotrc's targets do not apply
  reset_state example-org/example-repo "$tip1"; files_of bin/wrap; pv "$1"
  [ "$rc" -eq 0 ] && [ ! -s "$tmp/out" ]
}
ck_dotrc() {  # knagiri/dotrc: its targets apply, read from the tip
  reset_state knagiri/dotrc "$tip1"; files_of bin/wrap docs/a.md; pv "$1"
  [ "$rc" -eq 4 ] && out_is "bin/wrap${TAB}bin/wrap is protected" || return 1
  reset_state knagiri/dotrc "$tip1"; files_of bin/plain; pv "$1"
  [ "$rc" -eq 0 ] && [ ! -s "$tmp/out" ]
}
ck_reads_tip() {  # the targets come from the tip's commit, not a working tree or HEAD
  # main's HEAD is tip2 (grants plain); the tip is tip1: plain is not protected
  reset_state knagiri/dotrc "$tip1"; files_of bin/plain; pv "$1"
  [ "$rc" -eq 0 ] || return 1
  reset_state knagiri/dotrc "$tip2"; files_of bin/plain; pv "$1"
  [ "$rc" -eq 4 ] && out_is "bin/plain${TAB}bin/plain is protected" || return 1
  # uncommitted edits in the main checkout and the worktree are not read
  local s="$main/dot/claude/settings.json" w="$wt/dot/claude/settings.json" r
  cp "$s" "$tmp/s.orig"; cp "$w" "$tmp/w.orig"
  echo '{"permissions":{"allow":["Bash(docs *)"]}}' | tee "$s" >"$w"
  reset_state knagiri/dotrc "$tip2"; files_of bin/plain; pv "$1"; r=$rc
  cp "$tmp/s.orig" "$s"; cp "$tmp/w.orig" "$w"
  [ "$r" -eq 4 ] && out_is "bin/plain${TAB}bin/plain is protected"
}
ck_absent_tip() {  # a tip that is not fetched: cannot judge (1)
  reset_state knagiri/dotrc "$tip1"; echo "$absent_sha" >"$state/branch_sha"; files_of docs/a.md; pv "$1"
  [ "$rc" -eq 1 ] && grep -q 'git fetch origin' "$tmp/err"
}
ck_linkmap() {  # a new entry in a dot/ dir: the dir is listed with a trailing '/'
  reset_state knagiri/dotrc "$tip1"; added dot/claude/new.md; listing "$tip1" dot/claude new.md; pv "$1"
  [ "$rc" -eq 4 ] && [ "$(cut -f1 "$tmp/out")" = dot/claude/ ] || return 1
  # an edit in place under it is not
  reset_state knagiri/dotrc "$tip1"; files_of dot/claude/rules/a.md; pv "$1"
  [ "$rc" -eq 0 ]
}

ck_fmfail() {  # a frontmatter that cannot be compared: listed once; its excerpt goes to stderr, not stdout
  reset_state example-org/example-repo "$tip1"; files_of skills/x/SKILL.md; pv "$1"
  [ "$rc" -eq 4 ] && [ "$(wc -l <"$tmp/out")" -eq 1 ] \
    && [ "$(cut -f1 "$tmp/out")" = skills/x/SKILL.md ] \
    && grep -q 'frontmatter could not be compared' "$tmp/out" \
    && ! grep -q 'Not Found' "$tmp/out" && grep -q 'Not Found' "$tmp/err"
}
ck_entry() {  # the entry itself (its source lines) lists dotrc's targets; <dir> holds gh-request-approval and lib/
  local e="$tmp/entry"
  rm -rf "$e"; mkdir -p "$e/stub"
  cp -a "$1/gh-request-approval" "$1/lib" "$e/"
  # the clean PATH of the entry gets the stubs in front; nothing else is changed
  sed -i "s|^fixed_path=.*|fixed_path=\"$e/stub:\$home/.local/bin:/usr/local/bin:/usr/bin:/bin\"|" "$e/gh-request-approval"
  # the entry refuses any other variable, so the stub carries its own state
  { echo '#!/usr/bin/env bash'; echo "export GRA_LOG='$tmp/log' GRA_STATE='$state'"; tail -n +2 "$stubdir/gh"; } >"$e/stub/gh"
  cp "$stubdir/mise" "$e/stub/mise"; chmod +x "$e/stub/gh" "$e/stub/mise"
  reset_state knagiri/dotrc "$tip1"; files_of bin/wrap docs/a.md; : >"$tmp/log"
  rc=0
  (cd "$wt" && timeout 30 "$e/gh-request-approval" --preview "$sha") >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 4 ] && out_is "bin/wrap${TAB}bin/wrap is protected"
}
ck_die_head() {  # a head-side dot/<dir> listing that cannot be read: cannot judge (1), nothing listed
  reset_state knagiri/dotrc "$tip1"; added dot/claude/new.md; rm -f "$state/dirs/$sha/dot/claude.json"; pv "$1"
  [ "$rc" -eq 1 ] && [ ! -s "$tmp/out" ] && grep -q 'contents/dot/claude' "$tmp/err"
}
ck_both() {  # a listed path and a reason that names none: cannot judge (1), the path still listed
  reset_state example-org/example-repo "$tip1"; files_of .github/x.yml docs/a.md; diff_block .github/x.yml >"$state/diff"
  pv "$1"
  [ "$rc" -eq 1 ] && [ "$(cut -f1 "$tmp/out")" = .github/x.yml ] && grep -q 'cannot judge' "$tmp/err"
}
ck_symrename() {  # a renamed symlink: the old and the new path are both listed
  reset_state example-org/example-repo "$tip1"
  jq -n '[{filename: "docs/l2", previous_filename: "docs/l1", status: "renamed"}]' >"$state/files.json"
  printf '%s\n' 'diff --git a/docs/l1 b/docs/l2' 'similarity index 100%' 'rename from docs/l1' 'rename to docs/l2' \
    'index 1111111..1111111 120000' >"$state/diff"
  pv "$1"
  [ "$rc" -eq 4 ] && [ "$(cut -f1 "$tmp/out" | sort)" = "$(printf '%s\n' docs/l1 docs/l2)" ]
}
ck_newline() {  # a path with a newline: cannot judge (1), nothing listed, and by that reason
  reset_state example-org/example-repo "$tip1"
  jq -n --arg p $'docs/a\nb.md' '[{filename: $p, status: "modified"}]' >"$state/files.json"; : >"$state/diff"
  pv "$1"
  [ "$rc" -eq 1 ] && [ ! -s "$tmp/out" ] && grep -q 'tab or a newline' "$tmp/err"
}
ck_newdir() {  # a new dot/<dir> that the base cannot list: labeled "dot/<dir>/", with "dot/"
  reset_state knagiri/dotrc "$tip1"; added dot/newdir/x; listing "$tip1" dot newdir
  pv "$1"
  [ "$rc" -eq 4 ] && [ "$(cut -f1 "$tmp/out")" = "$(printf '%s\n' dot/ dot/newdir/)" ]
}

checks="ck_no_pr ck_args ck_paths ck_content ck_join ck_rename ck_symlink ck_unattributed ck_limits ck_tab ck_nondotrc ck_dotrc ck_reads_tip ck_absent_tip ck_linkmap ck_fmfail ck_entry ck_die_head ck_both ck_symrename ck_newline ck_newdir"
for c in $checks; do
  arg="$bindir/lib"; [ "$c" = ck_entry ] && arg="$bindir"
  if "$c" "$arg"; then echo "ok: $c"
  else echo "FAIL: $c rc=$rc out=$(cat "$tmp/out") log=$(cat "$tmp/log") err=$(cat "$tmp/err")"; fail=1; fi
done

# --- discrimination (evidence-over-guesswork §4) -------------------------------
# gra_preview is new, so it is mutated one place at a time; each mutant must
# break the check that covers it. mutate_file (test/lib/mutate.sh) keeps a sed
# that failed, matched nothing or emptied the file from being a mutant, and
# `bash -n` one that no longer parses from passing for the wrong reason. Every
# mutant still runs only against the stub.
expect_broken() {  # expect_broken <name> <sed expression> <check>
  expect_broken_in gh-request-approval.sh "$@"
}
expect_broken_in() {  # expect_broken_in <lib file> <name> <sed expression> <check>
  local lib="$1"; shift
  local d="$tmp/mutant-$1"
  rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/lib/." "$d/"
  mutate_file "$bindir/lib/$lib" "$d/$lib" "$2" \
    || { echo "FAIL: mutant '$1': $mutate_err"; fail=1; return; }
  bash -n "$d/$lib" || { echo "FAIL: mutant '$1' does not parse"; fail=1; return; }
  if ! "$3" "$d"; then echo "ok: mutant '$1' breaks $3"
  else echo "FAIL: mutant '$1' still passes $3"; fail=1; fi
}
expect_broken nodotrc 's|if \[ "\$nwo" = knagiri/dotrc \]; then|if false; then|' ck_dotrc
expect_broken alwaysdotrc 's|if \[ "\$nwo" = knagiri/dotrc \]; then|if true; then|' ck_nondotrc
expect_broken readshead 's|reset -q "\$gra_base_sha"|reset -q HEAD|' ck_reads_tip
expect_broken readsworktree 's|aap_root="\$scratch/base"|aap_root="$root"|' ck_reads_tip
expect_broken nofetchcheck 's|git -C "\$root" cat-file -e "\$gra_base_sha^{commit}" 2>/dev/null|true|' ck_absent_tip
expect_broken nopathreason 's|\[ -z "\$r" \] \|\| gra_preview_add "\$p" "\$r"|:|' ck_paths
expect_broken nocontent 's|^  gra_scan_content "\$nwo" "\$sha"|  : gra_scan_content "$nwo" "$sha"|' ck_content
expect_broken nojoin 's|gra_pv_why\[\$1\]+="; \$2"|gra_pv_why[$1]="$2"|' ck_join
expect_broken norenamenew 's/ || "\$r" == \*" -> \$p: "\*//' ck_rename
expect_broken nosymlink 's/|| "\$r" == "\$sym\$p b\/"\* || ( "\$r" == "\$sym"\* \&\& "\$r" == \*" b\/\$p" ) //' ck_symlink
expect_broken nounattributed 's|if \[ "\${#unattributed\[@\]}" -ne 0 \]; then|if false; then|' ck_unattributed
expect_broken limitrc 's|"\$sha" "\$scratch" 1$|"$sha" "$scratch" 4|' ck_limits
expect_broken notab 's|\[\[ "\$p" != \*\[\$'"'"'\\t\\n'"'"'\]\* \]\] \|\||true \|\||' ck_tab
expect_broken exit4as0 '/need a human.s approval\$scope_note" >&2$/{n;s/exit 4/exit 0/}' ck_paths
expect_broken nodotrcreasons 's|gra_preview_add "\${aap_reason_paths\[\$i\]}"|: "${aap_reason_paths[$i]}"|' ck_dotrc
expect_broken nopreviewbranch 's|gra_preview "\$root" "\$nwo"|: "$root" "$nwo"|' ck_no_pr
expect_broken nofmstderr 's|printf '"'"'%s\\n'"'"' "\$r" >&2; continue; fi|continue; fi|' ck_fmfail
expect_broken fmnocontinue 's|>&2; continue; fi|>\&2; fi|' ck_fmfail
expect_broken dieas4 's|aap_die() { gra_die 1 |aap_die() { gra_die 4 |' ck_die_head
expect_broken dienoop 's|aap_die() { gra_die 1 "\$\*"; }|aap_die() { :; }|' ck_die_head
expect_broken unattrafter4 's|if \[ "\${#unattributed\[@\]}" -ne 0 \]; then|if [ "${#unattributed[@]}" -ne 0 ] \&\& [ "${#gra_pv_order[@]}" -eq 0 ]; then|' ck_both
expect_broken nosymold 's/ || "\$r" == "\$sym\$p b\/"\*//' ck_symrename
expect_broken nosymnew 's/ || ( "\$r" == "\$sym"\* \&\& "\$r" == \*" b\/\$p" )//' ck_symrename
expect_broken nonewline 's|\[\$'"'"'\\t\\n'"'"'\]|[$'"'"'\\t'"'"']|' ck_newline
expect_broken_in approve-dotrc.sh nodirlabel 's|aap_add "\$d/" "\$d: cannot list|aap_add "$d" "$d: cannot list|' ck_newdir
# the entry: mutated copy of bin/gh-request-approval (with the real lib/)
d="$tmp/mutant-entry"; rm -rf "$d"; mkdir -p "$d"; cp -a "$bindir/lib" "$d/"
sed '/^\. "\$here\/lib\/approve-dotrc.sh"$/d' "$bindir/gh-request-approval" >"$d/gh-request-approval"
if cmp -s "$bindir/gh-request-approval" "$d/gh-request-approval"; then echo "FAIL: mutant 'noentrysource' is identical"; fail=1
elif ! ck_entry "$d"; then echo "ok: mutant 'noentrysource' breaks ck_entry"
else echo "FAIL: mutant 'noentrysource' still passes ck_entry"; fail=1; fi

exit "$fail"
