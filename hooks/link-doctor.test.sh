#!/usr/bin/env bash
# Self-test for link-doctor.sh. Points the hook at a throwaway HOME so the real
# ~/.claude is never touched, and asserts (a) it exits 0 in every case, (b) it is
# silent when links are healthy, and (c) it names the broken ones when they are
# not. Run locally or in CI:
#   bash hooks/link-doctor.test.sh
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$HERE/link-doctor.sh"
fail=0

# The doctor judges a copy of the tree under test, not a live checkout: a
# checkout carries state this test did not set up (a stale mcp/github/dist), and
# bootstrap.sh redirects a linked worktree to the main checkout's copy. The copy
# is not a git repo and has no node_modules, so neither applies.
REPO="$(mktemp -d)"
trap 'rm -rf "$REPO"' EXIT
(
  cd "$HERE/.." \
    && git ls-files -z -co --exclude-standard | xargs -0 cp -P --parents -t "$REPO"
) || { echo "FAIL: could not copy the tree under test"; exit 1; }

# Everything bootstrap links whole, read from bootstrap.sh itself — a hardcoded
# copy here leaves the fixture reporting drift the moment a shared file or
# directory is added, which reads as a failure of the case under test.
shared_names() {
  awk '/^SHARED_(FILES|DIRS)=\(/ {inside = 1; next} inside && /^\)/ {inside = 0} inside' \
    "$REPO/bootstrap.sh" | sed -n 's/^[[:space:]]*"\([^"]*\)".*/\1/p'
}

# A fake HOME whose ~/.claude is linked to the fixture repo, minus whatever the
# caller asks to leave unlinked.
make_home() {
  local skip="${1:-}" h name
  h="$(mktemp -d)"
  mkdir -p "$h/.claude/skills"
  for name in $(shared_names); do
    [ -e "$REPO/$name" ] || continue
    ln -s "$REPO/$name" "$h/.claude/$name"
  done
  for name in "$REPO"/skills/*; do
    [ -d "$name" ] || continue
    [ "$(basename "$name")" = "$skip" ] && continue
    ln -s "$name" "$h/.claude/skills/$(basename "$name")"
  done
  printf '%s' "$h"
}

run() { HOME="$1" "$HOOK" 2>/dev/null; }

# --- healthy: silent, exit 0 ---
h="$(make_home)"
out="$(run "$h")"; code=$?
[ "$code" = 0 ] || { echo "FAIL: must exit 0 when healthy, got $code"; fail=1; }
[ -z "$out" ] || { echo "FAIL: must stay silent when healthy, got: $out"; fail=1; }
rm -rf "$h"

# --- drift: reports the unlinked skill and the fix command, still exit 0 ---
skill="$(basename "$(find "$REPO/skills" -mindepth 1 -maxdepth 1 -type d | head -1)")"
h="$(make_home "$skill")"
out="$(run "$h")"; code=$?
[ "$code" = 0 ] || { echo "FAIL: must exit 0 on drift, got $code"; fail=1; }
grep -q "skills/$skill" <<<"$out" \
  || { echo "FAIL: drift report should name skills/$skill, got: $out"; fail=1; }
grep -q 'bootstrap.sh' <<<"$out" \
  || { echo "FAIL: drift report should carry the fix command"; fail=1; }
grep -q '"hookEventName": "SessionStart"' <<<"$out" \
  || { echo "FAIL: output should be a SessionStart hook payload"; fail=1; }
# The ✓ lines are noise and must not be forwarded.
grep -q '✓' <<<"$out" \
  && { echo "FAIL: healthy links should not appear in the drift report"; fail=1; }
rm -rf "$h"

# --- stale MCP build: reported ---
h="$(make_home)"
mkdir -p "$REPO/mcp/github/node_modules" "$REPO/mcp/github/dist"
touch -d '2000-01-01' "$REPO/mcp/github/dist/index.js"
out="$(run "$h")"; code=$?
[ "$code" = 0 ] || { echo "FAIL: must exit 0 on a stale build, got $code"; fail=1; }
grep -q 'mcp/github/dist' <<<"$out" \
  || { echo "FAIL: a stale mcp/github build should be reported, got: $out"; fail=1; }
rm -rf "$h" "$REPO/mcp/github/node_modules" "$REPO/mcp/github/dist"

# --- no repo reachable: silent, exit 0 (never blocks a session start) ---
h="$(mktemp -d)"
out="$(run "$h")"; code=$?
[ "$code" = 0 ] || { echo "FAIL: must exit 0 with no repo, got $code"; fail=1; }
[ -z "$out" ] || { echo "FAIL: must stay silent with no repo, got: $out"; fail=1; }
rm -rf "$h"

if [ "$fail" = 0 ]; then
  echo "link-doctor: all cases passed"
fi
exit "$fail"
