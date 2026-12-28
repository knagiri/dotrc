#!/usr/bin/env bash
# Tests for bin/agent-review-once (review, second-opinion, --new-dir,
# --resolve-role, --increment). No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
bin="$here/../bin/agent-review-once"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

# --- git fixture for review and --increment ----------------------------------
repo="$tmp/repo"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" config user.name test
git -C "$repo" config user.email test@example.com
echo "v1" >"$repo/a.txt"
git -C "$repo" add a.txt
git -C "$repo" commit -q -m "init"
base_sha="$(git -C "$repo" rev-parse HEAD)"

git -C "$repo" checkout -q -b feat/x
echo "pr1" >"$repo/pr.txt"
git -C "$repo" add pr.txt
git -C "$repo" commit -q -m "pr step 1"
since_sha="$(git -C "$repo" rev-parse HEAD)"

# Advance main and merge it into feat/x (base update must drop out of increment).
git -C "$repo" checkout -q main
echo "v2" >"$repo/base_only.txt"
git -C "$repo" add base_only.txt
git -C "$repo" commit -q -m "base update"
new_base_sha="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" update-ref refs/remotes/origin/main "$new_base_sha"

git -C "$repo" checkout -q feat/x
git -C "$repo" merge -q --no-edit main
echo "pr2" >>"$repo/pr.txt"
git -C "$repo" add pr.txt
git -C "$repo" commit -q -m "pr step 2"
head_sha="$(git -C "$repo" rev-parse HEAD)"

# --- stubs -------------------------------------------------------------------
stubs="$tmp/stubs"
mkdir -p "$stubs"

cat >"$stubs/gh" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ -n "${GH_STUB_LOG:-}" ]; then
  printf '%s\n' "$*" >>"$GH_STUB_LOG"
fi
if [ -n "${GH_STUB_CWD_FILE:-}" ]; then
  pwd -P >>"$GH_STUB_CWD_FILE"
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
  if [ -n "${GH_STUB_MOVE_FILE:-}" ]; then
    if [ ! -e "$GH_STUB_MOVE_FILE" ]; then
      : >"$GH_STUB_MOVE_FILE"
      printf '{"title":"Test PR","baseRefName":"main","headRefOid":"%s"}\n' "$GH_STUB_HEAD"
    elif [ "${GH_STUB_MOVE_BASE:-0}" = 1 ]; then
      printf '{"title":"Test PR","baseRefName":"release","headRefOid":"%s"}\n' "$GH_STUB_HEAD"
    else
      printf '{"title":"Test PR","baseRefName":"main","headRefOid":"deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"}\n'
    fi
  else
    printf '{"title":"Test PR","baseRefName":"main","headRefOid":"%s"}\n' "$GH_STUB_HEAD"
  fi
  exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "diff" ]; then
  printf '%s\n' 'diff --git a/pr.txt b/pr.txt' '--- a/pr.txt' '+++ b/pr.txt' '@@ -1 +1,2 @@' ' pr1' '+pr2'
  exit 0
fi
echo "unexpected gh args: $*" >&2
exit 1
EOF
chmod +x "$stubs/gh"

cat >"$stubs/claude" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ -n "${AGENT_STUB_ARGV:-}" ]; then
  printf '%s\n' "$@" >"$AGENT_STUB_ARGV"
fi
if [ -n "${AGENT_STUB_ENV:-}" ]; then
  env | sort >"$AGENT_STUB_ENV"
fi
if [ -n "${AGENT_STUB_STDIN:-}" ]; then
  cat >"$AGENT_STUB_STDIN"
else
  cat >/dev/null
fi
if [ -n "${AGENT_STUB_SLEEP:-}" ]; then
  sleep "$AGENT_STUB_SLEEP"
fi
if [ -n "${AGENT_STUB_STDERR:-}" ]; then
  printf '%s\n' "$AGENT_STUB_STDERR" >&2
fi
if [ -n "${AGENT_STUB_OUT:-}" ]; then
  printf '%s\n' "$AGENT_STUB_OUT"
fi
exit "${AGENT_STUB_RC:-0}"
EOF
chmod +x "$stubs/claude"

cat >"$stubs/agy" <<'EOF'
#!/usr/bin/env bash
set -eu
if [ -n "${AGENT_STUB_ARGV:-}" ]; then
  printf '%s\n' "$@" >"$AGENT_STUB_ARGV"
fi
if [ -n "${AGENT_STUB_ENV:-}" ]; then
  env | sort >"$AGENT_STUB_ENV"
fi
if [ -n "${AGENT_STUB_SLEEP:-}" ]; then
  sleep "$AGENT_STUB_SLEEP"
fi
if [ -n "${AGENT_STUB_STDERR:-}" ]; then
  printf '%s\n' "$AGENT_STUB_STDERR" >&2
fi
if [ -n "${AGENT_STUB_OUT:-}" ]; then
  printf '%s\n' "$AGENT_STUB_OUT"
fi
exit "${AGENT_STUB_RC:-0}"
EOF
chmod +x "$stubs/agy"

# Helper to run agent-review-once with clean env and stubs on PATH.
run_once() {
  local -a extra_env=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    extra_env+=("$1"); shift
  done
  [ "${1:-}" = "--" ] && shift
  out="$(cd "$repo" && env \
    -u CLAUDECODE -u CLAUDE_CODE_SESSION_ID -u CLAUDE_JOB_DIR \
    -u ANTIGRAVITY_CONVERSATION_ID -u ANTIGRAVITY_AGENT -u ANTIGRAVITY_TRAJECTORY_ID \
    -u TMUX_PANE -u AGENT_DEFAULT -u AGENT_ROLE_REVIEW -u AGENT_ROLE_SECOND_OPINION \
    -u AGENT_MODEL_CLAUDE_ULTRA -u AGENT_MODEL_CLAUDE_HEAVY \
    -u AGENT_MODEL_AGY_ULTRA -u AGENT_MODEL_AGY_HEAVY \
    -u AGENT_REVIEW_PLUGIN_ROOT -u AGENT_REVIEW_ONCE_TIMEOUT -u AGENT_REVIEW_ONCE_MAX_ARG_BYTES \
    PATH="$stubs:$PATH" \
    GH_STUB_HEAD="$head_sha" \
    CLAUDE_CONFIG_DIR="$tmp/empty-claude-cfg" \
    "${extra_env[@]}" \
    "$bin" "$@" 2>"$tmp/err")"
  rc=$?
  err="$(cat "$tmp/err")"
}

# --- --new-dir ---------------------------------------------------------------
run_once -- --new-dir
if [ "$rc" -eq 0 ] && [ -d "$out" ] && [[ "$out" == /tmp/* ]]; then
  pass "--new-dir creates a directory under /tmp"
  rm -rf "$out"
else
  nope "--new-dir default failed (rc=$rc out=$out err=$err)"
fi

mkdir -p "$HOME/.claude/jobs/job1"
run_once CLAUDE_JOB_DIR="$HOME/.claude/jobs/job1" -- --new-dir
if [ "$rc" -eq 0 ] && [ -d "$out" ] && [[ "$out" == "$HOME/.claude/jobs/job1/tmp/"* ]]; then
  pass "--new-dir honors valid CLAUDE_JOB_DIR under ~/.claude/jobs"
else
  nope "--new-dir with valid CLAUDE_JOB_DIR failed (rc=$rc out=$out err=$err)"
fi

run_once CLAUDE_JOB_DIR="$here" -- --new-dir
if [ "$rc" -eq 0 ] && [ -d "$out" ] && [[ "$out" == /tmp/* ]] && grep -q 'not using CLAUDE_JOB_DIR' <<<"$err"; then
  pass "--new-dir falls back to /tmp and warns when CLAUDE_JOB_DIR is outside temp roots"
  rm -rf "$out"
else
  nope "--new-dir outside CLAUDE_JOB_DIR fallback failed (rc=$rc out=$out err=$err)"
fi

run_once -- --new-dir extra
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage:' <<<"$err"; then
  pass "--new-dir rejects extra arguments with empty stdout and structured failure"
else
  nope "--new-dir extra args (rc=$rc out=$out err=$err)"
fi

# --- --resolve-role ----------------------------------------------------------
run_once CLAUDE_CODE_SESSION_ID=c1 -- --resolve-role REVIEW
if [ "$rc" -eq 0 ] && [ "$out" = "agy" ]; then
  pass "--resolve-role REVIEW resolves opposite (claude -> agy)"
else
  nope "--resolve-role REVIEW claude->agy (rc=$rc out=$out err=$err)"
fi

run_once ANTIGRAVITY_CONVERSATION_ID=g1 -- --resolve-role SECOND_OPINION
if [ "$rc" -eq 0 ] && [ "$out" = "claude" ]; then
  pass "--resolve-role SECOND_OPINION resolves opposite (agy -> claude)"
else
  nope "--resolve-role SECOND_OPINION agy->claude (rc=$rc out=$out err=$err)"
fi

run_once -- --resolve-role DELEGATE
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage:' <<<"$err"; then
  pass "--resolve-role rejects roles outside REVIEW|SECOND_OPINION"
else
  nope "--resolve-role invalid role (rc=$rc out=$out err=$err)"
fi

# --- --increment -------------------------------------------------------------
incdir="$(mktemp -d -p /tmp aro-inc.XXXXXX)"
trap 'sandbox_cleanup; rm -rf "$tmp" "$incdir"' EXIT

run_once -- --increment 42 "$since_sha" "$incdir"
if [ "$rc" -eq 0 ] && [ -z "$out" ] && [ -s "$incdir/increment.diff" ] \
   && [ "$(cat "$incdir/increment.files")" = "pr.txt" ] \
   && ! grep -q 'base_only.txt' "$incdir/increment.diff"; then
  pass "--increment computes PR-only delta excluding merged base updates"
else
  nope "--increment failed (rc=$rc out=$out err=$err files=$(cat "$incdir/increment.files" 2>/dev/null || true))"
fi

run_once -- --increment 42 "$head_sha" "$incdir"
if [ "$rc" -eq 8 ] && [ -z "$out" ] && [ ! -e "$incdir/increment.diff" ] && grep -q 'increment: empty' <<<"$err"; then
  pass "--increment returns 8 on empty increment and cleans stale files"
else
  nope "--increment empty (rc=$rc out=$out err=$err)"
fi

orphan_sha="$(git -C "$repo" commit-tree -m "orphan" "$(git -C "$repo" rev-parse 'HEAD^{tree}')")"
run_once -- --increment 42 "$orphan_sha" "$incdir"
if [ "$rc" -eq 7 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: since:' <<<"$err"; then
  pass "--increment returns 7 (since) when commit is not an ancestor"
else
  nope "--increment non-ancestor (rc=$rc out=$out err=$err)"
fi

# <dir> outside /tmp and ~/.claude/jobs is a usage error and nothing is written.
outdir="$(mktemp -d -p /var/tmp)"
trap 'sandbox_cleanup; rm -rf "$tmp" "$incdir" "$outdir"' EXIT
run_once -- --increment 42 "$since_sha" "$outdir"
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage:' <<<"$err" \
   && [ ! -e "$outdir/increment.diff" ] && [ ! -e "$outdir/increment.files" ]; then
  pass "--increment rejects a <dir> outside the temp roots without writing"
else
  nope "--increment outside dir (rc=$rc out=$out err=$err)"
fi

# --- review with claude stub -------------------------------------------------
claude_review_ok='{"type":"result","subtype":"success","is_error":false,"structured_output":{"findings":[{"perspective":"pr-test-analyzer","title":"Missing edge test","detail":"Add test for empty input","severity_label":"Critical Gap (8)","file":"pr.txt","line":2,"confidence":0.9}]},"usage":{"input_tokens":100,"output_tokens":50}}'
gh_log="$tmp/gh.log"; : >"$gh_log"

run_once \
  ANTIGRAVITY_CONVERSATION_ID=g1 TMUX_PANE=%9 \
  GH_STUB_LOG="$gh_log" \
  AGENT_STUB_ARGV="$tmp/claude.argv" \
  AGENT_STUB_ENV="$tmp/claude.env" \
  AGENT_STUB_STDIN="$tmp/claude.prompt" \
  AGENT_STUB_OUT="$claude_review_ok" \
  -- review --model heavy --since "$since_sha" --perspectives pr-test-analyzer,silent-failure-hunter 42

if [ "$rc" -eq 0 ] \
   && jq -e '.pr == 42 and .agent == "claude" and .model == "opus" and (.perspectives == ["pr-test-analyzer","silent-failure-hunter"]) and (.findings | length == 1) and .findings[0].perspective == "pr-test-analyzer" and .usage.input_tokens == 100' <<<"$out" >/dev/null \
   && grep -qx -- '--no-session-persistence' "$tmp/claude.argv" \
   && grep -qx -- 'Read,Grep,Glob' "$tmp/claude.argv" \
   && grep -qx -- 'opus' "$tmp/claude.argv" \
   && grep -qx -- 'AGENT_QUEUE_IGNORE=1' "$tmp/claude.env" \
   && ! grep -q '^TMUX_PANE=' "$tmp/claude.env" \
   && ! grep -q '^ANTIGRAVITY_CONVERSATION_ID=' "$tmp/claude.env" \
   && ! grep -q '^## Prohibitions' "$tmp/claude.prompt" \
   && grep -q '^BEGIN-DATA-[0-9a-f]\{16\}$' "$tmp/claude.prompt" \
   && ! grep -q 'body' "$gh_log"; then
  pass "review via claude: resolves opposite+heavy, read-only tools, strips env, omits PR body, emits the findings JSON"
else
  nope "review via claude failed (rc=$rc out=$out err=$err)"
fi

# The schema sent to the agent has its perspective enum narrowed to the requested ones.
if grep -qx -- '--json-schema' "$tmp/claude.argv" \
   && grep -x -A1 -- '--json-schema' "$tmp/claude.argv" | tail -n 1 \
      | jq -e '.properties.findings.items.properties.perspective.enum == ["pr-test-analyzer","silent-failure-hunter"]' >/dev/null; then
  pass "review narrows the schema's perspective enum to the requested perspectives"
else
  nope "schema perspective enum not narrowed ($(grep -x -A1 -- '--json-schema' "$tmp/claude.argv" | tail -n 1))"
fi

# --- review with agy stub ----------------------------------------------------
agy_review_ok='{"conversation_id":"c1","status":"SUCCESS","structured_output":{"findings":[]},"usage":{"input_tokens":50,"output_tokens":10,"total_tokens":60}}'
run_once \
  CLAUDE_CODE_SESSION_ID=s1 TMUX_PANE=%5 \
  AGENT_STUB_ARGV="$tmp/agy.argv" \
  AGENT_STUB_ENV="$tmp/agy.env" \
  AGENT_STUB_OUT="$agy_review_ok" \
  -- review --model heavy --perspectives comment-analyzer 42

if [ "$rc" -eq 0 ] \
   && jq -e '.pr == 42 and .agent == "agy" and .model == "gemini-4-neon-high" and .since == null and (.perspectives == ["comment-analyzer"]) and (.findings == [])' <<<"$out" >/dev/null \
   && grep -qx -- '--sandbox' "$tmp/agy.argv" \
   && grep -qx -- '--disable-slash-commands' "$tmp/agy.argv" \
   && grep -q 'write_file(\*)' "$tmp/agy.argv" \
   && grep -q 'command(\*)' "$tmp/agy.argv" \
   && grep -qx -- 'gemini-4-neon-high' "$tmp/agy.argv" \
   && grep -qx -- 'AGENT_QUEUE_IGNORE=1' "$tmp/agy.env" \
   && ! grep -q '^CLAUDE_CODE_SESSION_ID=' "$tmp/agy.env" \
   && ! grep -q '^TMUX_PANE=' "$tmp/agy.env"; then
  pass "review via agy: resolves opposite+heavy, enforces --sandbox + write_file(*)/command(*) deny, strips env"
else
  nope "review via agy failed (rc=$rc out=$out err=$err)"
fi

# --- agy large prompt spillover ----------------------------------------------
run_once \
  AGENT_REVIEW_ONCE_MAX_ARG_BYTES=50 \
  AGENT_STUB_ARGV="$tmp/agy-large.argv" \
  AGENT_STUB_OUT="$agy_review_ok" \
  -- review --agent agy --perspectives comment-analyzer 42
if [ "$rc" -eq 0 ] && grep -q 'prompt-large.txt' "$tmp/agy-large.argv" \
   && grep -q 'StartLine' "$tmp/agy-large.argv" && grep -q 'END-DATA-' "$tmp/agy-large.argv"; then
  pass "agy spills oversized prompt to temp file with chunked read_file instructions"
else
  nope "agy large prompt spillover failed (rc=$rc err=$err)"
fi

# --- perspective validation & default all 4 ----------------------------------
run_once AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy 42
if [ "$rc" -eq 0 ] && jq -e '.perspectives == ["pr-test-analyzer","silent-failure-hunter","type-design-analyzer","comment-analyzer"]' <<<"$out" >/dev/null; then
  pass "review defaults to all 4 specialist perspectives when --perspectives is omitted"
else
  nope "review default perspectives (rc=$rc out=$out err=$err)"
fi

for bad_p in "code-reviewer" "code-simplifier" "pr-test-analyzer,pr-test-analyzer" "pr-test-analyzer," "unknown"; do
  run_once AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy --perspectives "$bad_p" 42
  if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage:' <<<"$err"; then
    pass "review rejects invalid perspective '$bad_p'"
  else
    nope "review should reject perspective '$bad_p' (rc=$rc out=$out err=$err)"
  fi
done

# --- the removed --prohibitions flag is an unknown flag ----------------------
printf 'x\n' >"$incdir/old-prohib.txt"
run_once AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy --prohibitions "$incdir/old-prohib.txt" 42
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage: unknown flag: --prohibitions' <<<"$err"; then
  pass "review rejects the removed --prohibitions flag as an unknown flag"
else
  nope "review --prohibitions should be an unknown flag (rc=$rc out=$out err=$err)"
fi

# --- review --since empty increment -> exit 1 usage --------------------------
run_once AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy --since "$head_sha" --perspectives pr-test-analyzer 42
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage:' <<<"$err"; then
  pass "review --since with empty increment exits 1 (usage)"
else
  nope "review --since empty increment (rc=$rc out=$out err=$err)"
fi

# --- PR head / base moved during fetch -> exit 2 gh --------------------------
move_flag="$tmp/moved"
rm -f "$move_flag"
run_once GH_STUB_MOVE_FILE="$move_flag" AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 2 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: gh:' <<<"$err"; then
  pass "review stops with exit 2 (gh) when PR head moves during fetch"
else
  nope "review head moved (rc=$rc out=$out err=$err)"
fi

rm -f "$move_flag"
run_once GH_STUB_MOVE_FILE="$move_flag" GH_STUB_MOVE_BASE=1 AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 2 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: gh:' <<<"$err"; then
  pass "review stops with exit 2 (gh) when PR base branch moves during fetch"
else
  nope "review base moved (rc=$rc out=$out err=$err)"
fi

# --- plugin definition resolution (explicit root, registry, cache, built-in) -
proot="$tmp/plugins"
mkdir -p "$proot/1.0.2/agents"
printf '%s\n' '---' 'name: pr-test-analyzer' '---' 'CUSTOM-DEF-MARKER' >"$proot/1.0.2/agents/pr-test-analyzer.md"
run_once \
  AGENT_REVIEW_PLUGIN_ROOT="$proot" \
  AGENT_STUB_STDIN="$tmp/plugin.prompt" \
  AGENT_STUB_OUT="$claude_review_ok" \
  -- review --agent claude --perspectives pr-test-analyzer 42
if [ "$rc" -eq 0 ] && grep -q 'CUSTOM-DEF-MARKER' "$tmp/plugin.prompt"; then
  pass "review loads plugin definition from AGENT_REVIEW_PLUGIN_ROOT and strips frontmatter"
else
  nope "review plugin root (rc=$rc err=$err)"
fi

# Valid installed_plugins.json user-scope install.
good_cfg="$tmp/good-cfg"
mkdir -p "$good_cfg/plugins"
jq -n --arg p "$proot/1.0.2" '{"plugins":{"pr-review-toolkit@claude-plugins-official":[{"scope":"user","installPath":$p}]}}' \
  >"$good_cfg/plugins/installed_plugins.json"
run_once CLAUDE_CONFIG_DIR="$good_cfg" AGENT_STUB_STDIN="$tmp/reg.prompt" AGENT_STUB_OUT="$claude_review_ok" \
  -- review --agent claude --perspectives pr-test-analyzer 42
if [ "$rc" -eq 0 ] && grep -q 'CUSTOM-DEF-MARKER' "$tmp/reg.prompt"; then
  pass "review loads definition from valid installed_plugins.json user-scope install"
else
  nope "review valid installed_plugins.json (rc=$rc err=$err)"
fi

# Corrupt, 0-byte, and duplicate user-scope installed_plugins.json fail closed (exit 3).
bad_cfg="$tmp/bad-cfg"
mkdir -p "$bad_cfg/plugins"
printf '%s\n' 'not json' >"$bad_cfg/plugins/installed_plugins.json"
run_once CLAUDE_CONFIG_DIR="$bad_cfg" AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 3 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: definition:' <<<"$err"; then
  pass "review fails closed (exit 3 definition) on corrupt installed_plugins.json"
else
  nope "review corrupt installed_plugins.json (rc=$rc out=$out err=$err)"
fi

: >"$bad_cfg/plugins/installed_plugins.json"
run_once CLAUDE_CONFIG_DIR="$bad_cfg" AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 3 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: definition:' <<<"$err"; then
  pass "review fails closed (exit 3 definition) on 0-byte installed_plugins.json"
else
  nope "review empty installed_plugins.json (rc=$rc out=$out err=$err)"
fi

jq -n --arg p "$proot/1.0.2" '{"plugins":{"pr-review-toolkit@claude-plugins-official":[{"scope":"user","installPath":$p},{"scope":"user","installPath":$p}]}}' \
  >"$bad_cfg/plugins/installed_plugins.json"
run_once CLAUDE_CONFIG_DIR="$bad_cfg" AGENT_STUB_OUT="$agy_review_ok" -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 3 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: definition:' <<<"$err"; then
  pass "review fails closed (exit 3 definition) on ambiguous user-scope installs"
else
  nope "review ambiguous installed_plugins.json (rc=$rc out=$out err=$err)"
fi

# Empty definition after frontmatter strip fails closed (exit 3).
empty_def_root="$tmp/empty-def-plugins"
mkdir -p "$empty_def_root/1.0.0/agents"
printf '%s\n' '---' 'name: pr-test-analyzer' '---' '' >"$empty_def_root/1.0.0/agents/pr-test-analyzer.md"
run_once AGENT_REVIEW_PLUGIN_ROOT="$empty_def_root" AGENT_STUB_OUT="$agy_review_ok" \
  -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 3 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: definition:' <<<"$err"; then
  pass "review rejects plugin definition that is empty after stripping frontmatter"
else
  nope "review empty def after frontmatter (rc=$rc out=$out err=$err)"
fi

# Cache fallback when installed_plugins.json is absent.
cache_cfg="$tmp/cache-cfg"
mkdir -p "$cache_cfg/plugins/cache/claude-plugins-official/pr-review-toolkit/2.0.0/agents"
printf '%s\n' 'CACHE-DEF-MARKER' >"$cache_cfg/plugins/cache/claude-plugins-official/pr-review-toolkit/2.0.0/agents/pr-test-analyzer.md"
run_once CLAUDE_CONFIG_DIR="$cache_cfg" AGENT_STUB_STDIN="$tmp/cache.prompt" AGENT_STUB_OUT="$claude_review_ok" \
  -- review --agent claude --perspectives pr-test-analyzer 42
if [ "$rc" -eq 0 ] \
   && jq -e '.definition_source == "plugin_cache"' <<<"$out" >/dev/null \
   && grep -q 'CACHE-DEF-MARKER' "$tmp/cache.prompt"; then
  pass "review falls back to plugin cache when installed_plugins.json is absent"
else
  nope "review cache fallback (rc=$rc err=$err)"
fi

# --- second-opinion happy paths & security -----------------------------------
brief="$incdir/brief.md"
cat >"$brief" <<'EOF'
## 症状
Tests fail intermittently.

## 事実
Ran test X, saw exit 1.

## 推測
Maybe a race condition.
EOF

so_payload='{"root_cause":{"hypothesis":"Unclosed fd","evidence":["foo.sh:10"]},"next_steps":["Close fd 3"],"session_health":{"verdict":"continue","reason":"Facts align with code","signals":[]}}'
so_claude_ok="{\"type\":\"result\",\"subtype\":\"success\",\"is_error\":false,\"structured_output\":$so_payload,\"usage\":{\"input_tokens\":200,\"output_tokens\":80}}"
so_agy_ok="{\"conversation_id\":\"c2\",\"status\":\"SUCCESS\",\"structured_output\":$so_payload,\"usage\":{\"input_tokens\":150,\"output_tokens\":60}}"

run_once \
  ANTIGRAVITY_CONVERSATION_ID=g1 \
  AGENT_STUB_ARGV="$tmp/so-claude.argv" \
  AGENT_STUB_STDIN="$tmp/so-claude.prompt" \
  AGENT_STUB_OUT="$so_claude_ok" \
  -- second-opinion --model heavy "$brief"
if [ "$rc" -eq 0 ] \
   && jq -e '.agent == "claude" and .model == "opus" and .root_cause.hypothesis == "Unclosed fd" and .session_health.verdict == "continue"' <<<"$out" >/dev/null \
   && grep -qx -- '--disallowedTools' "$tmp/so-claude.argv" \
   && grep -q 'Bash(sed:\*)' "$tmp/so-claude.argv" \
   && grep -q 'Bash(awk:\*)' "$tmp/so-claude.argv" \
   && grep -q 'Bash(gofmt:\*)' "$tmp/so-claude.argv" \
   && grep -q 'Bash(uv run ruff format:\*)' "$tmp/so-claude.argv" \
   && grep -q 'Bash(agent-review-once:\*)' "$tmp/so-claude.argv" \
   && grep -q 'Bash(db-query:\*)' "$tmp/so-claude.argv" \
   && grep -q 'Tests fail intermittently.' "$tmp/so-claude.prompt" \
   && grep -q 'do NOT call search_web' "$tmp/so-claude.prompt" \
   && grep -q '^BEGIN-DATA-[0-9a-f]\{16\}$' "$tmp/so-claude.prompt"; then
  pass "second-opinion via claude returns validated structured JSON with read-only + tightened disallowedTools"
else
  nope "second-opinion via claude failed (rc=$rc out=$out err=$err)"
fi

run_once \
  CLAUDE_CODE_SESSION_ID=c1 \
  AGENT_STUB_ARGV="$tmp/so-agy.argv" \
  AGENT_STUB_OUT="$so_agy_ok" \
  -- second-opinion --model heavy "$brief"
if [ "$rc" -eq 0 ] \
   && jq -e '.agent == "agy" and .model == "gemini-4-neon-high" and .session_health.verdict == "continue"' <<<"$out" >/dev/null \
   && grep -qx -- '--sandbox' "$tmp/so-agy.argv" \
   && grep -q 'write_file(\*)' "$tmp/so-agy.argv" \
   && grep -q 'command(sed)' "$tmp/so-agy.argv" \
   && grep -q 'command(awk)' "$tmp/so-agy.argv" \
   && grep -q 'command(gofmt)' "$tmp/so-agy.argv" \
   && grep -q 'command(uv run ruff format)' "$tmp/so-agy.argv" \
   && grep -q 'command(agent-review-once)' "$tmp/so-agy.argv" \
   && grep -q 'command(db-query)' "$tmp/so-agy.argv" \
   && grep -q 'command(git-reap-gone)' "$tmp/so-agy.argv" \
   && grep -q 'do NOT call search_web' "$tmp/so-agy.argv"; then
  pass "second-opinion via agy returns validated structured JSON with tightened deny settings"
else
  nope "second-opinion via agy failed (rc=$rc out=$out err=$err)"
fi

# Main working tree: `.git/` is inside the sandbox's workspace, so no allow list
# is passed (it would replace settings.json's).
if jq -e '.permissions | has("allow") | not' >/dev/null 2>&1 <<<"$(grep -A1 -Fx -- '--settings' "$tmp/so-agy.argv" | tail -n1)"; then
  pass "second-opinion via agy in a main working tree passes no allow list"
else
  nope "second-opinion via agy main tree settings: $(grep -A1 -Fx -- '--settings' "$tmp/so-agy.argv" | tail -n1)"
fi

# Linked worktree: the --sandbox cannot see the shared git dir, so it is granted
# read-only (merged with settings.json's allow list); write_file stays denied.
so_wt="$repo/.worktrees/so"
git -C "$repo" worktree add -q --detach "$so_wt"
mkdir -p "$HOME/.gemini/antigravity-cli"
printf '{"permissions":{"allow":["command(git log)"]}}\n' >"$HOME/.gemini/antigravity-cli/settings.json"
for so_mode in second-opinion review; do
  so_argv="$tmp/so-agy-wt-$so_mode.argv"
  so_args=(second-opinion --model heavy "$brief"); so_stub="$so_agy_ok"
  [ "$so_mode" = review ] && { so_args=(review --agent agy 42); so_stub="$agy_review_ok"; }
  saved_repo="$repo"; repo="$so_wt"
  run_once CLAUDE_CODE_SESSION_ID=c1 AGENT_STUB_ARGV="$so_argv" AGENT_STUB_OUT="$so_stub" -- "${so_args[@]}"
  repo="$saved_repo"
  so_settings="$(grep -A1 -Fx -- '--settings' "$so_argv" | tail -n1)"
  if [ "$rc" -eq 0 ] \
     && jq -e --arg c "$repo/.git" '.permissions.allow == ["command(git log)", "read_file(\($c))"] and (.permissions.deny | index("write_file(*)") != null)' >/dev/null 2>&1 <<<"$so_settings"; then
    pass "$so_mode via agy in a linked worktree grants read-only access to the shared git dir, keeping settings.json's allow list"
  else
    nope "$so_mode via agy linked worktree (rc=$rc settings=$so_settings err=$err)"
  fi
done

# Unparsable settings.json in a linked worktree: structured setup failure (exit 6),
# agy never runs.
printf '{"permissions":{"allow":' >"$HOME/.gemini/antigravity-cli/settings.json"
rm -f "$tmp/so-agy-bad.argv"
saved_repo="$repo"; repo="$so_wt"
run_once CLAUDE_CODE_SESSION_ID=c1 AGENT_STUB_ARGV="$tmp/so-agy-bad.argv" AGENT_STUB_OUT="$so_agy_ok" -- second-opinion --model heavy "$brief"
repo="$saved_repo"
if [ "$rc" -eq 6 ] && [ -z "$out" ] && [ ! -e "$tmp/so-agy-bad.argv" ] \
   && [ "$(tail -n1 <<<"$err")" = "agent-review-once: failure: setup: cannot merge git grants into agy settings (unreadable settings.json permissions.allow?)" ]; then
  pass "agy in a linked worktree with unparsable settings.json fails with structured setup error and does not run agy"
else
  nope "bad settings.json rc=$rc out=$out err=$err"
fi
rm -f "$HOME/.gemini/antigravity-cli/settings.json"
git -C "$repo" worktree remove --force "$so_wt"

run_once \
  ANTIGRAVITY_CONVERSATION_ID=g1 \
  AGENT_STUB_ARGV="$tmp/so-claude-ultra.argv" \
  AGENT_STUB_OUT="$so_claude_ok" \
  -- second-opinion --model ultra "$brief"
if [ "$rc" -eq 0 ] \
   && jq -e '.agent == "claude" and .model == "fable" and .session_health.verdict == "continue"' <<<"$out" >/dev/null \
   && grep -A1 -Fx -- '--model' "$tmp/so-claude-ultra.argv" | grep -Fxq 'fable'; then
  pass "second-opinion --model ultra via claude resolves to fable"
else
  nope "second-opinion --model ultra via claude failed (rc=$rc out=$out err=$err)"
fi

run_once \
  CLAUDE_CODE_SESSION_ID=c1 \
  AGENT_STUB_ARGV="$tmp/so-agy-ultra.argv" \
  AGENT_STUB_OUT="$so_agy_ok" \
  -- second-opinion --model ultra "$brief"
if [ "$rc" -eq 0 ] \
   && jq -e '.agent == "agy" and .model == "gemini-4-carbon-high" and .session_health.verdict == "continue"' <<<"$out" >/dev/null \
   && grep -A1 -Fx -- '--model' "$tmp/so-agy-ultra.argv" | grep -Fxq 'gemini-4-carbon-high'; then
  pass "second-opinion --model ultra via agy resolves to gemini-4-carbon-high"
else
  nope "second-opinion --model ultra via agy failed (rc=$rc out=$out err=$err)"
fi

# A readable file in the checkout, outside /tmp and ~/.claude/jobs (sandbox.sh
# places $HOME under /tmp).
outside_file="$here/agent-review-once.test.sh"
# Brief outside temp roots (and symlink under /tmp pointing outside temp roots) rejected.
run_once AGENT_STUB_OUT="$so_agy_ok" -- second-opinion --agent agy "$outside_file"
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage:' <<<"$err"; then
  pass "second-opinion rejects brief file outside temp roots"
else
  nope "second-opinion outside brief (rc=$rc out=$out err=$err)"
fi

ln -sf "$outside_file" "$incdir/evil-link.md"
run_once AGENT_STUB_OUT="$so_agy_ok" -- second-opinion --agent agy "$incdir/evil-link.md"
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage:' <<<"$err"; then
  pass "second-opinion rejects symlink resolving outside temp roots"
else
  nope "second-opinion symlink escape (rc=$rc out=$out err=$err)"
fi

empty_brief="$incdir/empty.md"
printf '   \n' >"$empty_brief"
run_once AGENT_STUB_OUT="$so_agy_ok" -- second-opinion --agent agy "$empty_brief"
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: usage:' <<<"$err"; then
  pass "second-opinion rejects whitespace-only brief"
else
  nope "second-opinion empty brief (rc=$rc out=$out err=$err)"
fi

# --- failure modes: empty stdout + structured stderr -------------------------
# Missing binary -> exit 4 not_installed.
no_agent_bin="$tmp/no-agent"
mkdir -p "$no_agent_bin"
for cmd in bash jq git readlink dirname mktemp cat grep rm; do
  ln -s "$(command -v "$cmd")" "$no_agent_bin/$cmd"
done
out="$(cd "$repo" && env -u AGENT_ROLE_SECOND_OPINION PATH="$no_agent_bin" "$bin" second-opinion --agent agy "$brief" 2>"$tmp/err")"; rc=$?
err="$(cat "$tmp/err")"
if [ "$rc" -eq 4 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: not_installed:' <<<"$err"; then
  pass "missing target agent exits 4 (not_installed) with empty stdout"
else
  nope "missing target agent (rc=$rc out=$out err=$err)"
fi

# Timeout -> exit 5 timeout.
run_once AGENT_REVIEW_ONCE_TIMEOUT=1 AGENT_STUB_SLEEP=5 AGENT_STUB_OUT="$so_agy_ok" -- second-opinion --agent agy "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: timeout:' <<<"$err"; then
  pass "agent timeout exits 5 (timeout) with empty stdout"
else
  nope "agent timeout (rc=$rc out=$out err=$err)"
fi

# Error envelope classification (quota / auth / model).
run_once AGENT_STUB_OUT='{"type":"result","is_error":true,"result":"HTTP 429 rate limit exceeded"}' -- second-opinion --agent claude "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: quota:' <<<"$err"; then
  pass "claude quota error envelope classified as quota (exit 5)"
else
  nope "claude quota classification (rc=$rc out=$out err=$err)"
fi

run_once AGENT_STUB_OUT='{"status":"ERROR","error":"Unauthorized 401 token expired"}' -- second-opinion --agent agy "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: auth:' <<<"$err"; then
  pass "agy auth error envelope classified as auth (exit 5)"
else
  nope "agy auth classification (rc=$rc out=$out err=$err)"
fi

# Object-shaped .error envelope (and empty .result) still extracts message and classifies.
run_once AGENT_STUB_OUT='{"type":"error","result":"","error":{"type":"rate_limit_error","message":"HTTP 429 rate limit"}}' -- second-opinion --agent claude "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: quota:.*HTTP 429 rate limit' <<<"$err"; then
  pass "object-shaped .error envelope extracts .message and classifies quota"
else
  nope "object .error envelope (rc=$rc out=$out err=$err)"
fi

# Non-zero exit with model error on stderr classifies as model.
run_once AGENT_STUB_RC=1 AGENT_STUB_STDERR="Error: unknown model foo-bar" -- second-opinion --agent agy "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: model:' <<<"$err"; then
  pass "non-zero exit with model stderr classifies as model (exit 5)"
else
  nope "model stderr classification (rc=$rc out=$out err=$err)"
fi

# .result / .response JSON-string fallback when structured_output is absent.
so_str="$(jq -Rs . <<<"$so_payload")"
run_once AGENT_STUB_OUT="{\"type\":\"result\",\"is_error\":false,\"result\":$so_str}" -- second-opinion --agent claude "$brief"
if [ "$rc" -eq 0 ] && jq -e '.root_cause.hypothesis == "Unclosed fd"' <<<"$out" >/dev/null; then
  pass "claude falls back to parsing .result JSON string when structured_output is absent"
else
  nope "claude .result fallback (rc=$rc out=$out err=$err)"
fi

# Multiple JSON values on stdout rejected as schema error.
run_once AGENT_STUB_OUT="$so_agy_ok"$'\n'"$so_agy_ok" -- second-opinion --agent agy "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: schema:' <<<"$err"; then
  pass "multiple JSON objects on stdout rejected as exit 5 schema"
else
  nope "multiple JSON objects (rc=$rc out=$out err=$err)"
fi

# Schema violation (wrong perspective in review; bad verdict in second-opinion).
bad_review='{"status":"SUCCESS","structured_output":{"findings":[{"perspective":"code-reviewer","title":"x","detail":"y","severity_label":"HIGH","file":"a.txt","line":1,"confidence":0.5}]}}'
run_once AGENT_STUB_OUT="$bad_review" -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: schema:' <<<"$err"; then
  pass "review rejects finding with unrequested perspective (exit 5 schema, empty stdout)"
else
  nope "review schema check (rc=$rc out=$out err=$err)"
fi

# Each finding has exactly the schema's keys and types (bin/lib/review-findings.jq).
good_finding='{"perspective":"pr-test-analyzer","title":"x","detail":"y","severity_label":"HIGH","file":"a.txt","line":1,"confidence":0.5}'
# review_payload <findings-json> [extra top-level members]: an agy envelope.
review_payload() { printf '{"status":"SUCCESS","structured_output":{"findings":[%s]%s}}' "$1" "${2:-}"; }
run_once AGENT_STUB_OUT="$(review_payload "$(jq -c '.line = null' <<<"$good_finding")")" \
  -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 0 ] && jq -e '.findings[0].line == null' <<<"$out" >/dev/null; then
  pass "review accepts a finding with line null"
else
  nope "line null (rc=$rc out=$out err=$err)"
fi
for bad in "no perspective|$(jq -c 'del(.perspective)' <<<"$good_finding")|" \
           "non-integer line|$(jq -c '.line = 1.5' <<<"$good_finding")|" \
           "string confidence|$(jq -c '.confidence = "0.5"' <<<"$good_finding")|" \
           "extra finding key|$(jq -c '. + {extra: 1}' <<<"$good_finding")|" \
           "extra top-level key|$good_finding|,\"extra\":1"; do
  IFS='|' read -r label finding extra <<<"$bad"
  run_once AGENT_STUB_OUT="$(review_payload "$finding" "$extra")" \
    -- review --agent agy --perspectives pr-test-analyzer 42
  if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: schema:' <<<"$err"; then
    pass "review rejects a payload with $label (exit 5 schema, empty stdout)"
  else
    nope "review payload with $label (rc=$rc out=$out err=$err)"
  fi
done

# findings must be an array (valid_findings), not an object or a string.
for bad_findings in '{}' '"x"'; do
  run_once AGENT_STUB_OUT="{\"status\":\"SUCCESS\",\"structured_output\":{\"findings\":$bad_findings}}" \
    -- review --agent agy --perspectives pr-test-analyzer 42
  if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: schema:' <<<"$err"; then
    pass "review rejects findings that is $bad_findings (exit 5 schema, empty stdout)"
  else
    nope "findings $bad_findings (rc=$rc out=$out err=$err)"
  fi
done

# A missing or broken findings lib or schema file stops the run (exit 6 setup)
# before the agent runs. The copy of bin/ is broken one file at a time.
brk="$tmp/brk-bin"
mkdir -p "$brk"
cp "$bin" "$brk/agent-review-once"
cp -a "$here/../bin/lib" "$brk/lib"
bin_orig="$bin"; bin="$brk/agent-review-once"
argv_file="$tmp/brk.argv"
# brk_case <label> <file-under-lib> <content|-> : "-" removes the file.
brk_case() {
  if [ "$3" = - ]; then rm -f "$brk/lib/$2"; else printf '%s' "$3" >"$brk/lib/$2"; fi
  rm -f "$argv_file"
  run_once AGENT_STUB_ARGV="$argv_file" AGENT_STUB_OUT="$agy_review_ok" \
    -- review --agent agy --perspectives pr-test-analyzer 42
  if [ "$rc" -eq 6 ] && [ -z "$out" ] && [ ! -e "$argv_file" ] \
    && grep -q "^agent-review-once: failure: setup: .*$2" <<<"$err"; then
    pass "$1 exits 6 (setup) without running the agent"
  else
    nope "$1 (rc=$rc out=$out argv=$([ -e "$argv_file" ] && echo ran) err=$err)"
  fi
  cp "$here/../bin/lib/$2" "$brk/lib/$2"
}
# Control: the intact copy reviews, and the agent stub records its argv.
rm -f "$argv_file"
run_once AGENT_STUB_ARGV="$argv_file" AGENT_STUB_OUT="$agy_review_ok" \
  -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 0 ] && [ -s "$argv_file" ]; then
  pass "control: the intact copy of bin/ runs the agent"
else
  nope "control: intact copy (rc=$rc err=$err)"
fi
brk_case "a missing review-findings.jq" review-findings.jq -
brk_case "a review-findings.jq that does not compile" review-findings.jq 'def valid_finding: (;'
brk_case "a missing review-findings-schema.json" review-findings-schema.json -
for bad_schema in '' '{}{}' '{}'; do
  brk_case "schema file '$bad_schema'" review-findings-schema.json "$bad_schema"
done
bin="$bin_orig"

bad_so='{"status":"SUCCESS","structured_output":{"root_cause":{"hypothesis":"h","evidence":[]},"next_steps":[],"session_health":{"verdict":"maybe","reason":"r","signals":[]}}}'
run_once AGENT_STUB_OUT="$bad_so" -- second-opinion --agent agy "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: schema:' <<<"$err"; then
  pass "second-opinion rejects invalid session_health.verdict (exit 5 schema, empty stdout)"
else
  nope "second-opinion schema check (rc=$rc out=$out err=$err)"
fi

# Claude 5-hour limit message classifies as quota; context limit stays other.
run_once AGENT_STUB_RC=1 AGENT_STUB_OUT='{"type":"result","is_error":true,"result":"You'\''ve hit your 5-hour limit · resets 3:40pm (Asia/Tokyo)"}' -- second-opinion --agent claude "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: quota:' <<<"$err"; then
  pass "claude 5-hour limit message classified as quota (exit 5)"
else
  nope "claude 5-hour limit classification (rc=$rc out=$out err=$err)"
fi

run_once AGENT_STUB_OUT='{"type":"result","is_error":true,"result":"You hit your context limit for this conversation"}' -- second-opinion --agent claude "$brief"
if [ "$rc" -eq 5 ] && [ -z "$out" ] && grep -q '^agent-review-once: failure: other:' <<<"$err"; then
  pass "non-quota context limit message stays classified as other (no false positive)"
else
  nope "context limit non-quota check (rc=$rc out=$out err=$err)"
fi

# --- definition_source (plugin / plugin_cache / builtin) + Conventions + linked worktree ---
empty_cfg="$tmp/empty-claude-cfg"
mkdir -p "$empty_cfg"
review_ok_agy='{"status":"SUCCESS","structured_output":{"findings":[]}}'
run_once \
  AGENT_REVIEW_PLUGIN_ROOT="" \
  CLAUDE_CONFIG_DIR="$empty_cfg" \
  AGENT_STUB_OUT="$review_ok_agy" \
  AGENT_STUB_ARGV="$tmp/builtin-agy.argv" \
  -- review --agent agy --perspectives silent-failure-hunter 42
if [ "$rc" -eq 0 ] \
   && jq -e '.definition_source == "builtin"' <<<"$out" >/dev/null \
   && grep -q 'Focus on silent failures' "$tmp/builtin-agy.argv" \
   && grep -q 'do NOT call search_web' "$tmp/builtin-agy.argv"; then
  pass "review falls back to builtin rubric when plugin is absent and reports definition_source=builtin"
else
  nope "builtin definition_source check (rc=$rc out=$out err=$err)"
fi

# Conventions section lists safe repo files, excludes symlinks escaping
# checkout and broken symlinks silently, and warns on real find errors.
mkdir -p "$repo/.claude/rules"
printf '# Repo AGENTS\n' >"$repo/AGENTS.md"
printf '# Safe rule\n' >"$repo/.claude/rules/safe-rule.md"
printf '# Outside secret\n' >"$tmp/outside-rule.md"
ln -sf "$tmp/outside-rule.md" "$repo/.claude/rules/escape-link.md"
ln -sf "$repo/.claude/rules/nonexistent.md" "$repo/.claude/rules/broken-link.md"
run_once \
  AGENT_REVIEW_PLUGIN_ROOT="$proot" \
  AGENT_STUB_OUT="$review_ok_agy" \
  AGENT_STUB_ARGV="$tmp/conv-agy.argv" \
  -- review --agent agy --perspectives pr-test-analyzer 42
if [ "$rc" -eq 0 ] \
   && jq -e '.definition_source == "plugin"' <<<"$out" >/dev/null \
   && grep -q '## Conventions' "$tmp/conv-agy.argv" \
   && grep -q '`AGENTS.md`' "$tmp/conv-agy.argv" \
   && grep -q '`.claude/rules/safe-rule.md`' "$tmp/conv-agy.argv" \
   && ! grep -q 'escape-link.md' "$tmp/conv-agy.argv" \
   && ! grep -q 'broken-link.md' "$tmp/conv-agy.argv" \
   && ! grep -q 'collect_conventions:' <<<"$err"; then
  pass "review includes safe ## Conventions paths and silently excludes escaping/broken symlinks"
else
  nope "Conventions check (rc=$rc out=$out err=$err)"
fi
if [ "$(id -u)" -ne 0 ]; then
  mkdir -p "$repo/.claude/rules/unreadable"
  chmod 000 "$repo/.claude/rules/unreadable"
  run_once \
    AGENT_REVIEW_PLUGIN_ROOT="$proot" \
    AGENT_STUB_OUT="$review_ok_agy" \
    AGENT_STUB_ARGV="$tmp/conv-warn.argv" \
    -- review --agent agy --perspectives pr-test-analyzer 42
  chmod 755 "$repo/.claude/rules/unreadable"
  rmdir "$repo/.claude/rules/unreadable"
  if [ "$rc" -eq 0 ] \
     && grep -q '`.claude/rules/safe-rule.md`' "$tmp/conv-warn.argv" \
     && grep -q '^agent-review-once: collect_conventions: find warning' <<<"$err"; then
    pass "collect_conventions warns on stderr when find encounters an error"
  else
    nope "collect_conventions find warning (rc=$rc err=$err)"
  fi
fi
rm -f "$repo/AGENTS.md" "$repo/.claude/rules/safe-rule.md" "$repo/.claude/rules/escape-link.md" "$repo/.claude/rules/broken-link.md"

# Linked worktree: run_agent runs in the linked worktree (not main checkout) while gh_mise anchors to main.
wt_rev="$tmp/wt-review"
git -C "$repo" worktree add -q -b feat/wt-rev "$wt_rev"
printf '# Worktree-only rule\n' >"$wt_rev/AGENTS.md"
wt_cwd_file="$tmp/wt-agent.cwd"
wt_gh_cwd="$tmp/wt-gh.cwd"
: >"$wt_gh_cwd"
wt_stub_bin="$tmp/wt-stub-bin"
mkdir -p "$wt_stub_bin"
cp -a "$stubs"/* "$wt_stub_bin/"
cat >"$wt_stub_bin/agy" <<'STUB'
#!/usr/bin/env bash
pwd >"$WT_CWD_FILE"
printf '%s\n' "$@" >"$AGENT_STUB_ARGV"
printf '%s\n' "$AGENT_STUB_OUT"
STUB
chmod +x "$wt_stub_bin/agy"
repo_real="$(readlink -f "$repo")"
wt_real="$(readlink -f "$wt_rev")"
out="$(cd "$wt_rev" && env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
  PATH="$wt_stub_bin:$PATH" GH_STUB_HEAD="$head_sha" GH_STUB_CWD_FILE="$wt_gh_cwd" \
  AGENT_REVIEW_PLUGIN_ROOT="$proot" WT_CWD_FILE="$wt_cwd_file" \
  AGENT_STUB_ARGV="$tmp/wt-agy.argv" AGENT_STUB_OUT="$review_ok_agy" \
  "$bin" review --agent agy --perspectives pr-test-analyzer 42 2>"$tmp/wt.err")"; rc=$?
if [ "$rc" -eq 0 ] \
   && [ "$(cat "$wt_cwd_file" 2>/dev/null)" = "$wt_real" ] \
   && [ -s "$wt_gh_cwd" ] \
   && grep -qxF "$repo_real" "$wt_gh_cwd" \
   && ! grep -qxF "$wt_real" "$wt_gh_cwd" \
   && grep -q '`AGENTS.md`' "$tmp/wt-agy.argv"; then
  pass "linked worktree review runs agent and Conventions lookup in worktree while gh_mise anchors to main"
else
  nope "linked worktree review check (rc=$rc cwd=$(cat "$wt_cwd_file" 2>/dev/null) gh_cwd=$(tr '\n' ',' <"$wt_gh_cwd" 2>/dev/null) out=$out err=$(cat "$tmp/wt.err"))"
fi

# Linked worktree --increment also anchors gh_mise to main checkout.
wt_incdir="$tmp/wt-inc"
mkdir -p "$wt_incdir"
wt_inc_gh_cwd="$tmp/wt-inc-gh.cwd"
: >"$wt_inc_gh_cwd"
out="$(cd "$wt_rev" && env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
  PATH="$wt_stub_bin:$PATH" GH_STUB_HEAD="$head_sha" GH_STUB_CWD_FILE="$wt_inc_gh_cwd" \
  "$bin" --increment 42 "$since_sha" "$wt_incdir" 2>"$tmp/wt-inc.err")"; rc=$?
if [ "$rc" -eq 0 ] \
   && [ -s "$wt_incdir/increment.diff" ] \
   && [ -s "$wt_inc_gh_cwd" ] \
   && grep -qxF "$repo_real" "$wt_inc_gh_cwd" \
   && ! grep -qxF "$wt_real" "$wt_inc_gh_cwd"; then
  pass "linked worktree --increment anchors gh_mise to main checkout"
else
  nope "linked worktree --increment check (rc=$rc gh_cwd=$(tr '\n' ',' <"$wt_inc_gh_cwd" 2>/dev/null) err=$(cat "$tmp/wt-inc.err"))"
fi

# --- discrimination controls -------------------------------------------------
# Copy bin/ into a temp dir, mutate key security/schema guards, and confirm the
# boundary tests fail against each mutant.
mut_dir="$tmp/mut-bin"
mkdir -p "$mut_dir"
cp -a "$here/../bin/lib" "$mut_dir/lib"

sed 's|under_temp_root /proc/self/fd/3|true|' "$bin" >"$mut_dir/agent-review-once"
chmod +x "$mut_dir/agent-review-once"
if cmp -s "$bin" "$mut_dir/agent-review-once"; then
  nope "control: under_temp_root mutant identical to original"
else
  mut_out="$(cd "$repo" && env -u AGENT_ROLE_SECOND_OPINION PATH="$stubs:$PATH" \
    AGENT_STUB_OUT="$so_agy_ok" "$mut_dir/agent-review-once" second-opinion --agent agy "$outside_file" 2>/dev/null)"
  mut_rc=$?
  if [ "$mut_rc" -eq 0 ] && [ -n "$mut_out" ]; then
    pass "control: disabling under_temp_root allows outside brief through (proving guard test discriminates)"
  else
    nope "control: under_temp_root mutant did not let outside brief pass (rc=$mut_rc)"
  fi
fi

sed 's|valid_findings(\$ps)|true|' "$bin" >"$mut_dir/agent-review-once"
chmod +x "$mut_dir/agent-review-once"
if cmp -s "$bin" "$mut_dir/agent-review-once"; then
  nope "control: valid_findings mutant identical to original"
else
  mut_out="$(cd "$repo" && env -u AGENT_ROLE_REVIEW PATH="$stubs:$PATH" \
    GH_STUB_HEAD="$head_sha" CLAUDE_CONFIG_DIR="$tmp/empty-claude-cfg" \
    AGENT_STUB_OUT="$bad_review" "$mut_dir/agent-review-once" review --agent agy --perspectives pr-test-analyzer 42 2>/dev/null)"
  mut_rc=$?
  if [ "$mut_rc" -eq 0 ] && [ -n "$mut_out" ]; then
    pass "control: disabling valid_findings lets unrequested perspective through (proving schema test discriminates)"
  else
    nope "control: valid_findings mutant did not pass bad_review (rc=$mut_rc)"
  fi
fi

# Control: reverting gh_mise_use "$main_root" to gh_mise_use "$root" runs gh in the worktree (both review and --increment).
sed 's|gh_mise_use "$main_root"|gh_mise_use "$(gh_mise_repo_root)"|g' "$bin" >"$mut_dir/agent-review-once"
chmod +x "$mut_dir/agent-review-once"
if cmp -s "$bin" "$mut_dir/agent-review-once"; then
  nope "control: gh_mise_use mutant identical to original"
else
  mut_rev_gh="$tmp/mut-rev-gh.cwd"; : >"$mut_rev_gh"
  mut_inc_gh="$tmp/mut-inc-gh.cwd"; : >"$mut_inc_gh"
  (cd "$wt_rev" && env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
    PATH="$wt_stub_bin:$PATH" GH_STUB_HEAD="$head_sha" GH_STUB_CWD_FILE="$mut_rev_gh" \
    AGENT_REVIEW_PLUGIN_ROOT="$proot" WT_CWD_FILE="$wt_cwd_file" \
    AGENT_STUB_ARGV="$tmp/mut-wt-agy.argv" AGENT_STUB_OUT="$review_ok_agy" \
    "$mut_dir/agent-review-once" review --agent agy --perspectives pr-test-analyzer 42 >/dev/null 2>&1) || true
  (cd "$wt_rev" && env -u CLAUDE_CODE_SESSION_ID -u ANTIGRAVITY_CONVERSATION_ID \
    PATH="$wt_stub_bin:$PATH" GH_STUB_HEAD="$head_sha" GH_STUB_CWD_FILE="$mut_inc_gh" \
    "$mut_dir/agent-review-once" --increment 42 "$since_sha" "$wt_incdir" >/dev/null 2>&1) || true
  if grep -qxF "$wt_real" "$mut_rev_gh" && grep -qxF "$wt_real" "$mut_inc_gh"; then
    pass "control: reverting gh_mise_use to repo_root runs gh in worktree for review and --increment (proving tests discriminate)"
  else
    nope "control: gh_mise_use mutant did not run gh in worktree (rev=$(tr '\n' ',' <"$mut_rev_gh") inc=$(tr '\n' ',' <"$mut_inc_gh"))"
  fi
fi
git -C "$repo" worktree remove --force "$wt_rev" >/dev/null 2>&1 || true

# --- local range (--base / --head): no gh, diff = git diff <merge-base>...<head> ---
# A side branch off the first commit: its merge base with feat/x is the first
# commit, so the two-dot diff and the three-dot diff differ.
git -C "$repo" branch side "$base_sha"
git -C "$repo" worktree add -q "$tmp/side-wt" side
echo "side" >"$tmp/side-wt/side.txt"
git -C "$tmp/side-wt" add side.txt
git -C "$tmp/side-wt" commit -q -m "side change"
git -C "$repo" worktree remove --force "$tmp/side-wt"

# prompt_diff <prompt-file>: the diff section of a review prompt.
prompt_diff() {
  awk '/^Diff:$/ { on = 1; next } /^END-DATA-/ { on = 0 } on' "$1"
}

lr_gh_log="$tmp/lr-gh.log"; : >"$lr_gh_log"
for lr_case in "main feat/x" "feat/x side" "$base_sha feat/x"; do
  set -- $lr_case
  lr_prompt="$tmp/lr.prompt"; : >"$lr_prompt"
  run_once GH_STUB_LOG="$lr_gh_log" AGENT_STUB_STDIN="$lr_prompt" AGENT_STUB_OUT="$claude_review_ok" \
    -- review --agent claude --perspectives pr-test-analyzer --base "$1" --head "$2"
  lr_want="$(git -C "$repo" diff "$1...$2")"
  lr_got="$(prompt_diff "$lr_prompt")"
  if [ "$rc" -eq 0 ] && [ -n "$lr_want" ] && [ "$lr_got" = "$lr_want" ] \
     && jq -e --arg h "$(git -C "$repo" rev-parse "$2")" '.pr == null and .head_sha == $h and .since == null' <<<"$out" >/dev/null \
     && [ ! -s "$lr_gh_log" ] && ! grep -q '^Title:' "$lr_prompt"; then
    pass "local_range_diff_matches_git_diff: review --base $1 --head $2 reads git diff $1...$2 and never calls gh"
  else
    nope "local_range_diff_matches_git_diff $1 $2 (rc=$rc out=$out err=$err)"
  fi
done

# --since in a local range: what head added after since, with base merged in.
lr_prompt="$tmp/lr.prompt"; : >"$lr_prompt"
run_once GH_STUB_LOG="$lr_gh_log" AGENT_STUB_STDIN="$lr_prompt" AGENT_STUB_OUT="$claude_review_ok" \
  -- review --agent claude --perspectives pr-test-analyzer --base main --head feat/x --since "$since_sha"
lr_got="$(prompt_diff "$lr_prompt")"
if [ "$rc" -eq 0 ] && grep -q '^+pr2$' <<<"$lr_got" && ! grep -q 'base_only' <<<"$lr_got" \
   && jq -e --arg s "$since_sha" '.since == $s' <<<"$out" >/dev/null && [ ! -s "$lr_gh_log" ]; then
  pass "local range review --since limits the diff to the increment (base update dropped)"
else
  nope "local range --since (rc=$rc out=$out got=$lr_got err=$err)"
fi

run_once GH_STUB_LOG="$lr_gh_log" -- review --agent claude --base feat/x --head feat/x
if [ "$rc" -eq 1 ] && [ -z "$out" ] && grep -q 'empty' <<<"$err"; then
  pass "local range review of an empty range exits 1"
else
  nope "local range empty (rc=$rc out=$out err=$err)"
fi

# --increment on a local range.
lr_inc="$(mktemp -d -p /tmp aro-lr-inc.XXXXXX)"
run_once GH_STUB_LOG="$lr_gh_log" -- --increment --base main --head feat/x "$since_sha" "$lr_inc"
if [ "$rc" -eq 0 ] && [ "$(cat "$lr_inc/increment.files")" = "pr.txt" ] \
   && ! grep -q 'base_only' "$lr_inc/increment.diff" && [ ! -s "$lr_gh_log" ]; then
  pass "local range --increment computes the increment without gh"
else
  nope "local range --increment (rc=$rc out=$out err=$err)"
fi
run_once GH_STUB_LOG="$lr_gh_log" -- --increment --base main --head feat/x "$head_sha" "$lr_inc"
if [ "$rc" -eq 8 ] && [ ! -e "$lr_inc/increment.diff" ]; then
  pass "local range --increment of an empty increment exits 8"
else
  nope "local range --increment empty (rc=$rc err=$err)"
fi
rm -rf "$lr_inc"

# Ref arguments are checked before git sees them.
# A tag that looks like an option: only the leading "-" check refuses it.
git -C "$repo" update-ref refs/tags/-x "$base_sha"
lr_bad=0
for lr_args in \
  "review --base -x --head feat/x" \
  "review --base main --head --output=/tmp/aro-pwn" \
  "review --base main --head no-such-ref" \
  "review --base main" \
  "review --head feat/x" \
  "review --base main --head feat/x 42" \
  "review --base= --head feat/x"; do
  # shellcheck disable=SC2086
  run_once -- $lr_args
  if [ "$rc" -ne 1 ] || [ -n "$out" ] || ! grep -q '^agent-review-once: failure: usage:' <<<"$err"; then
    nope "local range bad args '$lr_args' (rc=$rc out=$out err=$err)"; lr_bad=1
  fi
done
run_once -- --increment --base -x --head feat/x "$since_sha" /tmp
[ "$rc" -eq 1 ] || { nope "local range --increment base -x (rc=$rc err=$err)"; lr_bad=1; }
[ ! -e /tmp/aro-pwn ] || { nope "a ref value was taken as an option"; lr_bad=1; }
[ "$lr_bad" = 0 ] && pass "local range refuses option-looking, unresolvable, partial and mixed ref arguments"

# Keep unused base_sha / new_base_sha quiet for shellcheck.
: "$base_sha" "$new_base_sha"

exit "$fail"
