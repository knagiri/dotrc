#!/usr/bin/env bash
# Functional tests for bin/gh-issue-read. A gh stub records its argv (one
# element per bracketed line), so we can assert what reaches gh and that a
# refused call never does. No test framework; run with bash.
set -u

here="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=test/lib/sandbox.sh
. "$here/lib/sandbox.sh"
sandbox_assert
# shellcheck source=test/lib/mutate.sh
. "$here/lib/mutate.sh"
cd "$here/.." || exit 1
bindir="$here/../bin"
fail=0

tmp="$(mktemp -d)"
trap 'sandbox_cleanup; rm -rf "$tmp"' EXIT

stubdir="$tmp/stub"; mkdir -p "$stubdir"
cat >"$stubdir/gh" <<'STUB'
#!/usr/bin/env bash
printf '[%s]\n' "$@" >>"$GH_ARGS_FILE"
case "$1 ${2:-}" in
  "repo view")
    # The privacy check (bin/lib/issue-repo.sh): what its --jq prints.
    [ -z "${GH_EXIT_REPO:-}" ] || { echo "gh stub: forced failure" >&2; exit "$GH_EXIT_REPO"; }
    echo "${GH_PRIVATE-true}" ;;
  "issue view"|"issue list")
    echo "stub output"
    exit "${GH_EXIT_ISSUE:-0}" ;;
esac
exit 0
STUB
chmod +x "$stubdir/gh"

# Stands in for `mise exec -C <dir> -- <cmd> [args...]` (bin/lib/gh-mise.sh).
cat >"$stubdir/mise" <<'STUB'
#!/usr/bin/env bash
[ -z "${MISE_ARGS_FILE:-}" ] || printf '[mise:%s]\n' "$@" "MISE_ENV=${MISE_ENV:-}" >>"$MISE_ARGS_FILE"
dir=""
while [ $# -gt 0 ]; do
  case "$1" in
    -C) dir="$2"; shift 2 ;;
    --) shift; break ;;
    *)  shift ;;
  esac
done
cd "${dir:-.}" && exec "$@"
STUB
chmod +x "$stubdir/mise"

if [ "$(PATH="$stubdir:$PATH" command -v gh)" != "$stubdir/gh" ] \
  || [ "$(PATH="$stubdir:$PATH" command -v mise)" != "$stubdir/mise" ]; then
  echo "FAIL: stub gh/mise do not shadow the real ones"; exit 1
fi

issue_repo=example-owner/example-issues
export ISSUE_REPO="$issue_repo"

run_in() {  # run_in <bindir> <args...>; fresh argv log, sets $rc
  : >"$tmp/args"
  env GH_ARGS_FILE="$tmp/args" PATH="$stubdir:$PATH" \
    "$1/gh-issue-read" "${@:2}" >"$tmp/out" 2>"$tmp/err"
  rc=$?
}
run() { run_in "$bindir" "$@"; }
# The argv of the `issue` call, one element per line (empty if none was made).
issue_call() { sed -n '/^\[issue\]$/,$p' "$tmp/args"; }

# --- pass-through -------------------------------------------------------------
run view 12 --json number,title,body --jq .title
want=$'[issue]\n[view]\n[-R]\n['"$issue_repo"$']\n[12]\n[--json]\n[number,title,body]\n[--jq]\n[.title]'
if [ "$rc" -eq 0 ] && [ "$(issue_call)" = "$want" ] && grep -qxF 'stub output' "$tmp/out"; then
  echo "ok: view passes its flags to gh issue view -R <issue repo>"
else echo "FAIL: view rc=$rc args=$(tr '\n' ' ' <"$tmp/args") err=$(cat "$tmp/err")"; fail=1; fi

run list --label observation --state all --search "created:>=2026-01-01" --limit 200 --json number
want=$'[issue]\n[list]\n[-R]\n['"$issue_repo"$']\n[--label]\n[observation]\n[--state]\n[all]\n[--search]\n[created:>=2026-01-01]\n[--limit]\n[200]\n[--json]\n[number]'
if [ "$rc" -eq 0 ] && [ "$(issue_call)" = "$want" ]; then
  echo "ok: list passes its flags to gh issue list -R <issue repo>"
else echo "FAIL: list rc=$rc args=$(tr '\n' ' ' <"$tmp/args")"; fail=1; fi

# Positive cases: the forms the consumers use are not refused and reach gh.
pos_ok=1
for c in \
  "view 5 --json title,body,labels,subIssues" \
  "view 5 --json number,title,body,parent,subIssues" \
  'list --search created:>=2026-01-01' \
  "list -L 200" "list -L200" "list --jq .[].number" \
  "list --label group --state all --limit 200 --json number,title,body,state,closedAt"; do
  # shellcheck disable=SC2086
  run $c
  if [ "$rc" -ne 0 ] || ! grep -qxF '[issue]' "$tmp/args"; then
    echo "  consumer form refused: $c (rc=$rc err=$(cat "$tmp/err"))"; pos_ok=0
  fi
done
if [ "$pos_ok" -eq 1 ]; then echo "ok: the forms the consumers use reach gh"
else echo "FAIL: consumer forms"; fail=1; fi

# The issue call goes through `mise exec -C <repo root> --` with MISE_ENV=gh.
# MISE_ENV is unset for the caller so the stub records only what gh_mise sets.
viamise() {  # viamise <bindir>; 0 iff the issue call is run by mise with MISE_ENV=gh
  : >"$tmp/args"; : >"$tmp/mise-args"
  env -u MISE_ENV MISE_ARGS_FILE="$tmp/mise-args" GH_ARGS_FILE="$tmp/args" PATH="$stubdir:$PATH" \
    "$1/gh-issue-read" view 3 >/dev/null 2>&1 || return 1
  local root; root="$(cd "$bindir/.." && pwd -P)"
  grep -qxF '[mise:MISE_ENV=gh]' "$tmp/mise-args" \
    && grep -qxF '[mise:exec]' "$tmp/mise-args" \
    && grep -qxF '[mise:-C]' "$tmp/mise-args" \
    && grep -qxF "[mise:$root]" "$tmp/mise-args" \
    && grep -qxF '[mise:--]' "$tmp/mise-args" \
    && grep -qxF '[mise:gh]' "$tmp/mise-args" \
    && grep -qxF '[issue]' "$tmp/args"
}
if viamise "$bindir"; then
  echo "ok: the issue read goes through mise exec -C <repo root> with MISE_ENV=gh"
else echo "FAIL: via mise mise-args=$(cat "$tmp/mise-args")"; fail=1; fi
bare="$tmp/mut-bare"; rm -rf "$bare"; mkdir -p "$bare"; cp -a "$bindir/." "$bare/"
sed 's/^gh_mise issue /gh issue /' "$bindir/gh-issue-read" >"$bare/gh-issue-read"
if cmp -s "$bindir/gh-issue-read" "$bare/gh-issue-read"; then
  echo "FAIL: the bare-gh mutant is identical; the check above is a no-op"; fail=1
elif ! viamise "$bare"; then
  echo "ok: a bare gh issue call is caught (the via-mise case is discriminating)"
else echo "FAIL: bare-gh mutant still passed"; fail=1; fi
nogh="$tmp/mut-noenv"; rm -rf "$nogh"; mkdir -p "$nogh"; cp -a "$bindir/." "$nogh/"
sed 's/MISE_ENV=gh mise exec/mise exec/' "$bindir/lib/gh-mise.sh" >"$nogh/lib/gh-mise.sh"
if cmp -s "$bindir/lib/gh-mise.sh" "$nogh/lib/gh-mise.sh"; then
  echo "FAIL: the no-MISE_ENV mutant is identical; the check above is a no-op"; fail=1
elif ! viamise "$nogh"; then
  echo "ok: dropping MISE_ENV=gh from gh_mise is caught"
else echo "FAIL: no-MISE_ENV mutant still passed"; fail=1; fi

# --help forms exit 0 without calling gh.
for c in "-h" "--help" "view --help" "view -h"; do
  # shellcheck disable=SC2086
  run $c
  if [ "$rc" -eq 0 ] && [ ! -s "$tmp/args" ]; then echo "ok: '$c' prints usage, exit 0, no gh call"
  else echo "FAIL: '$c' rc=$rc args=$(tr '\n' ' ' <"$tmp/args")"; fail=1; fi
done

# GH_REPO is not what picks the repo: -R is always given (gh lets -R win).
: >"$tmp/args"
env GH_REPO=other-owner/other-repo GH_ARGS_FILE="$tmp/args" PATH="$stubdir:$PATH" \
  "$bindir/gh-issue-read" list >/dev/null 2>&1
if grep -A1 -xF '[-R]' "$tmp/args" | grep -qxF "[$issue_repo]"; then
  echo "ok: with GH_REPO set, the issue repo is still named with -R"
else echo "FAIL: GH_REPO args=$(tr '\n' ' ' <"$tmp/args")"; fail=1; fi

# gh's exit code comes back unchanged.
: >"$tmp/args"
env GH_EXIT_ISSUE=4 GH_ARGS_FILE="$tmp/args" PATH="$stubdir:$PATH" \
  "$bindir/gh-issue-read" view 3 >/dev/null 2>&1
rc=$?
if [ "$rc" -eq 4 ]; then echo "ok: gh's exit code is passed through"
else echo "FAIL: gh exit passthrough rc=$rc"; fail=1; fi

# --- refusals -----------------------------------------------------------------
# refusals <bindir>; 0 iff every bad call exits 1 with no gh call at all.
refusals() {
  local bad=0 c
  local -a cases=(
    "list -R other/repo" "list --repo other/repo" "list --repo=other/repo" "list -Rother/repo"
    "view 3 -R other/repo" "view 3 --repo=other/repo"
    "view 3 -w" "view 3 --web" "list --web=true" "list -w"
    "view 3 -cRother/repo" "view 3 -cw"
    "edit 3" "close 3" "create" "comment 3" "repo"
    "view" "view abc" "view https://github.com/o/r/issues/3" "view --json title 3"
  )
  for c in "${cases[@]}"; do
    # shellcheck disable=SC2086
    run_in "$1" $c
    if [ "$rc" -ne 1 ] || [ -s "$tmp/args" ]; then
      echo "  refused case got through: $c (rc=$rc args=$(tr '\n' ' ' <"$tmp/args"))"
      bad=1
    fi
  done
  run_in "$1"
  { [ "$rc" -eq 1 ] && [ ! -s "$tmp/args" ]; } || { echo "  no-argument case got through"; bad=1; }
  return "$bad"
}
if refusals "$bindir"; then
  echo "ok: repo-changing flags, --web, other subcommands and bad <N> exit 1 without calling gh"
else echo "FAIL: refusals"; fail=1; fi

# Discrimination (evidence-over-guesswork §4): drop each refusal in turn; the
# set above must then let something through.
mutate() {  # mutate <name> <sed expr>; 0 iff refusals no longer hold
  local m="$tmp/mut-$1"
  rm -rf "$m"; mkdir -p "$m"; cp -a "$bindir/." "$m/"
  # mutate_file (test/lib/mutate.sh): a failed, empty or no-op mutant FAILs
  mutate_file "$bindir/gh-issue-read" "$m/gh-issue-read" "$2" \
    || { echo "FAIL: mutant $1: $mutate_err"; fail=1; return 1; }
  ! refusals "$m" >/dev/null
}
for spec in \
  "long|s/--repo|--repo=\*|--web|--web=\*) die/--__never__) die/" \
  "short|/refuse-short@dotrc\$/d" \
  "subcommand|s/^  \*) die \"unknown subcommand/  *) : \"unknown subcommand/" \
  "number|s/\[\[ \"\$1\" =~ ^\[0-9\]+\$ \]\] || die/true || die/"; do
  name="${spec%%|*}"; expr="${spec#*|}"
  if mutate "$name" "$expr"; then
    echo "ok: without the $name check a bad call reaches gh (the refusal cases are discriminating)"
  else echo "FAIL: $name mutant still refused everything"; fail=1; fi
done

# --- issue repo failures --------------------------------------------------------
# Not configured: ISSUE_REPO absent and no config file in the sandbox HOME.
: >"$tmp/args"
env -u ISSUE_REPO GH_ARGS_FILE="$tmp/args" PATH="$stubdir:$PATH" \
  "$bindir/gh-issue-read" view 3 >/dev/null 2>"$tmp/err"
rc=$?
if [ "$rc" -eq 3 ] && [ ! -s "$tmp/args" ]; then
  echo "ok: with no issue repo configured it exits 3 without calling gh"
else echo "FAIL: unconfigured rc=$rc args=$(tr '\n' ' ' <"$tmp/args")"; fail=1; fi

not_private_stops() {  # not_private_stops <bindir>; 0 iff every case exits 5 with no issue call
  local bad=0 v c
  for v in GH_PRIVATE=false GH_EXIT_REPO=1 GH_PRIVATE=maybe GH_PRIVATE=; do
    for c in "view 3" "list"; do
      : >"$tmp/args"
      # shellcheck disable=SC2086
      env "$v" GH_ARGS_FILE="$tmp/args" PATH="$stubdir:$PATH" \
        "$1/gh-issue-read" $c >/dev/null 2>"$tmp/err"
      rc=$?
      { [ "$rc" -eq 5 ] && ! grep -qxF '[issue]' "$tmp/args"; } || bad=1
    done
  done
  return "$bad"
}
if not_private_stops "$bindir"; then
  echo "ok: a public or unverifiable issue repo exits 5 before any issue is read"
else echo "FAIL: not private rc=$rc args=$(tr '\n' ' ' <"$tmp/args")"; fail=1; fi
privmut="$tmp/privmut"; rm -rf "$privmut"; mkdir -p "$privmut"; cp -a "$bindir/." "$privmut/"
sed '/private-check@dotrc$/d' "$bindir/gh-issue-read" >"$privmut/gh-issue-read"
if cmp -s "$bindir/gh-issue-read" "$privmut/gh-issue-read"; then
  echo "FAIL: the no-check mutant is identical; the check below is a no-op"; fail=1
fi
if ! not_private_stops "$privmut"; then
  echo "ok: without the privacy check a public issue repo is read (the exit-5 cases are discriminating)"
else echo "FAIL: no-check mutant still stopped everything"; fail=1; fi

exit "$fail"
