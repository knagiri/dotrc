#!/usr/bin/env bash
# Tests for bin/lib/agy-git-grants.sh: the agy `--settings` sandbox grants for a
# linked worktree's shared git dir, and the merge with settings.json's allow list.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=bin/lib/agy-git-grants.sh
. "$here/../bin/lib/agy-git-grants.sh"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

# Path with a space, quotes, a backslash and parentheses: grants are JSON
# strings, so jq must escape them rather than string-concatenate.
repo="$tmp/my \"repo\" \\x (1)"
mkdir -p "$repo"
git -C "$repo" init -q -b main
git -C "$repo" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
wt="$repo/.worktrees/feat"
git -C "$repo" worktree add -q -b feat "$wt"
common="$repo/.git"
gitdir="$repo/.git/worktrees/feat"
mkdir -p "$wt/sub"

# --- agy_git_grants_json -----------------------------------------------------
want_rw="$(jq -cn --arg c "$common" --arg g "$gitdir" \
  '["read_file(\($c))", "write_file(\($c)/objects)", "write_file(\($c)/refs)", "write_file(\($c)/logs)", "write_file(\($g))"]')"
got="$(agy_git_grants_json "$wt" rw)"
if [ "$got" = "$want_rw" ]; then
  pass "rw grants for a linked worktree: read the shared git dir, write only objects/refs/logs and the worktree admin dir"
else
  nope "rw grants got=$got want=$want_rw"
fi

got="$(agy_git_grants_json "$wt/sub" rw)"
if [ "$got" = "$want_rw" ]; then
  pass "rw grants resolve from a subdirectory of the worktree"
else
  nope "rw grants from subdir got=$got"
fi

want_ro="$(jq -cn --arg c "$common" '["read_file(\($c))"]')"
got="$(agy_git_grants_json "$wt" ro)"
if [ "$got" = "$want_ro" ]; then
  pass "ro grants for a linked worktree are read-only"
else
  nope "ro grants got=$got want=$want_ro"
fi

got="$(agy_git_grants_json "$wt" rw)"
if jq -e 'map(select(test("/config\\)$|/hooks\\)$|\\.git\\)$") and startswith("write_file("))) == []' >/dev/null <<<"$got"; then
  pass "rw grants never write the shared git dir root, config or hooks"
else
  nope "rw grants include a forbidden write target: $got"
fi

got="$(agy_git_grants_json "$repo" rw)"
if [ "$got" = "[]" ]; then
  pass "main working tree needs no grants"
else
  nope "main working tree grants got=$got"
fi

mkdir -p "$tmp/plain"
got="$(agy_git_grants_json "$tmp/plain" rw)"
if [ "$got" = "[]" ]; then
  pass "non-repo dir needs no grants"
else
  nope "non-repo grants got=$got"
fi

# --- agy_user_allow_json -----------------------------------------------------
app="$HOME/.gemini/antigravity-cli"
got="$(agy_user_allow_json)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$got" = "[]" ]; then
  pass "absent settings.json yields an empty allow list"
else
  nope "absent settings.json rc=$rc got=$got"
fi

mkdir -p "$app"
printf '{"permissions":{"deny":["command(curl)"]}}\n' >"$app/settings.json"
got="$(agy_user_allow_json)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$got" = "[]" ]; then
  pass "settings.json without an allow list yields an empty allow list"
else
  nope "no-allow settings.json rc=$rc got=$got"
fi

printf '{"permissions":{"allow":["command(git log)","command(go test)"]}}\n' >"$app/settings.json"
got="$(agy_user_allow_json)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$got" = '["command(git log)","command(go test)"]' ]; then
  pass "settings.json allow list is read from ~/.gemini/antigravity-cli"
else
  nope "settings.json allow rc=$rc got=$got"
fi

printf '{"permissions":{"allow":' >"$app/settings.json"
got="$(agy_user_allow_json 2>"$tmp/err")"; rc=$?
if [ "$rc" -ne 0 ] && grep -q 'cannot read permissions.allow' "$tmp/err"; then
  pass "unparsable settings.json fails instead of dropping the user's allow list"
else
  nope "unparsable settings.json rc=$rc got=$got err=$(cat "$tmp/err")"
fi

printf '{"permissions":{"allow":"command(git log)"}}\n' >"$app/settings.json"
got="$(agy_user_allow_json 2>/dev/null)"; rc=$?
if [ "$rc" -ne 0 ]; then
  pass "non-array allow list fails"
else
  nope "non-array allow rc=$rc got=$got"
fi

custom="$tmp/custom-app"
mkdir -p "$custom"
printf '{"permissions":{"allow":["command(custom)"]}}\n' >"$custom/settings.json"
got="$(ANTIGRAVITY_APP_DATA_DIR="$custom" agy_user_allow_json)"; rc=$?
if [ "$rc" -eq 0 ] && [ "$got" = '["command(custom)"]' ]; then
  pass "ANTIGRAVITY_APP_DATA_DIR overrides the settings.json location"
else
  nope "ANTIGRAVITY_APP_DATA_DIR rc=$rc got=$got"
fi

# --- agy_settings_add_git_grants ---------------------------------------------
base="$(jq -cn --arg p "$wt" '{trustedWorkspaces: [$p]}')"
user='["command(git log)"]'
got="$(agy_settings_add_git_grants "$base" "$user" "$wt" rw)"
want="$(jq -cn --arg p "$wt" --argjson g "$want_rw" '{trustedWorkspaces: [$p], permissions: {allow: (["command(git log)"] + $g)}}')"
if [ "$got" = "$want" ]; then
  pass "linked worktree: user allow list is kept ahead of the grants, other keys untouched"
else
  nope "merge got=$got want=$want"
fi

in='{"permissions":{"allow":["command(x)"],"deny":["write_file(*)"]}}'
got="$(agy_settings_add_git_grants "$in" "$user" "$wt" ro)"
want="$(jq -cn --argjson g "$want_ro" '{permissions: {allow: (["command(git log)", "command(x)"] + $g), deny: ["write_file(*)"]}}')"
if [ "$got" = "$want" ]; then
  pass "existing allow and deny in the input settings are preserved"
else
  nope "merge with existing allow/deny got=$got want=$want"
fi

got="$(agy_settings_add_git_grants "$base" "$user" "$repo" rw)"
if [ "$got" = "$base" ]; then
  pass "main working tree: settings unchanged (no allow list replacement)"
else
  nope "main tree settings got=$got want=$base"
fi

exit "$fail"
