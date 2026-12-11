#!/usr/bin/env bash
# Tests for .github/scripts/approve-agent-pr.sh (the judge of the approve
# workflow), run with bin/lib/grant-gate.sh, bin/lib/gh-request-approval.sh and
# bin/lib/approve-dotrc.sh.
#
# The script judges against the checkout it sits in, so each run uses a fixture
# repo built here (settings, wrappers, a symlink, a Makefile-built binary,
# deploy.sh) with copies of the script and the three libs. gh is a stub that
# plays one PR from files under $state and appends every call to a log; it
# never runs the real gh, so no test can post a review on a real repository.
# No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src_root="$here/.."
script_src="$src_root/.github/scripts/approve-agent-pr.sh"
fail=0

tmp="$(mktemp -d)" || { echo 'FAIL: mktemp -d failed'; exit 1; }
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT
tmp="$(cd "$tmp" && pwd -P)" || { echo 'FAIL: cannot resolve tmp'; exit 1; }

sha="$(printf '%040d' 0 | tr 0 a)"
other_sha="$(printf '%040d' 0 | tr 0 b)"
nwo=example-org/example-repo
owner=knagiri  # the script's allowlist

# --- the fixture checkout (the default branch's tip) ------------------------
repo="$tmp/repo"
mkfile() { mkdir -p "$(dirname "$repo/$1")"; printf '%s\n' "${2:-x}" >"$repo/$1"; }
git init -q -b main "$repo"
mkdir -p "$repo/.github/scripts" "$repo/bin/lib"
cp "$script_src" "$repo/.github/scripts/approve-agent-pr.sh"
cp "$src_root/bin/lib/grant-gate.sh" "$src_root/bin/lib/gh-request-approval.sh" \
  "$src_root/bin/lib/approve-dotrc.sh" "$repo/bin/lib/"
mkfile dot/claude/settings.json '{"permissions":{"allow":["Bash(wrap *)","Bash(linked *)","Bash(qtool pin)",
  "Bash(colon:*)","Bash(MixedCmd *)","Bash(MixBuilt *)","Bash(git diff *)","Read(**)","Bash(../../escape *)"]},
  "hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"hookimpl --x","timeout":5}]}],
           "Stop":[{"hooks":[{"type":"command","command":"$HOME/bin/abshook stop"}]}]}}'
mkfile dot/agy-cli/settings.json '{"permissions":{"allow":["command(agywrap)"]}}'
mkfile dot/gemini-config/hooks.json '{"x":{"SessionStart":[{"type":"command","command":"gemhook a"}]}}'
mkfile dot/claude/rules/a.md
mkfile dot/nvim/init.lua
for f in wrap realimpl hookimpl abshook agywrap gemhook colon plain deploy.sh MixedCmd; do mkfile "bin/$f"; done
ln -s realimpl "$repo/bin/linked"
mkfile src/q/Makefile 'BIN := $(REPO_ROOT)/bin/qtool'
mkfile src/q/main.go
mkfile src/MixDir/Makefile 'BIN := $(REPO_ROOT)/bin/MixBuilt'
mkfile src/r/Makefile 'BIN := $(REPO_ROOT)/bin/qtoolx'
mkfile src/r/main.go
mkfile githooks/pre-commit
mkfile rc/bashrc
mkfile dot/git/config
mkfile dot/tmux.conf
mkfile dot/systemd-user/job.service $'[Service]\nExecStart=/usr/bin/nice -n 10 %h/x/bin/timerjob run'
mkfile bin/timerjob
mkfile docs/a.md
git -C "$repo" add -A
git -C "$repo" -c user.name=t -c user.email=t@example.invalid commit -q -m init
base_sha="$(git -C "$repo" rev-parse HEAD)"

# --- gh stub -----------------------------------------------------------------
stubdir="$tmp/stub"; mkdir -p "$stubdir"
state="$tmp/state"
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$AAP_TEST_LOG"
jqexpr=""; prev=""
for a in "$@"; do [ "$prev" = --jq ] && jqexpr="$a"; prev="$a"; done
emit() { if [ -n "$jqexpr" ]; then jq -r "$jqexpr" <<<"$1"; else printf '%s\n' "$1"; fi; }
# pop <file>: the first line; it is consumed unless it is the last one left.
pop() {
  local f="$S/$1" first
  first="$(head -n1 "$f")"
  if [ "$(wc -l <"$f")" -gt 1 ]; then tail -n +2 "$f" >"$f.next" && mv "$f.next" "$f"; fi
  printf '%s\n' "$first"
}
S="$AAP_TEST_STATE"
case "$*" in
  "api graphql "*) cat "$S/threads" ;;
  "api -X POST repos/"*/pulls/*/reviews*)
    jq -cn --arg s "$(cat "$S/review_sha")" --arg st "$(cat "$S/review_state")" \
      '{id: 7, state: $st, commit_id: $s}'
    exit "$(cat "$S/review_rc")" ;;
  "api -X PUT repos/"*/reviews/*/dismissals*) exit "$(cat "$S/dismiss_rc")" ;;
  "api -X "*) echo "gh stub: unexpected write: $*" >&2; exit 99 ;;
  "api repos/"*/pulls/*)
    h="$(pop heads)"
    [ "$h" != FAIL ] || { echo "gh: HTTP 502" >&2; exit 1; }
    jq -c --arg h "$h" '.head.sha = $h' "$S/pr.json" ;;
  "api repos/"*/branches/*) emit "{\"commit\":{\"sha\":\"$(cat "$S/branch_sha")\"}}" ;;
  "api repos/"*/compare/*)
    case "$*" in
      *"Accept: application/vnd.github.diff"*) cat "$S/diff" ;;
      *) jq -c '{files: .}' "$S/files.json" ;;
    esac ;;
  "api repos/"*/contents/*)
    ep="${2#repos/*/*/contents/}"; p="${ep%%\?ref=*}"; p="$(printf '%b' "${p//%/\\x}")"; ref="${ep##*\?ref=}"
    case "$*" in
      *"Accept: application/vnd.github.raw"*) f="$S/files/$ref/$p" ;;
      *) f="$S/dirs/$ref/$p.json" ;;
    esac
    [ -f "$f" ] && { cat "$f"; exit 0; }
    echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
  "api repos/"*) emit "$(cat "$S/repo.json")" ;;
  *) echo "gh stub: unexpected call: $*" >&2; exit 99 ;;
esac
STUB
chmod +x "$stubdir/gh"

# git stub: fails the one `ls-files -z -- <pathspec>` named by AAP_TEST_GITFAIL
# and hands every other call to the real git.
real_git="$(command -v git)"
cat >"$stubdir/git" <<STUB
#!/usr/bin/env bash
if [ -n "\${AAP_TEST_GITFAIL:-}" ]; then
  case "\$*" in *"ls-files -z -- \$AAP_TEST_GITFAIL") echo "git stub: failing ls-files" >&2; exit 128 ;; esac
fi
exec "$real_git" "\$@"
STUB
chmod +x "$stubdir/git"

diff_block() {  # diff_block <path> -> a one-line in-place change of <path>
  printf '%s\n' "diff --git a/$1 b/$1" 'index 1111111..2222222 100644' "--- a/$1" "+++ b/$1" \
    '@@ -1 +1 @@' '-a' '+b'
}
# files_of <path>... -> one "modified" entry each in files.json and one diff block each
files_of() {
  printf '%s\n' "$@" | jq -R . | jq -s 'map({filename: ., status: "modified"})' >"$state/files.json"
  local p; : >"$state/diff"
  for p in "$@"; do diff_block "$p" >>"$state/diff"; done
}
# added <path>... -> the same, as new files
added() {
  printf '%s\n' "$@" | jq -R . | jq -s 'map({filename: ., status: "added"})' >"$state/files.json"
  local p; : >"$state/diff"
  for p in "$@"; do
    printf '%s\n' "diff --git a/$p b/$p" 'new file mode 100644' 'index 0000000..2222222' \
      '--- /dev/null' "+++ b/$p" '@@ -0,0 +1 @@' '+b' >>"$state/diff"
  done
}
# renamed <from> <to> -> one rename
renamed() {
  jq -n --arg f "$1" --arg t "$2" '[{filename: $t, previous_filename: $f, status: "renamed"}]' >"$state/files.json"
  printf '%s\n' "diff --git a/$1 b/$2" 'similarity index 100%' "rename from $1" "rename to $2" >"$state/diff"
}
# listing <dir> [<extra name>...] -> what contents/<dir>?ref=<sha> lists: the
# base's entries plus the extra names
listing() {
  local d="$1"; shift
  mkdir -p "$(dirname "$state/dirs/$sha/$d")"
  { git -C "$repo" ls-tree --name-only "HEAD:$d"; printf '%s\n' "$@"; } | sed '/^$/d' \
    | jq -R '{name: .}' | jq -s . >"$state/dirs/$sha/$d.json"
}
heads() { printf '%s\n' "$@" >"$state/heads"; }
threads() {  # threads <isResolved> <first comment author __typename> <review state or "">
  jq -cn --argjson r "$1" --arg t "$2" --arg s "$3" \
    '{data:{repository:{pullRequest:{
      reviewThreads:{pageInfo:{hasNextPage:false}, nodes:[{isResolved:$r, comments:{nodes:[{author:{__typename:$t}}]}}]},
      latestOpinionatedReviews:{pageInfo:{hasNextPage:false},
        nodes:(if $s == "" then [] else [{state:$s, author:{__typename:"User"}}] end)}}}}}' >"$state/threads"
}
pr_set() { jq -c "$1" "$state/pr.json" >"$state/pr.next" && mv "$state/pr.next" "$state/pr.json"; }
reset_state() {
  rm -rf "$state"; mkdir -p "$state"
  echo '{"default_branch":"main"}' >"$state/repo.json"
  jq -cn --arg o "$owner" --arg n "$nwo" \
    '{state:"open", user:{login:$o}, head:{sha:"", repo:{full_name:$n}}, base:{ref:"main"}}' >"$state/pr.json"
  heads "$sha"
  threads true User ""
  echo "$base_sha" >"$state/branch_sha"
  echo "$sha" >"$state/review_sha"; echo APPROVED >"$state/review_state"
  echo 0 >"$state/review_rc"; echo 0 >"$state/dismiss_rc"
  local d; for d in dot dot/claude dot/claude/rules dot/nvim dot/agy-cli dot/gemini-config dot/git dot/systemd-user; do listing "$d"; done
  files_of docs/a.md
  run_env=(AAP_PR=42 "AAP_HEAD_SHA=$sha" AAP_REF=refs/heads/main "AAP_ACTOR=$owner" "AAP_REPO=$nwo")
}

# aap <script> [VAR=value...]: runs <script> (a file of a checkout, a copy of the script);
# rc in $rc, stderr in $tmp/err. timeout: a mutant that loops must not hang the suite.
aap() {
  local s="$1"; shift
  : >"$tmp/log"
  rc=0
  (cd "$tmp" && timeout 30 env AAP_TEST_LOG="$tmp/log" AAP_TEST_STATE="$state" \
    PATH="$stubdir:$PATH" GH_TOKEN=dummy "${run_env[@]}" "$@" bash "$s") >/dev/null 2>"$tmp/err" || rc=$?
}
approved() { grep -q '^api -X POST ' "$tmp/log"; }
dismissed() { grep -q '^api -X PUT .*/dismissals' "$tmp/log"; }
# refused: failed, and never posted a review
refused() { [ "$rc" -ne 0 ] && ! approved; }

# --- control: the stub is what the script's review reaches --------------------
reset_state
aap "$repo/.github/scripts/approve-agent-pr.sh"
if [ "$rc" -eq 0 ] \
  && [ "$(grep '^api -X POST' "$tmp/log")" = "api -X POST repos/$nwo/pulls/42/reviews --hostname github.com -f commit_id=$sha -f event=APPROVE -f body=Approved by the approve workflow: every gate passed for $sha." ] \
  && ! dismissed \
  && grep -qFx "api repos/$nwo/compare/$base_sha...$sha --hostname github.com" "$tmp/log" \
  && grep -qFx "api repos/$nwo/compare/$base_sha...$sha --hostname github.com -H Accept: application/vnd.github.diff" "$tmp/log" \
  && [ "$(PATH="$stubdir:$PATH" command -v gh)" = "$stubdir/gh" ]; then
  echo "ok: control: gh resolves to the stub; the happy path approves through it with commit_id=<SHA> and event=APPROVE, judging base...SHA"
else echo "FAIL: happy path rc=$rc log=$(cat "$tmp/log") err=$(cat "$tmp/err")"; fail=1; fi

# --- checks, as functions so mutants can rerun them ---------------------------
# Each takes the script to run and returns 0 when it behaves as specified.

ck_happy() {
  reset_state; aap "$1"; [ "$rc" -eq 0 ] && approved && ! dismissed || return 1
  # a rule edited in place under a directory whose entries do not change
  reset_state; files_of dot/claude/rules/a.md; aap "$1"; [ "$rc" -eq 0 ] && approved || return 1
  # a rule added beside it: dot/claude's entries stay the same
  reset_state; added dot/claude/rules/b.md; aap "$1"; [ "$rc" -eq 0 ] && approved || return 1
  # a wrapper that no setting grants, and a build dir whose binary nobody grants
  reset_state; files_of bin/plain src/r/main.go; aap "$1"; [ "$rc" -eq 0 ] && approved
}
ck_inputs() {  # malformed input stops before any gh call
  local kv
  for kv in AAP_PR= AAP_PR=4x AAP_PR=0 AAP_PR=-1 "AAP_HEAD_SHA=${sha:0:39}" "AAP_HEAD_SHA=${sha^^}" \
            AAP_REPO= AAP_REPO=a AAP_REPO=a/b/c AAP_REPO=./b AAP_REPO=a/..; do
    reset_state; aap "$1" "$kv"
    [ "$rc" -ne 0 ] && [ ! -s "$tmp/log" ] || return 1
  done
}
ck_ref() {
  reset_state; aap "$1" AAP_REF=refs/heads/other; [ "$rc" -ne 0 ] && [ ! -s "$tmp/log" ] || return 1
  reset_state; aap "$1" AAP_REF=refs/tags/main; [ "$rc" -ne 0 ] && [ ! -s "$tmp/log" ] || return 1
  # main has to be the default branch too
  # (the PR targets that default branch, so only this check can refuse it)
  reset_state; echo '{"default_branch":"trunk"}' >"$state/repo.json"; pr_set '.base.ref = "trunk"'
  aap "$1"; refused
}
ck_actor() {
  # not on the allowlist, even as the PR's author
  reset_state; pr_set '.user.login = "someone"'; aap "$1" AAP_ACTOR=someone; refused || return 1
  # on the allowlist but not the PR's author
  reset_state; pr_set '.user.login = "someone"'; aap "$1"; refused
}
ck_pr() {
  reset_state; pr_set '.state = "closed"'; aap "$1"; refused || return 1
  reset_state; pr_set '.head.repo.full_name = "fork-owner/example-repo"'; aap "$1"; refused || return 1
  reset_state; pr_set '.head.repo = null'; aap "$1"; refused || return 1
  reset_state; pr_set '.base.ref = "release"'; aap "$1"; refused || return 1
  reset_state; pr_set '.user.login = ""'; aap "$1"; refused || return 1
  reset_state; pr_set 'del(.head)'; aap "$1"; refused || return 1
  # the head is not the SHA from the start: nothing is compared
  reset_state; heads "$other_sha"; aap "$1"; refused && ! grep -q compare "$tmp/log"
}
ck_human() {  # gh-request-approval's human-review gate
  reset_state; threads false User ""; aap "$1"; refused && grep -q 'started by a human' "$tmp/err" || return 1
  reset_state; threads true User CHANGES_REQUESTED; aap "$1"; refused && grep -q CHANGES_REQUESTED "$tmp/err" || return 1
  # a thread a bot started does not stop it
  reset_state; threads false Bot ""; aap "$1"; [ "$rc" -eq 0 ] && approved
}
ck_head_race() {
  # moved while it was judged: no review
  reset_state; heads "$sha" "$other_sha"; aap "$1"; refused || return 1
  # moved right after the review: the review is dismissed and the run fails
  reset_state; heads "$sha" "$sha" "$other_sha"; aap "$1"
  [ "$rc" -ne 0 ] && approved && dismissed \
    && grep -qF "api -X PUT repos/$nwo/pulls/42/reviews/7/dismissals" "$tmp/log" || return 1
  # the read after the review fails: dismissed as well
  reset_state; heads "$sha" "$sha" FAIL; aap "$1"; [ "$rc" -ne 0 ] && dismissed || return 1
  # a dismissal that fails is reported, and the run fails
  reset_state; heads "$sha" "$sha" "$other_sha"; echo 1 >"$state/dismiss_rc"; aap "$1"
  [ "$rc" -ne 0 ] && grep -q 'FAILED' "$tmp/err"
}
ck_review_response() {  # a response that is not an approval of the SHA fails the run
  # the response still names a review: it is dismissed
  reset_state; echo COMMENTED >"$state/review_state"; aap "$1"; [ "$rc" -ne 0 ] && dismissed || return 1
  reset_state; echo "$other_sha" >"$state/review_sha"; aap "$1"; [ "$rc" -ne 0 ] && dismissed || return 1
  # a failed POST may have recorded an approval: the message says to check by hand
  reset_state; echo 1 >"$state/review_rc"; aap "$1"; [ "$rc" -ne 0 ] && grep -q 'by hand' "$tmp/err"
}
ck_b_gates() {  # gh-request-approval's protected paths and content check, and completeness
  # each asserts its own gate's reason: gate 5 skipped would still be refused by
  # the base-commit check
  reset_state; files_of .github/workflows/x.yml; aap "$1"; refused && grep -q 'never approved this way' "$tmp/err" || return 1
  reset_state; files_of a/.claude/x.md; aap "$1"; refused && grep -q 'never approved this way' "$tmp/err" || return 1
  reset_state; files_of dot/claude/settings.json; aap "$1"; refused && grep -q 'settings file' "$tmp/err" || return 1
  # a symlink (mode 120000) under any name
  reset_state; files_of docs/link
  printf '%s\n' 'diff --git a/docs/link b/docs/link' 'new file mode 120000' 'index 0000000..1111111' \
    '--- /dev/null' '+++ b/docs/link' '@@ -0,0 +1 @@' '+target' >"$state/diff"
  aap "$1"; refused || return 1
  # the diff holds fewer files than the compare lists
  reset_state; files_of docs/a.md docs/b.md; diff_block docs/a.md >"$state/diff"; aap "$1"; refused || return 1
  # 100 files or more
  reset_state; files_of $(seq -f 'docs/%g.md' 1 100); aap "$1"; refused
}
ck_base_moved() {  # the default branch's tip is not the checked-out commit
  reset_state; echo "$other_sha" >"$state/branch_sha"; aap "$1"; refused
}
ck_targets() {  # this repo's targets, each alone (both sides of a rename)
  local p
  for p in bin/lib/new.sh githooks/pre-commit bin/deploy.sh dot/gemini-config/hooks.json \
           bin/wrap bin/linked bin/realimpl bin/colon bin/hookimpl bin/abshook bin/agywrap \
           bin/gemhook src/q/main.go rc/bashrc rc/new dot/git/config dot/tmux.conf \
           dot/systemd-user/job.service bin/timerjob; do
    reset_state; files_of "$p"; aap "$1"; refused && grep -qF "$p" "$tmp/err" || { echo "  (target $p)"; return 1; }
  done
  reset_state; renamed bin/wrap docs/wrap.md; aap "$1"; refused || return 1
  reset_state; renamed docs/a.md bin/hookimpl; aap "$1"; refused
}
ck_linkmap() {  # deploy's link map: entries of dot/ and of a touched dot/<dir>/
  reset_state; added dot/newtool/x; listing dot newtool; aap "$1"; refused || return 1
  reset_state; added dot/claude/newfile.md; listing dot/claude newfile.md; aap "$1"; refused || return 1
  reset_state; added dot/newfile; listing dot newfile; aap "$1"; refused || return 1
  # an entry that is gone at the head (its listing lacks one name)
  reset_state; files_of dot/nvim/init.lua; echo '[{"name":"other.lua"}]' >"$state/dirs/$sha/dot/nvim.json"
  aap "$1"; refused && grep -q 'entries differ' "$tmp/err" || return 1
  # a file renamed out of dot/<dir>/ brings that dir in through previous_filename
  reset_state; renamed dot/nvim/init.lua docs/init.lua; echo '[{"name":"other.lua"}]' >"$state/dirs/$sha/dot/nvim.json"
  aap "$1"; refused && grep -q 'entries differ' "$tmp/err" || return 1
  # a listing that cannot be read counts as a refusal too
  reset_state; files_of dot/nvim/init.lua; rm "$state/dirs/$sha/dot/nvim.json"; aap "$1"; refused
}

ck_case() {  # a target or dot/ spelled in another case (one file on a case-insensitive FS)
  local p
  for p in BIN/lib/new.sh Githooks/pre-commit bin/Deploy.sh Bin/Wrap RC/bashrc Dot/Git/config Dot/newtool/x; do
    reset_state; files_of "$p"; aap "$1"; refused && grep -qF "$p" "$tmp/err" || { echo "  (case $p)"; return 1; }
  done
  # a target that itself has capitals (a granted bin/MixedCmd; the src/MixDir/
  # prefix of a granted built binary), hit by the same spelling and by another
  for p in bin/MixedCmd bin/mixedcmd BIN/MIXEDCMD src/MixDir/main.go src/mixdir/main.go; do
    reset_state; files_of "$p"; aap "$1"; refused && grep -qF "$p" "$tmp/err" || { echo "  (capital target $p)"; return 1; }
  done
}

ck_fail_closed() {  # what the gate cannot read or recognise refuses
  local pat f
  for pat in dot 'dot/*.service' 'src/*/Makefile'; do
    reset_state; aap "$1" "AAP_TEST_GITFAIL=$pat"; refused && grep -q 'ls-files' "$tmp/err" || { echo "  (ls-files $pat)"; return 1; }
  done
  # a granted name outside [A-Za-z0-9_.-] (a glob)
  f="$repo/dot/claude/settings.json"; cp "$f" "$tmp/settings.orig"
  sed 's|"Bash(wrap \*)"|"Bash(gh-pr-*)"|' "$tmp/settings.orig" >"$f"
  reset_state; aap "$1"; local r=$rc; cp "$tmp/settings.orig" "$f"
  { [ "$r" -ne 0 ] && ! approved && grep -q 'unexpected command name' "$tmp/err"; } || { echo "  (odd name)"; return 1; }
  # an Exec line and a Makefile that cannot be read (a read error is not "no match")
  for f in dot/systemd-user/job.service src/q/Makefile; do
    chmod 000 "$repo/$f"
    if [ ! -r "$repo/$f" ]; then
      reset_state; aap "$1"; r=$rc; chmod 644 "$repo/$f"
      { [ "$r" -ne 0 ] && ! approved && grep -q 'cannot read' "$tmp/err"; } || { echo "  (unreadable $f)"; return 1; }
    else chmod 644 "$repo/$f"; fi
  done
}

checks="ck_happy ck_inputs ck_ref ck_actor ck_pr ck_human ck_head_race ck_review_response ck_b_gates ck_base_moved ck_targets ck_linkmap ck_case ck_fail_closed"
for c in $checks; do
  if "$c" "$repo/.github/scripts/approve-agent-pr.sh"; then echo "ok: $c"
  else echo "FAIL: $c rc=$rc log=$(cat "$tmp/log") err=$(cat "$tmp/err")"; fail=1; fi
done

# A settings file the default branch cannot parse refuses rather than drop its grants.
cp -a "$repo" "$tmp/repo-bad"
printf '{ not json\n' >"$tmp/repo-bad/dot/claude/settings.json"
git -C "$tmp/repo-bad" -c user.name=t -c user.email=t@example.invalid commit -qam bad
reset_state; git -C "$tmp/repo-bad" rev-parse HEAD >"$state/branch_sha"
aap "$tmp/repo-bad/.github/scripts/approve-agent-pr.sh"
if refused && grep -q 'cannot read the command names' "$tmp/err"; then
  echo "ok: an unparsable settings file on the default branch refuses"
else echo "FAIL: unparsable settings rc=$rc err=$(cat "$tmp/err")"; fail=1; fi

# --- discrimination (evidence-over-guesswork §4) -------------------------------
# The script is new, so its checks are mutated one at a time; each mutant must
# break the check that covers it. A mutant replaces one literal string that has
# to occur exactly once (so a mutant is never a textual no-op or ambiguous), must still
# parse, sits beside the script so it judges the same checkout, and runs only
# against the stub.
expect_broken() {  # expect_broken <name> <old literal> <new literal> <check>
  local m="$repo/.github/scripts/mutant-$1.sh" src rest
  src="$(cat "$script_src")"
  rest="${src#*"$2"}"
  if [ "$rest" = "$src" ] || [ "${rest#*"$2"}" != "$rest" ]; then
    echo "FAIL: mutant '$1': the string does not occur exactly once"; fail=1; return
  fi
  printf '%s\n' "${src/"$2"/"$3"}" >"$m"
  bash -n "$m" || { echo "FAIL: mutant '$1' does not parse"; fail=1; return; }
  if ! "$4" "$m"; then echo "ok: mutant '$1' breaks $4"
  else echo "FAIL: mutant '$1' still passes $4"; fail=1; fi
  rm -f "$m"
}
# expect_broken_lib: the same for bin/lib/approve-dotrc.sh. The mutant replaces
# only the fixture's working-tree copy of the lib, which nothing the script
# judges reads, and is run through the unchanged script; the copy is put back
# from the source afterwards.
expect_broken_lib() {  # expect_broken_lib <name> <old literal> <new literal> <check>
  local lib="$repo/bin/lib/approve-dotrc.sh" lib_src="$src_root/bin/lib/approve-dotrc.sh" src rest
  src="$(cat "$lib_src")"
  rest="${src#*"$2"}"
  if [ "$rest" = "$src" ] || [ "${rest#*"$2"}" != "$rest" ]; then
    echo "FAIL: lib mutant '$1': the string does not occur exactly once"; fail=1; return
  fi
  printf '%s\n' "${src/"$2"/"$3"}" >"$lib"
  if ! bash -n "$lib"; then
    echo "FAIL: lib mutant '$1' does not parse"; fail=1
  elif ! "$4" "$repo/.github/scripts/approve-agent-pr.sh"; then echo "ok: lib mutant '$1' breaks $4"
  else echo "FAIL: lib mutant '$1' still passes $4"; fail=1; fi
  cp "$lib_src" "$lib"
}
expect_broken noprcheck '[[ "$pr" =~ ^[1-9][0-9]*$ ]]' 'true' ck_inputs
expect_broken noshacheck '[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || aap_die "head_sha' 'true || aap_die "head_sha' ck_inputs
expect_broken nodotdot '*/./*|*/../*) aap_die' '*/.nothing/*) aap_die' ck_inputs
expect_broken noref '[ "$ref" = refs/heads/main ]' 'true' ck_ref
expect_broken nodefault '[ "$default_branch" = main ]' 'true' ck_ref
expect_broken noallow '[ "$ok" -eq 1 ]' 'true' ck_actor
expect_broken noauthor '[ "$author" = "$actor" ]' 'true' ck_actor
expect_broken nostate '[ "$state" = open ]' 'true' ck_pr
expect_broken nofork '[ "$head_repo" = "$nwo" ]' 'true' ck_pr
expect_broken nobase '[ "$base_ref" = "$default_branch" ]' 'true' ck_pr
# Not mutated alone, being double guards: the field count after a failed PR read
# (every field check below it refuses the fields of a failed read too), and the
# failure of the read after the review (an empty head differs from the SHA).
expect_broken nohead1 '[ "$head" = "$sha" ] || aap_die "#$pr head is $head, not $sha"' 'true' ck_pr
expect_broken nohead2 '[ "$head" = "$sha" ] || aap_die "#$pr head moved' 'true || aap_die "#$pr head moved' ck_head_race
expect_broken nohead3 'if ! head="$(aap_head "$nwo" "$pr")" || [ "$head" != "$sha" ]; then' 'if false; then' ck_head_race
expect_broken nodismissfail '|| aap_die "#$pr head is ${head:-unknown}, not $sha, and dismissing' '|| true "' ck_head_race
expect_broken noreviewcheck 'select(.state == "APPROVED" and .commit_id == $s) | ' '' ck_review_response
expect_broken nopaths '  gra_check_paths "$nwo"' '  : gra_check_paths "$nwo"' ck_b_gates
expect_broken nocontent '  gra_check_content "$nwo"' '  : gra_check_content "$nwo"' ck_b_gates
expect_broken nobasecheck '[ "$gra_base_sha" = "$(git -C "$aap_root" rev-parse HEAD)" ]' 'true' ck_base_moved
expect_broken_lib nofixed "'prefix bin/lib/' 'prefix githooks/' 'exact bin/deploy.sh' \\" '\' ck_targets
expect_broken_lib noexecuted "'prefix rc/' 'prefix dot/git/' 'prefix dot/systemd-user/' 'exact dot/tmux.conf'" "'exact nothing'" ck_targets
expect_broken_lib nosystemd "grep -oE '/bin/[A-Za-z0-9_.-]+'" "grep -oE '/nothing/'" ck_targets
expect_broken nohuman '  gra_check_human_reviews "${nwo%%/*}"' '  : gra_check_human_reviews "${nwo%%/*}"' ck_human
expect_broken_lib nofixedhooks "    'exact dot/gemini-config/hooks.json'" "    'exact nothing'" ck_targets
expect_broken_lib noallowlist 'capture("^(Bash|command)' 'capture("^(Nothing)' ck_targets
expect_broken_lib nocommandform 'capture("^(Bash|command)' 'capture("^(Bash)' ck_targets
expect_broken_lib nohooks '[(if $hooks_file == "1" then . else (.hooks // {}) end)' '[(empty)' ck_targets
expect_broken_lib nohooksjson '      hooks.json) ;;' '      hooks.json) continue ;;' ck_targets
expect_broken_lib nobasename '| (split("/") | last // "");' ';' ck_targets
expect_broken_lib nocolon '(split(":")[0] // "")' '.' ck_targets
expect_broken_lib nosymlink 'case "$real" in ../*|/*) ;; *) echo "exact $real" ;; esac' ':' ck_targets
expect_broken_lib nomakefile 'echo "prefix ${mk%/Makefile}/"' ':' ck_targets
expect_broken_lib nopathsread 'done <"$aap_scratch/paths"' 'done </dev/null' ck_targets
expect_broken_lib nolsdot '|| aap_die "git ls-files dot failed"' '|| true' ck_fail_closed
expect_broken_lib nolsservice '|| aap_die "git ls-files dot/*.service failed"' '|| true' ck_fail_closed
expect_broken_lib nolsmakefile '|| aap_die "git ls-files src/*/Makefile failed"' '|| true' ck_fail_closed
expect_broken_lib noexecrc '"$aap_root/$f" || [ $? -eq 1 ]' '"$aap_root/$f" || true' ck_fail_closed
expect_broken_lib nomakefilerc '*) aap_die "cannot read $mk" ;;' '*) ;;' ck_fail_closed
expect_broken_lib nonamedie '|| aap_die "unexpected command name' '|| continue; : "' ck_fail_closed
expect_broken nodismissresp '&& aap_dismiss "$nwo" "$pr" "$review_id" "The review response' '&& false "' ck_review_response
expect_broken nopostbyhand '; an approval may have been recorded: check #$pr and dismiss it by hand"' '"' ck_review_response
expect_broken_lib nolinkmap 'cmp -s "$aap_scratch/base-names" "$aap_scratch/head-names"' 'true' ck_linkmap
expect_broken_lib nosubdir 'dot/*/*) d="${p#dot/}"; dirs+=("dot/${d%%/*}") ;;' 'dot/*/*) ;;' ck_linkmap
expect_broken_lib notopdir '      dot/*) dirs+=(dot) ;;' '      dot/*) ;;' ck_linkmap
expect_broken_lib nodirsfile 'done <"$aap_scratch/dirs"' 'done </dev/null' ck_linkmap
expect_broken_lib nocaseexact 'exact) if [ "${p,,}" = "${t,,}" ]' 'exact) if [ "$p" = "$t" ]' ck_case
expect_broken_lib nocaseprefix 'prefix) if [[ "${p,,}" == "${t,,}"* ]]' 'prefix) if [[ "$p" == "$t"* ]]' ck_case
expect_broken_lib notargetcaseexact 'exact) if [ "${p,,}" = "${t,,}" ]' 'exact) if [ "${p,,}" = "$t" ]' ck_case
expect_broken_lib notargetcaseprefix 'prefix) if [[ "${p,,}" == "${t,,}"* ]]' 'prefix) if [[ "${p,,}" == "$t"* ]]' ck_case
expect_broken_lib nocasedot 'if [[ "${p,,}" == dot/* ]]; then' 'if false; then' ck_case
expect_broken_lib nonamesuffix '([^A-Za-z0-9_.-]|$)' '' ck_happy
expect_broken nodotrcrefuse 'if [ "${#aap_reasons[@]}" -ne 0 ]; then' 'if false; then' ck_targets

exit "$fail"
