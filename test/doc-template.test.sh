#!/usr/bin/env bash
# Tests for bin/doc-template.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert

repo="$(cd "$here/.." && pwd)"
sut="$repo/bin/doc-template"
tpl_dir="$repo/docs/templates"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

pass() { echo "ok: $1"; }
nope() { echo "FAIL: $1"; fail=1; }

err="$tmp/stderr.txt"

# --- 1. --list reflects the files in docs/templates/ --------------------------
expected="$(for f in "$tpl_dir"/*.md; do basename "$f" .md; done)"
got="$("$sut" --list 2>"$err")"; rc=$?
if [ "$rc" -eq 0 ] && [ -n "$expected" ] && [ "$got" = "$expected" ]; then
  pass "--list prints the basenames of docs/templates/*.md"
else
  nope "--list prints the basenames of docs/templates/*.md (rc=$rc got=[$got] expected=[$expected])"
fi

# --- 2. copy each role, byte-identical, from any cwd ------------------------------
mkdir -p "$tmp/target/docs"
all_ok=1
for role in $expected; do
  dest="$tmp/target/docs/$role-copy.md"
  if ! (cd "$tmp/target" && "$sut" "$role" "$dest") 2>"$err" || ! cmp -s "$tpl_dir/$role.md" "$dest"; then
    all_ok=0; echo "  role=$role err=$(cat "$err")"
  fi
done
if [ "$all_ok" -eq 1 ]; then
  pass "each role is copied byte-identical to the given path"
else
  nope "each role is copied byte-identical to the given path"
fi

# A relative destination is taken relative to cwd.
first="$(printf '%s\n' "$expected" | head -n1)"
if (cd "$tmp/target" && "$sut" "$first" rel.md) 2>"$err" && cmp -s "$tpl_dir/$first.md" "$tmp/target/rel.md"; then
  pass "relative path is resolved against cwd"
else
  nope "relative path is resolved against cwd (err=$(cat "$err"))"
fi

# --- 3. source is the dotrc checkout, not cwd or the target repo -----------------
# A decoy docs/templates/ in cwd must be ignored.
mkdir -p "$tmp/decoy/docs/templates"
echo "DECOY" >"$tmp/decoy/docs/templates/$first.md"
echo "DECOY" >"$tmp/decoy/docs/templates/decoyrole.md"
if (cd "$tmp/decoy" && "$sut" "$first" out.md) 2>"$err" && cmp -s "$tpl_dir/$first.md" "$tmp/decoy/out.md"; then
  pass "templates in cwd's docs/templates/ are ignored"
else
  nope "templates in cwd's docs/templates/ are ignored"
fi
if ! (cd "$tmp/decoy" && "$sut" decoyrole out2.md) 2>/dev/null; then
  pass "roles defined only in cwd are unknown"
else
  nope "roles defined only in cwd are unknown"
fi

# Invoked through a symlink (as from PATH), the source still resolves.
ln -s "$sut" "$tmp/linked-doc-template"
if "$tmp/linked-doc-template" "$first" "$tmp/via-link.md" 2>"$err" && cmp -s "$tpl_dir/$first.md" "$tmp/via-link.md"; then
  pass "invoked via a symlink, templates resolve from the real checkout"
else
  nope "invoked via a symlink, templates resolve from the real checkout (err=$(cat "$err"))"
fi

# --- 4. never overwrite ------------------------------------------------------------
echo "keep me" >"$tmp/existing.md"
"$sut" "$first" "$tmp/existing.md" >/dev/null 2>"$err"; rc=$?
if [ "$rc" -eq 2 ] && [ "$(cat "$tmp/existing.md")" = "keep me" ] && [ -s "$err" ]; then
  pass "existing file is not overwritten (exit 2)"
else
  nope "existing file is not overwritten (exit 2) (rc=$rc)"
fi

ln -s "$tmp/nowhere" "$tmp/dangling.md"
"$sut" "$first" "$tmp/dangling.md" >/dev/null 2>"$err"; rc=$?
if [ "$rc" -eq 2 ] && [ ! -e "$tmp/nowhere" ]; then
  pass "dangling symlink is not written through (exit 2)"
else
  nope "dangling symlink is not written through (exit 2) (rc=$rc)"
fi

"$sut" "$first" "$tmp/no/such/dir/x.md" >/dev/null 2>"$err"; rc=$?
if [ "$rc" -eq 2 ] && [ ! -e "$tmp/no" ]; then
  pass "missing parent directory is an error and is not created (exit 2)"
else
  nope "missing parent directory is an error and is not created (exit 2) (rc=$rc)"
fi

# --- 5. argument errors --------------------------------------------------------------
check_usage_error() {
  local desc="$1"; shift
  local rc=0
  (cd "$tmp" && "$sut" "$@") >/dev/null 2>"$err" || rc=$?
  if [ "$rc" -eq 1 ] && [ -s "$err" ]; then
    pass "$desc exits 1 with a diagnostic"
  else
    nope "$desc exits 1 with a diagnostic (rc=$rc)"
  fi
}
check_usage_error "no arguments"
check_usage_error "role only" "$first"
check_usage_error "extra argument" "$first" "$tmp/extra.md" more
check_usage_error "unknown role" no-such-role "$tmp/unknown.md"
check_usage_error "role with path traversal" "../templates/$first" "$tmp/trav.md"
check_usage_error "role with .md suffix" "$first.md" "$tmp/suffix.md"
check_usage_error "unknown option" --bogus
check_usage_error "--list with extra argument" --list x
if [ ! -e "$tmp/extra.md" ] && [ ! -e "$tmp/unknown.md" ] && [ ! -e "$tmp/trav.md" ] && [ ! -e "$tmp/suffix.md" ]; then
  pass "usage errors write nothing"
else
  nope "usage errors write nothing"
fi

help_out="$("$sut" --help 2>"$err")"; rc_help=$?
help_short="$("$sut" -h 2>"$err")"; rc_h=$?
if [ "$rc_help" -eq 0 ] && [ "$rc_h" -eq 0 ] && [ "$help_out" = "$help_short" ] \
   && [[ "$help_out" == *"usage: doc-template"* ]]; then
  pass "-h and --help exit 0 with usage on stdout"
else
  nope "-h and --help exit 0 with usage on stdout"
fi

# --- 6. missing template directory ---------------------------------------------------
# A copy of the script in a tree without docs/templates/ reports exit 3.
mkdir -p "$tmp/bare/bin"
cp "$sut" "$tmp/bare/bin/doc-template"
"$tmp/bare/bin/doc-template" "$first" "$tmp/bare-out.md" >/dev/null 2>"$err"; rc=$?
"$tmp/bare/bin/doc-template" --list >/dev/null 2>/dev/null; rc_list=$?
if [ "$rc" -eq 3 ] && [ "$rc_list" -eq 3 ] && [ ! -e "$tmp/bare-out.md" ]; then
  pass "missing docs/templates/ exits 3"
else
  nope "missing docs/templates/ exits 3 (rc=$rc list=$rc_list)"
fi

exit "$fail"
