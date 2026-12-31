#!/usr/bin/env bash
# Functional tests for the Bashrc block of bin/deploy.sh, the one part of the
# script that was not idempotent (the symlink loop below it uses `ln -snvf`).
# Everything runs inside a mktemp sandbox: the script is copied into a fake
# minimal checkout so $REPO_DIR points there rather than at the real one, and
# $HOME is a directory under the sandbox, so nothing touches the real home.
#
# The fake checkout deliberately has no src/agent-queue, which is what keeps
# deploy.sh from running `make install` here -- the guard on that block is
# `-d "${REPO_DIR}/src/agent-queue"`, so no PATH surgery is needed to keep Go
# out of the test.
#
# Case B is the discrimination check (evidence-over-guesswork §4): the same
# script with its `guard@dotrc` lines stripped must append twice. If that tag
# ever disappears from deploy.sh the mutant becomes identical to the original
# and case B fails, so the check cannot rot into a no-op silently.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
src="$here/../bin/deploy.sh"
fail=0

sandbox="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$sandbox"' EXIT
# mise walks up from cwd for .config/mise/config.toml and reads it as project
# config, so a cwd under the real HOME (a dotrc checkout) picks up the real
# global trusted_config_paths over the sandbox's. Pin cwd outside HOME.
cd "$sandbox" || exit 1

check() {  # check <description> <0-or-1>
  if [ "$2" = 0 ]; then echo "ok: $1"; else echo "FAIL: $1"; fail=1; fi
}

marker='# DOTRC =================================='
blocks() {  # blocks <bashrc>; how many DOTRC blocks it holds
  grep -cF "$marker" "$1" 2>/dev/null || true
}

# A minimal checkout: just enough for deploy.sh to have something to link and
# a bashrc path to substitute into the block.
repo="$sandbox/repo"
mkdir -p "$repo/bin" "$repo/rc" "$repo/dot/example" "$repo/dot/claude/rules"
: >"$repo/rc/bashrc"
: >"$repo/dot/example/file"
: >"$repo/dot/claude/rules/rule.md"
cp "$src" "$repo/bin/deploy.sh"
chmod +x "$repo/bin/deploy.sh"
repo="$(cd "$repo" && pwd -P)"  # deploy.sh resolves REPO_DIR with realpath

# The control: the same script with its guard removed.
grep -v 'guard@dotrc' "$repo/bin/deploy.sh" >"$repo/bin/deploy-noguard.sh"
chmod +x "$repo/bin/deploy-noguard.sh"
check "the guard-less control really differs from the script under test" \
  "$(if ! cmp -s "$repo/bin/deploy.sh" "$repo/bin/deploy-noguard.sh"
     then echo 0; else echo 1; fi)"

# Everything deploy.sh resolves off the environment has to land in the sandbox.
# HOME alone is not enough: mise honours XDG_* and its own MISE_* overrides, and
# an inherited one would point `mise settings add` at the real global config.
sandboxed() {  # sandboxed <home> <cmd...>
  local h="$1"; shift
  env -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_STATE_HOME -u XDG_CACHE_HOME \
      -u MISE_GLOBAL_CONFIG_FILE -u MISE_CONFIG_DIR -u MISE_DATA_DIR -u MISE_STATE_DIR \
      -u MISE_CACHE_DIR -u MISE_TRUSTED_CONFIG_PATHS -u MISE_ENV -u CLAUDE_CONFIG_DIR \
      HOME="$h" "$@"
}

run() {  # run <script> <home>
  sandboxed "$2" "$1" >/dev/null 2>&1
}

# Separate from run(): captures stderr instead of discarding it, to check the
# skip notice the guard prints on its else branch (a stale block pointing at
# another checkout should not go silently unnoticed -- dotrc-deploy.md §4).
run_capture_stderr() {  # run_capture_stderr <script> <home> <stderr-out-file>
  sandboxed "$2" "$1" >/dev/null 2>"$3"
}

# --- Case A: a first-time home, then a re-run -------------------------------
home_a="$sandbox/home_a"; mkdir -p "$home_a"
run "$repo/bin/deploy.sh" "$home_a"; rc_a=$?
check "a first run on a home with no ~/.bashrc exits 0 and writes the block" \
  "$(if [ "$rc_a" -eq 0 ] && [ "$(blocks "$home_a/.bashrc")" -eq 1 ]
     then echo 0; else echo 1; fi)"
# envsubst has to have expanded the two exported paths; an unexpanded or empty
# block would still carry the marker and so still satisfy the count above.
check "the block sources the checkout's own rc/bashrc" \
  "$(if grep -qF "source \"$repo/rc/bashrc\"" "$home_a/.bashrc"; then echo 0; else echo 1; fi)"
check "the block puts the checkout's own bin/ on PATH" \
  "$(if grep -qF "export PATH=\"$repo/bin:\$PATH\"" "$home_a/.bashrc"
     then echo 0; else echo 1; fi)"
run "$repo/bin/deploy.sh" "$home_a"
check "re-running deploy.sh does not append the block a second time" \
  "$(if [ "$(blocks "$home_a/.bashrc")" -eq 1 ]; then echo 0; else echo 1; fi)"
# deploy.sh is re-run precisely to expand new dot/ entries, so the guard must
# not have cost the rest of the script its second pass.
check "the re-run still expands dot/ entries" \
  "$(if [ -L "$home_a/.example" ]; then echo 0; else echo 1; fi)"
stderr_a="$sandbox/stderr_a"
run_capture_stderr "$repo/bin/deploy.sh" "$home_a" "$stderr_a"
check "re-running deploy.sh reports the skip on stderr instead of staying silent" \
  "$(if grep -qE 'already in .*; skipped' "$stderr_a"
     then echo 0; else echo 1; fi)"

# --- Case B: the same two runs without the guard ----------------------------
home_b="$sandbox/home_b"; mkdir -p "$home_b"
run "$repo/bin/deploy-noguard.sh" "$home_b"
run "$repo/bin/deploy-noguard.sh" "$home_b"
check "without the guard, two runs leave two blocks" \
  "$(if [ "$(blocks "$home_b/.bashrc")" -eq 2 ]; then echo 0; else echo 1; fi)"

# --- Case C: an existing ~/.bashrc that knows nothing about dotrc -----------
home_c="$sandbox/home_c"; mkdir -p "$home_c"
printf '%s\n' '# hand-written line' >"$home_c/.bashrc"
run "$repo/bin/deploy.sh" "$home_c"
run "$repo/bin/deploy.sh" "$home_c"
check "an unrelated ~/.bashrc keeps its content and gains exactly one block" \
  "$(if grep -qF '# hand-written line' "$home_c/.bashrc" \
       && [ "$(blocks "$home_c/.bashrc")" -eq 1 ]
     then echo 0; else echo 1; fi)"

# --- Case D: a subdirectory under bin/ --------------------------------------
# bin/lib/ (the gh wrappers' shared helper) is the first non-executable
# subdirectory to live under bin/. deploy.sh only puts bin/ on PATH -- it never
# links bin/ entry by entry, and its symlink loop walks dot/ -- so the
# subdirectory should be invisible to it. Asserted rather than assumed: the
# failure mode would be a stray ~/.lib symlink, or the dot/ expansion breaking.
mkdir -p "$repo/bin/lib"
: >"$repo/bin/lib/gh-mise.sh"
check "the fixture really has a subdirectory under bin/" \
  "$(if [ -d "$repo/bin/lib" ]; then echo 0; else echo 1; fi)"
home_d="$sandbox/home_d"; mkdir -p "$home_d"
run "$repo/bin/deploy.sh" "$home_d"; rc_d=$?
check "a subdirectory under bin/ leaves deploy.sh's block and dot/ expansion intact" \
  "$(if [ "$rc_d" -eq 0 ] && [ "$(blocks "$home_d/.bashrc")" -eq 1 ] \
       && [ -L "$home_d/.example" ] && [ ! -e "$home_d/.lib" ] && [ ! -e "$home_d/.bin" ]
     then echo 0; else echo 1; fi)"

# --- Case E: dot/claude goes to ~/.claude only ----------------------------
# A re-run must leave the links links (not a nested rules/rules, which is what
# `ln -snvf` onto an existing real dir would make), and no second config dir
# is created next to ~/.claude.
linked_to_rules() {  # linked_to_rules <path>
  [ -L "$1" ] && [ "$(readlink "$1")" = "$repo/dot/claude/rules" ]
}
home_e="$sandbox/home_e"; mkdir -p "$home_e"
run "$repo/bin/deploy.sh" "$home_e"
run "$repo/bin/deploy.sh" "$home_e"
check "dot/claude entries are linked into ~/.claude, idempotently" \
  "$(if linked_to_rules "$home_e/.claude/rules" && [ ! -e "$repo/dot/claude/rules/rules" ]
     then echo 0; else echo 1; fi)"
check "deploy.sh creates no ~/.claude-personal" \
  "$(if [ ! -e "$home_e/.claude-personal" ]; then echo 0; else echo 1; fi)"

# --- Case F: personal.env and mise.gh.local.toml templates -------------------
# Created when absent, owner-only; never overwritten, since by the second run
# the token has been filled in. The control drops the absence check.
home_f="$sandbox/home_f"; mkdir -p "$home_f"
rm -f "$repo/mise.gh.local.toml"
run "$repo/bin/deploy.sh" "$home_f"
penv="$home_f/.config/gh/personal.env"
check "a missing personal.env is created, mode 600, with an empty GH_TOKEN key" \
  "$(if [ "$(stat -c %a "$penv" 2>/dev/null)" = 600 ] && grep -qx 'GH_TOKEN=' "$penv"
     then echo 0; else echo 1; fi)"
check "a missing mise.gh.local.toml is created pointing at personal.env" \
  "$(if grep -qF '_.file = "~/.config/gh/personal.env"' "$repo/mise.gh.local.toml" 2>/dev/null
     then echo 0; else echo 1; fi)"
printf 'GH_TOKEN=filled\n' >"$penv"
printf '# hand-edited\n' >"$repo/mise.gh.local.toml"
run "$repo/bin/deploy.sh" "$home_f"
check "a re-run leaves a filled-in personal.env and mise.gh.local.toml alone" \
  "$(if grep -qx 'GH_TOKEN=filled' "$penv" && grep -qx '# hand-edited' "$repo/mise.gh.local.toml"
     then echo 0; else echo 1; fi)"
sed 's|^if \[ ! -e "${__personal_env}" \]; then$|if true; then|' \
  "$repo/bin/deploy.sh" >"$repo/bin/deploy-clobber.sh"
chmod +x "$repo/bin/deploy-clobber.sh"
run "$repo/bin/deploy-clobber.sh" "$home_f"
check "without the absence check, the filled-in token would be overwritten" \
  "$(if ! grep -qx 'GH_TOKEN=filled' "$penv"; then echo 0; else echo 1; fi)"

# --- Case H: mise.local.toml is not deploy.sh's ----------------------------
# deploy.sh neither creates it nor touches one that already exists (a checkout
# may still carry a hand-written one).
home_h="$sandbox/home_h"; mkdir -p "$home_h"
rm -f "$repo/mise.local.toml"
run "$repo/bin/deploy.sh" "$home_h"
check "a fresh deploy does not create mise.local.toml" \
  "$(if [ ! -e "$repo/mise.local.toml" ]; then echo 0; else echo 1; fi)"
printf '# hand-edited\n' >"$repo/mise.local.toml"
run "$repo/bin/deploy.sh" "$home_h"
check "an existing mise.local.toml is left alone" \
  "$(if [ "$(cat "$repo/mise.local.toml")" = '# hand-edited' ]; then echo 0; else echo 1; fi)"
rm -f "$repo/mise.local.toml"

# --- Case G: the checkout is trusted by path prefix, once --------------------
# A worktree's own mise.toml is not covered by `mise trust` on the checkout, so
# deploy.sh adds the checkout to trusted_config_paths. `mise settings add`
# appends a duplicate per call, so two runs must still leave one entry; the
# control without the check-first leaves two.
if command -v mise >/dev/null 2>&1; then
  mise_cfg() { printf '%s\n' "$1/.config/mise/config.toml"; }
  trusted_count() {  # trusted_count <home>
    grep -oF "\"$repo\"" "$(mise_cfg "$1")" 2>/dev/null | wc -l
  }
  home_g="$sandbox/home_g"; mkdir -p "$home_g"
  run "$repo/bin/deploy.sh" "$home_g"
  run "$repo/bin/deploy.sh" "$home_g"
  check "two runs leave the checkout in trusted_config_paths exactly once" \
    "$(if [ "$(trusted_count "$home_g")" -eq 1 ]; then echo 0; else echo 1; fi)"
  # A leftover untrusted parent mise.local.toml would make the control below
  # fail for the wrong reason, so do not depend on Case H's cleanup.
  rm -f "$repo/mise.local.toml"
  mkdir -p "$repo/.worktrees/wt"
  printf '[env]\nDEPLOY_TEST = "yes"\n' >"$repo/.worktrees/wt/mise.toml"
  check "the control: without deploy.sh, that worktree mise.toml is untrusted" \
    "$(home_g0="$sandbox/home_g0"; mkdir -p "$home_g0"
       if ! sandboxed "$home_g0" mise env -C "$repo/.worktrees/wt" >/dev/null 2>&1
       then echo 0; else echo 1; fi)"
  check "a worktree's own mise.toml is trusted after deploy.sh" \
    "$(if sandboxed "$home_g" mise env -C "$repo/.worktrees/wt" 2>/dev/null | grep -qF 'DEPLOY_TEST=yes'
       then echo 0; else echo 1; fi)"
  grep -v '^    if ! mise settings get trusted_config_paths' "$repo/bin/deploy.sh" \
    | sed '/^        mise settings add trusted_config_paths/{n;d}' >"$repo/bin/deploy-dup.sh"
  chmod +x "$repo/bin/deploy-dup.sh"
  home_g2="$sandbox/home_g2"; mkdir -p "$home_g2"
  run "$repo/bin/deploy-dup.sh" "$home_g2"
  run "$repo/bin/deploy-dup.sh" "$home_g2"
  check "without the check-first, two runs leave a duplicate entry" \
    "$(if [ "$(trusted_count "$home_g2")" -eq 2 ]; then echo 0; else echo 1; fi)"
else
  echo "skip: mise not available; trusted_config_paths not exercised"
fi

# --- Case J: corepack shims for mise's node installs --------------------------
# node.corepack is set for future installs, and installs already present get
# `corepack enable` unless they already have both the yarn and pnpm shims. The
# installs are fakes under the sandbox HOME's mise data dir; their corepack is
# a stub that records the call and the path `command -v corepack` resolves to,
# and creates the shims beside itself (never beside what PATH resolves to, so a
# mutant that breaks the PATH prefix cannot write outside the sandbox). It never
# forwards to a real corepack.
if command -v mise >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
  fake_node() {  # fake_node <home> <version> [shims|yarn-only|no-corepack|failing]
    local d="$1/.local/share/mise/installs/node/$2/bin"
    mkdir -p "$d"
    case "${3-}" in
      no-corepack) return 0 ;;
      failing) printf '#!/bin/sh\nexit 1\n' >"$d/corepack" ;;
      *) printf '#!/bin/sh\necho "$*" >>"$(dirname "$0")/corepack.calls"\ncommand -v corepack >"$(dirname "$0")/corepack.which"\ntouch "$(dirname "$0")/yarn" "$(dirname "$0")/pnpm"\n' >"$d/corepack" ;;
    esac
    chmod +x "$d/corepack"
    case "${3-}" in
      shims) : >"$d/yarn"; : >"$d/pnpm" ;;
      yarn-only) : >"$d/yarn" ;;
    esac
  }
  nbin() { printf '%s\n' "$1/.local/share/mise/installs/node/$2/bin"; }
  # Assumes mise writes the setting as `corepack = true` under [settings.node].
  corepack_lines() {  # corepack_lines <home>
    grep -c '^corepack = true$' "$1/.config/mise/config.toml" 2>/dev/null || true
  }
  called() {  # called <home> <version>; 0 if corepack enable ran there
    [ -e "$(nbin "$1" "$2")/corepack.calls" ]
  }

  home_j="$sandbox/home_j"; mkdir -p "$home_j"
  fake_node "$home_j" 96.0.0 no-corepack
  fake_node "$home_j" 97.0.0 yarn-only
  fake_node "$home_j" 97.5.0 failing
  fake_node "$home_j" 98.0.0
  fake_node "$home_j" 99.0.0 shims
  run_capture_stderr "$repo/bin/deploy.sh" "$home_j" "$sandbox/j.err"; rc_j=$?
  run "$repo/bin/deploy.sh" "$home_j"
  check "node.corepack is true after deploy (set once, not duplicated)" \
    "$(if [ "$(sandboxed "$home_j" mise settings get node.corepack 2>/dev/null)" = true ] \
         && [ "$(corepack_lines "$home_j")" -eq 1 ]
       then echo 0; else echo 1; fi)"
  check "deploy exits 0 with a failing corepack and a node without corepack" \
    "$(if [ "$rc_j" -eq 0 ]; then echo 0; else echo 1; fi)"
  check "an install without shims gets exactly one corepack enable across two runs" \
    "$(if [ -e "$(nbin "$home_j" 98.0.0)/yarn" ] \
         && [ "$(cat "$(nbin "$home_j" 98.0.0)/corepack.calls" 2>/dev/null)" = enable ]
       then echo 0; else echo 1; fi)"
  check "corepack enable runs with the install's own corepack first on PATH" \
    "$(if [ "$(cat "$(nbin "$home_j" 98.0.0)/corepack.which" 2>/dev/null)" = "$(nbin "$home_j" 98.0.0)/corepack" ]
       then echo 0; else echo 1; fi)"
  check "an install with yarn but no pnpm shim is enabled" \
    "$(if called "$home_j" 97.0.0 && [ -e "$(nbin "$home_j" 97.0.0)/pnpm" ]; then echo 0; else echo 1; fi)"
  check "an install that already has both shims is left alone" \
    "$(if ! called "$home_j" 99.0.0; then echo 0; else echo 1; fi)"
  check "a node without corepack is reported, and the other installs are still processed" \
    "$(if grep -qF "no corepack in $(cd "$(nbin "$home_j" 96.0.0)/.." && pwd -P)" "$sandbox/j.err" \
         && called "$home_j" 97.0.0 && called "$home_j" 98.0.0
       then echo 0; else echo 1; fi)"
  check "a failing corepack enable is reported and does not stop the other installs" \
    "$(if grep -qF "corepack enable failed in $(cd "$(nbin "$home_j" 97.5.0)/.." && pwd -P)" "$sandbox/j.err" \
         && called "$home_j" 97.0.0 && called "$home_j" 98.0.0
       then echo 0; else echo 1; fi)"

  home_j0="$sandbox/home_j0"; mkdir -p "$home_j0"
  run "$repo/bin/deploy.sh" "$home_j0"; rc_j0=$?
  check "deploy succeeds when no node is installed" \
    "$(if [ "$rc_j0" -eq 0 ]; then echo 0; else echo 1; fi)"

  # Controls. Each mutant replaces one line with a no-op (or an edited form) and
  # must differ from the script under test; a syntax error would make every
  # control pass vacuously, so each run is also required to exit 0. An empty
  # mutant (a failed sed) would exit 0 as well; mutate_file (test/lib/mutate.sh)
  # refuses it, a failed sed and a no-op one, and the check below reports it.
  mutate_bad=0
  mutate() {  # mutate <out> <sed-expr>
    mutate_file "$repo/bin/deploy.sh" "$repo/bin/$1" "$2" \
      || { echo "  mutant $1: $mutate_err"; mutate_bad=1; }
    chmod +x "$repo/bin/$1"
  }
  mutate deploy-nocp.sh 's|^        mise settings set node.corepack true$|        :|'
  mutate deploy-reenable.sh 's|^            if \[ -e "${__node_dir}/bin/yarn" \] \&\& \[ -e "${__node_dir}/bin/pnpm" \]; then$|            if false; then|'
  mutate deploy-yarnonly.sh 's|^            if \[ -e "${__node_dir}/bin/yarn" \] \&\& \[ -e "${__node_dir}/bin/pnpm" \]; then$|            if [ -e "${__node_dir}/bin/yarn" ]; then|'
  mutate deploy-nopath.sh 's|PATH="${__node_dir}/bin:${PATH}" "${__node_dir}/bin/corepack" enable|"${__node_dir}/bin/corepack" enable|'
  check "the controls really differ from the script under test" \
    "$mutate_bad"
  home_j2="$sandbox/home_j2"; mkdir -p "$home_j2"
  fake_node "$home_j2" 98.0.0
  run "$repo/bin/deploy-nocp.sh" "$home_j2"; rc_nocp=$?
  check "without the setting line, node.corepack stays off (and the rest still ran)" \
    "$(if [ "$rc_nocp" -eq 0 ] && called "$home_j2" 98.0.0 \
         && [ "$(sandboxed "$home_j2" mise settings get node.corepack 2>/dev/null)" != true ]
       then echo 0; else echo 1; fi)"
  home_j3="$sandbox/home_j3"; mkdir -p "$home_j3"
  fake_node "$home_j3" 99.0.0 shims
  run "$repo/bin/deploy-reenable.sh" "$home_j3"; rc_re=$?
  check "without the shim check, an enabled install would be enabled again" \
    "$(if [ "$rc_re" -eq 0 ] && called "$home_j3" 99.0.0; then echo 0; else echo 1; fi)"
  home_j4="$sandbox/home_j4"; mkdir -p "$home_j4"
  fake_node "$home_j4" 97.0.0 yarn-only
  run "$repo/bin/deploy-yarnonly.sh" "$home_j4"; rc_yo=$?
  check "with a yarn-only check, an install missing the pnpm shim would be skipped" \
    "$(if [ "$rc_yo" -eq 0 ] && ! called "$home_j4" 97.0.0; then echo 0; else echo 1; fi)"
  home_j5="$sandbox/home_j5"; mkdir -p "$home_j5"
  fake_node "$home_j5" 98.0.0
  run "$repo/bin/deploy-nopath.sh" "$home_j5"; rc_np=$?
  check "without the PATH prefix, corepack would not resolve to the install's own" \
    "$(if [ "$rc_np" -eq 0 ] && called "$home_j5" 98.0.0 \
         && [ "$(cat "$(nbin "$home_j5" 98.0.0)/corepack.which" 2>/dev/null)" != "$(nbin "$home_j5" 98.0.0)/corepack" ]
       then echo 0; else echo 1; fi)"
else
  echo "skip: mise or jq not available; corepack shims not exercised"
fi

# --- Case I: githooks/post-merge is linked into the checkout's hooks/ --------
# Only in a git checkout (the minimal one above has no .git, so the block is a
# no-op there; that holds because sandbox.sh unsets GIT_DIR, which would
# otherwise make git look at another repo). The link goes where `git rev-parse --git-path` says, which from a
# linked worktree is the common dir's hooks/. A hand-written hook that is not a
# symlink is kept and reported; the control drops that check and clobbers it.
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
grepo="$sandbox/grepo"
mkdir -p "$grepo/bin" "$grepo/rc" "$grepo/dot/example" "$grepo/githooks"
: >"$grepo/rc/bashrc"
: >"$grepo/dot/example/file"
printf '#!/bin/sh\n' >"$grepo/githooks/post-merge"
cp "$src" "$grepo/bin/deploy.sh"
chmod +x "$grepo/bin/deploy.sh" "$grepo/githooks/post-merge"
grepo="$(cd "$grepo" && pwd -P)"
git -C "$grepo" init -q -b main
git -C "$grepo" add -A
git -C "$grepo" commit -q -m init
ghook="$grepo/.git/hooks/post-merge"
links_to() {  # links_to <link> <target>
  [ -L "$1" ] && [ "$(readlink "$1")" = "$2" ]
}

home_i="$sandbox/home_i"; mkdir -p "$home_i"
rm -f "$ghook"
run "$grepo/bin/deploy.sh" "$home_i"
# The re-run must see its own link as a symlink, not resolve it to the target
# (a regular file) and report a hand-written hook it does not have.
stderr_i0="$sandbox/stderr_i0"
run_capture_stderr "$grepo/bin/deploy.sh" "$home_i" "$stderr_i0"
check "deploy.sh links githooks/post-merge into .git/hooks, idempotently and quietly" \
  "$(if links_to "$ghook" "$grepo/githooks/post-merge" && ! grep -qF 'post-merge' "$stderr_i0"
     then echo 0; else echo 1; fi)"

ln -snf "$sandbox/elsewhere/githooks/post-merge" "$ghook"
stderr_i1="$sandbox/stderr_i1"
run_capture_stderr "$grepo/bin/deploy.sh" "$home_i" "$stderr_i1"
check "a stale symlink (another checkout's githooks/post-merge) is replaced, with a note" \
  "$(if links_to "$ghook" "$grepo/githooks/post-merge" && grep -qF 're-pointing' "$stderr_i1"
     then echo 0; else echo 1; fi)"

# A symlink to something that is not a githooks/post-merge (a hook manager's)
# is not ours: kept, and the skip is reported.
ln -snf "$sandbox/manager/dispatch" "$ghook"
stderr_i2="$sandbox/stderr_i2"
run_capture_stderr "$grepo/bin/deploy.sh" "$home_i" "$stderr_i2"
check "a symlink to a foreign target is kept and the skip is reported" \
  "$(if links_to "$ghook" "$sandbox/manager/dispatch" && grep -qF 'skipped installing' "$stderr_i2"
     then echo 0; else echo 1; fi)"
sed 's|; __hook_install=0 ;;$| ;;|' "$grepo/bin/deploy.sh" >"$grepo/bin/deploy-clobber-link.sh"
chmod +x "$grepo/bin/deploy-clobber-link.sh"
check "the foreign-symlink control really differs from the script under test" \
  "$(if ! cmp -s "$grepo/bin/deploy.sh" "$grepo/bin/deploy-clobber-link.sh"; then echo 0; else echo 1; fi)"
run "$grepo/bin/deploy-clobber-link.sh" "$home_i"
check "without the foreign-symlink skip, the manager's link would be replaced" \
  "$(if links_to "$ghook" "$grepo/githooks/post-merge"; then echo 0; else echo 1; fi)"

rm -f "$ghook"; printf '# hand-written hook\n' >"$ghook"
stderr_i="$sandbox/stderr_i"
run_capture_stderr "$grepo/bin/deploy.sh" "$home_i" "$stderr_i"
check "an existing non-symlink post-merge is kept and the skip is reported" \
  "$(if [ ! -L "$ghook" ] && [ "$(cat "$ghook")" = '# hand-written hook' ] \
       && grep -qF 'is not a symlink; skipped' "$stderr_i"
     then echo 0; else echo 1; fi)"
sed 's|^        if \[ -e "${__hook_dst}" \] && \[ ! -L "${__hook_dst}" \]; then$|        if false; then|' \
  "$grepo/bin/deploy.sh" >"$grepo/bin/deploy-clobber-hook.sh"
chmod +x "$grepo/bin/deploy-clobber-hook.sh"
check "the clobber control really differs from the script under test" \
  "$(if ! cmp -s "$grepo/bin/deploy.sh" "$grepo/bin/deploy-clobber-hook.sh"; then echo 0; else echo 1; fi)"
run "$grepo/bin/deploy-clobber-hook.sh" "$home_i"
check "without the non-symlink check, the hand-written hook would be replaced" \
  "$(if [ -L "$ghook" ]; then echo 0; else echo 1; fi)"

# core.hooksPath wins over .git/hooks, and a missing dir is created (mkdir -p).
chooks="$sandbox/custom-hooks/sub"
git -C "$grepo" config core.hooksPath "$chooks"
rm -f "$ghook"
run "$grepo/bin/deploy.sh" "$home_i"
check "with core.hooksPath set, the missing dir is created and holds the link" \
  "$(if [ -d "$chooks" ] && links_to "$chooks/post-merge" "$grepo/githooks/post-merge" && [ ! -e "$ghook" ]
     then echo 0; else echo 1; fi)"
git -C "$grepo" config --unset core.hooksPath

# From a linked worktree checkout: the link lands in the common dir's hooks/
# (where git reads hooks for every worktree), pointing at that checkout.
rm -f "$ghook"
gwt="$sandbox/grepo-wt"
git -C "$grepo" worktree add -q -b wt "$gwt"
gwt="$(cd "$gwt" && pwd -P)"
run "$gwt/bin/deploy.sh" "$home_i"
check "from a linked worktree, the hook is linked into the common dir's hooks/" \
  "$(if links_to "$ghook" "$gwt/githooks/post-merge"; then echo 0; else echo 1; fi)"

# --- Case K: multi-agent (Antigravity CLI) deployment ------------------------
# dot/agent/AGENTS.md links into both ~/.claude and ~/.gemini/config (never
# ~/.agent), dot/gemini-config/ and dot/agy-cli/ merge-link into their target
# dirs, and shared rules/skills under dot/claude/ are projected into
# ~/.gemini/config/{rules,skills} without creating ~/.gemini-config or ~/.agy-cli.
arepo="$sandbox/arepo"
mkdir -p "$arepo/bin/lib" "$arepo/rc" \
         "$arepo/dot/agent" \
         "$arepo/dot/claude/rules" \
         "$arepo/dot/claude/skills/shared-skill" \
         "$arepo/dot/claude/skills/schedule-session" \
         "$arepo/dot/gemini-config/agents" \
         "$arepo/dot/agy-cli"
: >"$arepo/rc/bashrc"
printf '# Shared AGENTS\n' >"$arepo/dot/agent/AGENTS.md"
printf '# Claude\n' >"$arepo/dot/claude/CLAUDE.md"
printf '{"permissions":{}}\n' >"$arepo/dot/claude/settings.json"
printf '## Shared Rule\n' >"$arepo/dot/claude/rules/shared.md"
printf '## Claude Only\n' >"$arepo/dot/claude/rules/claude-settings.md"
printf '%s\n' '---' 'name: shared-skill' '---' >"$arepo/dot/claude/skills/shared-skill/SKILL.md"
printf '%s\n' '---' 'name: schedule-session' '---' >"$arepo/dot/claude/skills/schedule-session/SKILL.md"
printf '# Subagent\n' >"$arepo/dot/gemini-config/agents/impl.md"
printf '{"agent-queue":{}}\n' >"$arepo/dot/gemini-config/hooks.json"
printf '{"permissions":{}}\n' >"$arepo/dot/agy-cli/settings.json"
printf 'other\n' >"$arepo/dot/agy-cli/other.txt"
cp "$src" "$arepo/bin/deploy.sh"
cp "$here/../bin/lib/agy-rules-sync.sh" "$arepo/bin/lib/agy-rules-sync.sh"
cp "$here/../bin/lib/agy-skills-sync.sh" "$arepo/bin/lib/agy-skills-sync.sh"
cp "$here/../bin/dotrc-settings-sync" "$arepo/bin/dotrc-settings-sync"
chmod +x "$arepo/bin/deploy.sh" "$arepo/bin/dotrc-settings-sync"
arepo="$(cd "$arepo" && pwd -P)"
# dotrc-settings-sync resolves the common file from the checkout's main working
# tree, so the fixture is a git checkout.
git -C "$arepo" init -q -b main
git -C "$arepo" add -A
git -C "$arepo" commit -q -m init

home_k="$sandbox/home_k"; mkdir -p "$home_k/.gemini/antigravity-cli/brain"
run "$arepo/bin/deploy.sh" "$home_k"
run "$arepo/bin/deploy.sh" "$home_k"
check "dot/agent/AGENTS.md links into both ~/.claude and ~/.gemini/config, with no ~/.agent" \
  "$(if links_to "$home_k/.claude/AGENTS.md" "$arepo/dot/agent/AGENTS.md" \
       && links_to "$home_k/.gemini/config/AGENTS.md" "$arepo/dot/agent/AGENTS.md" \
       && [ ! -e "$home_k/.agent" ]
     then echo 0; else echo 1; fi)"
check "dot/gemini-config and dot/agy-cli merge-link without replacing runtime dirs or creating dotfiles" \
  "$(if links_to "$home_k/.gemini/config/agents" "$arepo/dot/gemini-config/agents" \
       && links_to "$home_k/.gemini/config/hooks.json" "$arepo/dot/gemini-config/hooks.json" \
       && [ -d "$home_k/.gemini/antigravity-cli/brain" ] \
       && [ ! -e "$home_k/.gemini-config" ] && [ ! -e "$home_k/.agy-cli" ]
     then echo 0; else echo 1; fi)"
# settings.json under agy-cli and claude are exceptions: they are generated,
# not linked (Case N covers migration and sync).
if command -v jq >/dev/null 2>&1 && command -v flock >/dev/null 2>&1; then
  check "agy-cli/settings.json is a regular file holding the common settings, not a symlink" \
    "$(if [ -f "$home_k/.gemini/antigravity-cli/settings.json" ] \
         && [ ! -L "$home_k/.gemini/antigravity-cli/settings.json" ] \
         && [ "$(jq -cS . "$home_k/.gemini/antigravity-cli/settings.json" 2>/dev/null)" = '{"permissions":{}}' ]
       then echo 0; else echo 1; fi)"
  check "claude/settings.json is a regular file holding the common settings, not a symlink" \
    "$(if [ -f "$home_k/.claude/settings.json" ] \
         && [ ! -L "$home_k/.claude/settings.json" ] \
         && [ "$(jq -cS . "$home_k/.claude/settings.json" 2>/dev/null)" = '{"permissions":{}}' ]
       then echo 0; else echo 1; fi)"
else
  check "agy-cli/settings.json is not a symlink (jq or flock missing, so its content is not checked)" \
    "$(if [ ! -L "$home_k/.gemini/antigravity-cli/settings.json" ]; then echo 0; else echo 1; fi)"
  check "claude/settings.json is not a symlink (jq or flock missing, so its content is not checked)" \
    "$(if [ ! -L "$home_k/.claude/settings.json" ]; then echo 0; else echo 1; fi)"
fi
check "the skip is per file: other dot/agy-cli and dot/claude entries are still linked" \
  "$(if links_to "$home_k/.gemini/antigravity-cli/other.txt" "$arepo/dot/agy-cli/other.txt" \
       && links_to "$home_k/.claude/CLAUDE.md" "$arepo/dot/claude/CLAUDE.md"
     then echo 0; else echo 1; fi)"
check "shared rules are synced to ~/.gemini/config/rules with trigger frontmatter, excluding claude-settings.md" \
  "$(if [ -f "$home_k/.gemini/config/rules/shared.md" ] \
       && grep -qxF 'trigger: always_on' "$home_k/.gemini/config/rules/shared.md" \
       && [ ! -e "$home_k/.gemini/config/rules/claude-settings.md" ]
     then echo 0; else echo 1; fi)"
check "shared skills are copied into ~/.gemini/config/skills with marker while schedule-session is skipped" \
  "$(if [ -d "$home_k/.gemini/config/skills/shared-skill" ] \
       && [ ! -L "$home_k/.gemini/config/skills/shared-skill" ] \
       && [ -f "$home_k/.gemini/config/skills/shared-skill/.dotrc-agy-generated" ] \
       && [ -f "$home_k/.gemini/config/skills/shared-skill/SKILL.md" ] \
       && [ ! -L "$home_k/.gemini/config/skills/shared-skill/SKILL.md" ] \
       && [ ! -e "$home_k/.gemini/config/skills/schedule-session" ]
     then echo 0; else echo 1; fi)"

# --- Case L: deploy.sh runs src/agent-queue make install idempotently --------
# When src/agent-queue exists and go is on PATH, deploy.sh invokes `make install`
# there. Verify idempotency when a legacy bin/claude-queue regular file exists
# beforehand (as on an upgraded host): the stub Makefile (mirroring the real
# build target's symlink rule) replaces it with a relative symlink to
# agent-queue without failing across two runs.
lrepo="$sandbox/lrepo"
mkdir -p "$lrepo/bin" "$lrepo/rc" "$lrepo/dot/example" "$lrepo/src/agent-queue"
: >"$lrepo/rc/bashrc"
: >"$lrepo/dot/example/file"
cp "$src" "$lrepo/bin/deploy.sh"
chmod +x "$lrepo/bin/deploy.sh"
cat >"$lrepo/src/agent-queue/Makefile" <<'EOF'
.PHONY: build install
REPO_ROOT := $(shell git rev-parse --show-toplevel)
BIN := $(REPO_ROOT)/bin/agent-queue
COMPAT_LINK := $(REPO_ROOT)/bin/claude-queue
build:
	printf '#!/bin/sh\necho built\n' > $(BIN)
	chmod +x $(BIN)
	ln -snf agent-queue $(COMPAT_LINK)
install: build
EOF
lrepo="$(cd "$lrepo" && pwd -P)"
git -C "$lrepo" init -q -b main
git -C "$lrepo" add -A
git -C "$lrepo" commit -q -m init
# Untracked legacy binary on an upgraded host.
printf '#!/bin/sh\necho legacy\n' >"$lrepo/bin/claude-queue"
chmod +x "$lrepo/bin/claude-queue"
lstubs="$sandbox/lstubs"
mkdir -p "$lstubs"
printf '#!/bin/sh\nexit 0\n' >"$lstubs/go"
chmod +x "$lstubs/go"
home_l="$sandbox/home_l"; mkdir -p "$home_l"
PATH="$lstubs:$PATH" run "$lrepo/bin/deploy.sh" "$home_l"; rc_l1=$?
PATH="$lstubs:$PATH" run "$lrepo/bin/deploy.sh" "$home_l"; rc_l2=$?
check "deploy.sh builds bin/agent-queue and replaces legacy bin/claude-queue with compat symlink idempotently" \
  "$(if [ "$rc_l1" -eq 0 ] && [ "$rc_l2" -eq 0 ] \
       && [ -x "$lrepo/bin/agent-queue" ] && [ ! -L "$lrepo/bin/agent-queue" ] \
       && [ -L "$lrepo/bin/claude-queue" ] && [ "$(readlink "$lrepo/bin/claude-queue")" = "agent-queue" ]
     then echo 0; else echo 1; fi)"

# --- Case M: dotrc/config template creation ----------------------------------
# Created with commented-out defaults (mode 600) only when absent, honouring
# XDG_CONFIG_HOME; re-runs never touch an existing file. A failing generator
# leaves no empty/partial file behind.
mrepo="$sandbox/mrepo"
mkdir -p "$mrepo/bin/lib" "$mrepo/rc" "$mrepo/dot/example"
: >"$mrepo/rc/bashrc"
: >"$mrepo/dot/example/file"
cp "$src" "$mrepo/bin/deploy.sh"
cp "$here/../bin/dotrc-config-template" "$mrepo/bin/dotrc-config-template"
cp "$here/../bin/lib/dotrc-config.sh" "$mrepo/bin/lib/dotrc-config.sh"
cp "$here/../bin/lib/agent-role.sh" "$mrepo/bin/lib/agent-role.sh"
cp "$here/../bin/lib/agent-quota-config.sh" "$mrepo/bin/lib/agent-quota-config.sh"
chmod +x "$mrepo/bin/deploy.sh" "$mrepo/bin/dotrc-config-template"
mrepo="$(cd "$mrepo" && pwd -P)"

home_m="$sandbox/home_m"; mkdir -p "$home_m"
stderr_m1="$sandbox/stderr_m1"
run_capture_stderr "$mrepo/bin/deploy.sh" "$home_m" "$stderr_m1"; rc_m1=$?
mcfg="$home_m/.config/dotrc/config"
check "a missing dotrc/config is created, mode 600, with all 3 config systems commented out" \
  "$(if [ "$rc_m1" -eq 0 ] && [ "$(stat -c %a "$mcfg" 2>/dev/null)" = 600 ] \
       && grep -qF "deploy.sh: created $mcfg" "$stderr_m1" \
       && grep -qx '# ISSUE_REPO=' "$mcfg" \
       && grep -qE '^# AGENT_DEFAULT=.+' "$mcfg" \
       && grep -qE '^# AGENT_ROLE_DELEGATE=.+' "$mcfg" \
       && grep -qE '^# AGENT_MODEL_CLAUDE_HEAVY=.+' "$mcfg" \
       && grep -qE '^# AGENT_QUOTA_WEEKLY_HIGH_PCT=.+' "$mcfg" \
       && ! grep -qE '^[[:space:]]*[^#[:space:]]' "$mcfg"
     then echo 0; else echo 1; fi)"

# Reading the generated template as-is falls back to builtin defaults and treats
# ISSUE_REPO as unset (exit 1).
check "the generated template leaves builtin defaults intact and ISSUE_REPO unset" \
  "$(if sandboxed "$home_m" env \
         -u ISSUE_REPO -u AGENT_DEFAULT -u AGENT_ROLE_DELEGATE -u AGENT_MODEL_CLAUDE_HEAVY \
         -u AGENT_QUOTA_WEEKLY_HIGH_PCT \
         bash -c '
           . "$1/bin/lib/dotrc-config.sh"
           . "$1/bin/lib/agent-role.sh"
           . "$1/bin/lib/agent-quota-config.sh"
           rc=0; dotrc_config ISSUE_REPO >/dev/null 2>&1 || rc=$?
           [ "$rc" -eq 1 ] || exit 1
           [ "$(agent_default_agent)" = "claude" ] || exit 1
           [ "$(dotrc_config AGENT_ROLE_DELEGATE "$(agent_role_default DELEGATE)")" = "inherit" ] || exit 1
           [ "$(agent_resolve_model claude heavy)" = "opus" ] || exit 1
           qdef="$(agent_quota_default AGENT_QUOTA_WEEKLY_HIGH_PCT)"
           [ "$(dotrc_config AGENT_QUOTA_WEEKLY_HIGH_PCT "$qdef")" = "$qdef" ] || exit 1
         ' _ "$mrepo"
     then echo 0; else echo 1; fi)"

# XDG_CONFIG_HOME moves the created file.
home_m_xdg="$sandbox/home_m_xdg"; xdg_m="$sandbox/xdg_m"
mkdir -p "$home_m_xdg" "$xdg_m"
stderr_m_xdg="$sandbox/stderr_m_xdg"
sandboxed "$home_m_xdg" env XDG_CONFIG_HOME="$xdg_m" "$mrepo/bin/deploy.sh" >/dev/null 2>"$stderr_m_xdg"; rc_m_xdg=$?
check "XDG_CONFIG_HOME places the initial dotrc/config under XDG_CONFIG_HOME" \
  "$(if [ "$rc_m_xdg" -eq 0 ] \
       && [ -f "$xdg_m/dotrc/config" ] && [ "$(stat -c %a "$xdg_m/dotrc/config" 2>/dev/null)" = 600 ] \
       && [ ! -e "$home_m_xdg/.config/dotrc/config" ] \
       && grep -qF "deploy.sh: created $xdg_m/dotrc/config" "$stderr_m_xdg"
     then echo 0; else echo 1; fi)"

# Re-running never overwrites an existing config file.
printf 'ISSUE_REPO=owner/hand-edited\n' >"$mcfg"
stderr_m2="$sandbox/stderr_m2"
run_capture_stderr "$mrepo/bin/deploy.sh" "$home_m" "$stderr_m2"
check "a re-run leaves an existing dotrc/config untouched" \
  "$(if [ "$(cat "$mcfg")" = 'ISSUE_REPO=owner/hand-edited' ] \
       && ! grep -qF "deploy.sh: created $mcfg" "$stderr_m2"
     then echo 0; else echo 1; fi)"

# Discrimination control: without the absence check, the existing config is overwritten.
sed 's|^    if \[ ! -e "${__dotrc_config}" \] && \[ ! -L "${__dotrc_config}" \]; then$|    if true; then|' \
  "$mrepo/bin/deploy.sh" >"$mrepo/bin/deploy-clobber-cfg.sh"
chmod +x "$mrepo/bin/deploy-clobber-cfg.sh"
check "the dotrc/config clobber control really differs from deploy.sh" \
  "$(if ! cmp -s "$mrepo/bin/deploy.sh" "$mrepo/bin/deploy-clobber-cfg.sh"; then echo 0; else echo 1; fi)"
run "$mrepo/bin/deploy-clobber-cfg.sh" "$home_m"
check "without the absence check, an existing dotrc/config would be overwritten" \
  "$(if ! grep -qx 'ISSUE_REPO=owner/hand-edited' "$mcfg" && grep -qx '# ISSUE_REPO=' "$mcfg"
     then echo 0; else echo 1; fi)"

# Generator failure leaves no empty or corrupt file behind.
mfail="$sandbox/mfail"
mkdir -p "$mfail/bin/lib" "$mfail/rc" "$mfail/dot/example"
: >"$mfail/rc/bashrc"
: >"$mfail/dot/example/file"
cp "$src" "$mfail/bin/deploy.sh"
cp "$here/../bin/lib/dotrc-config.sh" "$mfail/bin/lib/dotrc-config.sh"
printf '#!/usr/bin/env bash\necho partial\nexit 1\n' >"$mfail/bin/dotrc-config-template"
chmod +x "$mfail/bin/deploy.sh" "$mfail/bin/dotrc-config-template"
mfail="$(cd "$mfail" && pwd -P)"
home_m_fail="$sandbox/home_m_fail"; mkdir -p "$home_m_fail"
stderr_m_fail="$sandbox/stderr_m_fail"
run_capture_stderr "$mfail/bin/deploy.sh" "$home_m_fail" "$stderr_m_fail"; rc_m_fail=$?
leftover_tmp="$(find "$home_m_fail/.config/dotrc" -maxdepth 1 -name '.config.*' 2>/dev/null)"
check "a failing template generator exits 0, leaves no dotrc/config or temp file behind, and continues deploy" \
  "$(if [ "$rc_m_fail" -eq 0 ] && [ ! -e "$home_m_fail/.config/dotrc/config" ] && [ -z "$leftover_tmp" ] \
       && grep -qF "deploy.sh: failed to generate $home_m_fail/.config/dotrc/config" "$stderr_m_fail" \
       && [ -L "$home_m_fail/.example" ]
     then echo 0; else echo 1; fi)"

# Empty stdout with exit 0 must not create an empty config file.
mempty="$sandbox/mempty"
mkdir -p "$mempty/bin/lib" "$mempty/rc" "$mempty/dot/example"
: >"$mempty/rc/bashrc"
: >"$mempty/dot/example/file"
cp "$src" "$mempty/bin/deploy.sh"
cp "$here/../bin/lib/dotrc-config.sh" "$mempty/bin/lib/dotrc-config.sh"
printf '#!/usr/bin/env bash\nexit 0\n' >"$mempty/bin/dotrc-config-template"
chmod +x "$mempty/bin/deploy.sh" "$mempty/bin/dotrc-config-template"
mempty="$(cd "$mempty" && pwd -P)"
home_m_empty="$sandbox/home_m_empty"; mkdir -p "$home_m_empty"
stderr_m_empty="$sandbox/stderr_m_empty"
run_capture_stderr "$mempty/bin/deploy.sh" "$home_m_empty" "$stderr_m_empty"; rc_m_empty=$?
leftover_empty="$(find "$home_m_empty/.config/dotrc" -maxdepth 1 -name '.config.*' 2>/dev/null)"
check "an empty-output generator exits 0, creates no dotrc/config or temp file, and continues deploy" \
  "$(if [ "$rc_m_empty" -eq 0 ] && [ ! -e "$home_m_empty/.config/dotrc/config" ] && [ -z "$leftover_empty" ] \
       && grep -qF "deploy.sh: failed to generate $home_m_empty/.config/dotrc/config" "$stderr_m_empty" \
       && [ -L "$home_m_empty/.example" ]
     then echo 0; else echo 1; fi)"

# Discrimination control: without [ -s ... ], empty stdout leaves a 0-byte config file.
grep -vF '[ -s "${__dotrc_config_tmp}" ]' "$mempty/bin/deploy.sh" >"$mempty/bin/deploy-empty-ok.sh"
chmod +x "$mempty/bin/deploy-empty-ok.sh"
check "the empty-output control really differs from deploy.sh" \
  "$(if ! cmp -s "$mempty/bin/deploy.sh" "$mempty/bin/deploy-empty-ok.sh"; then echo 0; else echo 1; fi)"
home_m_empty2="$sandbox/home_m_empty2"; mkdir -p "$home_m_empty2"
run "$mempty/bin/deploy-empty-ok.sh" "$home_m_empty2"
check "without the non-empty check, empty stdout would create a 0-byte dotrc/config" \
  "$(if [ -f "$home_m_empty2/.config/dotrc/config" ] && [ ! -s "$home_m_empty2/.config/dotrc/config" ]
     then echo 0; else echo 1; fi)"

# Broken symlink at dotrc/config is left untouched, reported on stderr, and deploy continues.
home_m_broken="$sandbox/home_m_broken"; mkdir -p "$home_m_broken/.config/dotrc"
ln -s "$sandbox/nonexistent-config" "$home_m_broken/.config/dotrc/config"
stderr_m_broken="$sandbox/stderr_m_broken"
run_capture_stderr "$mrepo/bin/deploy.sh" "$home_m_broken" "$stderr_m_broken"; rc_m_broken=$?
check "a broken dotrc/config symlink is kept, reported on stderr, and deploy exits 0" \
  "$(if [ "$rc_m_broken" -eq 0 ] \
       && [ -L "$home_m_broken/.config/dotrc/config" ] \
       && [ ! -e "$home_m_broken/.config/dotrc/config" ] \
       && [ "$(readlink "$home_m_broken/.config/dotrc/config")" = "$sandbox/nonexistent-config" ] \
       && grep -qF "is a broken symlink; skipped creating $home_m_broken/.config/dotrc/config" "$stderr_m_broken" \
       && [ -L "$home_m_broken/.example" ]
     then echo 0; else echo 1; fi)"

# Discrimination control: without ! -L, a broken symlink would be replaced with a regular file.
sed 's|^    if \[ ! -e "${__dotrc_config}" \] && \[ ! -L "${__dotrc_config}" \]; then$|    if [ ! -e "${__dotrc_config}" ]; then|' \
  "$mrepo/bin/deploy.sh" >"$mrepo/bin/deploy-clobber-broken.sh"
chmod +x "$mrepo/bin/deploy-clobber-broken.sh"
check "the broken-symlink control really differs from deploy.sh" \
  "$(if ! cmp -s "$mrepo/bin/deploy.sh" "$mrepo/bin/deploy-clobber-broken.sh"; then echo 0; else echo 1; fi)"
home_m_broken2="$sandbox/home_m_broken2"; mkdir -p "$home_m_broken2/.config/dotrc"
ln -s "$sandbox/nonexistent-config" "$home_m_broken2/.config/dotrc/config"
run "$mrepo/bin/deploy-clobber-broken.sh" "$home_m_broken2"
check "without ! -L, a broken dotrc/config symlink would be overwritten" \
  "$(if [ ! -L "$home_m_broken2/.config/dotrc/config" ] && [ -f "$home_m_broken2/.config/dotrc/config" ]
     then echo 0; else echo 1; fi)"

# Missing/non-executable helper or generator reports the skip on stderr and continues deploy.
mnogen="$sandbox/mnogen"
mkdir -p "$mnogen/bin/lib" "$mnogen/rc" "$mnogen/dot/example"
: >"$mnogen/rc/bashrc"
: >"$mnogen/dot/example/file"
cp "$src" "$mnogen/bin/deploy.sh"
cp "$here/../bin/lib/dotrc-config.sh" "$mnogen/bin/lib/dotrc-config.sh"
cp "$here/../bin/dotrc-config-template" "$mnogen/bin/dotrc-config-template"
chmod +x "$mnogen/bin/deploy.sh"
chmod -x "$mnogen/bin/dotrc-config-template"
mnogen="$(cd "$mnogen" && pwd -P)"
home_m_noexec="$sandbox/home_m_noexec"; mkdir -p "$home_m_noexec"
stderr_m_noexec="$sandbox/stderr_m_noexec"
run_capture_stderr "$mnogen/bin/deploy.sh" "$home_m_noexec" "$stderr_m_noexec"; rc_m_noexec=$?
check "a non-executable dotrc-config-template reports the skip on stderr and exits 0" \
  "$(if [ "$rc_m_noexec" -eq 0 ] && [ ! -e "$home_m_noexec/.config/dotrc/config" ] \
       && grep -qF "missing or not executable; skipped creating dotrc/config" "$stderr_m_noexec" \
       && [ -L "$home_m_noexec/.example" ]
     then echo 0; else echo 1; fi)"

rm -f "$mnogen/bin/lib/dotrc-config.sh"
home_m_nohelper="$sandbox/home_m_nohelper"; mkdir -p "$home_m_nohelper"
stderr_m_nohelper="$sandbox/stderr_m_nohelper"
run_capture_stderr "$mnogen/bin/deploy.sh" "$home_m_nohelper" "$stderr_m_nohelper"; rc_m_nohelper=$?
check "a missing dotrc-config.sh helper reports the skip on stderr and exits 0" \
  "$(if [ "$rc_m_nohelper" -eq 0 ] && [ ! -e "$home_m_nohelper/.config/dotrc/config" ] \
       && grep -qF "not found; skipped creating dotrc/config" "$stderr_m_nohelper" \
       && [ -L "$home_m_nohelper/.example" ]
     then echo 0; else echo 1; fi)"

# --- Case N: agy and claude settings.json are migrated and synced, never linked
# deploy.sh hands ~/.gemini/antigravity-cli/settings.json and
# ~/.claude/settings.json to `dotrc-settings-sync migrate <target>`. A live file
# left by an older deploy (a symlink into the checkout) or written by the tool
# itself (a real file with keys the common file lacks) must end up a real file
# holding common + those keys, and keep them across re-runs and common changes.
# All values are fixtures.
if command -v jq >/dev/null 2>&1 && command -v flock >/dev/null 2>&1; then
  nrepo="$sandbox/nrepo"
  mkdir -p "$nrepo/bin" "$nrepo/rc" "$nrepo/dot/example" "$nrepo/dot/agy-cli" "$nrepo/dot/claude"
  : >"$nrepo/rc/bashrc"
  : >"$nrepo/dot/example/file"
  printf '{"permissions":{"allow":["Bash(example-a *)"],"deny":["Bash(example-x *)"]}}\n' \
    >"$nrepo/dot/agy-cli/settings.json"
  printf '{"permissions":{"allow":["Bash(example-a *)"],"deny":["Bash(example-x *)"]}}\n' \
    >"$nrepo/dot/claude/settings.json"
  printf '# example\n' >"$nrepo/dot/claude/CLAUDE.md"
  cp "$src" "$nrepo/bin/deploy.sh"
  cp "$here/../bin/dotrc-settings-sync" "$nrepo/bin/dotrc-settings-sync"
  chmod +x "$nrepo/bin/deploy.sh" "$nrepo/bin/dotrc-settings-sync"
  nrepo="$(cd "$nrepo" && pwd -P)"
  git -C "$nrepo" init -q -b main
  git -C "$nrepo" add -A
  git -C "$nrepo" commit -q -m init
  nlive() { printf '%s\n' "$1/.gemini/antigravity-cli/settings.json"; }
  clive() { printf '%s\n' "$1/.claude/settings.json"; }
  is_real() { [ -f "$1" ] && [ ! -L "$1" ]; }

  # N1: symlinks left by the old deploy become real files with the common content,
  # while sibling entries under dot/claude are still linked.
  home_n1="$sandbox/home_n1"
  mkdir -p "$home_n1/.gemini/antigravity-cli" "$home_n1/.claude"
  ln -s "$nrepo/dot/agy-cli/settings.json" "$(nlive "$home_n1")"
  ln -s "$nrepo/dot/claude/settings.json" "$(clive "$home_n1")"
  run "$nrepo/bin/deploy.sh" "$home_n1"; rc_n1=$?
  check "old agy and claude settings.json symlinks are replaced by real files with the common settings" \
    "$(if [ "$rc_n1" -eq 0 ] \
         && is_real "$(nlive "$home_n1")" \
         && [ "$(jq -cS . "$(nlive "$home_n1")")" = "$(jq -cS . "$nrepo/dot/agy-cli/settings.json")" ] \
         && is_real "$(clive "$home_n1")" \
         && [ "$(jq -cS . "$(clive "$home_n1")")" = "$(jq -cS . "$nrepo/dot/claude/settings.json")" ] \
         && links_to "$home_n1/.claude/CLAUDE.md" "$nrepo/dot/claude/CLAUDE.md"
       then echo 0; else echo 1; fi)"

  # N2: real live files with tool-written keys keep them, and the overlays are
  # printed on stdout for review.
  home_n2="$sandbox/home_n2"
  mkdir -p "$home_n2/.gemini/antigravity-cli" "$home_n2/.claude"
  printf '{"permissions":{"allow":["Bash(example-a *)"],"deny":["Bash(example-x *)"]},"trustedWorkspaces":["/example/ws"]}\n' \
    >"$(nlive "$home_n2")"
  printf '{"permissions":{"allow":["Bash(example-a *)"],"deny":["Bash(example-x *)"]},"autoMode":{"enabled":true}}\n' \
    >"$(clive "$home_n2")"
  sandboxed "$home_n2" "$nrepo/bin/deploy.sh" >"$sandbox/n2.out" 2>"$sandbox/n2.err"; rc_n2=$?
  check "real agy and claude live files keep tool-written keys after migration, and overlays are shown on stdout" \
    "$(if [ "$rc_n2" -eq 0 ] \
         && is_real "$(nlive "$home_n2")" \
         && jq -e '.trustedWorkspaces == ["/example/ws"] and .permissions.allow == ["Bash(example-a *)"]' \
              "$(nlive "$home_n2")" >/dev/null \
         && grep -qF '/example/ws' "$sandbox/n2.out" \
         && is_real "$(clive "$home_n2")" \
         && jq -e '.autoMode.enabled == true and .permissions.allow == ["Bash(example-a *)"]' \
              "$(clive "$home_n2")" >/dev/null \
         && grep -qF '"autoMode"' "$sandbox/n2.out"
       then echo 0; else echo 1; fi)"

  # N2b: claude already migrated via `--source` (machine with uncommitted diff
  # before pull) keeps its overlay and real file when deploy.sh runs next.
  home_n2s="$sandbox/home_n2s"; mkdir -p "$home_n2s/.claude"
  ln -s "$nrepo/dot/claude/settings.json" "$(clive "$home_n2s")"
  n2s_saved="$sandbox/n2s-saved.json"
  printf '{"permissions":{"allow":["Bash(example-a *)","Bash(local-cmd *)"],"deny":["Bash(example-x *)"]},"autoMode":{"enabled":true}}\n' \
    >"$n2s_saved"
  sandboxed "$home_n2s" "$nrepo/bin/dotrc-settings-sync" migrate --source "$n2s_saved" claude >/dev/null 2>&1; rc_n2s_pre=$?
  check "migrate --source claude succeeds before deploy.sh" \
    "$(if [ "$rc_n2s_pre" -eq 0 ]; then echo 0; else echo 1; fi)"
  n2s_overlay="$home_n2s/.config/dotrc/claude-settings.local.json"
  sandboxed "$home_n2s" "$nrepo/bin/deploy.sh" >"$sandbox/n2s.out" 2>"$sandbox/n2s.err"; rc_n2s=$?
  check "deploy.sh after migrate --source keeps claude real file and overlay without re-linking" \
    "$(if [ "$rc_n2s" -eq 0 ] && is_real "$(clive "$home_n2s")" \
         && jq -e '.autoMode.enabled == true and (.permissions.allow | index("Bash(local-cmd *)"))' \
              "$(clive "$home_n2s")" >/dev/null \
         && is_real "$n2s_overlay" \
         && jq -e '.autoMode.enabled == true and .permissions.allow == ["Bash(local-cmd *)"] and (.permissions | has("deny") | not) and (keys == ["autoMode", "permissions"])' \
              "$n2s_overlay" >/dev/null \
         && ! grep -qF 'local-cmd' "$sandbox/n2s.out"
       then echo 0; else echo 1; fi)"

  # Common changes reach both live files on the next deploy (sync path), and
  # their tool-written keys survive it.
  printf '{"permissions":{"allow":["Bash(example-a *)","Bash(example-b *)"],"deny":["Bash(example-x *)"]}}\n' \
    >"$nrepo/dot/agy-cli/settings.json"
  printf '{"permissions":{"allow":["Bash(example-a *)","Bash(example-c *)"],"deny":["Bash(example-x *)"]}}\n' \
    >"$nrepo/dot/claude/settings.json"
  git -C "$nrepo" commit -q -am common-change
  run "$nrepo/bin/deploy.sh" "$home_n2"; rc_n2b=$?
  check "a re-run brings common changes into agy and claude live and keeps their tool-written keys" \
    "$(if [ "$rc_n2b" -eq 0 ] \
         && is_real "$(nlive "$home_n2")" \
         && jq -e '.trustedWorkspaces == ["/example/ws"] and (.permissions.allow | index("Bash(example-b *)"))' \
              "$(nlive "$home_n2")" >/dev/null \
         && is_real "$(clive "$home_n2")" \
         && jq -e '.autoMode.enabled == true and (.permissions.allow | index("Bash(example-c *)"))' \
              "$(clive "$home_n2")" >/dev/null
       then echo 0; else echo 1; fi)"

  # N3: a failing dotrc-settings-sync is reported for each target, failure on
  # the first target does not skip the second, live is not touched by the stub,
  # and the rest of deploy.sh still runs. The stub never forwards to the real script.
  nfail="$sandbox/nfail"
  mkdir -p "$nfail/bin" "$nfail/rc" "$nfail/dot/example" "$nfail/dot/agy-cli" "$nfail/dot/claude"
  : >"$nfail/rc/bashrc"
  : >"$nfail/dot/example/file"
  printf '{"permissions":{}}\n' >"$nfail/dot/agy-cli/settings.json"
  printf '{"permissions":{}}\n' >"$nfail/dot/claude/settings.json"
  printf '# example\n' >"$nfail/dot/claude/CLAUDE.md"
  cp "$src" "$nfail/bin/deploy.sh"
  printf '#!/bin/sh\necho "$*" >>"$(dirname "$0")/sync.calls"\nexit 1\n' >"$nfail/bin/dotrc-settings-sync"
  chmod +x "$nfail/bin/deploy.sh" "$nfail/bin/dotrc-settings-sync"
  nfail="$(cd "$nfail" && pwd -P)"
  home_n3="$sandbox/home_n3"
  mkdir -p "$home_n3/.gemini/antigravity-cli" "$home_n3/.claude"
  printf '{"example":"kept"}\n' >"$(nlive "$home_n3")"
  printf '{"example":"kept-claude"}\n' >"$(clive "$home_n3")"
  run_capture_stderr "$nfail/bin/deploy.sh" "$home_n3" "$sandbox/n3.err"; rc_n3=$?
  expected_calls="$(printf 'migrate agy\nmigrate claude')"
  check "a failing migrate is reported for both targets, does not touch live (the stub does nothing), and deploy continues" \
    "$(if [ "$rc_n3" -eq 0 ] && [ "$(cat "$nfail/bin/sync.calls" 2>/dev/null)" = "$expected_calls" ] \
         && grep -qF 'dotrc-settings-sync migrate agy failed' "$sandbox/n3.err" \
         && grep -qF 'dotrc-settings-sync migrate claude failed' "$sandbox/n3.err" \
         && is_real "$(nlive "$home_n3")" && [ "$(cat "$(nlive "$home_n3")")" = '{"example":"kept"}' ] \
         && is_real "$(clive "$home_n3")" && [ "$(cat "$(clive "$home_n3")")" = '{"example":"kept-claude"}' ] \
         && [ -L "$home_n3/.example" ] && [ -f "$home_n3/.config/gh/personal.env" ]
       then echo 0; else echo 1; fi)"

  # N4: a missing dotrc-settings-sync is reported, and neither settings.json is linked.
  rm -f "$nfail/bin/dotrc-settings-sync"
  home_n4="$sandbox/home_n4"; mkdir -p "$home_n4"
  run_capture_stderr "$nfail/bin/deploy.sh" "$home_n4" "$sandbox/n4.err"; rc_n4=$?
  check "a missing dotrc-settings-sync is reported on stderr and neither agy nor claude settings.json is linked" \
    "$(if [ "$rc_n4" -eq 0 ] && grep -qF 'dotrc-settings-sync missing or not executable' "$sandbox/n4.err" \
         && [ ! -e "$(nlive "$home_n4")" ] && [ ! -L "$(nlive "$home_n4")" ] \
         && [ ! -e "$(clive "$home_n4")" ] && [ ! -L "$(clive "$home_n4")" ] \
         && links_to "$home_n4/.claude/CLAUDE.md" "$nfail/dot/claude/CLAUDE.md" \
         && [ -L "$home_n4/.example" ] && [ -f "$home_n4/.config/gh/personal.env" ]
       then echo 0; else echo 1; fi)"

  # Control 1: without the skip entries, the merge-link loop links both
  # settings.json files (the migrate that follows then turns symlinks into real
  # files, so the control disables the migrate call too and looks at links alone).
  mutate_bad_n=0
  mutate_file "$nrepo/bin/deploy.sh" "$nrepo/bin/deploy-linkall.sh" \
    '/^MergeLinkSkip\["agy-cli\/settings.json"\]=1$/d; /^MergeLinkSkip\["claude\/settings.json"\]=1$/d; s|^        if ! "${REPO_DIR}/bin/dotrc-settings-sync" migrate "${__settings_target}"; then$|        if false; then|' \
    || { echo "  mutant deploy-linkall.sh: $mutate_err"; mutate_bad_n=1; }
  chmod +x "$nrepo/bin/deploy-linkall.sh"
  check "the link-all control really differs from deploy.sh" "$mutate_bad_n"
  home_n5="$sandbox/home_n5"; mkdir -p "$home_n5"
  run "$nrepo/bin/deploy-linkall.sh" "$home_n5"
  check "control: without the skip entries, both agy and claude settings.json would be linked into the checkout" \
    "$(if links_to "$(nlive "$home_n5")" "$nrepo/dot/agy-cli/settings.json" \
         && links_to "$(clive "$home_n5")" "$nrepo/dot/claude/settings.json"
       then echo 0; else echo 1; fi)"

  # Control 2: without the migrate call, a fresh home gets neither settings.json.
  mutate_bad_n6=0
  mutate_file "$nrepo/bin/deploy.sh" "$nrepo/bin/deploy-nomigrate.sh" \
    's|^        if ! "${REPO_DIR}/bin/dotrc-settings-sync" migrate "${__settings_target}"; then$|        if false; then|' \
    || { echo "  mutant deploy-nomigrate.sh: $mutate_err"; mutate_bad_n6=1; }
  chmod +x "$nrepo/bin/deploy-nomigrate.sh"
  check "the no-migrate control really differs from deploy.sh" "$mutate_bad_n6"
  home_n6="$sandbox/home_n6"; mkdir -p "$home_n6"
  run "$nrepo/bin/deploy-nomigrate.sh" "$home_n6"; rc_n6=$?
  check "control: without the migrate call, a fresh home gets neither agy nor claude settings.json" \
    "$(if [ "$rc_n6" -eq 0 ] && [ -L "$home_n6/.example" ] \
         && [ ! -e "$(nlive "$home_n6")" ] && [ ! -L "$(nlive "$home_n6")" ] \
         && [ ! -e "$(clive "$home_n6")" ] && [ ! -L "$(clive "$home_n6")" ]; then echo 0; else echo 1; fi)"

  # Control 3: dropping claude from the settings-sync target list leaves agy
  # deployed while leaving a pre-existing claude symlink unmigrated.
  mutate_bad_n7=0
  mutate_file "$nrepo/bin/deploy.sh" "$nrepo/bin/deploy-noclau.sh" \
    's|^    for __settings_target in agy claude; do$|    for __settings_target in agy; do|' \
    || { echo "  mutant deploy-noclau.sh: $mutate_err"; mutate_bad_n7=1; }
  chmod +x "$nrepo/bin/deploy-noclau.sh"
  check "the no-claude-migrate control really differs from deploy.sh" "$mutate_bad_n7"
  home_n7="$sandbox/home_n7"; mkdir -p "$home_n7/.claude"
  ln -s "$nrepo/dot/claude/settings.json" "$(clive "$home_n7")"
  run "$nrepo/bin/deploy-noclau.sh" "$home_n7"; rc_n7=$?
  check "control: without claude in the target list, agy is deployed while claude stays a symlink" \
    "$(if [ "$rc_n7" -eq 0 ] && is_real "$(nlive "$home_n7")" \
         && links_to "$(clive "$home_n7")" "$nrepo/dot/claude/settings.json"; then echo 0; else echo 1; fi)"
else
  echo "skip: jq or flock not available; agy and claude settings migration not exercised"
fi

# --- Case O: machine-local ~/.gitconfig creation -----------------------------
# Created with comments only when absent so `git config --global` writes there
# instead of into the tracked dot/git/config; any pre-existing file (filled or
# empty) or symlink (valid or broken) is left untouched.
orepo="$sandbox/orepo"
mkdir -p "$orepo/bin" "$orepo/rc" "$orepo/dot/git"
: >"$orepo/rc/bashrc"
printf '[user]\n\tname = xdg-user\n[pull]\n\trebase = false\n' >"$orepo/dot/git/config"
cp "$src" "$orepo/bin/deploy.sh"
chmod +x "$orepo/bin/deploy.sh"
orepo="$(cd "$orepo" && pwd -P)"

# O1: absent -> created with comments only, valid for git, and redirects --global.
home_o1="$sandbox/home_o1"; mkdir -p "$home_o1/.config"
stderr_o1="$sandbox/stderr_o1"
run_capture_stderr "$orepo/bin/deploy.sh" "$home_o1" "$stderr_o1"; rc_o1=$?
o1_cfg="$home_o1/.gitconfig"
o1_list="$(git config -f "$o1_cfg" --list 2>/dev/null)"; o1_list_rc=$?
check "a missing ~/.gitconfig is created as a comment-only regular file and reported on stderr" \
  "$(if [ "$rc_o1" -eq 0 ] && [ -f "$o1_cfg" ] && [ ! -L "$o1_cfg" ] && [ -s "$o1_cfg" ] \
       && grep -qF "deploy.sh: created $o1_cfg; set user.signingkey (or gpg.ssh.defaultKeyCommand) there" "$stderr_o1" \
       && ! grep -qE '^[[:space:]]*[^#[:space:]]' "$o1_cfg" \
       && [ "$o1_list_rc" -eq 0 ] && [ -z "$o1_list" ]
     then echo 0; else echo 1; fi)"

xdg_before="$(cat "$orepo/dot/git/config")"
sandboxed "$home_o1" git config --global user.name local-user
xdg_after="$(cat "$orepo/dot/git/config")"
check "with deployed ~/.gitconfig, git config --global writes there without touching dot/git/config and overrides XDG" \
  "$(if [ "$xdg_before" = "$xdg_after" ] \
       && [ "$(sandboxed "$home_o1" git config --get user.name 2>/dev/null)" = "local-user" ] \
       && [ "$(sandboxed "$home_o1" git config --get pull.rebase 2>/dev/null)" = "false" ] \
       && grep -qF 'name = local-user' "$o1_cfg"
     then echo 0; else echo 1; fi)"

# O2: pre-existing regular file with content -> left untouched, quiet on re-run.
stderr_o2="$sandbox/stderr_o2"
o1_before="$(cat "$o1_cfg")"
run_capture_stderr "$orepo/bin/deploy.sh" "$home_o1" "$stderr_o2"; rc_o2=$?
check "a re-run leaves an existing ~/.gitconfig with content untouched" \
  "$(if [ "$rc_o2" -eq 0 ] && [ "$(cat "$o1_cfg")" = "$o1_before" ] \
       && ! grep -qF "deploy.sh: created $o1_cfg" "$stderr_o2"
     then echo 0; else echo 1; fi)"

# O3: pre-existing empty regular file -> left empty.
home_o3="$sandbox/home_o3"; mkdir -p "$home_o3/.config"
: >"$home_o3/.gitconfig"
stderr_o3="$sandbox/stderr_o3"
run_capture_stderr "$orepo/bin/deploy.sh" "$home_o3" "$stderr_o3"; rc_o3=$?
check "an existing empty ~/.gitconfig is left empty" \
  "$(if [ "$rc_o3" -eq 0 ] && [ -f "$home_o3/.gitconfig" ] && [ ! -L "$home_o3/.gitconfig" ] \
       && [ ! -s "$home_o3/.gitconfig" ] \
       && ! grep -qF "deploy.sh: created $home_o3/.gitconfig" "$stderr_o3"
     then echo 0; else echo 1; fi)"

# O4: pre-existing valid symlink -> symlink and its target content stay intact.
home_o4="$sandbox/home_o4"; mkdir -p "$home_o4/.config"
o4_target="$sandbox/o4-target.gitconfig"
printf '[user]\n\tname = symlink-user\n' >"$o4_target"
ln -s "$o4_target" "$home_o4/.gitconfig"
stderr_o4="$sandbox/stderr_o4"
run_capture_stderr "$orepo/bin/deploy.sh" "$home_o4" "$stderr_o4"; rc_o4=$?
check "an existing valid ~/.gitconfig symlink and its target are left untouched" \
  "$(if [ "$rc_o4" -eq 0 ] && links_to "$home_o4/.gitconfig" "$o4_target" \
       && [ "$(cat "$o4_target")" = "$(printf '[user]\n\tname = symlink-user')" ] \
       && ! grep -qF "deploy.sh: created $home_o4/.gitconfig" "$stderr_o4"
     then echo 0; else echo 1; fi)"

# O5: pre-existing broken symlink -> kept untouched, target not created, reported on stderr.
home_o5="$sandbox/home_o5"; mkdir -p "$home_o5/.config"
o5_missing="$sandbox/o5-missing.gitconfig"
ln -s "$o5_missing" "$home_o5/.gitconfig"
stderr_o5="$sandbox/stderr_o5"
run_capture_stderr "$orepo/bin/deploy.sh" "$home_o5" "$stderr_o5"; rc_o5=$?
check "a broken ~/.gitconfig symlink is kept, its target is not created, and the skip is reported" \
  "$(if [ "$rc_o5" -eq 0 ] && links_to "$home_o5/.gitconfig" "$o5_missing" \
       && [ ! -e "$o5_missing" ] \
       && grep -qF "is a broken symlink; skipped creating $home_o5/.gitconfig" "$stderr_o5"
     then echo 0; else echo 1; fi)"

# O6: pre-existing directory -> left untouched, quiet (neither created nor skipped).
home_o_dir="$sandbox/home_o_dir"; mkdir -p "$home_o_dir/.config" "$home_o_dir/.gitconfig"
stderr_o_dir="$sandbox/stderr_o_dir"
run_capture_stderr "$orepo/bin/deploy.sh" "$home_o_dir" "$stderr_o_dir"; rc_o_dir=$?
check "an existing ~/.gitconfig directory is left untouched and reported as neither created nor skipped" \
  "$(if [ "$rc_o_dir" -eq 0 ] && [ -d "$home_o_dir/.gitconfig" ] && [ ! -L "$home_o_dir/.gitconfig" ] \
       && ! grep -qF "deploy.sh: created $home_o_dir/.gitconfig" "$stderr_o_dir" \
       && ! grep -qF "skipped creating $home_o_dir/.gitconfig" "$stderr_o_dir"
     then echo 0; else echo 1; fi)"

# O7: unwritable HOME -> failure reported on stderr, exits 0, no file created.
if [ "$(id -u)" -ne 0 ]; then
  home_o_ro="$sandbox/home_o_ro"; mkdir -p "$home_o_ro/.config"
  chmod a-w "$home_o_ro"
  stderr_o_ro="$sandbox/stderr_o_ro"
  run_capture_stderr "$orepo/bin/deploy.sh" "$home_o_ro" "$stderr_o_ro"; rc_o_ro=$?
  chmod u+w "$home_o_ro"
  check "an unwritable HOME reports failed creation on stderr, leaves no ~/.gitconfig, and exits 0" \
    "$(if [ "$rc_o_ro" -eq 0 ] && [ ! -e "$home_o_ro/.gitconfig" ] && [ ! -L "$home_o_ro/.gitconfig" ] \
         && grep -qF "deploy.sh: failed to create $home_o_ro/.gitconfig" "$stderr_o_ro"
       then echo 0; else echo 1; fi)"
else
  echo "skip: running as root; unwritable HOME ~/.gitconfig test skipped"
fi

# Discrimination controls for ~/.gitconfig.
mutate_bad_o=0
mutate_o() {  # mutate_o <out> <sed-expr>
  mutate_file "$orepo/bin/deploy.sh" "$orepo/bin/$1" "$2" \
    || { echo "  mutant $1: $mutate_err"; mutate_bad_o=1; }
  chmod +x "$orepo/bin/$1"
}
mutate_o deploy-nogitcfg.sh 's|^if \[ ! -e "${__gitconfig}" \] && \[ ! -L "${__gitconfig}" \]; then$|if false; then|'
mutate_o deploy-clobber-gitcfg.sh 's|^if \[ ! -e "${__gitconfig}" \] && \[ ! -L "${__gitconfig}" \]; then$|if true; then|'
mutate_o deploy-clobber-broken-gitcfg.sh 's|^if \[ ! -e "${__gitconfig}" \] && \[ ! -L "${__gitconfig}" \]; then$|if [ ! -e "${__gitconfig}" ]; then|'
check "the ~/.gitconfig controls really differ from deploy.sh" "$mutate_bad_o"

home_o_c1="$sandbox/home_o_c1"; mkdir -p "$home_o_c1/.config"
run "$orepo/bin/deploy-nogitcfg.sh" "$home_o_c1"; rc_o_c1=$?
check "control: without the creation block, a missing ~/.gitconfig is not created" \
  "$(if [ "$rc_o_c1" -eq 0 ] && [ ! -e "$home_o_c1/.gitconfig" ] && [ ! -L "$home_o_c1/.gitconfig" ]
     then echo 0; else echo 1; fi)"

home_o_c2="$sandbox/home_o_c2"; mkdir -p "$home_o_c2/.config"
printf '[user]\n\tname = keep-me\n' >"$home_o_c2/.gitconfig"
run "$orepo/bin/deploy-clobber-gitcfg.sh" "$home_o_c2"; rc_o_c2=$?
check "control: without the absence check, an existing ~/.gitconfig would be overwritten" \
  "$(if [ "$rc_o_c2" -eq 0 ] && ! grep -qF 'keep-me' "$home_o_c2/.gitconfig"
     then echo 0; else echo 1; fi)"

home_o_c3="$sandbox/home_o_c3"; mkdir -p "$home_o_c3/.config"
o_c3_missing="$sandbox/o_c3-missing.gitconfig"
ln -s "$o_c3_missing" "$home_o_c3/.gitconfig"
run "$orepo/bin/deploy-clobber-broken-gitcfg.sh" "$home_o_c3"; rc_o_c3=$?
check "control: without ! -L, a broken ~/.gitconfig symlink target would be created" \
  "$(if [ "$rc_o_c3" -eq 0 ] && [ -f "$o_c3_missing" ]
     then echo 0; else echo 1; fi)"

exit "$fail"
