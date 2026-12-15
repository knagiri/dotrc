#!/usr/bin/env bash
# Functional tests for claude-worktree's repo anchoring. Two throwaway git repos
# stand in for the "script repo" (dotrc) and an unrelated "cwd repo". We assert
# add-only mode prints a worktree path anchored to cwd's repo, and that the
# removed --global / --self flags (which anchored to the script's own repo) are
# rejected without creating anything. Worktrees live INSIDE the anchor repo at
# <anchor>/.worktrees/<name>.
# No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
src="$here/../bin/claude-worktree"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; git -C "$tmp" worktree prune 2>/dev/null; rm -rf "$tmp"' EXIT

# "script repo" = where a copy of claude-worktree lives (stands in for dotrc).
scriptrepo="$tmp/scriptrepo"
mkdir -p "$scriptrepo/bin"
cp "$src" "$scriptrepo/bin/claude-worktree"
cp -R "$here/../bin/lib" "$scriptrepo/bin/"
chmod +x "$scriptrepo/bin/claude-worktree"
git -C "$scriptrepo" init -q
git -C "$scriptrepo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init

# unrelated "cwd repo".
cwdrepo="$tmp/cwdrepo"
mkdir -p "$cwdrepo"
git -C "$cwdrepo" init -q
git -C "$cwdrepo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init

wt="$scriptrepo/bin/claude-worktree"

# Default: anchored to cwd repo -> "<cwdrepo>/.worktrees/def".
out="$(cd "$cwdrepo" && "$wt" def 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "${cwdrepo}/.worktrees/def" ]; then
  echo "ok: default anchors worktree to cwd repo"
else echo "FAIL: default anchor rc=$rc out=$out want=${cwdrepo}/.worktrees/def"; fail=1; fi

# --global and its old spelling --self are removed: anchoring to the script's
# repo while the delegator stays the calling session made cross-repo
# parent/child pairs. Each must exit 1, point at agent-spinoff --global, and
# leave no worktree or branch in EITHER repo (a flag silently ignored would
# instead create one in the cwd repo and exit 0). Add-only mode on purpose: a
# launch-mode call would, under a mutation that drops the rejection, reach the
# real agent launcher before the stubs further down are in place.
for flag in --global --self; do
  label="rej${flag#--}"
  err="$tmp/${label}.err"
  (cd "$cwdrepo" && "$wt" "$flag" "$label") >/dev/null 2>"$err"; rc=$?
  if [ "$rc" -eq 1 ] && grep -q 'agent-spinoff --global' "$err" \
     && [ ! -e "${cwdrepo}/.worktrees/${label}" ] && [ ! -e "${scriptrepo}/.worktrees/${label}" ] \
     && ! git -C "$cwdrepo" show-ref --verify --quiet "refs/heads/${label}" \
     && ! git -C "$scriptrepo" show-ref --verify --quiet "refs/heads/${label}"; then
    echo "ok: $flag is rejected, points at agent-spinoff, and creates nothing"
  else echo "FAIL: $flag rc=$rc err=$(cat "$err" 2>/dev/null)"; fail=1; fi
done

# Unknown flags still rejected (regression: parser didn't swallow everything).
(cd "$cwdrepo" && "$wt" --bogus name) >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: unknown flag still rejected" || { echo "FAIL: unknown flag accepted"; fail=1; }

# --- --seed -------------------------------------------------------------------
# A gitignored file in the cwd repo lands at the same relative path inside the new
# worktree (that's what lets a delegated session read it without a permission
# prompt). Nested dir exercised so the parent is created.
#
# .gitignore must be COMMITTED: `git worktree add` only checks out the branch, so
# an uncommitted .gitignore never reaches the worktree and the seeded copy would
# show up as untracked-but-not-ignored. Committing it is what makes the "seeded
# files never land in the delegate's commit" guarantee real -- and testable below.
mkdir -p "$cwdrepo/docs/specs"
echo "plan body" >"$cwdrepo/docs/specs/plan.md"
echo "docs/" >"$cwdrepo/.gitignore"
git -C "$cwdrepo" add .gitignore
git -C "$cwdrepo" -c user.email=t@t -c user.name=t commit -q -m ignore

out="$(cd "$cwdrepo" && "$wt" --seed docs/specs/plan.md seeded 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "${cwdrepo}/.worktrees/seeded/docs/specs/plan.md" 2>/dev/null)" = "plan body" ]; then
  echo "ok: --seed copies the file to the same relative path in the worktree"
else echo "FAIL: --seed copy rc=$rc out=$out"; fail=1; fi

# The seeded copy inherits the branch's .gitignore, so it stays ignored -- a
# delegated session running `git add -A` cannot sweep the spec into a commit.
# Empty `status --porcelain` is exactly that guarantee.
# (guard on the file existing too, so this can't pass vacuously when nothing copied)
st="$(git -C "${cwdrepo}/.worktrees/seeded" status --porcelain 2>/dev/null)"
if [ -f "${cwdrepo}/.worktrees/seeded/docs/specs/plan.md" ] && [ -z "$st" ]; then
  echo "ok: seeded gitignored file stays ignored in the worktree"
else echo "FAIL: seeded file is visible to git: ${st:-<file missing>}"; fail=1; fi

# A missing seed must fail BEFORE `git worktree add` -- otherwise the delegated
# session stalls on a file that never arrives, and an orphan worktree is left.
(cd "$cwdrepo" && "$wt" --seed docs/specs/nope.md missingseed) >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -d "${cwdrepo}/.worktrees/missingseed" ]; then
  echo "ok: missing --seed fails before the worktree is created"
else echo "FAIL: missing seed rc=$rc, worktree created?=$([ -d "${cwdrepo}/.worktrees/missingseed" ] && echo yes || echo no)"; fail=1; fi

# Seeds outside cwd's checkout have no relative path in the worktree -> reject.
echo outside >"$tmp/outside.md"
(cd "$cwdrepo" && "$wt" --seed "$tmp/outside.md" outsideseed) >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -d "${cwdrepo}/.worktrees/outsideseed" ]; then
  echo "ok: --seed outside the checkout is rejected"
else echo "FAIL: out-of-checkout seed accepted rc=$rc"; fail=1; fi

# --seed is repeatable and takes directories. Re-running over the now-existing
# worktree is what exercises the `rm -rf` before `cp -a`: copying a directory onto
# an existing directory of the same name nests it (docs/specs/specs) instead of
# replacing it, which would leave the delegate reading a stale spec one level up.
echo "note body" >"$cwdrepo/docs/note.md"
(cd "$cwdrepo" && "$wt" --seed docs/specs --seed docs/note.md multiseed) >/dev/null 2>&1; rc=$?
(cd "$cwdrepo" && "$wt" --seed docs/specs --seed docs/note.md multiseed) >/dev/null 2>&1; rc2=$?
if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ] \
   && [ "$(cat "${cwdrepo}/.worktrees/multiseed/docs/specs/plan.md" 2>/dev/null)" = "plan body" ] \
   && [ "$(cat "${cwdrepo}/.worktrees/multiseed/docs/note.md" 2>/dev/null)" = "note body" ] \
   && [ ! -e "${cwdrepo}/.worktrees/multiseed/docs/specs/specs" ]; then
  echo "ok: repeated --seed and directory seeds replace rather than nest on reseed"
else echo "FAIL: multi/dir seed rc=$rc rc2=$rc2 nested?=$([ -e "${cwdrepo}/.worktrees/multiseed/docs/specs/specs" ] && echo yes || echo no)"; fail=1; fi

# --- .delegate/ return channel -------------------------------------------------
# `.delegate/` is where a delegate leaves files it wants to hand back. It has to
# be readable from the worktree by relative path AND invisible to git, or an
# untracked directory would make `git-reap-gone` skip the worktree as unclean.
# The exclude entry is what buys the second half.
#
# The entry belongs in the repo-wide `.git/info/exclude` (the common dir's),
# which is what --git-path returns from inside a linked worktree AND the only
# copy git reads: the same pattern in `.git/worktrees/<name>/info/exclude`
# leaves the path un-ignored (git 2.43.0). Asserting the resolved location, not
# just the entry, is what would catch a "fix" that moves the write to the
# per-worktree path -- where it would stop working without failing.
(cd "$cwdrepo" && "$wt" delegatewt) >/dev/null 2>&1; rc=$?
ex="$(git -C "${cwdrepo}/.worktrees/delegatewt" rev-parse --path-format=absolute --git-path info/exclude 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$ex" = "$cwdrepo/.git/info/exclude" ] && grep -qxF '/.delegate/' "$ex"; then
  echo "ok: worktree creation adds /.delegate/ to the repo-wide exclude"
else echo "FAIL: exclude entry missing rc=$rc path=${ex:-<unresolved>}"; fail=1; fi

# `/.worktrees/` rides the same write, for the reason the layout change created:
# worktrees now sit INSIDE the main checkout, so without this the main checkout
# sees `.worktrees/` as untracked -- and `git add -A` there stages the worktree
# as an embedded gitlink. The global excludesFile (dot/git/ignore) only covers
# machines that ran bin/deploy.sh, so the repo-local entry is what makes this
# hold on a fresh clone or a CI runner.
if [ "$rc" -eq 0 ] && grep -qxF '/.worktrees/' "$ex"; then
  echo "ok: worktree creation adds /.worktrees/ to the repo-wide exclude"
else echo "FAIL: /.worktrees/ exclude entry missing rc=$rc"; fail=1; fi

# The point of that entry, measured on the MAIN checkout (not the worktree):
# status stays empty even though .worktrees/delegatewt exists on disk. Guard on
# the directory existing so this cannot pass vacuously. `core.excludesFile` is
# emptied so the host's own ~/.config/git/ignore -- which on a deployed machine
# already carries `/.worktrees/` -- cannot be what makes this pass.
#
# It has to be `core.excludesFile`, not GIT_CONFIG_GLOBAL: when the option is
# unset git falls back to `$XDG_CONFIG_HOME/git/ignore`, and that default is
# resolved independently of the global *config* file. Emptying GIT_CONFIG_GLOBAL
# only drops the setting, so the XDG ignore stays in force and this assertion
# would pass on a deployed machine even with the exclude write removed entirely
# (measured on git 2.54.0).
mainst="$(git -c core.excludesFile=/dev/null -C "$cwdrepo" status --porcelain 2>/dev/null)"
if [ -d "${cwdrepo}/.worktrees/delegatewt" ] && [ -z "$mainst" ]; then
  echo "ok: .worktrees/ stays invisible to the main checkout's git status"
else echo "FAIL: .worktrees/ visible in the main checkout: ${mainst:-<worktree missing>}"; fail=1; fi

# The point of the entry: a file dropped in .delegate/ leaves `status --porcelain`
# empty, which is exactly the predicate git-reap-gone gates on. Guard on the file
# existing so this cannot pass vacuously.
mkdir -p "${cwdrepo}/.worktrees/delegatewt/.delegate"
echo "pr body draft" >"${cwdrepo}/.worktrees/delegatewt/.delegate/pr-body.md"
st="$(git -C "${cwdrepo}/.worktrees/delegatewt" status --porcelain 2>/dev/null)"
if [ -f "${cwdrepo}/.worktrees/delegatewt/.delegate/pr-body.md" ] && [ -z "$st" ]; then
  echo "ok: files under .delegate/ stay invisible to git status"
else echo "FAIL: .delegate/ is visible to git: ${st:-<file missing>}"; fail=1; fi

# ...and the worktree is still removable without --force, which is the other half
# of what git-reap-gone needs.
git -C "$cwdrepo" worktree remove "${cwdrepo}/.worktrees/delegatewt" >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ]; then
  echo "ok: a worktree holding .delegate/ files is removable without --force"
else echo "FAIL: worktree remove refused a .delegate/-holding worktree rc=$rc"; fail=1; fi

# Re-running over an existing worktree dir must not append a second copy of the
# entry (the script reuses the dir rather than recreating it).
(cd "$cwdrepo" && "$wt" dupwt) >/dev/null 2>&1
(cd "$cwdrepo" && "$wt" dupwt) >/dev/null 2>&1; rc=$?
ex="$(git -C "${cwdrepo}/.worktrees/dupwt" rev-parse --path-format=absolute --git-path info/exclude 2>/dev/null)"
n="$(grep -cxF '/.delegate/' "$ex" 2>/dev/null || echo 0)"
nw="$(grep -cxF '/.worktrees/' "$ex" 2>/dev/null || echo 0)"
if [ "$rc" -eq 0 ] && [ "$n" -eq 1 ] && [ "$nw" -eq 1 ]; then
  echo "ok: a repeat run leaves exactly one of each exclude entry"
else echo "FAIL: exclude entry counts delegate=$n worktrees=$nw rc=$rc"; fail=1; fi

# An exclude the repo already wrote must survive: the script appends, never
# rewrites. Losing a user's pattern would be a silent regression.
printf '/scratch/\n' >>"$ex"
(cd "$cwdrepo" && "$wt" dupwt) >/dev/null 2>&1
if grep -qxF '/scratch/' "$ex" && [ "$(grep -cxF '/.delegate/' "$ex")" -eq 1 ] \
   && [ "$(grep -cxF '/.worktrees/' "$ex")" -eq 1 ]; then
  echo "ok: an existing exclude entry is preserved"
else echo "FAIL: existing exclude entry clobbered"; fail=1; fi

# A pre-existing exclude with NO trailing newline is a distinct case from the one
# above (that file already ends in "\n" from the earlier append). A hand-written
# `.git/info/exclude` commonly lacks a final newline, and appending straight onto
# that glues our pattern onto the last line -- e.g. `/scratch/` becomes
# `/scratch//.delegate/`, which is neither the original entry nor a working
# `/.delegate/` line. Use a dedicated repo so the accumulated exclude state from
# the tests above (which already has a trailing newline) can't mask this.
noeolrepo="$tmp/noeolrepo"
mkdir -p "$noeolrepo"
git -C "$noeolrepo" init -q
git -C "$noeolrepo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$noeolrepo/.git/info"
printf '/scratch/' >"$noeolrepo/.git/info/exclude" # deliberately no trailing newline

(cd "$noeolrepo" && "$wt" noeolwt) >/dev/null 2>&1; rc=$?
ex2="$noeolrepo/.git/info/exclude"
if [ "$rc" -eq 0 ] && [ "$(grep -cxF '/scratch/' "$ex2")" -eq 1 ] \
   && grep -qxF '/.delegate/' "$ex2" && grep -qxF '/.worktrees/' "$ex2"; then
  echo "ok: appending to a non-newline-terminated exclude preserves the existing entry"
else echo "FAIL: exclude corrupted: $(cat "$ex2" 2>/dev/null)"; fail=1; fi

# The append loop writes two patterns in one run, so the SECOND one lands on a
# file the first just extended. An empty exclude is the other end of that range
# (no last line to glue onto, and `[ -s ]` skips the newline fixup): both
# patterns must still come out as their own lines.
emptyrepo="$tmp/emptyexcluderepo"
mkdir -p "$emptyrepo"
git -C "$emptyrepo" init -q
git -C "$emptyrepo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
mkdir -p "$emptyrepo/.git/info"
: >"$emptyrepo/.git/info/exclude" # exists but empty
(cd "$emptyrepo" && "$wt" emptywt) >/dev/null 2>&1; rc=$?
ex3="$emptyrepo/.git/info/exclude"
if [ "$rc" -eq 0 ] && [ "$(grep -cxF '/.delegate/' "$ex3")" -eq 1 ] \
   && [ "$(grep -cxF '/.worktrees/' "$ex3")" -eq 1 ]; then
  echo "ok: both patterns land as their own lines in an empty exclude"
else echo "FAIL: empty-exclude append: $(cat "$ex3" 2>/dev/null)"; fail=1; fi

# --- default seeds declared in .claude/worktree-seed ---------------------------
# A repo names the gitignored files a delegate cannot work without (the config
# supplying its GitHub token, a local .env) in .claude/worktree-seed, and they
# are copied without --seed being given. Terms differ from an explicit --seed in
# one place: a listed path that is absent here is skipped, not fatal.

# No list at all -> unchanged behavior (nothing copied, worktree still created).
out="$(cd "$cwdrepo" && "$wt" nolist 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "${cwdrepo}/.worktrees/nolist" ] \
   && ! (cd "$cwdrepo" && "$wt" nolist2 2>&1 >/dev/null) | grep -q deprecated; then
  echo "ok: no .claude/worktree-seed is a no-op (and warns nothing)"
else echo "FAIL: absent seed list rc=$rc out=$out"; fail=1; fi

mkdir -p "$cwdrepo/.claude"
# Blank lines, a comment, and an entry this checkout does not have are all in the
# list on purpose: the first two must be ignored and the third must be SKIPPED,
# because the list is written once for the repo while any checkout may lack an
# entry. An explicit --seed of the same missing path would abort instead.
cat >"$cwdrepo/.claude/worktree-seed" <<'LIST'
# a comment line

mise.local.toml
does/not/exist.env
LIST
printf '[env]\n_.file = "~/.config/gh/personal.env"\n' >"$cwdrepo/mise.local.toml"

# Both legacy lists present: still one warning line (checked below).
mkdir -p "$cwdrepo/.agent"; printf '# nothing\n' >"$cwdrepo/.agent/worktree-seed"
err="$tmp/list-default-err"
out="$(cd "$cwdrepo" && "$wt" listdefault 2>"$err")"; rc=$?
rm -f "$cwdrepo/.agent/worktree-seed"
if [ "$rc" -eq 0 ] \
   && grep -Fq '_.file' "${cwdrepo}/.worktrees/listdefault/mise.local.toml" 2>/dev/null \
   && [ "$(grep -c 'seeded mise.local.toml' "$err")" = 1 ] \
   && [ ! -e "${cwdrepo}/.worktrees/listdefault/does" ]; then
  echo "ok: listed paths are seeded, missing ones skipped, comments ignored"
else echo "FAIL: seed list rc=$rc seeded=$(grep -c 'seeded mise.local.toml' "$err")"; fail=1; fi
# legacy_file_warns: with no dotrc.worktreeSeed, reading the legacy lists says so
# once on stderr, however many of them there are.
if [ "$(grep -c 'worktree-seed is deprecated' "$err")" = 1 ]; then
  echo "ok: legacy_file_warns (one warning line when the legacy list is read)"
else echo "FAIL: legacy_file_warns: $(cat "$err")"; fail=1; fi

# Naming a listed path explicitly as well must not copy or log it twice.
err="$tmp/list-explicit-err"
out="$(cd "$cwdrepo" && "$wt" --seed mise.local.toml listexplicit 2>"$err")"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fq '_.file' "${cwdrepo}/.worktrees/listexplicit/mise.local.toml" 2>/dev/null \
   && [ "$(grep -c 'seeded mise.local.toml' "$err")" = 1 ]; then
  echo "ok: a listed path also passed as --seed is not seeded twice"
else echo "FAIL: list/--seed overlap rc=$rc seeded=$(grep -c 'seeded mise.local.toml' "$err")"; fail=1; fi

# An entry escaping the checkout has no relative path in the worktree. Unlike a
# merely absent entry this is a bug in a committed, reviewed file, so it must
# fail loudly -- and before the worktree exists.
printf '../outside.md\n' >"$cwdrepo/.claude/worktree-seed"
(cd "$cwdrepo" && "$wt" listescape) >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -d "${cwdrepo}/.worktrees/listescape" ]; then
  echo "ok: a seed-list entry outside the checkout fails before the worktree is created"
else echo "FAIL: escaping list entry accepted rc=$rc"; fail=1; fi

# An absolute entry is rejected outright (same committed-and-reviewed reasoning
# as the escaping-entry case above), before the worktree is created.
printf '/etc/passwd\n' >"$cwdrepo/.claude/worktree-seed"
(cd "$cwdrepo" && "$wt" listabs) >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -d "${cwdrepo}/.worktrees/listabs" ]; then
  echo "ok: an absolute seed-list entry fails before the worktree is created"
else echo "FAIL: absolute list entry accepted rc=$rc"; fail=1; fi

# --- default seeds when cwd is ITSELF a linked worktree of the anchor repo ----
# The worktree is anchored to the MAIN working tree (via --git-common-dir), while
# the default seed list is read from cwd's own checkout -- here a linked
# worktree, whose toplevel differs from the anchor. Delegating FROM a linked
# worktree is this repo's primary workflow, so the list in that linked worktree
# must still be honored and land in the new worktree under the main checkout.
lwdefault="$tmp/cwdrepo-lw-default"
git -C "$cwdrepo" worktree add -q "$lwdefault" -b lw-default-branch
mkdir -p "$lwdefault/.claude"
printf 'mise.local.toml\n' >"$lwdefault/.claude/worktree-seed"
printf '[env]\n_.file = "~/.config/gh/personal.env"\n' >"$lwdefault/mise.local.toml"

err="$tmp/lw-default-err"
out="$(cd "$lwdefault" && "$wt" fromlwdefault 2>"$err")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "${cwdrepo}/.worktrees/fromlwdefault" ] \
   && grep -Fq '_.file' "${cwdrepo}/.worktrees/fromlwdefault/mise.local.toml" 2>/dev/null \
   && [ "$(grep -c 'seeded mise.local.toml' "$err")" = 1 ]; then
  echo "ok: default seed list is honored when cwd is a linked worktree of the anchor repo"
else echo "FAIL: linked-worktree default seed rc=$rc out=$out"; fail=1; fi

# --- default seeds declared in git config (dotrc.worktreeSeed) ----------------
# The config replaces the legacy list: --local only, and once it has a value the
# legacy files are not read. The legacy list's terms carry over (missing path
# skipped, absolute / escaping entry fatal before the worktree exists, --seed
# overlap deduplicated).
printf 'legacy-only.env\n' >"$cwdrepo/.claude/worktree-seed"
printf 'legacy\n' >"$cwdrepo/legacy-only.env"
printf 'local\n' >"$cwdrepo/.env.local"
printf '[env]\n_.file = "~/.config/gh/personal.env"\n' >"$cwdrepo/mise.local.toml"
git -C "$cwdrepo" config --local --add dotrc.worktreeSeed .env.local
git -C "$cwdrepo" config --local --add dotrc.worktreeSeed does/not/exist.env

# seed_from_git_config + config_wins_over_legacy_file + missing path skipped.
err="$tmp/cfg-seed-err"
out="$(cd "$cwdrepo" && "$wt" cfgseed 2>"$err")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "${cwdrepo}/.worktrees/cfgseed/.env.local" 2>/dev/null)" = "local" ] \
   && [ ! -e "${cwdrepo}/.worktrees/cfgseed/does" ]; then
  echo "ok: seed_from_git_config (declared paths copied, missing ones skipped)"
else echo "FAIL: seed_from_git_config rc=$rc out=$out err=$(cat "$err")"; fail=1; fi
if [ "$rc" -eq 0 ] && [ ! -e "${cwdrepo}/.worktrees/cfgseed/legacy-only.env" ] \
   && ! grep -q deprecated "$err"; then
  echo "ok: config_wins_over_legacy_file (legacy list not read, no warning)"
else echo "FAIL: config_wins_over_legacy_file: legacy copied or warned: $(cat "$err")"; fail=1; fi

# Overlap with an explicit --seed: copied and logged once.
err="$tmp/cfg-explicit-err"
out="$(cd "$cwdrepo" && "$wt" --seed .env.local cfgexplicit 2>"$err")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(grep -c 'seeded .env.local' "$err")" = 1 ]; then
  echo "ok: a configured path also passed as --seed is not seeded twice"
else echo "FAIL: config/--seed overlap rc=$rc seeded=$(grep -c 'seeded .env.local' "$err")"; fail=1; fi

# A global value is not read (HOME is the sandbox's).
git -C "$cwdrepo" config --local --unset-all dotrc.worktreeSeed
git config --global --add dotrc.worktreeSeed .env.local
err="$tmp/cfg-global-err"
out="$(cd "$cwdrepo" && "$wt" cfgglobal 2>"$err")"; rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "${cwdrepo}/.worktrees/cfgglobal/.env.local" ] \
   && [ -e "${cwdrepo}/.worktrees/cfgglobal/legacy-only.env" ]; then
  echo "ok: a global dotrc.worktreeSeed is ignored (legacy list read instead)"
else echo "FAIL: global dotrc.worktreeSeed honored rc=$rc"; fail=1; fi
git config --global --unset-all dotrc.worktreeSeed

# config_absolute_path_rejected / outside: same exit code as a bad legacy line.
printf '/etc/passwd\n' >"$cwdrepo/.claude/worktree-seed"
(cd "$cwdrepo" && "$wt" legacyabs) >/dev/null 2>&1; legacy_rc=$?
printf 'legacy-only.env\n' >"$cwdrepo/.claude/worktree-seed"
for bad in /etc/passwd ../outside.md; do
  git -C "$cwdrepo" config --local --replace-all dotrc.worktreeSeed "$bad"
  label="cfgbad$(printf '%s' "$bad" | tr -cd 'a-z')"
  (cd "$cwdrepo" && "$wt" "$label") >/dev/null 2>&1; rc=$?
  if [ "$rc" -ne 0 ] && [ "$rc" -eq "$legacy_rc" ] && [ ! -d "${cwdrepo}/.worktrees/$label" ]; then
    echo "ok: config_absolute_path_rejected: '$bad' fails (rc=$rc, as a bad legacy line) before the worktree exists"
  else echo "FAIL: config entry '$bad' rc=$rc legacy_rc=$legacy_rc worktree?=$([ -d "${cwdrepo}/.worktrees/$label" ] && echo yes || echo no)"; fail=1; fi
done

# From a linked worktree: the shared local config applies there too.
git -C "$cwdrepo" config --local --replace-all dotrc.worktreeSeed .env.local
printf 'lw-local\n' >"$lwdefault/.env.local"
out="$(cd "$lwdefault" && "$wt" cfgfromlw 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "${cwdrepo}/.worktrees/cfgfromlw/.env.local" 2>/dev/null)" = "lw-local" ]; then
  echo "ok: dotrc.worktreeSeed is honored when cwd is a linked worktree (source is cwd's checkout)"
else echo "FAIL: config seed from linked worktree rc=$rc out=$out"; fail=1; fi
git -C "$cwdrepo" config --local --unset-all dotrc.worktreeSeed

# Removed again so the launch-mode tests below are unaffected by either.
rm -rf "$cwdrepo/.claude" "$cwdrepo/mise.local.toml" "$cwdrepo/.env.local" "$cwdrepo/legacy-only.env"

# --- session-launch mode (with a prompt) --------------------------------------
# We can't reproduce real tmux/claude behavior, so we stub `tmux` on PATH: it
# fails `has-session` (so the script proceeds) and records `new-session`'s argv
# (one element per line) to $TMUX_STUB_LOG. This lets us assert exactly how the
# launch command is built -- including the pane-return chain -- without spawning
# anything. `git` stays real (stub only shadows tmux).
stubbin="$tmp/stubbin"
mkdir -p "$stubbin"
cat >"$stubbin/tmux" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  has-session) exit 1 ;;                        # pretend no session exists yet
  new-session) printf '%s\n' "$@" >"$TMUX_STUB_LOG"; exit 0 ;;
  *) exit 0 ;;
esac
EOF
chmod +x "$stubbin/tmux"

# claude-worktree unconditionally calls `claude agents --json` to resolve the
# delegator name (and, in bg mode, to check for a colliding session) whenever a
# prompt is given -- including in the --tmux-mode tests below, which predate
# the more elaborate claude stub further down this file. Without a stub here,
# those tests would fall through to the AMBIENT claude on $PATH, making them
# depend on the host's live session roster (and call an external process from
# what should be a self-contained test). Default to an empty roster; tests that
# care about a specific roster override it via $CLAUDE_STUB_ROSTER.
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then
  if [ -n "${CLAUDE_STUB_ROSTER:-}" ]; then cat "$CLAUDE_STUB_ROSTER"; else printf '[]\n'; fi
  exit 0
fi
printf '%s\n' "$@" >"${CLAUDE_STUB_LOG:-/dev/null}"
printf 'backgrounded · %s\n' "${CLAUDE_STUB_ID:-abcd1234}"
EOF
chmod +x "$stubbin/claude"

# A bg launch with a resolvable delegator records the delegation through
# `claude-queue link`. The real binary is usually on PATH (bin/ is), and would
# write into the host's queue database, so every test gets this stub instead:
# one argv per call, space-joined, appended to $CQ_STUB_LOG, exiting with
# $CQ_STUB_RC. CLAUDE_QUEUE_DB is pointed into $tmp as a second guard, in case
# some test ever reaches a real claude-queue anyway.
export CLAUDE_QUEUE_DB="$tmp/never-the-real.db"
cat >"$stubbin/claude-queue" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"${CQ_STUB_LOG:-/dev/null}"
if [ -n "${CQ_STUB_REJECT_EXTRA:-}" ]; then
  case " $* " in *" --repo "*|*" --branch "*) echo "stub claude-queue: unknown flag" >&2; exit 1 ;; esac
fi
[ "${CQ_STUB_RC:-0}" = 0 ] || echo "stub claude-queue: failing on purpose" >&2
exit "${CQ_STUB_RC:-0}"
EOF
chmod +x "$stubbin/claude-queue"

# Every launch goes through `mise exec -C <worktree> --` when mise is on PATH
# (the --tmux pane's claude gets the worktree's mise env; a bg delegate only
# when this call starts the daemon). The real mise would read the
# host's global config and possibly install tools, so it is stubbed too: the
# argv goes to $MISE_STUB_LOG, and the command runs in <dir>, as mise does.
cat >"$stubbin/mise" <<'EOF'
#!/usr/bin/env bash
[ -z "${MISE_STUB_LOG:-}" ] || printf '%s\n' "$@" >>"$MISE_STUB_LOG"
[ "${1:-}" = exec ] || exit 0
shift
dir=.
while [ $# -gt 0 ]; do
  case "$1" in -C) dir="$2"; shift 2 ;; --) shift; break ;; *) shift ;; esac
done
cd "$dir" && exec "$@"
EOF
chmod +x "$stubbin/mise"

# Prompt carrying a space plus both quote kinds -- must survive as ONE argv
# element (the whole point of passing it separately, not folded into a string).
prompt='say "hi" it'\''s here'

# Inside tmux ($TMUX set): launch is wrapped in `bash -c` so claude's exit is
# chained to `switch-client -c <client> -t <origin_pane>` for each client showing
# the window, returning it to the pane we launched from. Assert the chain is
# wired (naming the client, never a bare switch-client) and quoting is intact.
# Which clients actually move is checked against a real tmux further down.
#
# --tmux keeps `acceptEdits` while the background launch moved to `auto`: a human
# sits with this session, so their judgment is preferred over the classifier's.
# Here the flag lives inside the `bash -c` command STRING (one log line, several
# tokens), so the mode is matched as the `--permission-mode <mode>` phrase rather
# than as a whole line.
log="$tmp/ns-in"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$log" TMUX=fake TMUX_PANE=%9
  "$wt" --tmux insess -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fq 'tmux switch-client -c "$c" -t "$2"' "$log" \
   && grep -Fxq '%9' "$log" \
   && grep -Fq -- '--permission-mode acceptEdits' "$log" \
   && ! grep -Fq -- '--permission-mode auto' "$log" \
   && grep -Fxq "$prompt" "$log" \
   && grep -A1 -Fx -- '-s' "$log" | grep -Fxq "$(basename "$cwdrepo")_insess" \
   && grep -q 'attach   : gts' <<<"$out"; then
  echo "ok: \$TMUX set wires switch-client back to origin pane, prompt intact, acceptEdits kept, session name is <repo>_<name>"
else
  echo "FAIL: in-tmux launch rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1
fi

# Outside tmux ($TMUX unset): no client to return, so claude runs directly (no
# wrapper, no switch-client) and the attach hint falls back to `tmux attach`.
# claude is exec'd directly here, so the mode is its own argv element (one per
# log line) -- assert acceptEdits present and the background mode's auto absent.
log="$tmp/ns-out"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$log"
  "$wt" --tmux nosess -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] \
   && ! grep -q 'switch-client' "$log" \
   && grep -Fxq 'claude' "$log" \
   && grep -A1 -Fx -- '--permission-mode' "$log" | grep -Fxq 'acceptEdits' \
   && ! grep -Fxq -- 'auto' "$log" \
   && grep -Fxq "$prompt" "$log" \
   && grep -A1 -Fx -- '-s' "$log" | grep -Fxq "$(basename "$cwdrepo")_nosess" \
   && grep -q 'attach   : tmux attach -t' <<<"$out"; then
  echo "ok: no \$TMUX launches claude directly, no pane-return chain, acceptEdits kept, session name is <repo>_<name>"
else
  echo "FAIL: out-of-tmux launch rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1
fi

# Omitting --model must leave the out-of-tmux launch byte-identical to before the
# flag existed: no `--model` in argv at all, so claude inherits its default model.
# (reuses the out-of-tmux log captured just above)
if ! grep -q -- '--model' "$tmp/ns-out" && ! grep -q 'model    :' <<<"$out"; then
  echo "ok: no --model in argv when the flag is omitted"
else
  echo "FAIL: --model leaked into a launch that did not ask for it"; fail=1
fi

# In-tmux the same check cannot grep for `--model`: the `bash -c` wrapper string
# carries that literal in BOTH branches, so a substring match there is vacuous
# (it passes even when the flag was never given). What actually decides is the
# model slot -- the trailing positional ($3) -- which must arrive EMPTY so the
# wrapper takes its else branch instead of running `claude --model ""`.
if [ -z "$(tail -n1 "$tmp/ns-in")" ]; then
  echo "ok: in-tmux model slot is empty when --model is omitted"
else
  echo "FAIL: in-tmux model slot is '$(tail -n1 "$tmp/ns-in")' without --model"; fail=1
fi

# --- pane return against a real tmux -------------------------------------------
# The wrapper string asserted above is run in a private tmux server (its own
# socket) with two real clients, script(1) giving each a terminal. claude is
# stubbed to wait on a gate file so the clients are in place before it exits.
#   viewed:   client A shows the wrapper's session, B another. Only A returns.
#   unviewed: neither shows it. Nobody moves -- the case a bare
#             `switch-client -t` gets wrong, since tmux then picks the most
#             recently active client and pulls it away from where it was.
# Skipped where tmux or util-linux script is missing.
return_e2e() { # <A's session> <A's session afterwards>
  local gone sock="$tmp/e2e.sock" gate="$tmp/e2e.gate" ebin="$tmp/e2ebin" wrapper origin want got s
  local -a T=(tmux -S "$sock" -f /dev/null) pids=()
  wrapper="$(grep -F 'switch-client' "$tmp/ns-in")"
  mkdir -p "$ebin"; rm -f "$gate"
  # The stub leaves a marker, so the case can prove the stub -- not a real
  # claude found on PATH -- is what ran in the pane.
  rm -f "$gate.ran"
  printf '#!/bin/sh\n: >"%s.ran"\nwhile [ ! -e "%s" ]; do sleep 0.05; done\n' "$gate" "$gate" >"$ebin/claude"
  chmod +x "$ebin/claude"
  # The other panes run sleep, not the default login shell: script(1) here has
  # /dev/null on stdin, so each client forwards an EOF to the pane it attaches
  # to, and a bare shell logs out on it. With the real HOME's shell startup
  # files it happened not to; under the sandbox HOME it does, the session ends
  # and its client vanishes.
  env -u TMUX -u TMUX_PANE "${T[@]}" new-session -d -s home -x 80 -y 24 sleep 600
  origin="$(env -u TMUX "${T[@]}" display-message -p -t home '#{pane_id}')"
  env -u TMUX "${T[@]}" new-session -d -s away sleep 600
  env -u TMUX "${T[@]}" new-session -d -s side sleep 600
  # PATH via env(1), not new-session -e: observed against tmux 3.6b, -e PATH
  # shows up in show-environment but not in the pane, which would run the real
  # claude here.
  env -u TMUX "${T[@]}" new-session -d -s work \
    env PATH="$ebin:$PATH" bash -c "$wrapper" bash "$prompt" "$origin" ""
  for s in "$1" away; do
    env -u TMUX -u TMUX_PANE TERM=xterm script -qfc "tmux -S $sock attach -t $s" /dev/null >/dev/null 2>&1 &
    pids+=($!)
  done
  want="$(printf '%s\n' "$1" away | sort | paste -sd' ')"
  for _ in $(seq 200); do
    got="$(env -u TMUX "${T[@]}" list-clients -F '#{client_session}' 2>/dev/null | sort | paste -sd' ')"
    [ "$got" = "$want" ] && break; sleep 0.05
  done
  # A timeout must fail: the unviewed case expects nobody to move, which is also
  # true if the clients never attached or the clause never ran.
  [ "$got" = "$want" ] || { echo "  clients never attached: on [$got], want [$want]"
    kill "${pids[@]}" 2>/dev/null; env -u TMUX "${T[@]}" kill-server 2>/dev/null; wait 2>/dev/null; return 1; }
  : >"$gate"
  # The window closes only after the return clause finishes, so its absence is
  # when the clients are final.
  for _ in $(seq 200); do
    env -u TMUX "${T[@]}" has-session -t =work 2>/dev/null || break; sleep 0.05
  done
  gone=0; env -u TMUX "${T[@]}" has-session -t =work 2>/dev/null || gone=1
  got="$(env -u TMUX "${T[@]}" list-clients -F '#{client_session}' 2>/dev/null | sort | paste -sd' ')"
  kill "${pids[@]}" 2>/dev/null; env -u TMUX "${T[@]}" kill-server 2>/dev/null; wait 2>/dev/null
  [ "$gone" = 1 ] || { echo "  the work session never closed: the return clause did not finish"; return 1; }
  [ -e "$gate.ran" ] || { echo "  the claude stub never ran in the pane"; return 1; }
  want="$(printf '%s\n' "$2" away | sort | paste -sd' ')"
  [ "$got" = "$want" ] || { echo "  clients on [$got], want [$want]"; return 1; }
}
if command -v tmux >/dev/null && script -qc true /dev/null >/dev/null 2>&1; then
  if return_e2e work home; then
    echo "ok: real tmux: the client showing the wrapper's window returns to the origin pane, the other stays"
  else echo "FAIL: real tmux: viewed-window return"; fail=1; fi
  if return_e2e side side; then
    echo "ok: real tmux: no client moves when none shows the wrapper's window"
  else echo "FAIL: real tmux: unviewed-window return moved a client"; fail=1; fi
else
  echo "skip: real tmux pane-return (tmux or script(1) unavailable)"
fi

# --- --model ------------------------------------------------------------------
# Inside tmux the model rides in as a positional arg ($3) of the `bash -c` wrapper
# rather than being folded into the command string, so it cannot break the
# pane-return chain. The alias reaching argv as its own element is what proves the
# flag was honored -- grepping the log for `--model` would be vacuous here (see
# the omitted-flag check above). Assert instead that the wrapper still guards on
# an empty $3, that the alias arrives, the chain survives, and the report names it.
log="$tmp/ns-model-in"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$log" TMUX=fake TMUX_PANE=%9
  "$wt" --tmux --model opus modelin -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fq 'if [ -n "$3" ]; then' "$log" \
   && grep -Fxq 'opus' "$log" \
   && grep -Fq 'tmux switch-client -c "$c" -t "$2"' "$log" \
   && grep -Fxq "$prompt" "$log" \
   && grep -q 'model    : opus' <<<"$out"; then
  echo "ok: --model reaches the in-tmux launch and is reported"
else
  echo "FAIL: in-tmux --model rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1
fi

# Outside tmux claude is exec'd directly, so `--model <alias>` must sit in argv
# as two adjacent elements ahead of the prompt.
log="$tmp/ns-model-out"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$log"
  "$wt" --tmux --model sonnet modelout -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -A1 -Fx -- '--model' "$log" | grep -Fxq 'sonnet' \
   && grep -A1 -Fx -- '--permission-mode' "$log" | grep -Fxq 'acceptEdits' \
   && ! grep -Fxq -- 'auto' "$log" \
   && grep -Fxq "$prompt" "$log" \
   && grep -q 'model    : sonnet' <<<"$out"; then
  echo "ok: --model reaches the out-of-tmux launch, which keeps acceptEdits, and is reported"
else
  echo "FAIL: out-of-tmux --model rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1
fi

# A dangling --model would otherwise swallow the worktree name as its value.
(cd "$cwdrepo" && "$wt" --model) >/dev/null 2>&1; [ $? -ne 0 ] \
  && echo "ok: --model without a value is rejected" \
  || { echo "FAIL: dangling --model accepted"; fail=1; }

# `--model ""` -- the common unset-variable expansion at a call site. Falling back
# to the inherited default here would run an unwatched delegation on a model the
# caller did not ask for, so it must fail loudly (and before the worktree exists).
(cd "$cwdrepo" && "$wt" --model "" emptymodel) >/dev/null 2>&1; rc=$?
if [ "$rc" -ne 0 ] && [ ! -d "${cwdrepo}/.worktrees/emptymodel" ]; then
  echo "ok: empty --model value is rejected before the worktree is created"
else echo "FAIL: empty --model accepted rc=$rc"; fail=1; fi

# --- remote-only branch resolution --------------------------------------------
# `-b <branch>` must resolve against LOCAL branches, then origin's remote-tracking
# branches, before falling back to "create new from current HEAD". A dedicated
# bare origin + clone (not cwdrepo/scriptrepo, to avoid interfering with the
# tests above) lets us push branches that never get a local tracking branch.

remotesrc="$tmp/remotesrc"
mkdir -p "$remotesrc"
git -C "$remotesrc" init -q
git -C "$remotesrc" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
# `git init`'s initial branch follows init.defaultBranch, which varies by
# environment (e.g. "master" instead of "main") -- pin it explicitly so the
# `checkout -q main` calls below don't fail on non-"main"-default setups.
git -C "$remotesrc" branch -q -M main

originbare="$tmp/origin.git"
git init -q --bare "$originbare"
# Push the initial commit to an explicit "main" ref, then point the bare repo's
# HEAD at it directly -- `git init --bare`'s HEAD follows init.defaultBranch,
# which varies by environment, so this is what makes `git clone` below check out
# the branch we actually intend ("main") rather than whatever the default was.
git -C "$remotesrc" push -q "$originbare" HEAD:refs/heads/main
git -C "$originbare" symbolic-ref HEAD refs/heads/main

# origin-only branch: pushed to origin, then deleted locally, so nothing but the
# remote-tracking ref (refs/remotes/origin/remoteonly) will exist in the clone.
git -C "$remotesrc" checkout -q -b remoteonly
echo "remote content" >"$remotesrc/remote.txt"
git -C "$remotesrc" add remote.txt
git -C "$remotesrc" -c user.email=t@t -c user.name=t commit -q -m "remote-only commit"
git -C "$remotesrc" push -q "$originbare" remoteonly
remote_only_sha="$(git -C "$remotesrc" rev-parse remoteonly)"
git -C "$remotesrc" checkout -q main
git -C "$remotesrc" branch -q -D remoteonly

# a branch that will exist BOTH locally (in the clone, below) and on origin, at
# DIFFERENT commits -- proves local takes precedence over same-named remote.
git -C "$remotesrc" checkout -q -b localdiff
echo "origin's localdiff content" >"$remotesrc/localdiff.txt"
git -C "$remotesrc" add localdiff.txt
git -C "$remotesrc" -c user.email=t@t -c user.name=t commit -q -m "origin's localdiff commit"
git -C "$remotesrc" push -q "$originbare" localdiff
git -C "$remotesrc" checkout -q main
git -C "$remotesrc" branch -q -D localdiff

clone2="$tmp/clone2"
git clone -q "$originbare" "$clone2"
clone_head_sha="$(git -C "$clone2" rev-parse HEAD)"

# Give the clone its OWN local "localdiff" branch, at a commit that differs from
# origin/localdiff (sanity-checked below so this can't pass vacuously).
git -C "$clone2" checkout -q -b localdiff main
echo "local's localdiff content" >"$clone2/localdiff.txt"
git -C "$clone2" add localdiff.txt
git -C "$clone2" -c user.email=t@t -c user.name=t commit -q -m "local's localdiff commit"
local_localdiff_sha="$(git -C "$clone2" rev-parse localdiff)"
origin_localdiff_sha="$(git -C "$clone2" rev-parse origin/localdiff)"
git -C "$clone2" checkout -q main

if [ "$local_localdiff_sha" = "$origin_localdiff_sha" ] || [ "$remote_only_sha" = "$clone_head_sha" ]; then
  echo "FAIL: test setup produced colliding shas, the assertions below would be vacuous"; fail=1
fi

# Case 1: branch absent locally but present on origin -> checked out at origin's
# commit (NOT built fresh from the clone's current HEAD, which is the bug) and
# tracking origin/<branch>.
out="$(cd "$clone2" && "$wt" remoteonlytest -b remoteonly 2>/dev/null)"; rc=$?
wt_sha="$(git -C "$out" rev-parse HEAD 2>/dev/null)"
wt_upstream="$(git -C "$out" rev-parse --abbrev-ref --symbolic-full-name "@{upstream}" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$wt_sha" = "$remote_only_sha" ] && [ "$wt_upstream" = "origin/remoteonly" ]; then
  echo "ok: remote-only branch checks out origin's commit and tracks origin/<branch>"
else
  echo "FAIL: remote-only branch rc=$rc sha=$wt_sha want=$remote_only_sha upstream=$wt_upstream want=origin/remoteonly"
  fail=1
fi

# Case 2: branch exists both locally and on origin, at different commits -> the
# LOCAL branch wins (must not be pulled from origin just because origin also
# has it).
out="$(cd "$clone2" && "$wt" localdifftest -b localdiff 2>/dev/null)"; rc=$?
wt_sha="$(git -C "$out" rev-parse HEAD 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$wt_sha" = "$local_localdiff_sha" ]; then
  echo "ok: local branch takes precedence over a same-named branch on origin"
else
  echo "FAIL: local-branch precedence rc=$rc sha=$wt_sha want=$local_localdiff_sha (origin has $origin_localdiff_sha)"
  fail=1
fi

# Case 3: branch absent from both local and origin -> created fresh. This clone
# has not diverged from origin, so its HEAD and origin's default are the same
# commit; which of the two the base came from is pinned down by the stale-clone
# section further below, where they differ.
out="$(cd "$clone2" && "$wt" newbranchtest -b brandnew 2>/dev/null)"; rc=$?
wt_sha="$(git -C "$out" rev-parse HEAD 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$wt_sha" = "$clone_head_sha" ]; then
  echo "ok: branch absent from both local and origin is created fresh"
else
  echo "FAIL: new-branch fallback rc=$rc sha=$wt_sha want=$clone_head_sha"; fail=1
fi

# --- new-branch base + fetch --------------------------------------------------
# A new branch must be based on origin's default branch, NOT on cwd's HEAD.
# cwd is routinely a long-lived linked worktree that has not pulled in days, and
# a delegate branched off it reads the repo's own files -- the ones a prompt
# names as the reference implementation -- at whatever version that stale base
# carried. Measured at 822 commits behind, on all three delegations out of one
# session. A dedicated bare origin + clone is used so the clone can be left
# deliberately stale without disturbing the repos above.
stalebare="$tmp/stale-origin.git"
git init -q --bare "$stalebare"
stalesrc="$tmp/stalesrc"
mkdir -p "$stalesrc"
git -C "$stalesrc" init -q
git -C "$stalesrc" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$stalesrc" branch -q -M main       # init.defaultBranch varies by environment
git -C "$stalesrc" push -q "$stalebare" HEAD:refs/heads/main
git -C "$stalebare" symbolic-ref HEAD refs/heads/main

staleclone="$tmp/staleclone"
git clone -q "$stalebare" "$staleclone"
stale_head="$(git -C "$staleclone" rev-parse HEAD)"

# origin moves AFTER the clone, and the clone never pulls.
echo "upstream moved on" >"$stalesrc/moved.txt"
git -C "$stalesrc" add moved.txt
git -C "$stalesrc" -c user.email=t@t -c user.name=t commit -q -m "commit the stale clone never saw"
git -C "$stalesrc" push -q "$stalebare" main
fresh_head="$(git -C "$stalesrc" rev-parse main)"

if [ "$stale_head" = "$fresh_head" ] \
   || [ "$(git -C "$staleclone" rev-parse origin/main)" != "$stale_head" ]; then
  echo "FAIL: test setup did not produce a stale clone, the assertions below would be vacuous"; fail=1
fi

# The case itself: branch created from origin's default, not from the stale HEAD.
# This needs BOTH halves of the change -- the leading fetch (or origin/main is as
# stale as HEAD) and taking the base from origin/HEAD.
out="$(cd "$staleclone" && "$wt" freshbase 2>/dev/null)"; rc=$?
wt_sha="$(git -C "$out" rev-parse HEAD 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$wt_sha" = "$fresh_head" ]; then
  echo "ok: a new branch is based on origin's default even when cwd's HEAD is stale"
else
  echo "FAIL: new-branch base rc=$rc sha=$wt_sha want=$fresh_head (cwd HEAD is $stale_head)"; fail=1
fi

# A new branch off a remote-tracking start point must NOT pick up that ref as
# its upstream (branch.autoSetupMerge would otherwise set it to origin/main).
# An untracked new branch has no upstream at all, so anything reading
# `@{upstream}` (my-create-pr's `git log @{upstream}..HEAD`, ahead/behind) is
# not silently measured against origin/main. (What actually pushes it is that skill's explicit
# `git push -u origin HEAD` -- NOT a plain `git push`, which would fail here:
# this repo sets neither push.default=current nor push.autoSetupRemote, so with
# no upstream configured git has nothing to push to.)
if git -C "$out" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' >/dev/null 2>&1; then
  echo "FAIL: new branch off origin's default has an upstream set (expected none)"; fail=1
else
  echo "ok: a new branch off origin's default has no upstream configured"
fi

# An EXISTING local branch must keep its own commit: the base only applies where
# a branch is being created. Rebasing a delegator's chosen branch onto origin
# would silently discard whatever it was pointed at.
git -C "$staleclone" branch -q keepme "$stale_head"
out="$(cd "$staleclone" && "$wt" keepmewt -b keepme 2>/dev/null)"; rc=$?
wt_sha="$(git -C "$out" rev-parse HEAD 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$wt_sha" = "$stale_head" ]; then
  echo "ok: an existing local branch is checked out as-is, not re-based on origin"
else
  echo "FAIL: local branch re-based rc=$rc sha=$wt_sha want=$stale_head"; fail=1
fi

# The chosen base is reported. A base decided silently is how the staleness above
# went unnoticed across three delegations, so the report is part of the fix.
# This goes through the ladder's 1st rung (origin/HEAD, which `git clone` always
# sets) -- the 2nd rung (origin/HEAD absent, falling back to origin/main) is
# exercised separately further below, since this case can't tell the two apart:
# origin/HEAD resolves to origin/main here regardless of which rung is taken.
log="$tmp/base-report"
out="$(cd "$staleclone" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log"
  "$wt" basereport -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq 'base     : origin/main (new branch)' <<<"$out"; then
  echo "ok: the report names the base a new branch was created from"
else echo "FAIL: base not reported rc=$rc out=$out"; fail=1; fi

# The leading fetch also fixes the neighbouring miss: a branch that exists on
# origin but was never fetched used to fall through to "create new", quietly
# ignoring the branch the delegation was told to work on. Push it only now, so
# it is still unfetched in the clone (the `wt` runs above each fetch) -- and
# assert that absence, or this case would pass without testing anything.
git -C "$stalesrc" checkout -q -b unfetched
echo "only on origin" >"$stalesrc/unfetched.txt"
git -C "$stalesrc" add unfetched.txt
git -C "$stalesrc" -c user.email=t@t -c user.name=t commit -q -m "branch pushed after the clone last fetched"
unfetched_sha="$(git -C "$stalesrc" rev-parse unfetched)"
git -C "$stalesrc" push -q "$stalebare" unfetched
git -C "$stalesrc" checkout -q main
if [ -n "$(git -C "$staleclone" rev-parse --verify --quiet origin/unfetched)" ]; then
  echo "FAIL: origin/unfetched already present in the clone, the assertion below would be vacuous"; fail=1
fi

out="$(cd "$staleclone" && "$wt" unfetchedwt -b unfetched 2>/dev/null)"; rc=$?
wt_sha="$(git -C "$out" rev-parse HEAD 2>/dev/null)"
wt_upstream="$(git -C "$out" rev-parse --abbrev-ref --symbolic-full-name "@{upstream}" 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$wt_sha" = "$unfetched_sha" ] && [ "$wt_upstream" = "origin/unfetched" ]; then
  echo "ok: a branch pushed since the last fetch is picked up instead of created fresh"
else
  echo "FAIL: unfetched branch rc=$rc sha=$wt_sha want=$unfetched_sha upstream=$wt_upstream"; fail=1
fi

# --- new_base ladder, 2nd rung: origin/HEAD absent, origin/main present -------
# freshbase/keepmewt/basereport/unfetchedwt above all resolve through
# origin/HEAD, since `git clone` always sets that ref -- none of them exercise
# the `elif git rev-parse --verify --quiet origin/main` branch, and deleting
# that elif still leaves every case above passing. A dedicated clone with
# origin/HEAD explicitly dropped is what actually forces the 2nd rung.
headclone="$tmp/headclone"
git clone -q "$stalebare" "$headclone"
git -C "$headclone" symbolic-ref -d refs/remotes/origin/HEAD

# git >= 2.47 defaults remote.<name>.followRemoteHEAD to "create", which makes
# a bare `git fetch` (the wrapper's leading step) silently RECREATE the
# origin/HEAD symref we just deleted -- and since it recreates it pointing at
# origin/main, the 1st rung's sha and report string both match what the 2nd
# rung would also produce, so the elif below would go untested without ever
# failing (confirmed against git's own config docs and a throwaway-repo
# fetch; git 2.43 here predates the setting and ignores the unknown key as a
# no-op, so this line is inert locally but load-bearing on newer git in CI).
git -C "$headclone" config remote.origin.followRemoteHEAD never

# Advance the clone's own HEAD past origin/main (a local-only commit, never
# pushed) so the 2nd rung (origin/main) and the 3rd rung (cwd's HEAD, the
# no-origin-default fallback) would produce DIFFERENT shas here. Without this,
# both rungs land on the same commit in this clone and the sha check below
# would pass even with the elif deleted -- as observed while mutation-testing
# this case (see evidence-over-guesswork.md §4).
echo "local-only, never pushed" >"$headclone/local.txt"
git -C "$headclone" add local.txt
git -C "$headclone" -c user.email=t@t -c user.name=t commit -q -m "diverges headclone from origin/main"
head_local_sha="$(git -C "$headclone" rev-parse HEAD)"
if [ "$head_local_sha" = "$fresh_head" ]; then
  echo "FAIL: test setup did not diverge headclone from origin/main, the assertion below would be vacuous"; fail=1
fi

out="$(cd "$headclone" && "$wt" headfallback 2>/dev/null)"; rc=$?
wt_sha="$(git -C "$out" rev-parse HEAD 2>/dev/null)"
if [ "$rc" -eq 0 ] && [ "$wt_sha" = "$fresh_head" ]; then
  echo "ok: with origin/HEAD absent, a new branch falls back to origin/main"
else
  echo "FAIL: origin/HEAD-absent fallback rc=$rc sha=$wt_sha want=$fresh_head"; fail=1
fi

# The leading `git fetch origin` inside `wt` must not have recreated
# origin/HEAD behind our back (see the followRemoteHEAD comment above) -- if
# it did, the sha check above would have passed via the 1st rung instead of
# the 2nd, same as if the elif had been deleted outright.
if git -C "$headclone" symbolic-ref -q refs/remotes/origin/HEAD >/dev/null; then
  echo "FAIL: origin/HEAD was recreated by fetch, the sha check above did not test the 2nd rung"; fail=1
fi

out="$(cd "$headclone" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$tmp/base-report-headfallback"
  "$wt" headfallbackreport -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq 'base     : origin/main (new branch)' <<<"$out"; then
  echo "ok: the report names origin/main as the base when origin/HEAD is absent"
else echo "FAIL: origin/HEAD-absent base not reported rc=$rc out=$out"; fail=1; fi

# A failing fetch must not abort the launch -- offline, or a checkout with no
# `origin` at all, is not a reason to refuse a delegation. It degrades to the
# previous behavior (cwd's HEAD as the base) and says so, since in add-only mode
# the report above is not printed and this is the one case worth noticing.
# cwdrepo has no remote, so `git fetch origin` fails outright.
err="$tmp/nofetch-err"
out="$(cd "$cwdrepo" && "$wt" nofetch 2>"$err")"; rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "${cwdrepo}/.worktrees/nofetch" ] \
   && grep -q 'git fetch origin failed' "$err" \
   && grep -q "no origin/HEAD or origin/main" "$err" \
   && [ "$(git -C "$out" rev-parse HEAD 2>/dev/null)" = "$(git -C "$cwdrepo" rev-parse HEAD)" ]; then
  echo "ok: a failing fetch warns and falls back to cwd's HEAD instead of aborting"
else
  echo "FAIL: fetch-failure fallback rc=$rc out=$out"; sed 's/^/  err| /' "$err" 2>/dev/null; fail=1
fi

# --- background launch mode (default when a prompt is given) ------------------
# `claude` is stubbed on PATH: `--bg` records its argv and prints the real
# banner shape, `agents --json` prints a roster fixture. Nothing is spawned.
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then cat "$CLAUDE_STUB_ROSTER"; exit 0; fi
printf '%s\n' "$@" >"$CLAUDE_STUB_LOG"
printf 'Starting background service…\n'
printf 'backgrounded · %s\n' "${CLAUDE_STUB_ID:-abcd1234}"
printf '  claude attach %s    open in this terminal\n' "${CLAUDE_STUB_ID:-abcd1234}"
EOF
chmod +x "$stubbin/claude"

emptyroster="$tmp/roster-empty.json"
echo '[]' >"$emptyroster"

# Default (no --tmux): claude --bg is launched in permission mode `auto` (NOT
# acceptEdits -- nobody is attached to answer a prompt; see the script header),
# the short id is lifted out of the banner, and the report tells the user how to
# attach. The mode is asserted as the element right after --permission-mode, and
# acceptEdits asserted absent, so a partial rename can't pass.
log="$tmp/bg-default"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" bgdefault -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fxq -- '--bg' "$log" \
   && grep -A1 -Fx -- '--permission-mode' "$log" | grep -Fxq 'auto' \
   && ! grep -Fxq -- 'acceptEdits' "$log" \
   && grep -Fxq "$prompt" "$log" \
   && grep -Fq 'session  : abcd1234 (background; auto)' <<<"$out" \
   && grep -q 'attach   : claude attach abcd1234' <<<"$out"; then
  echo "ok: default launch uses claude --bg in auto mode and reports the short id"
else
  echo "FAIL: bg default rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; echo "$out"; fail=1
fi

# The worktree dir must be the launched session's cwd -- otherwise the delegate
# reads the wrong checkout. The stub records it via PWD.
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then cat "$CLAUDE_STUB_ROSTER"; exit 0; fi
printf '%s\n' "$PWD" >"$CLAUDE_STUB_CWDLOG"
printf '%s\n' "$@" >"$CLAUDE_STUB_LOG"
printf 'backgrounded · %s\n' "${CLAUDE_STUB_ID:-abcd1234}"
EOF
chmod +x "$stubbin/claude"
log="$tmp/bg-cwd"; cwdlog="$tmp/bg-cwd-pwd"
(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_CWDLOG="$cwdlog" \
         CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" bgcwd -- "$prompt"; }) >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$cwdlog" 2>/dev/null)" = "${cwdrepo}/.worktrees/bgcwd" ]; then
  echo "ok: bg launch runs with the worktree as cwd"
else echo "FAIL: bg cwd rc=$rc got=$(cat "$cwdlog" 2>/dev/null) want=${cwdrepo}/.worktrees/bgcwd"; fail=1; fi

# A `--global` inside the prompt (after `--`) is prompt text, not a flag: the
# parser must stop at `--`, or a delegation that merely mentions the removed
# flag would be rejected before launch.
log="$tmp/bg-promptflag"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_CWDLOG="$tmp/x" \
         CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" promptflag -- "mention --global here"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq -- '--global' "$log"; then
  echo "ok: --global in the prompt after -- is not rejected and reaches the launch"
else echo "FAIL: prompt --global rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1; fi

# --model rides through to the bg launch as two adjacent argv elements. The
# launch has a separate branch per --model, so the mode is re-asserted here:
# otherwise one branch could keep acceptEdits unnoticed.
log="$tmp/bg-model"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_CWDLOG="$tmp/x" \
         CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" --model opus bgmodel -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -A1 -Fx -- '--model' "$log" | grep -Fxq 'opus' \
   && grep -A1 -Fx -- '--permission-mode' "$log" | grep -Fxq 'auto' \
   && ! grep -Fxq -- 'acceptEdits' "$log" \
   && grep -q 'model    : opus' <<<"$out"; then
  echo "ok: --model reaches the bg launch, which stays in auto mode, and is reported"
else echo "FAIL: bg --model rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1; fi

# Omitting --model must not synthesise `--model ""` (claude rejects it).
log="$tmp/bg-nomodel"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_CWDLOG="$tmp/x" \
         CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" bgnomodel -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && ! grep -q -- '--model' "$log" && ! grep -q 'model    :' <<<"$out"; then
  echo "ok: no --model in the bg launch when the flag is omitted"
else echo "FAIL: bg model leak rc=$rc"; fail=1; fi

# A banner the parser does not recognise must not be swallowed: the session IS
# running, so the raw output is surfaced instead of a silently missing id.
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then cat "$CLAUDE_STUB_ROSTER"; exit 0; fi
printf 'some unexpected banner shape\n'
EOF
chmod +x "$stubbin/claude"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" bgweird -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'some unexpected banner shape' <<<"$out"; then
  echo "ok: unparseable banner is surfaced rather than dropped"
else echo "FAIL: unparseable banner rc=$rc out=$out"; fail=1; fi

# When claude itself FAILS (nonzero exit), the failure must be diagnosable: rc
# is nonzero AND the captured stderr reaches the caller. Under `set -e`, a bare
# `launch_out="$(... claude ...)"` assignment aborts the script the instant
# claude exits nonzero -- before the captured output is ever printed -- so this
# guards against that regression (rc=1 with empty output).
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then cat "$CLAUDE_STUB_ROSTER"; exit 0; fi
echo "claude: fatal: something went wrong" >&2
exit 1
EOF
chmod +x "$stubbin/claude"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" bgfail -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && grep -q 'claude: fatal: something went wrong' <<<"$out"; then
  echo "ok: a failing bg launch reports its captured stderr instead of dying silently"
else echo "FAIL: bg launch failure rc=$rc out=$out"; fail=1; fi

# A background session already running in the same worktree means a second
# delegation would race the first -- refuse, and say how to reach the existing
# one. Must fail BEFORE launching (stub log stays empty).
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then cat "$CLAUDE_STUB_ROSTER"; exit 0; fi
printf '%s\n' "$@" >"$CLAUDE_STUB_LOG"
printf 'backgrounded · abcd1234\n'
EOF
chmod +x "$stubbin/claude"
busyroster="$tmp/roster-busy.json"
cat >"$busyroster" <<EOF
[{"pid":1,"cwd":"${cwdrepo}/.worktrees/bgbusy","kind":"background","sessionId":"feedface-1111-2222-3333-444444444444","status":"working"}]
EOF
log="$tmp/bg-busy"; : >"$log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$busyroster"
  "$wt" bgbusy -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -ne 0 ] && [ ! -s "$log" ] && grep -qF 'attach with: claude attach feedface' <<<"$out"; then
  echo "ok: an existing bg session in the same worktree blocks a second launch"
else echo "FAIL: bg collision rc=$rc out=$out"; fail=1; fi

# --- delegator name injection -------------------------------------------------
# The delegate has no conversation history, so it can only report back if it is
# told who to report to. The name is resolved by walking this process's
# ancestors until one is a live claude session -- the test shell stands in for
# that session by putting its own pid in the roster.
# This stub additionally records the LAST argv element on its own. The injected
# block must ride inside the prompt argument; splitting it into a second
# argument would make claude treat it as a separate positional. Since the log
# writes one element per LINE and the prompt itself is multi-line, a line-based
# grep cannot tell the two apart -- capturing the last element does.
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then cat "$CLAUDE_STUB_ROSTER"; exit 0; fi
printf '%s\n' "$@" >"$CLAUDE_STUB_LOG"
printf '%s' "${!#}" >"${CLAUDE_STUB_LASTARG:-/dev/null}"
printf 'backgrounded · abcd1234\n'
EOF
chmod +x "$stubbin/claude"

namedroster="$tmp/roster-named.json"
cat >"$namedroster" <<EOF
[{"pid":$$,"cwd":"$cwdrepo","kind":"interactive","sessionId":"eeeeeeee-1111-2222-3333-444444444444","name":"test-delegator","status":"busy"}]
EOF

log="$tmp/bg-name"; lastarg="$tmp/bg-name-last"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_LASTARG="$lastarg" \
         CLAUDE_STUB_ROSTER="$namedroster"
  "$wt" bgname -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fq '## 委譲元' "$log" \
   && grep -Fq '報告先 name: test-delegator' "$log" \
   && grep -q 'report-to: test-delegator' <<<"$out"; then
  echo "ok: delegator name is resolved, injected, and reported"
else
  echo "FAIL: name injection rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1
fi

# Same argv element: the last argument must contain BOTH the original prompt and
# the injected block. Two separate arguments would make claude read the block as
# a stray positional instead of part of the delegated instructions.
if grep -Fq "$prompt" "$lastarg" && grep -Fq '報告先 name: test-delegator' "$lastarg"; then
  echo "ok: the injected block rides inside the prompt argument"
else
  echo "FAIL: injected block is not in the prompt argv element"; fail=1
fi

# Claude -> Claude keeps the SendMessage return channel: no inbox notification
# (`agent-queue send`) and no `delegator session:` line is injected.
# CLAUDE_CODE_SESSION_ID is unset by the sandbox, so run with it set to the
# roster's sessionId to exercise the real Claude caller path.
log="$tmp/bg-name-sid"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$namedroster" \
         CLAUDE_CODE_SESSION_ID="eeeeeeee-1111-2222-3333-444444444444"
  "$wt" bgnamesid -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq '報告先 name: test-delegator' "$log" \
   && ! grep -Fq 'agent-queue send' "$log" && ! grep -Fq 'delegator session:' "$log"; then
  echo "ok: Claude -> Claude delegation does not inject agent-queue send"
else
  echo "FAIL: Claude -> Claude injected the inbox notification rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1
fi

# No claude ancestor (a human running the script from a plain shell) -> nothing
# is injected and no report-to line is printed. Silence is correct here: there
# is no delegator to report to.
log="$tmp/bg-noname"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" bgnoname -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] \
   && ! grep -Fq '委譲元' "$log" \
   && ! grep -q 'report-to' <<<"$out"; then
  echo "ok: no delegator resolvable -> nothing injected, nothing reported"
else echo "FAIL: unexpected injection rc=$rc"; fail=1; fi

# A roster entry without a `name` field (older sessions have none) must be
# treated as unresolvable rather than injecting an empty name.
nonameroster="$tmp/roster-noname.json"
cat >"$nonameroster" <<EOF
[{"pid":$$,"cwd":"$cwdrepo","kind":"interactive","sessionId":"ffffffff-1111-2222-3333-444444444444","status":"busy"}]
EOF
log="$tmp/bg-nullname"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$nonameroster"
  "$wt" bgnullname -- "$prompt"; } 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && ! grep -Fq '委譲元' "$log" && ! grep -q 'report-to' <<<"$out"; then
  echo "ok: a roster entry without a name is treated as unresolvable"
else echo "FAIL: nameless entry injected rc=$rc"; fail=1; fi

# `claude agents --json` exiting 0 with non-JSON output (e.g. a roster entry
# that isn't the shape resolve_delegator expects) must not abort the launch.
# resolve_delegator is called directly in the main shell (not via a command
# substitution, which would have swallowed its errexit), so an unguarded jq
# parse failure inside it would take down the whole script under
# `set -euo pipefail`. Regression test for that abort.
badroster="$tmp/roster-bad.json"
printf 'not json' >"$badroster"
cqlog="$tmp/cq-badroster"; : >"$cqlog"
log="$tmp/bg-badroster"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$badroster" \
         CQ_STUB_LOG="$cqlog"
  "$wt" bgbadroster -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && ! grep -Fq '委譲元' "$log" \
   && [ ! -s "$cqlog" ]; then
  echo "ok: a jq parse failure while resolving the delegator does not abort the launch"
else
  echo "FAIL: bad roster rc=$rc"; printf '%s\n' "$out" | sed 's/^/  out| /'; fail=1
fi

# Exit 0 alone only says nothing failed; it is also what a script that stopped
# early and quietly would return. The launch itself is what must be shown: claude
# was started with --bg and the report that follows it came out in full.
if grep -Fxq -- '--bg' "$log" \
   && grep -Fxq "worktree : ${cwdrepo}/.worktrees/bgbadroster" <<<"$out" \
   && grep -Fxq 'branch   : bgbadroster' <<<"$out" \
   && grep -Fxq 'session  : abcd1234 (background; auto)' <<<"$out"; then
  echo "ok: with a non-JSON roster the launch still completes and reports"
else
  echo "FAIL: bad roster launch incomplete"; printf '%s\n' "$out" | sed 's/^/  out| /'; fail=1
fi

# --tmux gets the same injection: a human may be sitting with that session, but
# the delegate still benefits from knowing who asked.
log="$tmp/tmux-name"
(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$namedroster"
  "$wt" --tmux tmuxname -- "$prompt"; }) >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq '報告先 name: test-delegator' "$log"; then
  echo "ok: --tmux receives the same delegator injection"
else echo "FAIL: --tmux missing injection rc=$rc"; sed 's/^/  argv| /' "$log" 2>/dev/null; fail=1; fi

# --- delegation link (claude-queue link) --------------------------------------
# A bg launch whose delegator resolves records parent -> child exactly once: the
# parent as the delegator's FULL sessionId (from the same roster entry as the
# name), the child as the short id read off the banner.
cqlog="$tmp/cq-link"; : >"$cqlog"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$tmp/bg-link" CLAUDE_STUB_ROSTER="$namedroster" \
         CQ_STUB_LOG="$cqlog"
  "$wt" bglink -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && [ "$(wc -l <"$cqlog")" -eq 1 ] \
   && [ "$(cat "$cqlog")" = "link --parent eeeeeeee-1111-2222-3333-444444444444 --child abcd1234 --branch bglink" ]; then
  echo "ok: a bg launch with a delegator records the link once, with full parent, short child and branch (no origin -> no --repo)"
else echo "FAIL: link call rc=$rc calls=$(cat "$cqlog") out=$out"; fail=1; fi

# The link also carries the repo, as owner/repo off the worktree's origin, so
# claude-queue watch can look the branch's PR up. Every spelling GitHub hands
# out for the same repo must come out the same; a non-GitHub origin gets no
# --repo at all (gh could not look it up) but keeps --branch. Its own repo, so
# cwdrepo's origin stays unset for the cases above and below.
# GIT_ALLOW_PROTOCOL=file makes claude-worktree's `git fetch origin` fail fast
# (it only warns) instead of reaching out to github.com.
linkrepo="$tmp/linkrepo"
mkdir -p "$linkrepo"
git -C "$linkrepo" init -q
git -C "$linkrepo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
git -C "$linkrepo" remote add origin placeholder
i=0
for case in \
    "git@github.com:example-org/example-repo.git|--repo example-org/example-repo" \
    "https://github.com/example-org/example-repo|--repo example-org/example-repo" \
    "https://github.com/example-org/example-repo.git/|--repo example-org/example-repo" \
    "ssh://git@github.com/example-org/example-repo.git|--repo example-org/example-repo" \
    "git@example.com:o/r.git|" \
    "https://gitlab.example.com/example-org/example-repo.git|"; do
  url="${case%%|*}"; want_repo="${case#*|}"; i=$((i + 1))
  git -C "$linkrepo" remote set-url origin "$url"
  : >"$cqlog"
  out="$(cd "$linkrepo" && { unset TMUX TMUX_PANE
    export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$tmp/bg-linkrepo$i" CLAUDE_STUB_ROSTER="$namedroster" \
           CQ_STUB_LOG="$cqlog" GIT_ALLOW_PROTOCOL=file
    "$wt" "linkrepo$i" -b "feat/foo-$i" -- "$prompt"; } 2>&1)"; rc=$?
  want="link --parent eeeeeeee-1111-2222-3333-444444444444 --child abcd1234${want_repo:+ $want_repo} --branch feat/foo-$i"
  if [ "$rc" -eq 0 ] && [ "$(cat "$cqlog")" = "$want" ]; then
    echo "ok: origin $url -> link ${want_repo:-without --repo}"
  else echo "FAIL: origin $url rc=$rc calls=$(cat "$cqlog") want=$want out=$out"; fail=1; fi
done

# No delegator -> nothing to link. A human launching from a plain shell has no
# parent session, and recording one would invent a tree.
: >"$cqlog"
(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$tmp/bg-nolink" CLAUDE_STUB_ROSTER="$emptyroster" \
         CQ_STUB_LOG="$cqlog"
  "$wt" bgnolink -- "$prompt"; }) >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$cqlog" ]; then
  echo "ok: no delegator -> no link"
else echo "FAIL: link without delegator rc=$rc calls=$(cat "$cqlog")"; fail=1; fi

# A nameless entry is unresolvable as a delegator, so it is not a parent either,
# even though it carries a sessionId.
: >"$cqlog"
(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$tmp/bg-nonamelink" CLAUDE_STUB_ROSTER="$nonameroster" \
         CQ_STUB_LOG="$cqlog"
  "$wt" bgnonamelink -- "$prompt"; }) >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$cqlog" ]; then
  echo "ok: a nameless roster entry is not recorded as a parent"
else echo "FAIL: link for nameless entry rc=$rc calls=$(cat "$cqlog")"; fail=1; fi

# --- explicit --delegator -------------------------------------------------------
# A launch with no claude ancestor (a timer firing) can still name its delegator:
# --delegator <name>:<sid> gets the same injection and link as a resolved one.
: >"$cqlog"
log="$tmp/bg-explicit"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$emptyroster" \
         CQ_STUB_LOG="$cqlog"
  "$wt" --delegator parent-x:aaaaaaaa-1111-2222-3333-444444444444 bgexplicit -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq '報告先 name: parent-x' "$log" && grep -q 'report-to: parent-x' <<<"$out" \
   && [ "$(cat "$cqlog")" = "link --parent aaaaaaaa-1111-2222-3333-444444444444 --child abcd1234 --branch bgexplicit" ]; then
  echo "ok: --delegator without a claude ancestor injects the name and records the link"
else echo "FAIL: explicit delegator rc=$rc calls=$(cat "$cqlog") out=$out"; fail=1; fi

# It replaces the lookup rather than adding to it: a resolvable ancestor is ignored.
: >"$cqlog"
log="$tmp/bg-explicit2"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$namedroster" \
         CQ_STUB_LOG="$cqlog"
  "$wt" --delegator 'name:with:colons:bbbbbbbb-1111' bgexplicit2 -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq '報告先 name: name:with:colons' "$log" && ! grep -Fq 'test-delegator' "$log" \
   && [ "$(cat "$cqlog")" = "link --parent bbbbbbbb-1111 --child abcd1234 --branch bgexplicit2" ]; then
  echo "ok: --delegator wins over a resolvable ancestor and splits at the last ':'"
else echo "FAIL: explicit over resolved rc=$rc calls=$(cat "$cqlog") out=$out"; fail=1; fi

bad_n=0
for bad in 'no-colon' ':sid-only' 'name:' 'name:bad id' 'name:x;y' $'line1\nline2:aaaa' $'tab\there:aaaa'; do
  bad_n=$((bad_n + 1)); badname="bgbadexplicit$bad_n"
  : >"$cqlog"; log="$tmp/bg-badexplicit$bad_n"; rm -f "$log"
  err="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
    export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$emptyroster" CQ_STUB_LOG="$cqlog"
    "$wt" --delegator "$bad" "$badname" -- "$prompt"; } 2>&1 >/dev/null)"; rc=$?
  if [ "$rc" -eq 1 ] && grep -q -- '--delegator must be' <<<"$err" && [ ! -e "$log" ] \
     && [ ! -e "$cwdrepo/.worktrees/$badname" ]; then
    echo "ok: --delegator '${bad//[[:cntrl:]]/?}' is refused before anything is created"
  else echo "FAIL: --delegator '${bad//[[:cntrl:]]/?}' rc=$rc err=$err"; fail=1; fi
done

# A trailing --delegator (no value) is a usage error; add-only mode (no prompt) has
# nowhere to inject the name, so it is refused rather than silently dropped.
err="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE; export PATH="$stubbin:$PATH" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" bgnovalue --delegator; } 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -ne 0 ] && [ ! -e "$cwdrepo/.worktrees/bgnovalue" ]; then
  echo "ok: --delegator without a value is refused"
else echo "FAIL: --delegator without value rc=$rc err=$err"; fail=1; fi
err="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE; export PATH="$stubbin:$PATH" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" --delegator parent-x:aaaa bgaddonlyd; } 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q -- '--delegator needs a prompt' <<<"$err" && [ ! -e "$cwdrepo/.worktrees/bgaddonlyd" ]; then
  echo "ok: --delegator in add-only mode is refused"
else echo "FAIL: --delegator add-only rc=$rc err=$err"; fail=1; fi

# --tmux injects the explicit name but records no link, like a resolved delegator.
: >"$cqlog"; log="$tmp/tmux-explicit"
(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$emptyroster" CQ_STUB_LOG="$cqlog"
  "$wt" --tmux --delegator parent-x:aaaa tmuxexplicit -- "$prompt"; }) >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq '報告先 name: parent-x' "$log" && [ ! -s "$cqlog" ]; then
  echo "ok: --tmux with --delegator injects the name and records no link"
else echo "FAIL: --tmux --delegator rc=$rc calls=$(cat "$cqlog")"; fail=1; fi

# --model, --delegator, -b and a prompt together are accepted, injected and linked.
: >"$cqlog"; log="$tmp/bg-fullform"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$log" CLAUDE_STUB_ROSTER="$emptyroster" CQ_STUB_LOG="$cqlog"
  "$wt" --model sonnet --delegator parent-x:aaaaaaaa-1111-2222-3333-444444444444 bgfullform -b feat/fullform -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fq '報告先 name: parent-x' "$log" \
   && [ "$(cat "$cqlog")" = "link --parent aaaaaaaa-1111-2222-3333-444444444444 --child abcd1234 --branch feat/fullform" ]; then
  echo "ok: --model + --delegator + -b + prompt together are accepted, injected and linked"
else echo "FAIL: full form rc=$rc calls=$(cat "$cqlog") out=$out"; fail=1; fi

# --tmux never links: the interactive claude picks its own id inside the pane,
# so there is no child id to record at launch.
: >"$cqlog"
(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$tmp/tmux-link" CLAUDE_STUB_ROSTER="$namedroster" \
         CQ_STUB_LOG="$cqlog"
  "$wt" --tmux tmuxlink -- "$prompt"; }) >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$cqlog" ]; then
  echo "ok: --tmux does not record a link"
else echo "FAIL: --tmux linked rc=$rc calls=$(cat "$cqlog")"; fail=1; fi

# A failing link warns and the launch still succeeds: the session is already
# running, so exiting non-zero would report a failed delegation that did not fail.
: >"$cqlog"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$tmp/bg-linkfail" CLAUDE_STUB_ROSTER="$namedroster" \
         CQ_STUB_LOG="$cqlog" CQ_STUB_RC=1
  "$wt" bglinkfail -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && [ -s "$cqlog" ] \
   && grep -q 'claude-queue link failed' <<<"$out" \
   && grep -q 'failing on purpose' <<<"$out" \
   && grep -q 'session  : abcd1234' <<<"$out"; then
  echo "ok: a failing claude-queue link warns and the launch still exits 0"
else echo "FAIL: link failure rc=$rc out=$out"; fail=1; fi

# An older claude-queue binary rejects --repo/--branch: the link is retried with
# only --parent/--child so the delegation is still recorded, and a note says the
# repo/branch were lost.
: >"$cqlog"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" CLAUDE_STUB_LOG="$tmp/bg-linkold" CLAUDE_STUB_ROSTER="$namedroster" \
         CQ_STUB_LOG="$cqlog" CQ_STUB_REJECT_EXTRA=1
  "$wt" bglinkold -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && [ "$(tail -n1 "$cqlog")" = "link --parent eeeeeeee-1111-2222-3333-444444444444 --child abcd1234" ] \
   && [ "$(wc -l <"$cqlog")" -eq 2 ] \
   && grep -q 'recorded without repo/branch' <<<"$out" \
   && ! grep -q 'link failed' <<<"$out"; then
  echo "ok: a claude-queue that rejects --repo/--branch gets a plain link retry"
else echo "FAIL: old-binary retry rc=$rc calls=$(cat "$cqlog") out=$out"; fail=1; fi

# claude-queue absent from PATH: same best-effort answer. The PATH is rebuilt
# without any directory holding a claude-queue (the host's bin/ usually has one),
# and the stubs other than claude-queue are copied ahead of it.
nocqbin="$tmp/nocqbin"
mkdir -p "$nocqbin"
cp "$stubbin/claude" "$stubbin/tmux" "$stubbin/mise" "$nocqbin/"
nocqpath="$nocqbin"
IFS=: read -r -a pathdirs <<<"$PATH"
for d in "${pathdirs[@]}"; do
  [ -n "$d" ] && [ -x "$d/claude-queue" ] && continue
  nocqpath="$nocqpath:$d"
done
if PATH="$nocqpath" command -v claude-queue >/dev/null 2>&1; then
  echo "FAIL: could not build a PATH without claude-queue; the absent case below proves nothing"; fail=1
fi
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$nocqpath" CLAUDE_STUB_LOG="$tmp/bg-linkabsent" CLAUDE_STUB_ROSTER="$namedroster"
  "$wt" bglinkabsent -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -q 'claude-queue not on PATH' <<<"$out" \
   && grep -q 'session  : abcd1234' <<<"$out"; then
  echo "ok: a missing claude-queue warns and the launch still exits 0"
else echo "FAIL: absent claude-queue rc=$rc out=$out"; fail=1; fi

# --- mise: the launch reads the worktree's mise config ------------------------
# Non-interactive shells never fire `mise activate`, so the `mise exec -C
# <worktree> --` prefix is the only thing that loads the worktree's mise env for
# the launched claude (for a bg delegate it reaches the session only when this
# call starts the daemon).
cat >"$stubbin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then cat "$CLAUDE_STUB_ROSTER"; exit 0; fi
printf 'backgrounded · %s\n' "${CLAUDE_STUB_ID:-abcd1234}"
EOF
chmod +x "$stubbin/claude"

misel="$tmp/miseprefix-mise"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" MISE_STUB_LOG="$misel" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" miseprefixbg -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && [ "$(head -n 4 "$misel" 2>/dev/null | tr '\n' ' ')" = "exec -C ${cwdrepo}/.worktrees/miseprefixbg -- " ] \
   && [ "$(sed -n 5p "$misel" 2>/dev/null)" = claude ]; then
  echo "ok: bg launch reads the worktree's mise config"
else echo "FAIL: bg mise prefix rc=$rc mise=$(tr '\n' ' ' <"$misel" 2>/dev/null) out=$out"; fail=1; fi

# Exactly one mise call per bg launch (the prefix itself, nothing else).
if [ "$(grep -cx 'exec' "$misel" 2>/dev/null)" = 1 ]; then
  echo "ok: bg launch calls mise once"
else echo "FAIL: mise call count: $(tr '\n' ' ' <"$misel" 2>/dev/null)"; fail=1; fi

# mise absent from PATH: the prefix is empty and claude still launches. The PATH
# holds only a stub claude/claude-queue plus symlinks to the tools the script
# needs, none of them mise.
nomisebin="$tmp/nomisebin"; mkdir -p "$nomisebin"
cp "$stubbin/claude-queue" "$nomisebin/"
for c in git jq env bash awk dirname basename realpath mkdir cat sed grep tr head wc date sort uname id sleep rm cp ln readlink mktemp tee printf; do
  p="$(command -v "$c" 2>/dev/null)" && [ -x "$p" ] && ln -sf "$p" "$nomisebin/$c"
done
nomiselog="$tmp/nomise-claude"; : >"$nomiselog"
cat >"$nomisebin/claude" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "agents" ]; then cat "$CLAUDE_STUB_ROSTER"; exit 0; fi
printf '%s\n' "$@" >>"$CLAUDE_STUB_LOG"
printf 'backgrounded · abcd1234\n'
STUB
chmod +x "$nomisebin/claude"
if PATH="$nomisebin" command -v mise >/dev/null 2>&1; then
  echo "FAIL: could not build a PATH without mise; the case below proves nothing"; fail=1
fi
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$nomisebin" CLAUDE_STUB_LOG="$nomiselog" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" nomisebg -- "$prompt"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -qxF -- '--bg' "$nomiselog"; then
  echo "ok: without mise on PATH a bg launch still runs claude --bg"
else echo "FAIL: no-mise bg rc=$rc log=$(tr '\n' ' ' <"$nomiselog") out=$out"; fail=1; fi

# --tmux: the pane runs claude with no shell for `mise activate` to act in, so
# the prefix has to be on the tmux command itself, ahead of both launch shapes.
for mode in in out; do
  log="$tmp/miseprefix-tmux-$mode"
  out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
    export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$log"
    [ "$mode" = out ] || export TMUX=fake TMUX_PANE=%9
    "$wt" --tmux "miseprefixtmux$mode" -- "$prompt"; } 2>&1)"; rc=$?
  want="mise exec -C ${cwdrepo}/.worktrees/miseprefixtmux$mode -- "
  [ "$mode" = out ] && want="${want}claude " || want="${want}bash -c "
  if [ "$rc" -eq 0 ] \
     && grep -Fq -- "-c ${cwdrepo}/.worktrees/miseprefixtmux$mode env " <<<"$(tr '\n' ' ' <"$log" 2>/dev/null)" \
     && grep -Fq -- "$want" <<<"$(tr '\n' ' ' <"$log" 2>/dev/null)"; then
    echo "ok: --tmux ($mode of tmux) launch carries the env-strip + mise exec prefix"
  else echo "FAIL: --tmux $mode mise prefix rc=$rc argv=$(tr '\n' ' ' <"$log" 2>/dev/null)"; fail=1; fi
done

# --- fetch guard: BatchMode survives a caller-supplied GIT_SSH_COMMAND ---------
# The leading fetch runs inside an unattended `claude --bg` delegation, so ssh
# must never be able to ask for a passphrase or a host-key confirmation. The
# guard is the composed GIT_SSH_COMMAND handed to `git fetch`; that string is
# what these cases assert.
#
# What is NOT asserted, and why: whether ssh actually declines to prompt needs a
# real remote, a real key and a controlling terminal, none of which a hermetic
# test has. The composed value is the boundary this script owns; ssh's handling
# of it is ssh's, and is pinned instead by the ssh_config(5) citation in the
# comment above the fetch.
#
# `git` is shimmed on PATH: it records GIT_SSH_COMMAND when it sees a `fetch`
# and then execs the real git, so the rest of claude-worktree runs unchanged.
gitshimbin="$tmp/gitshimbin"
mkdir -p "$gitshimbin"
realgit="$(command -v git)"
cat >"$gitshimbin/git" <<EOF
#!/usr/bin/env bash
for a in "\$@"; do
  if [ "\$a" = fetch ]; then
    printf '%s\n' "\${GIT_SSH_COMMAND-<unset>}" >>"\$GIT_SHIM_LOG"
    break
  fi
done
exec "$realgit" "\$@"
EOF
chmod +x "$gitshimbin/git"

# Fresh repo: fetch has no origin to reach, which is fine -- the failure lands on
# the tolerated warning path and the shim has already recorded what it needed.
sshrepo="$tmp/sshrepo"
git init -q "$sshrepo"
git -C "$sshrepo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init

# No GIT_SSH_COMMAND in the environment: BatchMode must still be there.
log="$tmp/gitshim-unset.log"; : >"$log"
(cd "$sshrepo" && { unset GIT_SSH_COMMAND
  export PATH="$gitshimbin:$PATH" GIT_SHIM_LOG="$log"
  "$wt" sshdefault; }) >/dev/null 2>&1
got="$(tail -n 1 "$log" 2>/dev/null)"
if [ "$got" = "ssh -o BatchMode=yes" ]; then
  echo "ok: fetch gets BatchMode=yes when GIT_SSH_COMMAND is unset"
else echo "FAIL: unset GIT_SSH_COMMAND composed '$got' want 'ssh -o BatchMode=yes'"; fail=1; fi

# The regression: a caller who already has GIT_SSH_COMMAND (`ssh -i <key>` is the
# common shape) used to get their value verbatim, BatchMode silently dropped.
# Their value must be preserved AND BatchMode appended.
log="$tmp/gitshim-set.log"; : >"$log"
(cd "$sshrepo" && { export PATH="$gitshimbin:$PATH" GIT_SHIM_LOG="$log" \
    GIT_SSH_COMMAND="ssh -i /nonexistent/id_test"
  "$wt" sshinherit; }) >/dev/null 2>&1
got="$(tail -n 1 "$log" 2>/dev/null)"
if [ "$got" = "ssh -i /nonexistent/id_test -o BatchMode=yes" ]; then
  echo "ok: a caller-supplied GIT_SSH_COMMAND is preserved and BatchMode appended"
else echo "FAIL: preset GIT_SSH_COMMAND composed '$got' want 'ssh -i /nonexistent/id_test -o BatchMode=yes'"; fail=1; fi

# --- multi-agent (--agent agy, inherit role, .agent/worktree-seed) ------------

# .agent/worktree-seed is read alongside .claude/worktree-seed (deduplicated).
mkdir -p "$cwdrepo/.agent"
printf 'agent-only.local\n' >"$cwdrepo/.agent/worktree-seed"
printf 'secret-from-agent\n' >"$cwdrepo/agent-only.local"
wt_agent_seed="$(cd "$cwdrepo" && "$wt" agentseed 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$wt_agent_seed/agent-only.local" 2>/dev/null)" = "secret-from-agent" ]; then
  echo "ok: .agent/worktree-seed entries are seeded into the new worktree"
else
  echo "FAIL: .agent/worktree-seed rc=$rc path=$wt_agent_seed"; fail=1
fi
rm -f "$cwdrepo/.agent/worktree-seed" "$cwdrepo/agent-only.local"

# Invalid --agent is rejected before creating the worktree.
if (cd "$cwdrepo" && "$wt" --agent bogus badagent -- "p") >/dev/null 2>&1 || [ -d "$cwdrepo/.worktrees/badagent" ]; then
  echo "FAIL: invalid --agent should fail before worktree creation"; fail=1
else
  echo "ok: invalid --agent is rejected before worktree creation"
fi

# --agent agy (unattended default): launches detached tmux session with
# `agy --mode auto --model <m> -i <prompt>`, injects AGENT_DELEGATOR_SESSION_ID
# ONLY into the pane command, strips caller ANTIGRAVITY_* on outer tmux while
# preserving ANTIGRAVITY_APP_DATA_DIR, and appends the `.delegate/report.md`
# protocol block to the prompt.
agy_tmux_env="$tmp/agy-tmux-outer.env"
agy_tmux_log="$tmp/agy-tmux-argv.log"
cat >"$stubbin/tmux" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  has-session) [ "${TMUX_STUB_HAS:-0}" = 1 ]; exit ;;
  new-session)
    [ -n "${TMUX_STUB_ENV:-}" ] && env >"$TMUX_STUB_ENV"
    printf '%s\n' "$@" >"$TMUX_STUB_LOG" ;;
esac
EOF
chmod +x "$stubbin/tmux"

out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$agy_tmux_log" TMUX_STUB_ENV="$agy_tmux_env" \
    ANTIGRAVITY_CONVERSATION_ID="aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001" \
    ANTIGRAVITY_TRAJECTORY_ID="traj-99" \
    ANTIGRAVITY_APP_DATA_DIR="$tmp/custom-app"
  "$wt" --agent agy --model gemini-pro agyunattended -- "implement feature"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fxq 'agy' "$agy_tmux_log" \
   && grep -A1 -Fx -- '--mode' "$agy_tmux_log" | grep -Fxq 'auto' \
   && grep -A1 -Fx -- '--model' "$agy_tmux_log" | grep -Fxq 'gemini-pro' \
   && grep -Fxq -- '-i' "$agy_tmux_log" \
   && grep -Fxq 'AGENT_DELEGATOR_SESSION_ID=aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001' "$agy_tmux_log" \
   && grep -Fxq 'AGENT_DELEGATE_BRANCH=agyunattended' "$agy_tmux_log" \
   && grep -Fq '.delegate/report.md' "$agy_tmux_log" \
   && grep -Fq 'agent-queue memo' "$agy_tmux_log" \
   && grep -Fq 'agent-queue send --to aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001 --kind report --report .delegate/report.md' "$agy_tmux_log" \
   && grep -qF 'agent    : agy' <<<"$out" \
   && grep -qF 'agy running with auto' <<<"$out"; then
  echo "ok: --agent agy unattended launches agy --mode auto -i with auto-link env and report+inbox protocol"
else
  echo "FAIL: --agent agy unattended rc=$rc out=$out"; sed 's/^/  argv| /' "$agy_tmux_log" 2>/dev/null; fail=1
fi

if ! grep -qE '^(ANTIGRAVITY_CONVERSATION_ID|ANTIGRAVITY_TRAJECTORY_ID|AGENT_DELEGATOR_SESSION_ID)=' "$agy_tmux_env" \
   && grep -qxF "ANTIGRAVITY_APP_DATA_DIR=$tmp/custom-app" "$agy_tmux_env"; then
  echo "ok: --agent agy strips caller ANTIGRAVITY_* on outer tmux while preserving ANTIGRAVITY_APP_DATA_DIR"
else
  echo "FAIL: --agent agy outer tmux env leak"; grep -E '^(ANTIGRAVITY|AGENT_DELEGAT)' "$agy_tmux_env" 2>/dev/null; fail=1
fi

# --agent agy --tmux inside tmux: uses accept-edits and pane-return wrapper,
# and deliberately omits AGENT_DELEGATOR_SESSION_ID + .delegate/report.md /
# agent-queue memo / agent-queue send (both in prompt and stdout report) so
# human-attended agy sessions cannot be stopped by agent-stop-bg.
agy_tmux_in="$tmp/agy-tmux-in.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$agy_tmux_in" TMUX=fake TMUX_PANE=%7 \
    ANTIGRAVITY_CONVERSATION_ID="aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001"
  "$wt" --agent agy --tmux agyinteractive -- "design together"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fq 'agy --mode accept-edits --settings "$4" -i "$1"' "$agy_tmux_in" \
   && grep -Fq 'tmux switch-client -c "$c" -t "$2"' "$agy_tmux_in" \
   && grep -Fxq '%7' "$agy_tmux_in" \
   && grep -Fq 'delegator session: aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001' "$agy_tmux_in" \
   && ! grep -q '^AGENT_DELEGATOR_SESSION_ID=' "$agy_tmux_in" \
   && ! grep -Fq '.delegate/report.md' "$agy_tmux_in" \
   && ! grep -Fq 'agent-queue memo' "$agy_tmux_in" \
   && ! grep -Fq 'agent-queue send' "$agy_tmux_in" \
   && ! grep -Fq '.delegate/report.md' <<<"$out" \
   && grep -qF 'agy running with accept-edits' <<<"$out"; then
  echo "ok: --agent agy --tmux uses accept-edits, omits auto-link env & report/inbox protocol, and preserves pane-return"
else
  echo "FAIL: --agent agy --tmux rc=$rc out=$out"; sed 's/^/  argv| /' "$agy_tmux_in" 2>/dev/null; fail=1
fi

# Cross-agent --tmux (agy -> claude --tmux): keeps delegator datum while
# omitting .delegate/report.md, agent-queue memo, and agent-queue send.
cross_tmux_in="$tmp/cross-tmux-in.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$cross_tmux_in" \
    ANTIGRAVITY_CONVERSATION_ID="aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001"
  "$wt" --agent claude --tmux crosstmux -- "design cross"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fq 'delegator session: aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001' "$cross_tmux_in" \
   && ! grep -Fq '.delegate/report.md' "$cross_tmux_in" \
   && ! grep -Fq 'agent-queue memo' "$cross_tmux_in" \
   && ! grep -Fq 'agent-queue send' "$cross_tmux_in"; then
  echo "ok: agy -> claude --tmux keeps delegator datum and omits report/memo/send protocol"
else
  echo "FAIL: agy -> claude --tmux rc=$rc out=$out"; sed 's/^/  argv| /' "$cross_tmux_in" 2>/dev/null; fail=1
fi

# Unattended agy with delegator name present but delegator_sid empty: injects
# .delegate/report.md + agent-queue memo without agent-queue send or auto-link env.
nosidroster="$tmp/roster-nosid.json"
cat >"$nosidroster" <<EOF
[{"pid":$$,"cwd":"$cwdrepo","kind":"interactive","name":"named-only","status":"busy"}]
EOF
agy_nosid_log="$tmp/agy-nosid.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE CLAUDE_CODE_SESSION_ID ANTIGRAVITY_CONVERSATION_ID
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$agy_nosid_log" \
    CLAUDE_STUB_ROSTER="$nosidroster"
  "$wt" --agent agy agynosid -- "work without sid"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fq '報告先 name: named-only' "$agy_nosid_log" \
   && grep -Fq '.delegate/report.md' "$agy_nosid_log" \
   && grep -Fq 'agent-queue memo' "$agy_nosid_log" \
   && ! grep -Fq 'agent-queue send' "$agy_nosid_log" \
   && ! grep -Fq 'delegator session:' "$agy_nosid_log" \
   && ! grep -q '^AGENT_DELEGATOR_SESSION_ID=' "$agy_nosid_log"; then
  echo "ok: unattended agy with empty delegator_sid injects memo/report without agent-queue send or auto-link env"
else
  echo "FAIL: unattended agy empty delegator_sid rc=$rc out=$out"; sed 's/^/  argv| /' "$agy_nosid_log" 2>/dev/null; fail=1
fi

# Explicit --delegator <name>:<sid> with --agent agy: the sid is the send target.
explicit_agy_log="$tmp/agy-explicit.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$explicit_agy_log" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" --agent agy --delegator parent-x:aaaaaaaa-1111-2222-3333-444444444444 agyexplicit -- "explicit task"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && grep -Fq 'agent-queue send --to aaaaaaaa-1111-2222-3333-444444444444 --kind report' "$explicit_agy_log"; then
  echo "ok: --delegator with --agent agy uses its sid as the agent-queue send target"
else
  echo "FAIL: explicit --delegator agy rc=$rc out=$out"; sed 's/^/  argv| /' "$explicit_agy_log" 2>/dev/null; fail=1
fi

# Inherit role: omitting --agent inside an agy session selects agy automatically.
agy_inherit_log="$tmp/agy-inherit.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$agy_inherit_log" \
    ANTIGRAVITY_CONVERSATION_ID="aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001"
  "$wt" agyinherit -- "do task"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fxq 'agy' "$agy_inherit_log" && grep -qF 'agent    : agy' <<<"$out"; then
  echo "ok: omitting --agent inside an agy session inherits agy via AGENT_ROLE_DELEGATE"
else
  echo "FAIL: agy role inherit rc=$rc out=$out"; fail=1
fi

# Existing tmux session blocks a second --agent agy launch BEFORE creating worktree/branch.
if (cd "$cwdrepo" && PATH="$stubbin:$PATH" TMUX_STUB_HAS=1 TMUX_STUB_LOG="$tmp/agy-dup.log" \
    "$wt" --agent agy agydup -- "dup") >/dev/null 2>&1 \
   || [ -d "$cwdrepo/.worktrees/agydup" ] \
   || git -C "$cwdrepo" show-ref --verify --quiet refs/heads/agydup; then
  echo "FAIL: existing tmux session should block --agent agy launch before creating worktree/branch"; fail=1
else
  echo "ok: existing tmux session blocks --agent agy launch before creating worktree or branch"
fi

# Existing tmux session also blocks --agent claude --tmux BEFORE creating worktree/branch.
if (cd "$cwdrepo" && PATH="$stubbin:$PATH" TMUX_STUB_HAS=1 TMUX_STUB_LOG="$tmp/claude-tmux-dup.log" \
    "$wt" --agent claude --tmux claudedup -- "dup") >/dev/null 2>&1 \
   || [ -d "$cwdrepo/.worktrees/claudedup" ] \
   || git -C "$cwdrepo" show-ref --verify --quiet refs/heads/claudedup; then
  echo "FAIL: existing tmux session should block --agent claude --tmux launch before creating worktree/branch"; fail=1
else
  echo "ok: existing tmux session blocks --agent claude --tmux launch before creating worktree or branch"
fi

# Repo basename containing '.' has its tmux session name sanitized to '_'.
dotrepo="$tmp/my.dot.repo"
mkdir -p "$dotrepo"
git -C "$dotrepo" init -q
git -C "$dotrepo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
dot_log="$tmp/dot-sess.log"
out="$(cd "$dotrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$dot_log"
  "$wt" --agent agy task1 -- "work"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -A1 -Fx -- '-s' "$dot_log" | grep -Fxq 'my_dot_repo_task1'; then
  echo "ok: '.' in repo basename is sanitized to '_' in worktree tmux session name"
else
  echo "FAIL: dot repo session sanitize rc=$rc out=$out"; sed 's/^/  argv| /' "$dot_log" 2>/dev/null; fail=1
fi

# Cross-agent delegation (agy -> claude --bg): ANTIGRAVITY_* caller markers must
# be stripped before reaching claude --bg so an on-demand Claude daemon never
# inherits ANTIGRAVITY_CONVERSATION_ID and misidentifies itself as agy.
cross_env_bin="$tmp/cross-env-bin"
mkdir -p "$cross_env_bin"
cross_env_log="$tmp/cross-claude.env"
cross_args_log="$tmp/cross-claude.argv"
cat >"$cross_env_bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = agents ]; then printf '[]\n'; exit 0; fi
env >"$CROSS_CLAUDE_ENV"
printf '%s\n' "$@" >"$CROSS_CLAUDE_ARGS"
printf 'backgrounded · beef1234\n'
EOF
chmod +x "$cross_env_bin/claude"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$cross_env_bin:$stubbin:$PATH" CROSS_CLAUDE_ENV="$cross_env_log" \
    CROSS_CLAUDE_ARGS="$cross_args_log" \
    ANTIGRAVITY_CONVERSATION_ID="aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001" \
    ANTIGRAVITY_AGENT=1 \
    ANTIGRAVITY_APP_DATA_DIR="$tmp/custom-app"
  "$wt" --agent claude crossbg -- "cross task"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] \
   && ! grep -qE '^(ANTIGRAVITY_CONVERSATION_ID|ANTIGRAVITY_AGENT|AGENT_DELEGATOR_SESSION_ID)=' "$cross_env_log" \
   && grep -qxF "ANTIGRAVITY_APP_DATA_DIR=$tmp/custom-app" "$cross_env_log" \
   && grep -Fq 'delegator session: aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001' "$cross_args_log" \
   && grep -Fq '.delegate/report.md' "$cross_args_log" \
   && grep -Fq 'agent-queue memo' "$cross_args_log" \
   && grep -Fq 'agent-queue send --to aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001 --kind report --report .delegate/report.md' "$cross_args_log"; then
  echo "ok: agy -> claude --bg strips ANTIGRAVITY_* session markers, preserves ANTIGRAVITY_APP_DATA_DIR, and injects report+inbox protocol"
else
  echo "FAIL: agy -> claude --bg rc=$rc out=$out"; grep -E '^(ANTIGRAVITY|AGENT_DELEGAT)' "$cross_env_log" 2>/dev/null; sed 's/^/  argv| /' "$cross_args_log" 2>/dev/null; fail=1
fi

# Nameless Claude session delegating to agy: CLAUDE_CODE_SESSION_ID is still
# passed as AGENT_DELEGATOR_SESSION_ID so SessionStart creates session_links
# (allowing agent-stop-bg to close the child).
nameless_agy_log="$tmp/nameless-claude-to-agy.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$nameless_agy_log" \
    CLAUDE_STUB_ROSTER="$emptyroster" \
    CLAUDE_CODE_SESSION_ID="11111111-2222-3333-4444-555555555555"
  "$wt" --agent agy fromnameless -- "cross to agy"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -Fxq 'AGENT_DELEGATOR_SESSION_ID=11111111-2222-3333-4444-555555555555' "$nameless_agy_log" \
   && grep -Fq 'agent-queue send --to 11111111-2222-3333-4444-555555555555 --kind report' "$nameless_agy_log"; then
  echo "ok: nameless Claude -> agy still passes CLAUDE_CODE_SESSION_ID for auto-link"
else
  echo "FAIL: nameless Claude -> agy rc=$rc out=$out"; sed 's/^/  argv| /' "$nameless_agy_log" 2>/dev/null; fail=1
fi

# Model tier resolution: --model heavy resolves per target agent.
tier_bin="$tmp/tier-bin"
mkdir -p "$tier_bin"
cat >"$tier_bin/claude" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = agents ]; then printf '[]\n'; exit 0; fi
printf '%s\n' "$@" >"$TIER_CLAUDE_LOG"
printf 'backgrounded · abcd1234\n'
EOF
chmod +x "$tier_bin/claude"
tier_claude_log="$tmp/tier-claude.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE AGENT_MODEL_CLAUDE_HEAVY
  export PATH="$tier_bin:$stubbin:$PATH" TIER_CLAUDE_LOG="$tier_claude_log" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" --agent claude --model heavy tierclaude -- "task"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -A1 -Fx -- '--model' "$tier_claude_log" | grep -Fxq 'opus' \
   && grep -q '^model    : opus$' <<<"$out"; then
  echo "ok: --agent claude --model heavy resolves to opus"
else
  echo "FAIL: claude tier resolution rc=$rc out=$out"; sed 's/^/  argv| /' "$tier_claude_log" 2>/dev/null; fail=1
fi

tier_agy_log="$tmp/tier-agy.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE AGENT_MODEL_AGY_HEAVY
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$tier_agy_log" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" --agent agy --model heavy tieragy -- "task"; } 2>&1)"; rc=$?
if [ "$rc" -eq 0 ] && grep -A1 -Fx -- '--model' "$tier_agy_log" | grep -Fxq 'gemini-4-neon-high' \
   && grep -q '^model    : gemini-4-neon-high$' <<<"$out"; then
  echo "ok: --agent agy --model heavy resolves to gemini-4-neon-high"
else
  echo "FAIL: agy tier resolution rc=$rc out=$out"; sed 's/^/  argv| /' "$tier_agy_log" 2>/dev/null; fail=1
fi

# --- agy workspace trust (--settings '{"trustedWorkspaces":["<wt_path>"]}') ---
# Both unattended (`--mode auto`) and `--tmux` (`--mode accept-edits`, inside
# and outside tmux, with and without `--model`) must pass `--settings` before
# `-i`, carrying a valid JSON object built with jq for the exact `-c <wt_path>`.
#
# The same JSON carries `permissions.allow` sandbox grants for the repo's shared
# git dir (agy's auto-mode sandbox cannot otherwise see `<repo>/.git/`). The
# expectation is spelled out here rather than taken from lib/agy-git-grants.sh,
# so a change to the grant set shows up as a test failure. The sandbox HOME has
# no agy settings.json, so no user allow entries are prepended.
# agy_want_json <repo> <wt-name>
agy_want_json() {
  jq -cn --arg p "$1/.worktrees/$2" --arg c "$1/.git" --arg n "$2" \
    '{trustedWorkspaces: [$p], permissions: {allow: [
       "read_file(\($c))", "write_file(\($c)/objects)", "write_file(\($c)/refs)",
       "write_file(\($c)/logs)", "write_file(\($c)/worktrees/\($n))"]}}'
}
for auto_case in "nomodel|" "withmodel|gemini-pro"; do
  alabel="${auto_case%%|*}"
  amodel="${auto_case#*|}"
  aname="agytrustauto${alabel}"
  alog="$tmp/agy-trust-unattended-${alabel}.log"
  want_wt="${cwdrepo}/.worktrees/${aname}"
  want_json="$(agy_want_json "$cwdrepo" "$aname")"
  model_args=()
  [ -z "$amodel" ] || model_args=(--model "$amodel")
  out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
    export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$alog" CLAUDE_STUB_ROSTER="$emptyroster"
    "$wt" --agent agy "${model_args[@]}" "$aname" -- "work"; } 2>&1)"; rc=$?
  mode_line="$(grep -n -Fx -- '--mode' "$alog" | head -n1 | cut -d: -f1)"
  model_line="$(grep -n -Fx -- '--model' "$alog" | head -n1 | cut -d: -f1)"
  settings_line="$(grep -n -Fx -- '--settings' "$alog" | head -n1 | cut -d: -f1)"
  prompt_flag_line="$(grep -n -Fx -- '-i' "$alog" | head -n1 | cut -d: -f1)"
  got_mode="$(sed -n "$(( ${mode_line:-0} + 1 ))p" "$alog" 2>/dev/null)"
  got_model="$(sed -n "$(( ${model_line:-0} + 1 ))p" "$alog" 2>/dev/null)"
  got_json="$(sed -n "$(( ${settings_line:-0} + 1 ))p" "$alog" 2>/dev/null)"
  got_c_path="$(grep -A1 -Fx -- '-c' "$alog" | tail -n1)"
  order_ok=1
  if [ -n "$amodel" ]; then
    [ -n "$model_line" ] && [ "$got_model" = "$amodel" ] \
      && [ "${mode_line:-0}" -lt "$model_line" ] && [ "$model_line" -lt "${settings_line:-0}" ] \
      || order_ok=0
  else
    [ -z "$model_line" ] || order_ok=0
  fi
  if [ "$rc" -eq 0 ] && [ "$order_ok" -eq 1 ] \
     && [ -n "$mode_line" ] && [ "$got_mode" = "auto" ] \
     && [ -n "$settings_line" ] && [ -n "$prompt_flag_line" ] \
     && [ "$mode_line" -lt "$settings_line" ] && [ "$settings_line" -lt "$prompt_flag_line" ] \
     && [ "$got_c_path" = "$want_wt" ] \
     && [ "$got_json" = "$want_json" ] \
     && jq -e --arg p "$want_wt" '.trustedWorkspaces == [$p]' >/dev/null <<<"$got_json"; then
    echo "ok: unattended agy ($alabel) passes --settings trustedWorkspaces + git-dir grants JSON matching -c before -i"
  else
    echo "FAIL: unattended agy ($alabel) --settings rc=$rc mode=$mode_line($got_mode) model=$model_line($got_model) settings=$settings_line i=$prompt_flag_line got_json=$got_json want=$want_json"
    sed 's/^/  argv| /' "$alog" 2>/dev/null; fail=1
  fi
done

# --agent agy --tmux outside tmux (direct agy_cmd branch, --mode accept-edits):
agy_trust_tmux_out="$tmp/agy-trust-tmux-out.log"
want_wt="${cwdrepo}/.worktrees/agytrusttmuxout"
want_json="$(agy_want_json "$cwdrepo" agytrusttmuxout)"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$agy_trust_tmux_out" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" --agent agy --tmux agytrusttmuxout -- "work"; } 2>&1)"; rc=$?
settings_line="$(grep -n -Fx -- '--settings' "$agy_trust_tmux_out" | head -n1 | cut -d: -f1)"
prompt_flag_line="$(grep -n -Fx -- '-i' "$agy_trust_tmux_out" | head -n1 | cut -d: -f1)"
got_json="$(sed -n "$(( ${settings_line:-0} + 1 ))p" "$agy_trust_tmux_out" 2>/dev/null)"
if [ "$rc" -eq 0 ] \
   && grep -A1 -Fx -- '--mode' "$agy_trust_tmux_out" | grep -Fxq 'accept-edits' \
   && [ -n "$settings_line" ] && [ -n "$prompt_flag_line" ] && [ "$settings_line" -lt "$prompt_flag_line" ] \
   && [ "$got_json" = "$want_json" ]; then
  echo "ok: --agent agy --tmux outside tmux passes --settings trustedWorkspaces JSON before -i"
else
  echo "FAIL: --agent agy --tmux outside tmux --settings rc=$rc got_json=$got_json want=$want_json"
  sed 's/^/  argv| /' "$agy_trust_tmux_out" 2>/dev/null; fail=1
fi

# --agent agy --tmux inside tmux (bash -c wrapper): execute the captured wrapper
# against a stub `agy` for both model-omitted and model-given launches so the
# positional-argument plumbing ($4 -> --settings) is verified end-to-end.
agy_wrap_bin="$tmp/agy-wrap-bin"
mkdir -p "$agy_wrap_bin"
cat >"$agy_wrap_bin/agy" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$AGY_STUB_LOG"
EOF
chmod +x "$agy_wrap_bin/agy"
cat >"$agy_wrap_bin/tmux" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$agy_wrap_bin/tmux"

for wrap_case in "nomodel|" "withmodel|gemini-pro"; do
  wlabel="${wrap_case%%|*}"
  wmodel="${wrap_case#*|}"
  wname="agytrustin${wlabel}"
  wlog="$tmp/agy-trust-in-${wlabel}.log"
  agy_argv_log="$tmp/agy-trust-in-${wlabel}.agy"
  want_wt="${cwdrepo}/.worktrees/${wname}"
  want_json="$(agy_want_json "$cwdrepo" "$wname")"
  model_args=()
  [ -z "$wmodel" ] || model_args=(--model "$wmodel")
  out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
    export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$wlog" TMUX=fake TMUX_PANE=%7 CLAUDE_STUB_ROSTER="$emptyroster"
    "$wt" --agent agy --tmux "${model_args[@]}" "$wname" -- "$prompt"; } 2>&1)"; rc=$?
  # Extract the bash -c script and its 4 positional args ($1..$4) from tmux's argv.
  bash_c_line="$(grep -n -Fx -- '-c' "$wlog" | tail -n1 | cut -d: -f1)"
  wrapper_src="$(sed -n "$(( ${bash_c_line:-0} + 1 ))p" "$wlog" 2>/dev/null)"
  arg0="$(sed -n "$(( ${bash_c_line:-0} + 2 ))p" "$wlog" 2>/dev/null)"
  arg1="$(sed -n "$(( ${bash_c_line:-0} + 3 ))p" "$wlog" 2>/dev/null)"
  arg2="$(sed -n "$(( ${bash_c_line:-0} + 4 ))p" "$wlog" 2>/dev/null)"
  arg3="$(sed -n "$(( ${bash_c_line:-0} + 5 ))p" "$wlog" 2>/dev/null)"
  arg4="$(sed -n "$(( ${bash_c_line:-0} + 6 ))p" "$wlog" 2>/dev/null)"
  : >"$agy_argv_log"
  if [ "$rc" -eq 0 ] && [ "$arg0" = "bash" ]; then
    PATH="$agy_wrap_bin:$PATH" AGY_STUB_LOG="$agy_argv_log" TMUX_PANE=%7 \
      bash -c "$wrapper_src" "$arg0" "$arg1" "$arg2" "$arg3" "$arg4" >/dev/null 2>&1
  fi
  settings_line="$(grep -n -Fx -- '--settings' "$agy_argv_log" | head -n1 | cut -d: -f1)"
  prompt_flag_line="$(grep -n -Fx -- '-i' "$agy_argv_log" | head -n1 | cut -d: -f1)"
  got_json="$(sed -n "$(( ${settings_line:-0} + 1 ))p" "$agy_argv_log" 2>/dev/null)"
  model_ok=1
  if [ -n "$wmodel" ]; then
    grep -A1 -Fx -- '--model' "$agy_argv_log" | grep -Fxq "$wmodel" || model_ok=0
  else
    ! grep -Fxq -- '--model' "$agy_argv_log" || model_ok=0
  fi
  if [ "$rc" -eq 0 ] && [ "$model_ok" -eq 1 ] \
     && grep -A1 -Fx -- '--mode' "$agy_argv_log" | grep -Fxq 'accept-edits' \
     && [ -n "$settings_line" ] && [ -n "$prompt_flag_line" ] && [ "$settings_line" -lt "$prompt_flag_line" ] \
     && [ "$got_json" = "$want_json" ] \
     && grep -Fxq "$prompt" "$agy_argv_log"; then
    echo "ok: --agent agy --tmux inside tmux ($wlabel) delivers --settings JSON to agy before -i"
  else
    echo "FAIL: --agent agy --tmux inside tmux ($wlabel) rc=$rc got_json=$got_json want=$want_json"
    sed 's/^/  tmux| /' "$wlog" 2>/dev/null
    sed 's/^/  agy | /' "$agy_argv_log" 2>/dev/null
    fail=1
  fi
done

# Path containing quotes, backslashes, and spaces: jq must JSON-escape it
# rather than string-concatenating (which would break JSON parsing or quoting).
specialrepo="$tmp/repo \"q\" \\bs\\ sp"
mkdir -p "$specialrepo"
git -C "$specialrepo" init -q
git -C "$specialrepo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
want_special_wt="${specialrepo}/.worktrees/spwt"

sp_auto_log="$tmp/agy-special-auto.log"
out="$(cd "$specialrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$sp_auto_log" CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" --agent agy spwt -- "work"; } 2>&1)"; rc=$?
sp_json="$(grep -A1 -Fx -- '--settings' "$sp_auto_log" | tail -n1)"
if [ "$rc" -eq 0 ] \
   && jq -e --argjson w "$(agy_want_json "$specialrepo" spwt)" '. == $w' >/dev/null 2>&1 <<<"$sp_json"; then
  echo "ok: unattended agy JSON-escapes worktree paths containing quotes, backslashes, and spaces"
else
  echo "FAIL: unattended agy special-path JSON rc=$rc sp_json=$sp_json want=$want_special_wt"; fail=1
fi

sp_tmux_log="$tmp/agy-special-tmux.log"
sp_agy_log="$tmp/agy-special-tmux.agy"
want_special_wt2="${specialrepo}/.worktrees/spwt2"
out="$(cd "$specialrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$sp_tmux_log" TMUX=fake TMUX_PANE=%7 CLAUDE_STUB_ROSTER="$emptyroster"
  "$wt" --agent agy --tmux spwt2 -- "work"; } 2>&1)"; rc=$?
bash_c_line="$(grep -n -Fx -- '-c' "$sp_tmux_log" | tail -n1 | cut -d: -f1)"
wrapper_src="$(sed -n "$(( ${bash_c_line:-0} + 1 ))p" "$sp_tmux_log" 2>/dev/null)"
arg0="$(sed -n "$(( ${bash_c_line:-0} + 2 ))p" "$sp_tmux_log" 2>/dev/null)"
arg1="$(sed -n "$(( ${bash_c_line:-0} + 3 ))p" "$sp_tmux_log" 2>/dev/null)"
arg2="$(sed -n "$(( ${bash_c_line:-0} + 4 ))p" "$sp_tmux_log" 2>/dev/null)"
arg3="$(sed -n "$(( ${bash_c_line:-0} + 5 ))p" "$sp_tmux_log" 2>/dev/null)"
arg4="$(sed -n "$(( ${bash_c_line:-0} + 6 ))p" "$sp_tmux_log" 2>/dev/null)"
: >"$sp_agy_log"
if [ "$rc" -eq 0 ] && [ "$arg0" = "bash" ]; then
  PATH="$agy_wrap_bin:$PATH" AGY_STUB_LOG="$sp_agy_log" TMUX_PANE=%7 \
    bash -c "$wrapper_src" "$arg0" "$arg1" "$arg2" "$arg3" "$arg4" >/dev/null 2>&1
fi
sp_json2="$(grep -A1 -Fx -- '--settings' "$sp_agy_log" | tail -n1)"
if [ "$rc" -eq 0 ] \
   && jq -e --argjson w "$(agy_want_json "$specialrepo" spwt2)" '. == $w' >/dev/null 2>&1 <<<"$sp_json2"; then
  echo "ok: --agent agy --tmux preserves JSON-escaped special-char paths through bash -c"
else
  echo "FAIL: --agent agy --tmux special-path JSON rc=$rc sp_json=$sp_json2 want=$want_special_wt2"; fail=1
fi

# Missing jq must fail before creating the worktree when launching agy.
nojqbin="$tmp/nojqbin"
mkdir -p "$nojqbin"
cp "$stubbin/tmux" "$nojqbin/"
for c in git env bash awk dirname basename realpath mkdir cat sed grep tr head wc date sort uname id sleep rm cp ln readlink mktemp tee printf; do
  p="$(command -v "$c" 2>/dev/null)" && [ -x "$p" ] && ln -sf "$p" "$nojqbin/$c"
done
if PATH="$nojqbin" command -v jq >/dev/null 2>&1; then
  echo "FAIL: could not build a PATH without jq"; fail=1
fi
err="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$nojqbin"
  "$wt" --agent agy nojqwt -- "work"; } 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -ne 0 ] && grep -q 'jq is required' <<<"$err" \
   && [ ! -d "$cwdrepo/.worktrees/nojqwt" ] \
   && ! git -C "$cwdrepo" show-ref --verify --quiet refs/heads/nojqwt; then
  echo "ok: missing jq fails before creating worktree or branch when launching agy"
else
  echo "FAIL: missing jq agy rc=$rc err=$err"; fail=1
fi

# `--settings`' permissions.allow replaces settings.json's allow list, so the
# user's allow entries must ride ahead of the git-dir grants.
agy_app="$tmp/agy-app-allow"
mkdir -p "$agy_app"
printf '{"permissions":{"allow":["command(git log)","command(go test)"],"deny":["command(curl)"]}}\n' >"$agy_app/settings.json"
ua_log="$tmp/agy-user-allow.log"
out="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$ua_log" CLAUDE_STUB_ROSTER="$emptyroster" ANTIGRAVITY_APP_DATA_DIR="$agy_app"
  "$wt" --agent agy uawt -- "work"; } 2>&1)"; rc=$?
ua_json="$(grep -A1 -Fx -- '--settings' "$ua_log" | tail -n1)"
ua_want="$(agy_want_json "$cwdrepo" uawt | jq -c '.permissions.allow = ["command(git log)", "command(go test)"] + .permissions.allow')"
if [ "$rc" -eq 0 ] && [ "$ua_json" = "$ua_want" ]; then
  echo "ok: unattended agy prepends settings.json's allow list to the git-dir grants (deny is left to settings.json)"
else
  echo "FAIL: agy user allow merge rc=$rc got=$ua_json want=$ua_want"; fail=1
fi

# An unreadable settings.json must fail before creating the worktree: launching
# with grants would silently drop the user's allow list.
printf '{"permissions":{"allow":' >"$agy_app/settings.json"
err="$(cd "$cwdrepo" && { unset TMUX TMUX_PANE
  export PATH="$stubbin:$PATH" TMUX_STUB_LOG="$tmp/agy-badsettings.log" CLAUDE_STUB_ROSTER="$emptyroster" ANTIGRAVITY_APP_DATA_DIR="$agy_app"
  "$wt" --agent agy badsetwt -- "work"; } 2>&1 >/dev/null)"; rc=$?
if [ "$rc" -ne 0 ] && grep -q 'cannot read permissions.allow' <<<"$err" \
   && [ ! -d "$cwdrepo/.worktrees/badsetwt" ] \
   && ! git -C "$cwdrepo" show-ref --verify --quiet refs/heads/badsetwt; then
  echo "ok: unreadable agy settings.json fails before creating worktree or branch"
else
  echo "FAIL: unreadable agy settings.json rc=$rc err=$err"; fail=1
fi

exit "$fail"
