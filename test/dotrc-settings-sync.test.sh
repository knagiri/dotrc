#!/usr/bin/env bash
# Tests for bin/dotrc-settings-sync. No test framework; run with bash.
# All fixtures use synthetic values only and isolate HOME / XDG_* inside tmp.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"

script="$here/../bin/dotrc-settings-sync"
fail=0

tmp="$(mktemp -d)"
trap 'chmod -R u+w "$tmp" 2>/dev/null || true; sandbox_cleanup; rm -rf "$tmp"' EXIT

check() {  # check <description> <0-or-1>
  if [ "$2" = 0 ]; then
    echo "ok: $1"
  else
    echo "FAIL: $1"
    fail=1
  fi
}

json_eq() {  # json_eq <file> <jq-expr-producing-expected-json>
  jq -e --argjson want "$2" '. == $want' "$1" >/dev/null 2>&1
}

file_perm() {
  local m
  if m="$(stat -c '%a' -- "$1" 2>/dev/null)" && [[ "$m" =~ ^[0-7]{3,4}$ ]]; then
    printf '%s\n' "$m"
  else
    stat -f '%Lp' -- "$1" 2>/dev/null
  fi
}

# Create an isolated environment directory with fresh HOME / XDG_* / repo.
# Sets: env_home, env_cfg, env_state, env_repo
new_env() {
  local name="$1"
  local root="$tmp/$name"
  env_home="$root/home"
  env_cfg="$root/xdg-config"
  env_state="$root/xdg-state"
  env_repo="$root/repo"
  mkdir -p "$env_home" "$env_cfg" "$env_state" "$env_repo/dot/claude" "$env_repo/dot/agy-cli"
}

run_sync() {
  local bin="${RUN_BIN:-$script}"
  HOME="$env_home" XDG_CONFIG_HOME="$env_cfg" XDG_STATE_HOME="$env_state" \
    "$bin" "$@"
}

# ---------------------------------------------------------------------------
# 1. Merge rules: recursive objects, order-preserving array dedup, object
#    equality in arrays, falsy/null scalars, container type-mismatch guard
# ---------------------------------------------------------------------------
new_env "merge"
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{
  "permissions": {
    "allow": ["Bash(z-cmd *)", "Bash(a-cmd *)"],
    "deny": ["Bash(rm -rf /)"],
    "defaultMode": "auto"
  },
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "example-guard", "timeout": 10}]}
    ]
  },
  "enabledPlugins": {
    "pluginA": true,
    "pluginB": false
  },
  "theme": "dark",
  "nullable": "present"
}
EOF
mkdir -p "$env_cfg/dotrc"
cat >"$env_cfg/dotrc/claude-settings.local.json" <<'EOF'
{
  "permissions": {
    "allow": ["Bash(b-cmd *)", "Bash(z-cmd *)"],
    "deny": "malformed-scalar"
  },
  "hooks": {
    "PreToolUse": [
      {"hooks": [{"timeout": 10, "command": "example-guard", "type": "command"}], "matcher": "Bash"},
      {"matcher": "Edit", "hooks": [{"type": "command", "command": "local-lint"}]}
    ]
  },
  "enabledPlugins": {
    "pluginA": false,
    "pluginC": true
  },
  "theme": "light",
  "nullable": null,
  "autoMode": {"enabled": true}
}
EOF

run_sync sync --repo "$env_repo" claude >"$tmp/merge.out" 2>"$tmp/merge.err"
rc=$?
live="$env_home/.claude/settings.json"

check "merge: sync succeeds on fresh live with pre-existing overlay" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check "merge: array preserves order and deduplicates keeping first occurrence" \
  "$(jq -e '.permissions.allow == ["Bash(z-cmd *)", "Bash(a-cmd *)", "Bash(b-cmd *)"]' "$live" >/dev/null 2>&1 && echo 0 || echo 1)"
check "merge: object array deduplicates by value equality regardless of key order and appends distinct" \
  "$(jq -e '(.hooks.PreToolUse | length) == 2 and .hooks.PreToolUse[0].matcher == "Bash" and .hooks.PreToolUse[1].matcher == "Edit"' "$live" >/dev/null 2>&1 && echo 0 || echo 1)"
check "merge: recursive object merge handles false, true, null scalars" \
  "$(jq -e '.enabledPlugins == {"pluginA": false, "pluginB": false, "pluginC": true} and .theme == "light" and (. | has("nullable")) and .nullable == null and .autoMode == {"enabled": true}' "$live" >/dev/null 2>&1 && echo 0 || echo 1)"
check "merge: scalar in overlay cannot wipe out common array (deny preserved) and warns" \
  "$(jq -e '.permissions.deny == ["Bash(rm -rf /)"]' "$live" >/dev/null 2>&1 && grep -q 'overlay type mismatch ignored.*permissions\.deny' "$tmp/merge.err" && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 2. Capture path, fast path, common removal non-leak, scalar reset to common
# ---------------------------------------------------------------------------
new_env "capture"
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{
  "permissions": {
    "allow": ["Bash(keep *)", "Bash(to-remove *)"],
    "deny": ["Bash(sudo *)"],
    "defaultMode": "auto"
  },
  "theme": "dark",
  "legacyKey": "old-val"
}
EOF
run_sync sync --repo "$env_repo" claude 2>"$tmp/cap0.err"
live="$env_home/.claude/settings.json"
overlay="$env_cfg/dotrc/claude-settings.local.json"

# Simulate tool writing local additions AND common changing before next sync.
cat >"$live" <<'EOF'
{
  "permissions": {
    "allow": ["Bash(keep *)", "Bash(to-remove *)", "Bash(local-added *)"],
    "deny": ["Bash(sudo *)"],
    "defaultMode": "auto"
  },
  "theme": "dark",
  "legacyKey": "old-val",
  "autoMode": {"mode": "opt-in"},
  "emptyList": [],
  "emptyObj": {}
}
EOF
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{
  "permissions": {
    "allow": ["Bash(keep *)", "Bash(new-common *)"],
    "deny": ["Bash(sudo *)"],
    "defaultMode": "auto"
  },
  "theme": "light"
}
EOF

run_sync sync --repo "$env_repo" claude 2>"$tmp/cap1.err"
rc=$?
check "capture: sync succeeds after tool write + common update" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check "capture: removed common array element and removed scalar do not leak into overlay" \
  "$(json_eq "$overlay" '{"permissions":{"allow":["Bash(local-added *)"]},"autoMode":{"mode":"opt-in"},"emptyList":[],"emptyObj":{}}' \
     && [ "$(file_perm "$overlay")" = "600" ] && echo 0 || echo 1)"
check "capture: untouched common scalar update propagates to live" \
  "$(jq -e '.theme == "light" and (. | has("legacyKey") | not) and .permissions.allow == ["Bash(keep *)", "Bash(new-common *)", "Bash(local-added *)"] and .emptyList == [] and .emptyObj == {}' "$live" >/dev/null 2>&1 && echo 0 || echo 1)"
check "capture: no false missing-common warning on clean tool write" \
  "$(if ! grep -q 'missing or modified' "$tmp/cap1.err"; then echo 0; else echo 1; fi)"

# Fast path: hand-edit overlay while live matches last_generated.
jq '. + {"handEdited": "yes"}' "$overlay" >"$tmp/ov.tmp" && mv "$tmp/ov.tmp" "$overlay"
run_sync sync --repo "$env_repo" claude 2>"$tmp/cap_fast.err"
check "fast path: hand-edited overlay applies when live matches last_generated" \
  "$(jq -e '.handEdited == "yes" and .autoMode.mode == "opt-in"' "$live" >/dev/null 2>&1 && echo 0 || echo 1)"

# Idempotency: re-running sync with no changes does not rewrite live (same inode).
inode_before="$(stat -c '%i' "$live" 2>/dev/null || stat -f '%i' "$live")"
run_sync sync --repo "$env_repo" claude 2>"$tmp/cap_noop.err"
inode_after="$(stat -c '%i' "$live" 2>/dev/null || stat -f '%i' "$live")"
check "idempotency: no-op sync skips rewriting live" "$([ "$inode_before" = "$inode_after" ] && echo 0 || echo 1)"

# Scalar override then reset back to common via tool UI -> drops from overlay & follows common again.
jq '.theme = "solarized"' "$live" >"$tmp/lv.tmp" && mv "$tmp/lv.tmp" "$live"
run_sync sync --repo "$env_repo" claude 2>"$tmp/cap_sc1.err"
check "capture: tool scalar change is captured into overlay" \
  "$(jq -e '.theme == "solarized"' "$overlay" >/dev/null 2>&1 && echo 0 || echo 1)"

jq '.theme = "light"' "$live" >"$tmp/lv.tmp" && mv "$tmp/lv.tmp" "$live"
run_sync sync --repo "$env_repo" claude 2>"$tmp/cap_sc2.err"
check "capture: resetting scalar to common value removes it from overlay" \
  "$(jq -e '. | has("theme") | not' "$overlay" >/dev/null 2>&1 && echo 0 || echo 1)"

jq '.theme = "nord"' "$env_repo/dot/claude/settings.json" >"$tmp/cm.tmp" && mv "$tmp/cm.tmp" "$env_repo/dot/claude/settings.json"
run_sync sync --repo "$env_repo" claude 2>"$tmp/cap_sc3.err"
check "capture: after reset to common, live follows subsequent common scalar updates" \
  "$(jq -e '.theme == "nord"' "$live" >/dev/null 2>&1 && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 3. Missing / modified common items in live -> backup + warn + restore
# ---------------------------------------------------------------------------
new_env "missing_common"
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{
  "permissions": {
    "deny": ["Bash(sudo *)", "Bash(rm -rf /)"]
  },
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "guard", "timeout": 10}]}
    ]
  },
  "tui": "fullscreen"
}
EOF
run_sync sync --repo "$env_repo" claude 2>/dev/null
live="$env_home/.claude/settings.json"
overlay="$env_cfg/dotrc/claude-settings.local.json"
state="$env_state/dotrc/claude-settings"

# Simulate live having one deny deleted, hook modified, and scalar key deleted.
cat >"$live" <<'EOF'
{
  "permissions": {
    "deny": ["Bash(sudo *)"]
  },
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "guard", "timeout": 99}]}
    ]
  }
}
EOF
run_sync sync --repo "$env_repo" claude 2>"$tmp/miss.err"
rc=$?
backups=("$state"/backup-modified-common-*.json)
check "missing common: sync completes without aborting" "$([ "$rc" -eq 0 ] && echo 0 || echo 1)"
check "missing common: live backed up with mode 600" \
  "$([ -f "${backups[0]}" ] && [ "$(file_perm "${backups[0]}")" = "600" ] && echo 0 || echo 1)"
check "missing common: stderr warns about removed deny, modified hook, and removed key" \
  "$(grep -q 'permissions\.deny: missing element' "$tmp/miss.err" \
     && grep -q 'hooks\.PreToolUse: missing element' "$tmp/miss.err" \
     && grep -q 'tui: key removed' "$tmp/miss.err" && echo 0 || echo 1)"
check "missing common: deleted deny & key restored; both old and modified hook kept" \
  "$(jq -e '.permissions.deny == ["Bash(sudo *)", "Bash(rm -rf /)"] and .tui == "fullscreen" and (.hooks.PreToolUse | length) == 2' "$live" >/dev/null 2>&1 && echo 0 || echo 1)"
check "missing common: modified hook element captured into overlay" \
  "$(jq -e '.hooks.PreToolUse | length == 1 and .[0].hooks[0].timeout == 99' "$overlay" >/dev/null 2>&1 && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 4. Warnings: protected keys (claude & agy) and common scalar drift
# ---------------------------------------------------------------------------
new_env "warnings"
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{
  "permissions": {"defaultMode": "auto"},
  "theme": "dark",
  "enabledPlugins": {"examplePlugin": false}
}
EOF
cat >"$env_repo/dot/agy-cli/settings.json" <<'EOF'
{
  "permissions": {"allow": ["command(example-cmd)"]}
}
EOF
run_sync sync --repo "$env_repo" all 2>"$tmp/warn0.err"

# Claude: override protected keys + theme (enabledPlugins.examplePlugin is pinned in overlay below to test common drift false->true)
jq '.disableAllHooks = true | .permissions.defaultMode = "bypassPermissions" | .theme = "solarized"' \
  "$env_home/.claude/settings.json" >"$tmp/c.tmp" && mv "$tmp/c.tmp" "$env_home/.claude/settings.json"
run_sync sync --repo "$env_repo" claude 2>"$tmp/warn_c1.err"
check "warnings (claude): warns on protected keys disableAllHooks and permissions.defaultMode" \
  "$(grep -q 'protected key overridden in overlay: disableAllHooks = true' "$tmp/warn_c1.err" \
     && grep -q 'protected key overridden in overlay: permissions\.defaultMode = "bypassPermissions"' "$tmp/warn_c1.err" \
     && echo 0 || echo 1)"
check "warnings (claude): warning does not alter merged result" \
  "$(jq -e '.disableAllHooks == true and .permissions.defaultMode == "bypassPermissions"' "$env_home/.claude/settings.json" >/dev/null 2>&1 && echo 0 || echo 1)"

# Hand-pin enabledPlugins.examplePlugin=false in overlay and change common (theme + examplePlugin + new scalar)
jq '.enabledPlugins.examplePlugin = false | .customLocal = "mine"' \
  "$env_cfg/dotrc/claude-settings.local.json" >"$tmp/ov.tmp" && mv "$tmp/ov.tmp" "$env_cfg/dotrc/claude-settings.local.json"
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{
  "permissions": {"defaultMode": "auto"},
  "theme": "light",
  "enabledPlugins": {"examplePlugin": true},
  "customLocal": "common-default"
}
EOF
run_sync sync --repo "$env_repo" claude 2>"$tmp/warn_c2.err"
check "warnings (claude): warns on shadowed common scalar change (string + boolean) and newly added shadowed scalar" \
  "$(grep -q 'common scalar changed but shadowed by overlay: theme' "$tmp/warn_c2.err" \
     && grep -q 'common scalar changed but shadowed by overlay: enabledPlugins\.examplePlugin' "$tmp/warn_c2.err" \
     && grep -q 'common scalar added but shadowed by overlay: customLocal' "$tmp/warn_c2.err" \
     && echo 0 || echo 1)"

# Next sync with unchanged common: drift warning does not repeat, protected key warning still emits.
run_sync sync --repo "$env_repo" claude 2>"$tmp/warn_c3.err"
check "warnings (claude): drift warning stops once last_common matches new_common; protected key still warns" \
  "$(! grep -q 'shadowed by overlay' "$tmp/warn_c3.err" \
     && grep -q 'protected key overridden in overlay: disableAllHooks' "$tmp/warn_c3.err" \
     && echo 0 || echo 1)"

# Agy: all four protected keys warn (including boolean false)
jq '.toolPermission = "always-proceed" | .agentMode = "auto" | .enableTerminalSandbox = false | .allowNonWorkspaceAccess = true' \
  "$env_home/.gemini/antigravity-cli/settings.json" >"$tmp/a.tmp" && mv "$tmp/a.tmp" "$env_home/.gemini/antigravity-cli/settings.json"
run_sync sync --repo "$env_repo" agy 2>"$tmp/warn_a1.err"
check "warnings (agy): warns on toolPermission, agentMode, enableTerminalSandbox=false, allowNonWorkspaceAccess=true" \
  "$(grep -q 'protected key overridden in overlay: toolPermission = "always-proceed"' "$tmp/warn_a1.err" \
     && grep -q 'protected key overridden in overlay: agentMode = "auto"' "$tmp/warn_a1.err" \
     && grep -q 'protected key overridden in overlay: enableTerminalSandbox = false' "$tmp/warn_a1.err" \
     && grep -q 'protected key overridden in overlay: allowNonWorkspaceAccess = true' "$tmp/warn_a1.err" \
     && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 5. Mode preservation, corrupt live JSON (fail & recover), concurrent hash
#    retry, flock exclusion, CLAUDE_CONFIG_DIR ignored, main-repo resolution
# ---------------------------------------------------------------------------
new_env "safety"
cat >"$env_repo/dot/agy-cli/settings.json" <<'EOF'
{"permissions": {"allow": ["command(base)"]}}
EOF
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{"permissions": {"allow": ["Bash(base *)"]}}
EOF
run_sync sync --repo "$env_repo" all 2>/dev/null
agy_live="$env_home/.gemini/antigravity-cli/settings.json"
agy_ov="$env_cfg/dotrc/agy-settings.local.json"
agy_state="$env_state/dotrc/agy-settings"
chmod 600 "$agy_live"

# Capture path writes overlay with mode 600 (even if previously 644), while preserving live mode (600 / 644) and keeping state at 600.
mkdir -p "$env_cfg/dotrc"
printf '{"trustedWorkspaces": ["/example/pre"]}\n' >"$agy_ov"
chmod 644 "$agy_ov"
jq '.trustedWorkspaces = ["/example/proj"]' "$agy_live" >"$tmp/agy_cap.tmp" && mv "$tmp/agy_cap.tmp" "$agy_live"
chmod 600 "$agy_live"
run_sync sync --repo "$env_repo" agy 2>/dev/null
check "mode preservation: 600 live stays 600 and overlay/state stay 600" \
  "$([ "$(file_perm "$agy_live")" = "600" ] \
     && [ "$(file_perm "$agy_ov")" = "600" ] \
     && [ "$(file_perm "$agy_state/last_common.json")" = "600" ] \
     && [ "$(file_perm "$agy_state/last_generated.json")" = "600" ] && echo 0 || echo 1)"

chmod 644 "$agy_live"
printf '{"trustedWorkspaces": ["/example/proj2"]}\n' >"$agy_ov"
run_sync sync --repo "$env_repo" agy 2>/dev/null
check "mode preservation: 644 live stays 644" "$([ "$(file_perm "$agy_live")" = "644" ] && echo 0 || echo 1)"

# Corrupt live JSON (unrecoverable): retries, backs up, warns, regenerates from common + existing overlay.
# Test empty file (0 bytes), concatenated objects, array, and truncated JSON.
for bad_kind in empty concat array trunc; do
  rm -f "$agy_state"/backup-corrupt-*.json
  case "$bad_kind" in
    empty)  : >"$agy_live" ;;
    concat) printf '{}{}\n' >"$agy_live" ;;
    array)  printf '[]\n' >"$agy_live" ;;
    trunc)  printf '{truncated' >"$agy_live" ;;
  esac
  run_sync sync --repo "$env_repo" agy 2>"$tmp/corrupt_${bad_kind}.err"
  rc=$?
  cbackups=("$agy_state"/backup-corrupt-*.json)
  check "corrupt live ($bad_kind): recovers from common + existing overlay with backup and warning" \
    "$([ "$rc" -eq 0 ] \
       && [ -f "${cbackups[0]}" ] \
       && grep -q 'not valid JSON' "$tmp/corrupt_${bad_kind}.err" \
       && jq -e '.permissions.allow == ["command(base)"] and .trustedWorkspaces == ["/example/proj2"]' "$agy_live" >/dev/null 2>&1 \
       && echo 0 || echo 1)"
done

# Non-object common JSON fails loudly without clobbering live, reporting type detail.
cp "$agy_live" "$tmp/agy_live_good"
printf '[]\n' >"$env_repo/dot/agy-cli/settings.json"
run_sync sync --repo "$env_repo" agy 2>"$tmp/bad_common.err"
rc=$?
check "corrupt common (non-object array): fails loudly without modifying live" \
  "$([ "$rc" -ne 0 ] && cmp -s "$agy_live" "$tmp/agy_live_good" \
     && grep -q 'common settings is not a valid JSON object' "$tmp/bad_common.err" \
     && grep -q 'expected JSON object, found array' "$tmp/bad_common.err" && echo 0 || echo 1)"
printf '{"permissions": {"allow": ["command(base)"]}}\n' >"$env_repo/dot/agy-cli/settings.json"

# JSON validation error details: syntax error, multiple top-level values, and empty file.
cp "$agy_live" "$tmp/agy_live_good2"
printf '{\n  "broken": \n}\n' >"$env_repo/dot/agy-cli/settings.json"
run_sync sync --repo "$env_repo" agy 2>"$tmp/bad_common_syn.err"
rc_syn=$?
printf '{}{}\n' >"$env_repo/dot/agy-cli/settings.json"
run_sync sync --repo "$env_repo" agy 2>"$tmp/bad_common_multi.err"
rc_multi=$?
: >"$env_repo/dot/agy-cli/settings.json"
run_sync sync --repo "$env_repo" agy 2>"$tmp/bad_common_empty.err"
rc_empty=$?
check "corrupt common details: distinguishes syntax error, multiple values, and empty file" \
  "$([ "$rc_syn" -ne 0 ] && [ "$rc_multi" -ne 0 ] && [ "$rc_empty" -ne 0 ] \
     && cmp -s "$agy_live" "$tmp/agy_live_good2" \
     && grep -qE 'parse error|line ' "$tmp/bad_common_syn.err" \
     && grep -q 'found 2 top-level values' "$tmp/bad_common_multi.err" \
     && grep -q 'file is empty' "$tmp/bad_common_empty.err" && echo 0 || echo 1)"
printf '{"permissions": {"allow": ["command(base)"]}}\n' >"$env_repo/dot/agy-cli/settings.json"

# Corrupt live JSON (transient: recovers during retry sleep -> captures instead of falling back).
stub_sleep="$tmp/stub-sleep"
mkdir -p "$stub_sleep"
cat >"$stub_sleep/sleep" <<EOF
#!/usr/bin/env bash
printf '{"permissions":{"allow":["command(base)"]},"trustedWorkspaces":["/example/recovered"]}\n' >"$agy_live"
EOF
chmod +x "$stub_sleep/sleep"
rm -f "$agy_state"/backup-corrupt-*.json
printf '{mid-write' >"$agy_live"
PATH="$stub_sleep:$PATH" run_sync sync --repo "$env_repo" agy 2>"$tmp/corrupt_rec.err"
rc=$?
check "corrupt live (transient): retry captures recovered JSON without corrupt backup" \
  "$([ "$rc" -eq 0 ] \
     && ! ls "$agy_state"/backup-corrupt-*.json >/dev/null 2>&1 \
     && jq -e '.trustedWorkspaces == ["/example/recovered"]' "$agy_ov" >/dev/null 2>&1 \
     && echo 0 || echo 1)"

# Concurrent write before mv: stub sha256sum mutates live once so pre-mv re-check retries and captures it.
stub_hash="$tmp/stub-hash"
mkdir -p "$stub_hash"
real_sha="$(command -v sha256sum)"
race_flag="$tmp/race_fired"
cat >"$stub_hash/sha256sum" <<EOF
#!/usr/bin/env bash
out="\$("$real_sha" "\$@")"
if [ ! -e "$race_flag" ]; then
  : >"$race_flag"
  printf '{"permissions":{"allow":["command(base)"]},"trustedWorkspaces":["/example/concurrent-win"]}\n' >"$agy_live"
fi
printf '%s\n' "\$out"
EOF
chmod +x "$stub_hash/sha256sum"
printf '{"permissions":{"allow":["command(base)"]},"trustedWorkspaces":["/example/before-race"]}\n' >"$agy_live"
PATH="$stub_hash:$PATH" run_sync sync --repo "$env_repo" agy 2>"$tmp/race.err"
rc=$?
check "concurrent write: pre-mv hash re-check retries and preserves concurrent tool write" \
  "$([ "$rc" -eq 0 ] \
     && [ -e "$race_flag" ] \
     && jq -e '.trustedWorkspaces == ["/example/concurrent-win"]' "$agy_live" >/dev/null 2>&1 \
     && jq -e '.trustedWorkspaces == ["/example/concurrent-win"]' "$agy_ov" >/dev/null 2>&1 \
     && echo 0 || echo 1)"

# flock exclusion: holding target lock blocks sync until released, then completes cleanly.
lock_file="$env_state/dotrc/agy-settings.lock"
lock_acquired="$tmp/lock_acquired"
lock_marker="$tmp/lock_released"
rm -f "$lock_acquired" "$lock_marker"
(
  exec 8>"$lock_file"
  flock 8
  : >"$lock_acquired"
  sleep 0.6
  : >"$lock_marker"
) &
holder_pid=$!
tries=0
while [ ! -e "$lock_acquired" ] && [ "$tries" -lt 40 ]; do
  sleep 0.05
  tries=$((tries + 1))
done
printf '{"trustedWorkspaces": ["/example/after-lock"]}\n' >"$agy_ov"
run_sync sync --repo "$env_repo" agy 2>/dev/null
rc=$?
marker_before_wait=1
[ -e "$lock_marker" ] && marker_before_wait=0
wait "$holder_pid"
check "flock: sync waits for per-target lock release and completes cleanly" \
  "$([ "$rc" -eq 0 ] && [ "$marker_before_wait" -eq 0 ] && jq -e '.trustedWorkspaces == ["/example/after-lock"]' "$agy_live" >/dev/null 2>&1 && echo 0 || echo 1)"

# CLAUDE_CONFIG_DIR is deliberately ignored.
alt_claude="$tmp/alt-claude"
mkdir -p "$alt_claude"
CLAUDE_CONFIG_DIR="$alt_claude" run_sync sync --repo "$env_repo" claude 2>/dev/null
check "CLAUDE_CONFIG_DIR is ignored (writes only \$HOME/.claude/settings.json)" \
  "$([ -f "$env_home/.claude/settings.json" ] && [ ! -e "$alt_claude/settings.json" ] && echo 0 || echo 1)"

# Corrupt existing overlay fails loudly without touching live.
cp "$agy_live" "$tmp/agy_live_before"
printf '{broken-overlay' >"$agy_ov"
run_sync sync --repo "$env_repo" agy 2>"$tmp/bad_ov.err"
rc=$?
check "corrupt overlay: fails loudly without modifying live" \
  "$([ "$rc" -ne 0 ] && cmp -s "$agy_live" "$tmp/agy_live_before" && grep -q 'overlay is not a valid JSON object' "$tmp/bad_ov.err" && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 6. Default main-repo resolution from a linked worktree + hook GIT_DIR
# ---------------------------------------------------------------------------
new_env "main_resolve"
main_repo="$tmp/main_resolve/main-repo"
wt_repo="$tmp/main_resolve/wt-repo"
other_cwd="$tmp/main_resolve/unrelated-cwd"
mkdir -p "$main_repo/bin" "$main_repo/dot/claude" "$other_cwd"
cp "$script" "$main_repo/bin/dotrc-settings-sync"
chmod +x "$main_repo/bin/dotrc-settings-sync"
printf '{"source": "from-main"}\n' >"$main_repo/dot/claude/settings.json"
(
  cd "$main_repo" || exit 1
  git init -q -b main
  git config user.email "test@example.com"
  git config user.name "Test"
  git config commit.gpgsign false
  git add bin/dotrc-settings-sync dot/claude/settings.json
  git commit -q -m "init"
  git worktree add -q -b feat-wt "$wt_repo"
)
printf '{"source": "from-worktree"}\n' >"$wt_repo/dot/claude/settings.json"
mkdir -p "$other_cwd/dot/claude"
printf '{"source": "from-cwd"}\n' >"$other_cwd/dot/claude/settings.json"

(
  cd "$other_cwd" || exit 1
  GIT_DIR="$wt_repo/.git" HOME="$env_home" XDG_CONFIG_HOME="$env_cfg" XDG_STATE_HOME="$env_state" \
    "$wt_repo/bin/dotrc-settings-sync" sync claude 2>/dev/null
)
check "main checkout resolution: worktree copy + unrelated cwd + exported GIT_DIR still reads main checkout" \
  "$(jq -e '.source == "from-main"' "$env_home/.claude/settings.json" >/dev/null 2>&1 && echo 0 || echo 1)"

# Broken .git gitfile in script repo must fail instead of falling back to unreviewed script dir.
new_env "main_resolve_broken"
broken_repo="$tmp/main_resolve_broken/broken-repo"
mkdir -p "$broken_repo/bin" "$broken_repo/dot/claude"
cp "$script" "$broken_repo/bin/dotrc-settings-sync"
chmod +x "$broken_repo/bin/dotrc-settings-sync"
printf 'gitdir: /nonexistent/worktree\n' >"$broken_repo/.git"
printf '{"source": "broken-wt"}\n' >"$broken_repo/dot/claude/settings.json"
HOME="$env_home" XDG_CONFIG_HOME="$env_cfg" XDG_STATE_HOME="$env_state" \
  "$broken_repo/bin/dotrc-settings-sync" sync claude 2>"$tmp/broken_resolve.err"
rc_brk=$?
check "main checkout resolution: fails loudly when .git exists but cannot resolve main tree" \
  "$([ "$rc_brk" -ne 0 ] && grep -q 'could not resolve main working tree' "$tmp/broken_resolve.err" \
     && [ ! -e "$env_home/.claude/settings.json" ] && echo 0 || echo 1)"

# Non-git deployment without .git warns on fallback and succeeds.
new_env "main_resolve_nongit"
nongit_repo="$tmp/main_resolve_nongit/plain-dir"
mkdir -p "$nongit_repo/bin" "$nongit_repo/dot/claude"
cp "$script" "$nongit_repo/bin/dotrc-settings-sync"
chmod +x "$nongit_repo/bin/dotrc-settings-sync"
printf '{"source": "plain"}\n' >"$nongit_repo/dot/claude/settings.json"
HOME="$env_home" XDG_CONFIG_HOME="$env_cfg" XDG_STATE_HOME="$env_state" \
  "$nongit_repo/bin/dotrc-settings-sync" sync claude 2>"$tmp/nongit_resolve.err"
rc_ng=$?
check "main checkout resolution: non-git deployment without .git warns on fallback" \
  "$([ "$rc_ng" -eq 0 ] && grep -q 'warning: no \.git in ' "$tmp/nongit_resolve.err" \
     && jq -e '.source == "plain"' "$env_home/.claude/settings.json" >/dev/null 2>&1 && echo 0 || echo 1)"

# Empty --repo / --source arguments are rejected loudly instead of falling back.
new_env "empty_args"
run_sync sync --repo "" claude 2>"$tmp/empty_repo_sync.err"
rc_er_s=$?
run_sync migrate --repo "" claude 2>"$tmp/empty_repo_mig.err"
rc_er_m=$?
run_sync migrate --repo "$env_repo" --source "" claude 2>"$tmp/empty_src_mig.err"
rc_es_m=$?
check "CLI validation: rejects empty --repo and --source arguments" \
  "$([ "$rc_er_s" -ne 0 ] && [ "$rc_er_m" -ne 0 ] && [ "$rc_es_m" -ne 0 ] \
     && grep -q 'non-empty' "$tmp/empty_repo_sync.err" \
     && grep -q 'non-empty' "$tmp/empty_repo_mig.err" \
     && grep -q 'non-empty' "$tmp/empty_src_mig.err" && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 7. --if-migrated and unmigrated safety
# ---------------------------------------------------------------------------
new_env "unmigrated"
printf '{"k": "c"}\n' >"$env_repo/dot/claude/settings.json"
printf '{"k": "a"}\n' >"$env_repo/dot/agy-cli/settings.json"
mkdir -p "$env_home/.claude" "$env_home/.gemini/antigravity-cli"
ln -s "$env_repo/dot/claude/settings.json" "$env_home/.claude/settings.json"
printf '{"k": "old-real"}\n' >"$env_home/.gemini/antigravity-cli/settings.json"

run_sync sync --if-migrated --repo "$env_repo" all 2>"$tmp/ifm.err"
rc=$?
check "--if-migrated: skips unmigrated targets without creating state/lock or modifying live" \
  "$([ "$rc" -eq 0 ] \
     && [ ! -e "$env_state/dotrc" ] \
     && [ -L "$env_home/.claude/settings.json" ] \
     && jq -e '.k == "old-real"' "$env_home/.gemini/antigravity-cli/settings.json" >/dev/null 2>&1 \
     && echo 0 || echo 1)"

run_sync sync --repo "$env_repo" claude 2>"$tmp/unsym.err"
rc_sym=$?
run_sync sync --repo "$env_repo" agy 2>"$tmp/unreal.err"
rc_real=$?
check "sync refuses unmigrated symlink and unmigrated existing real file" \
  "$([ "$rc_sym" -ne 0 ] && [ "$rc_real" -ne 0 ] \
     && [ -L "$env_home/.claude/settings.json" ] \
     && jq -e '.k == "old-real"' "$env_home/.gemini/antigravity-cli/settings.json" >/dev/null 2>&1 \
     && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 8. Initial migration: Claude symlink, Claude --source, Agy git-history union,
#    fresh machine, idempotent re-run
# ---------------------------------------------------------------------------

# 8a. Claude symlink + --source (pre-pull saved file)
new_env "mig_claude"
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{"permissions": {"allow": ["Bash(common *)"]}, "theme": "dark"}
EOF
mkdir -p "$env_home/.claude"
ln -s "$env_repo/dot/claude/settings.json" "$env_home/.claude/settings.json"
saved_src="$tmp/mig_claude/pre-pull.json"
cat >"$saved_src" <<'EOF'
{"permissions": {"allow": ["Bash(common *)", "Bash(local-cmd *)"]}, "theme": "dark", "autoMode": {"enabled": true}}
EOF

run_sync migrate --repo "$env_repo" --source "$saved_src" claude >"$tmp/mig_c.out" 2>"$tmp/mig_c.err"
rc=$?
c_live="$env_home/.claude/settings.json"
c_ov="$env_cfg/dotrc/claude-settings.local.json"
c_backups=("$env_state/dotrc/claude-settings"/backup-pre-migrate-*.json)
check "migrate claude --source: replaces symlink with real file, preserves tracked file, computes overlay" \
  "$([ "$rc" -eq 0 ] \
     && [ -f "$c_live" ] && [ ! -L "$c_live" ] \
     && [ -f "${c_backups[0]}" ] \
     && json_eq "$env_repo/dot/claude/settings.json" '{"permissions":{"allow":["Bash(common *)"]},"theme":"dark"}' \
     && json_eq "$c_ov" '{"permissions":{"allow":["Bash(local-cmd *)"]},"autoMode":{"enabled":true}}' \
     && jq -e '.permissions.allow == ["Bash(common *)", "Bash(local-cmd *)"] and .autoMode.enabled == true' "$c_live" >/dev/null 2>&1 \
     && jq -e '.autoMode.enabled == true' "$tmp/mig_c.out" >/dev/null 2>&1 \
     && echo 0 || echo 1)"

# Re-running migrate with --source on already-migrated target refuses; without --source delegates to sync.
run_sync migrate --repo "$env_repo" --source "$saved_src" claude >/dev/null 2>&1
rc_dup=$?
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_idem.out" 2>"$tmp/mig_idem.err"
rc_idem=$?
check "migrate re-run: refuses --source when already migrated, delegates to sync without --source and emits no stdout" \
  "$([ "$rc_dup" -ne 0 ] && [ "$rc_idem" -eq 0 ] && [ ! -s "$tmp/mig_idem.out" ] && echo 0 || echo 1)"

# 8b. Claude symlink without --source
new_env "mig_claude_sym"
cat >"$env_repo/dot/claude/settings.json" <<'EOF'
{"permissions": {"allow": ["Bash(common *)"]}}
EOF
mkdir -p "$env_home/.claude"
ln -s "$env_repo/dot/claude/settings.json" "$env_home/.claude/settings.json"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_cs.out" 2>"$tmp/mig_cs.err"
rc=$?
check "migrate claude symlink (no --source): replaces symlink with real file, empty overlay, and prints {} on stdout" \
  "$([ "$rc" -eq 0 ] \
     && [ -f "$env_home/.claude/settings.json" ] && [ ! -L "$env_home/.claude/settings.json" ] \
     && json_eq "$env_cfg/dotrc/claude-settings.local.json" '{}' \
     && json_eq "$tmp/mig_cs.out" '{}' \
     && echo 0 || echo 1)"

# 8c. Agy real-file migration with git log history union
new_env "mig_agy"
(
  cd "$env_repo" || exit 1
  git init -q -b main
  git config user.email "test@example.com"
  git config user.name "Test"
  git config commit.gpgsign false
  cat >dot/agy-cli/settings.json <<'EOF'
{
  "permissions": {
    "allow": ["command(kept)", "command(removed-in-v2)"],
    "deny": ["command(rm -rf /)"]
  },
  "colorScheme": "old-scheme"
}
EOF
  git add dot/agy-cli/settings.json
  git commit -q -m "v1"
  cat >dot/agy-cli/settings.json <<'EOF'
{
  "permissions": {
    "allow": ["command(kept)", "command(added-in-v2)"],
    "deny": ["command(rm -rf /)"]
  },
  "colorScheme": "new-scheme"
}
EOF
  git add dot/agy-cli/settings.json
  git commit -q -m "v2"
)
mkdir -p "$env_home/.gemini/antigravity-cli"
a_live="$env_home/.gemini/antigravity-cli/settings.json"
cat >"$a_live" <<'EOF'
{
  "permissions": {
    "allow": ["command(kept)", "command(removed-in-v2)", "command(local-only)"],
    "deny": ["command(rm -rf /)"]
  },
  "colorScheme": "old-scheme",
  "trustedWorkspaces": ["/example/repo-a", "/example/repo-b"]
}
EOF
chmod 600 "$a_live"

run_sync migrate --repo "$env_repo" agy >"$tmp/mig_a.out" 2>"$tmp/mig_a.err"
rc=$?
a_ov="$env_cfg/dotrc/agy-settings.local.json"
a_backups=("$env_state/dotrc/agy-settings"/backup-pre-migrate-*.json)
check "migrate agy real-file: subtracts git log union, preserves local entries & mode 600, backs up, prints overlay" \
  "$([ "$rc" -eq 0 ] \
     && [ "$(file_perm "$a_live")" = "600" ] \
     && [ -f "${a_backups[0]}" ] \
     && json_eq "$a_ov" '{"permissions":{"allow":["command(local-only)"]},"trustedWorkspaces":["/example/repo-a","/example/repo-b"]}' \
     && jq -e '.permissions.allow == ["command(kept)", "command(added-in-v2)", "command(local-only)"] and .colorScheme == "new-scheme" and .trustedWorkspaces == ["/example/repo-a", "/example/repo-b"]' "$a_live" >/dev/null 2>&1 \
     && json_eq "$tmp/mig_a.out" '{"permissions":{"allow":["command(local-only)"]},"trustedWorkspaces":["/example/repo-a","/example/repo-b"]}' \
     && echo 0 || echo 1)"

# After agy migration (while claude is still unmigrated), --if-migrated all syncs only agy.
printf '{"k": "c"}\n' >"$env_repo/dot/claude/settings.json"
jq '.permissions.allow += ["command(v3)"]' "$env_repo/dot/agy-cli/settings.json" >"$tmp/a3.tmp" \
  && mv "$tmp/a3.tmp" "$env_repo/dot/agy-cli/settings.json"
run_sync sync --if-migrated --repo "$env_repo" all 2>/dev/null
check "--if-migrated all: updates migrated agy while leaving unmigrated claude untouched" \
  "$(jq -e '.permissions.allow | index("command(v3)") != null' "$a_live" >/dev/null 2>&1 \
     && [ ! -e "$env_home/.claude/settings.json" ] \
     && [ ! -e "$env_state/dotrc/claude-settings" ] \
     && echo 0 || echo 1)"

# 8d. Fresh machine migrate, broken symlink migrate, pre-existing overlay preserved, and rename history
new_env "mig_edge"
(
  cd "$env_repo" || exit 1
  git init -q -b main
  git config user.email "test@example.com"
  git config user.name "Test"
  git config commit.gpgsign false
  mkdir -p dot/old-agy
  cat >dot/old-agy/settings.json <<'EOF'
{
  "permissions": {
    "allow": [
      "command(before-rename)",
      "command(kept)"
    ]
  }
}
EOF
  git add dot/old-agy/settings.json
  git commit -q -m "before rename"
  git mv dot/old-agy/settings.json dot/agy-cli/settings.json
  cat >dot/agy-cli/settings.json <<'EOF'
{
  "permissions": {
    "allow": [
      "command(kept)"
    ]
  }
}
EOF
  git add dot/agy-cli/settings.json
  git commit -q -m "renamed and removed"
)
printf '{"permissions":{"allow":["Bash(dup *)","Bash(dup *)"]}}\n' >"$env_repo/dot/claude/settings.json"
# Broken symlink for claude + pre-existing overlay
mkdir -p "$env_home/.claude" "$env_cfg/dotrc"
ln -s "$tmp/does-not-exist.json" "$env_home/.claude/settings.json"
printf '{"preExisting": true}\n' >"$env_cfg/dotrc/claude-settings.local.json"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_broken.out" 2>"$tmp/mig_broken.err"
rc_br=$?
check "migrate broken symlink: warns, replaces with real file, preserves pre-existing overlay, and emits no stdout" \
  "$([ "$rc_br" -eq 0 ] \
     && [ ! -s "$tmp/mig_broken.out" ] \
     && grep -q 'broken symlink' "$tmp/mig_broken.err" \
     && [ -f "$env_home/.claude/settings.json" ] && [ ! -L "$env_home/.claude/settings.json" ] \
     && jq -e '.preExisting == true and .permissions.allow == ["Bash(dup *)", "Bash(dup *)"]' "$env_home/.claude/settings.json" >/dev/null 2>&1 \
     && echo 0 || echo 1)"

# Duplicate element in common does not trigger false missing-common warning on later capture.
jq '.autoMode = {"enabled": true}' "$env_home/.claude/settings.json" >"$tmp/dup.tmp" \
  && mv "$tmp/dup.tmp" "$env_home/.claude/settings.json"
run_sync sync --repo "$env_repo" claude 2>"$tmp/dup_cap.err"
check "duplicate common array element: does not trigger false missing-common warning on capture" \
  "$(! grep -q 'missing or modified' "$tmp/dup_cap.err" \
     && jq -e '.autoMode.enabled == true' "$env_cfg/dotrc/claude-settings.local.json" >/dev/null 2>&1 \
     && echo 0 || echo 1)"

# Agy real file with pre-rename historical element -> --follow history subtracts it.
mkdir -p "$env_home/.gemini/antigravity-cli"
printf '{"permissions":{"allow":["command(before-rename)","command(kept)","command(local-x)"]}}\n' \
  >"$env_home/.gemini/antigravity-cli/settings.json"
run_sync migrate --repo "$env_repo" agy >/dev/null 2>&1
check "migrate agy git --follow: subtracts element from before file rename" \
  "$(json_eq "$env_cfg/dotrc/agy-settings.local.json" '{"permissions":{"allow":["command(local-x)"]}}' && echo 0 || echo 1)"

# Fresh machine migrate (no live file at all)
new_env "mig_fresh"
printf '{"theme": "dark"}\n' >"$env_repo/dot/claude/settings.json"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_fresh.out" 2>"$tmp/mig_fresh.err"
rc_fr=$?
check "migrate fresh machine (absent live): creates real live, empty overlay, and state, and emits no stdout" \
  "$([ "$rc_fr" -eq 0 ] \
     && [ ! -s "$tmp/mig_fresh.out" ] \
     && [ -f "$env_home/.claude/settings.json" ] && [ "$(file_perm "$env_home/.claude/settings.json")" = "600" ] \
     && json_eq "$env_cfg/dotrc/claude-settings.local.json" '{}' \
     && [ -f "$env_state/dotrc/claude-settings/last_common.json" ] \
     && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 8e. Failure guards: I/O failures, concurrent retries exhausted, migrate race,
#     lock timeout, and git history errors/warnings
# ---------------------------------------------------------------------------

# I/O failures (require non-root chmod enforcement).
if [ "$(id -u)" -eq 0 ]; then
  echo "skip: I/O chmod failure checks (running as root)"
else
  # (1) sync: unwritable overlay dir fails non-zero and leaves last_generated.json untouched.
  new_env "io_fail_sync"
  printf '{"theme": "dark"}\n' >"$env_repo/dot/claude/settings.json"
  run_sync sync --repo "$env_repo" claude 2>/dev/null
  cp "$env_state/dotrc/claude-settings/last_generated.json" "$tmp/io_lg_before"
  printf '{"theme": "dark", "localKey": "new"}\n' >"$env_home/.claude/settings.json"
  mkdir -p "$env_cfg/dotrc"
  chmod 500 "$env_cfg/dotrc"
  run_sync sync --repo "$env_repo" claude 2>"$tmp/io_sync.err"
  rc_ios=$?
  chmod 700 "$env_cfg/dotrc"
  check "I/O failure (sync): unwritable overlay dir aborts non-zero without updating last_generated.json" \
    "$([ "$rc_ios" -ne 0 ] \
       && [ ! -e "$env_cfg/dotrc/claude-settings.local.json" ] \
       && cmp -s "$env_state/dotrc/claude-settings/last_generated.json" "$tmp/io_lg_before" && echo 0 || echo 1)"

  # (2) migrate: unwritable state dir (backup_file fails) aborts non-zero without replacing live.
  new_env "io_fail_mig"
  printf '{"theme": "dark"}\n' >"$env_repo/dot/claude/settings.json"
  mkdir -p "$env_home/.claude" "$env_state/dotrc/claude-settings"
  printf '{"theme": "dark", "localKeep": true}\n' >"$env_home/.claude/settings.json"
  cp "$env_home/.claude/settings.json" "$tmp/io_mig_live_before"
  chmod 500 "$env_state/dotrc/claude-settings"
  run_sync migrate --repo "$env_repo" claude 2>"$tmp/io_mig.err"
  rc_iom=$?
  chmod 700 "$env_state/dotrc/claude-settings"
  check "I/O failure (migrate): unwritable state dir aborts non-zero without replacing live" \
    "$([ "$rc_iom" -ne 0 ] \
       && cmp -s "$env_home/.claude/settings.json" "$tmp/io_mig_live_before" \
       && [ ! -e "$env_state/dotrc/claude-settings/last_common.json" ] && echo 0 || echo 1)"
fi

# 5 consecutive concurrent writes during sync -> aborts exit 1 without overwriting live or updating state.
new_env "race_exhaust"
printf '{"permissions":{"allow":["command(base)"]}}\n' >"$env_repo/dot/agy-cli/settings.json"
run_sync sync --repo "$env_repo" agy 2>/dev/null
ex_live="$env_home/.gemini/antigravity-cli/settings.json"
cp "$env_state/dotrc/agy-settings/last_generated.json" "$tmp/ex_lg_before"
stub_ex="$tmp/stub-race-exhaust"
mkdir -p "$stub_ex"
ex_cnt_file="$tmp/race_exhaust_cnt"
printf '0\n' >"$ex_cnt_file"
cat >"$stub_ex/sha256sum" <<EOF
#!/usr/bin/env bash
out="\$("$real_sha" "\$@")"
cnt="\$(cat "$ex_cnt_file")"
cnt=\$((cnt + 1))
printf '%s\n' "\$cnt" >"$ex_cnt_file"
printf '{"permissions":{"allow":["command(base)"]},"raceIter":%d}\n' "\$cnt" >"$ex_live"
printf '%s\n' "\$out"
EOF
chmod +x "$stub_ex/sha256sum"
printf '{"permissions":{"allow":["command(base)"]},"raceIter":0}\n' >"$ex_live"
PATH="$stub_ex:$PATH" run_sync sync --repo "$env_repo" agy 2>"$tmp/race_ex.err"
rc_ex=$?
check "concurrent write (5 retries exhausted): aborts exit 1 without overwriting live or updating state" \
  "$([ "$rc_ex" -eq 1 ] \
     && grep -q 'live file changed concurrently 5 times' "$tmp/race_ex.err" \
     && jq -e '.raceIter == 10' "$ex_live" >/dev/null 2>&1 \
     && cmp -s "$env_state/dotrc/agy-settings/last_generated.json" "$tmp/ex_lg_before" && echo 0 || echo 1)"

# Real-file migrate aborts with exit 1 if live changes during migration.
new_env "mig_race"
(
  cd "$env_repo" || exit 1
  git init -q -b main
  git config user.email "test@example.com"
  git config user.name "Test"
  git config commit.gpgsign false
  printf '{"k": "common"}\n' >dot/claude/settings.json
  git add dot/claude/settings.json
  git commit -q -m "init"
)
mkdir -p "$env_home/.claude"
mr_live="$env_home/.claude/settings.json"
printf '{"k": "common", "local": 1}\n' >"$mr_live"
stub_mr="$tmp/stub-mig-race"
mkdir -p "$stub_mr"
mr_flag="$tmp/mig_race_fired"
cat >"$stub_mr/sha256sum" <<EOF
#!/usr/bin/env bash
out="\$("$real_sha" "\$@")"
if [ ! -e "$mr_flag" ]; then
  : >"$mr_flag"
  printf '{"k": "common", "local": 2}\n' >"$mr_live"
fi
printf '%s\n' "\$out"
EOF
chmod +x "$stub_mr/sha256sum"
PATH="$stub_mr:$PATH" run_sync migrate --repo "$env_repo" claude 2>"$tmp/mig_race.err"
rc_mr=$?
check "migrate race: aborts exit 1 when live changes mid-migration without overwriting live" \
  "$([ "$rc_mr" -eq 1 ] \
     && grep -q 'live file changed during migration' "$tmp/mig_race.err" \
     && jq -e '.local == 2' "$mr_live" >/dev/null 2>&1 \
     && [ ! -e "$env_state/dotrc/claude-settings/last_common.json" ] && echo 0 || echo 1)"

# Lock timeout (30s) via flock stub fails with exit 1 and timeout error message.
new_env "lock_timeout"
printf '{"theme": "dark"}\n' >"$env_repo/dot/claude/settings.json"
stub_flock="$tmp/stub-flock-fail"
mkdir -p "$stub_flock"
cat >"$stub_flock/flock" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$stub_flock/flock"
PATH="$stub_flock:$PATH" run_sync sync --repo "$env_repo" claude 2>"$tmp/lock_to_sync.err"
rc_lts=$?
PATH="$stub_flock:$PATH" run_sync migrate --repo "$env_repo" claude 2>"$tmp/lock_to_mig.err"
rc_ltm=$?
check "lock timeout: sync and migrate abort exit 1 with timeout message when flock fails" \
  "$([ "$rc_lts" -eq 1 ] && [ "$rc_ltm" -eq 1 ] \
     && grep -q 'could not acquire lock .* within 30s' "$tmp/lock_to_sync.err" \
     && grep -q 'could not acquire lock .* within 30s' "$tmp/lock_to_mig.err" && echo 0 || echo 1)"

# Real-file migrate with non-git --repo warns and subtracts current common only.
new_env "mig_nongit"
printf '{"commonKey": "v1"}\n' >"$env_repo/dot/claude/settings.json"
mkdir -p "$env_home/.claude"
printf '{"commonKey": "v1", "localKey": "keep"}\n' >"$env_home/.claude/settings.json"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_ng.out" 2>"$tmp/mig_ng.err"
rc_mng=$?
check "migrate non-git --repo: warns and subtracts current common only" \
  "$([ "$rc_mng" -eq 0 ] \
     && grep -q 'not a git repository' "$tmp/mig_ng.err" \
     && json_eq "$env_cfg/dotrc/claude-settings.local.json" '{"localKey":"keep"}' && echo 0 || echo 1)"

# Real-file migrate with broken .git (git log fails) aborts loudly without modifying live.
new_env "mig_git_fail"
printf '{"commonKey": "v1"}\n' >"$env_repo/dot/claude/settings.json"
printf 'gitdir: /nonexistent/bad-git\n' >"$env_repo/.git"
mkdir -p "$env_home/.claude"
printf '{"commonKey": "v1", "localKey": "keep"}\n' >"$env_home/.claude/settings.json"
cp "$env_home/.claude/settings.json" "$tmp/mig_gf_live_before"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_gf.out" 2>"$tmp/mig_gf.err"
rc_mgf=$?
check "migrate git log failure: aborts exit 1 with stderr reason and leaves live intact" \
  "$([ "$rc_mgf" -ne 0 ] \
     && grep -q 'git log failed' "$tmp/mig_gf.err" \
     && cmp -s "$env_home/.claude/settings.json" "$tmp/mig_gf_live_before" \
     && [ ! -e "$env_state/dotrc/claude-settings/last_common.json" ] && echo 0 || echo 1)"

# Real-file migrate when git repo has commits but common file is untracked (0 commits) warns and succeeds.
new_env "mig_git_untracked"
(
  cd "$env_repo" || exit 1
  git init -q -b main
  git config user.email "test@example.com"
  git config user.name "Test"
  git config commit.gpgsign false
  printf 'readme\n' >README.md
  git add README.md
  git commit -q -m "other file"
)
printf '{"commonKey": "v1"}\n' >"$env_repo/dot/claude/settings.json"
mkdir -p "$env_home/.claude"
printf '{"commonKey": "v1", "localKey": "keep"}\n' >"$env_home/.claude/settings.json"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_gut.out" 2>"$tmp/mig_gut.err"
rc_mgut=$?
check "migrate untracked common in git repo: warns no git history found and uses current common" \
  "$([ "$rc_mgut" -eq 0 ] \
     && grep -q 'no git history found' "$tmp/mig_gut.err" \
     && json_eq "$env_cfg/dotrc/claude-settings.local.json" '{"localKey":"keep"}' && echo 0 || echo 1)"

# Real-file migrate when git show fails for a historical revision warns with revision and error.
new_env "mig_git_show_fail"
(
  cd "$env_repo" || exit 1
  git init -q -b main
  git config user.email "test@example.com"
  git config user.name "Test"
  git config commit.gpgsign false
  printf '{"commonKey": "v1"}\n' >dot/claude/settings.json
  git add dot/claude/settings.json
  git commit -q -m "v1"
  printf '{"commonKey": "v2"}\n' >dot/claude/settings.json
  git add dot/claude/settings.json
  git commit -q -m "v2"
  v1_blob="$(git rev-parse HEAD~1:dot/claude/settings.json)"
  rm -f ".git/objects/${v1_blob:0:2}/${v1_blob:2}"
)
mkdir -p "$env_home/.claude"
printf '{"commonKey": "v2", "localKey": "keep"}\n' >"$env_home/.claude/settings.json"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_gsf.out" 2>"$tmp/mig_gsf.err"
rc_mgsf=$?
check "migrate git show failure: warns with revision and error and continues with available history" \
  "$([ "$rc_mgsf" -eq 0 ] \
     && grep -q 'failed to read historical revision' "$tmp/mig_gsf.err" \
     && json_eq "$env_cfg/dotrc/claude-settings.local.json" '{"localKey":"keep"}' && echo 0 || echo 1)"

# Corrupt symlink target aborts migrate exit 1, creates pre-migrate-corrupt backup, leaves live/state untouched.
new_env "mig_corrupt_sym"
printf '{"theme": "dark"}\n' >"$env_repo/dot/claude/settings.json"
mkdir -p "$env_home/.claude"
corrupt_sym_target="$tmp/mig_corrupt_sym/broken-target.json"
printf '{invalid-json' >"$corrupt_sym_target"
ln -s "$corrupt_sym_target" "$env_home/.claude/settings.json"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_csym.out" 2>"$tmp/mig_csym.err"
rc_mcs=$?
mcs_backups=("$env_state/dotrc/claude-settings"/backup-pre-migrate-corrupt-*.json)
check "migrate corrupt symlink target: backs up, reports detail, aborts exit 1 without updating live or state" \
  "$([ "$rc_mcs" -ne 0 ] \
     && [ ! -s "$tmp/mig_csym.out" ] \
     && grep -q 'symlink target is not valid JSON' "$tmp/mig_csym.err" \
     && [ -f "${mcs_backups[0]}" ] && cmp -s "$corrupt_sym_target" "${mcs_backups[0]}" \
     && [ "$(file_perm "${mcs_backups[0]}")" = "600" ] \
     && [ -L "$env_home/.claude/settings.json" ] \
     && [ "$(readlink "$env_home/.claude/settings.json")" = "$corrupt_sym_target" ] \
     && [ ! -e "$env_cfg/dotrc/claude-settings.local.json" ] \
     && [ ! -e "$env_state/dotrc/claude-settings/last_common.json" ] \
     && [ ! -e "$env_state/dotrc/claude-settings/last_generated.json" ] \
     && echo 0 || echo 1)"

# Corrupt existing real live file aborts migrate exit 1, creates pre-migrate-corrupt backup, leaves live/state untouched.
new_env "mig_corrupt_real"
printf '{"theme": "dark"}\n' >"$env_repo/dot/claude/settings.json"
mkdir -p "$env_home/.claude"
printf '[1, 2]\n' >"$env_home/.claude/settings.json"
cp "$env_home/.claude/settings.json" "$tmp/mig_creal_before"
run_sync migrate --repo "$env_repo" claude >"$tmp/mig_creal.out" 2>"$tmp/mig_creal.err"
rc_mcr=$?
mcr_backups=("$env_state/dotrc/claude-settings"/backup-pre-migrate-corrupt-*.json)
check "migrate corrupt real live file: backs up, reports detail, aborts exit 1 without updating live or state" \
  "$([ "$rc_mcr" -ne 0 ] \
     && [ ! -s "$tmp/mig_creal.out" ] \
     && grep -q 'existing live file is not valid JSON' "$tmp/mig_creal.err" \
     && grep -q 'expected JSON object, found array' "$tmp/mig_creal.err" \
     && [ -f "${mcr_backups[0]}" ] && cmp -s "$tmp/mig_creal_before" "${mcr_backups[0]}" \
     && [ "$(file_perm "${mcr_backups[0]}")" = "600" ] \
     && [ -f "$env_home/.claude/settings.json" ] && [ ! -L "$env_home/.claude/settings.json" ] \
     && cmp -s "$env_home/.claude/settings.json" "$tmp/mig_creal_before" \
     && [ ! -e "$env_cfg/dotrc/claude-settings.local.json" ] \
     && [ ! -e "$env_state/dotrc/claude-settings/last_common.json" ] \
     && [ ! -e "$env_state/dotrc/claude-settings/last_generated.json" ] \
     && echo 0 || echo 1)"

# Invalid output from json_merge / json_subtract reports error detail to stderr and aborts exit 1.
new_env "json_op_invalid"
printf '{"theme": "dark"}\n' >"$env_repo/dot/claude/settings.json"
run_sync sync --repo "$env_repo" claude 2>/dev/null
cp "$env_state/dotrc/claude-settings/last_generated.json" "$tmp/joi_lg_before"
real_jq="$(command -v jq)"
stub_jq_merge="$tmp/stub-jq-merge"
mkdir -p "$stub_jq_merge"
cat >"$stub_jq_merge/jq" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\$arg" == *"deep_merge("* ]]; then
    printf '[1, 2]\n'
    exit 0
  fi
done
exec "$real_jq" "\$@"
EOF
chmod +x "$stub_jq_merge/jq"
PATH="$stub_jq_merge:$PATH" run_sync sync --repo "$env_repo" claude 2>"$tmp/joi_merge.err"
rc_jm=$?

printf '{"theme": "dark", "local": 1}\n' >"$env_home/.claude/settings.json"
stub_jq_sub="$tmp/stub-jq-sub"
mkdir -p "$stub_jq_sub"
cat >"$stub_jq_sub/jq" <<EOF
#!/usr/bin/env bash
for arg in "\$@"; do
  if [[ "\$arg" == *"subtract_val("* ]]; then
    printf 'null\n'
    exit 0
  fi
done
exec "$real_jq" "\$@"
EOF
chmod +x "$stub_jq_sub/jq"
PATH="$stub_jq_sub:$PATH" run_sync sync --repo "$env_repo" claude 2>"$tmp/joi_sub.err"
rc_js=$?
check "json_merge / json_subtract validation failure: prints detail to stderr and aborts exit 1" \
  "$([ "$rc_jm" -eq 1 ] && [ "$rc_js" -eq 1 ] \
     && grep -q 'merge output is not a valid JSON object (expected JSON object, found array)' "$tmp/joi_merge.err" \
     && grep -q 'subtract output is not a valid JSON object (expected JSON object, found null)' "$tmp/joi_sub.err" \
     && cmp -s "$env_state/dotrc/claude-settings/last_generated.json" "$tmp/joi_lg_before" \
     && echo 0 || echo 1)"

# ---------------------------------------------------------------------------
# 9. Discrimination controls (mutants must fail the assertions they guard)
# ---------------------------------------------------------------------------

# Mutant A: replace order-preserving dedup with sorting `unique` in JQ_MERGE
mut_a="$tmp/mut-dedup"
if mutate_file "$script" "$mut_a" 's/(c + l) | dedup/(c + l) | unique/'; then
  chmod +x "$mut_a"
  new_env "mut_a_env"
  printf '{"permissions":{"allow":["Bash(z-cmd *)","Bash(a-cmd *)"]}}\n' >"$env_repo/dot/claude/settings.json"
  mkdir -p "$env_cfg/dotrc"
  printf '{"permissions":{"allow":["Bash(b-cmd *)","Bash(z-cmd *)"]}}\n' >"$env_cfg/dotrc/claude-settings.local.json"
  RUN_BIN="$mut_a" run_sync sync --repo "$env_repo" claude 2>/dev/null
  check "control (mutant A): sorting unique breaks order-preservation check" \
    "$(if ! jq -e '.permissions.allow == ["Bash(z-cmd *)", "Bash(a-cmd *)", "Bash(b-cmd *)"]' "$env_home/.claude/settings.json" >/dev/null 2>&1; then echo 0; else echo 1; fi)"
else
  check "control (mutant A): $mutate_err" 1
fi

# Mutant B: drop last_common from capture bases -> removed common item leaks into overlay
mut_b="$tmp/mut-last-common"
if mutate_file "$script" "$mut_b" 's|jq -c \. "\$last_common" >>"\$bases_file"|:|'; then
  chmod +x "$mut_b"
  new_env "mut_b_env"
  printf '{"permissions":{"allow":["Bash(keep *)","Bash(old *)"]}}\n' >"$env_repo/dot/claude/settings.json"
  RUN_BIN="$mut_b" run_sync sync --repo "$env_repo" claude 2>/dev/null
  printf '{"permissions":{"allow":["Bash(keep *)","Bash(old *)","Bash(local *)"]}}\n' >"$env_home/.claude/settings.json"
  printf '{"permissions":{"allow":["Bash(keep *)"]}}\n' >"$env_repo/dot/claude/settings.json"
  RUN_BIN="$mut_b" run_sync sync --repo "$env_repo" claude 2>/dev/null
  check "control (mutant B): dropping last_common leaks removed common entry into overlay" \
    "$(if jq -e '.permissions.allow | index("Bash(old *)") != null' "$env_cfg/dotrc/claude-settings.local.json" >/dev/null 2>&1; then echo 0; else echo 1; fi)"
else
  check "control (mutant B): $mutate_err" 1
fi

# Mutant C: disable pre-mv hash re-check -> concurrent tool write is lost
mut_c="$tmp/mut-hash"
if mutate_file "$script" "$mut_c" 's|if \[ "\$hash_now" != "\$hash_before" \]; then|if false; then|'; then
  chmod +x "$mut_c"
  new_env "mut_c_env"
  printf '{"permissions":{"allow":["command(base)"]}}\n' >"$env_repo/dot/agy-cli/settings.json"
  RUN_BIN="$mut_c" run_sync sync --repo "$env_repo" agy 2>/dev/null
  mut_live="$env_home/.gemini/antigravity-cli/settings.json"
  mut_stub="$tmp/mut-stub-hash"
  mkdir -p "$mut_stub"
  mut_flag="$tmp/mut_race_fired"
  cat >"$mut_stub/sha256sum" <<EOF
#!/usr/bin/env bash
out="\$("$real_sha" "\$@")"
if [ ! -e "$mut_flag" ]; then
  : >"$mut_flag"
  printf '{"permissions":{"allow":["command(base)"]},"trustedWorkspaces":["/example/concurrent-win"]}\n' >"$mut_live"
fi
printf '%s\n' "\$out"
EOF
  chmod +x "$mut_stub/sha256sum"
  printf '{"permissions":{"allow":["command(base)"]},"trustedWorkspaces":["/example/before-race"]}\n' >"$mut_live"
  PATH="$mut_stub:$PATH" RUN_BIN="$mut_c" run_sync sync --repo "$env_repo" agy 2>/dev/null
  check "control (mutant C): disabling pre-mv hash check loses concurrent write" \
    "$(if ! jq -e '.trustedWorkspaces == ["/example/concurrent-win"]' "$mut_live" >/dev/null 2>&1; then echo 0; else echo 1; fi)"
else
  check "control (mutant C): $mutate_err" 1
fi

# Mutant D: disable flock exclusion -> sync returns before holder releases lock
mut_d="$tmp/mut-flock"
if mutate_file "$script" "$mut_d" 's/if ! flock -w 30 9; then/if false; then/'; then
  chmod +x "$mut_d"
  new_env "mut_d_env"
  printf '{"permissions":{"allow":["command(base)"]}}\n' >"$env_repo/dot/agy-cli/settings.json"
  RUN_BIN="$mut_d" run_sync sync --repo "$env_repo" agy 2>/dev/null
  mut_lock_file="$env_state/dotrc/agy-settings.lock"
  mut_lock_acq="$tmp/mut_lock_acq"
  mut_lock_rel="$tmp/mut_lock_rel"
  rm -f "$mut_lock_acq" "$mut_lock_rel"
  (
    exec 8>"$mut_lock_file"
    flock 8
    : >"$mut_lock_acq"
    sleep 0.6
    : >"$mut_lock_rel"
  ) &
  mut_holder_pid=$!
  mut_tries=0
  while [ ! -e "$mut_lock_acq" ] && [ "$mut_tries" -lt 40 ]; do
    sleep 0.05
    mut_tries=$((mut_tries + 1))
  done
  RUN_BIN="$mut_d" run_sync sync --repo "$env_repo" agy 2>/dev/null
  mut_marker_absent=0
  [ -e "$mut_lock_rel" ] && mut_marker_absent=1
  wait "$mut_holder_pid"
  check "control (mutant D): disabling flock lets sync finish before lock release" \
    "$mut_marker_absent"
else
  check "control (mutant D): $mutate_err" 1
fi

[ "$fail" = 0 ] && echo "all passed"
exit "$fail"
