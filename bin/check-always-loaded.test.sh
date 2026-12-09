#!/usr/bin/env bash
# Self-test for check-always-loaded.sh against throwaway fixture trees.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$HERE/check-always-loaded.sh"
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
fixture() { # fixture <name> — a passing tree
  local d="$tmp/$1"; mkdir -p "$d/rules"
  printf '# claude\nshort\n' >"$d/CLAUDE.md"
  printf -- '---\ndescription: x\npaths:\n  - "**/*.ts"\n---\nbody\n' >"$d/rules/a.md"
  echo "$d"
}

d="$(fixture good)"
bash "$SCRIPT" "$d" >/dev/null && ok "passing tree passes" || bad "passing tree failed"

d="$(fixture big)"; head -c 20000 /dev/zero | tr '\0' 'x' >>"$d/CLAUDE.md"
bash "$SCRIPT" "$d" >/dev/null && bad "oversized CLAUDE.md passed" || ok "oversized CLAUDE.md fails"

d="$(fixture lines)"; yes line | head -200 >>"$d/CLAUDE.md"
bash "$SCRIPT" "$d" >/dev/null && bad "200-line CLAUDE.md passed" || ok "too many lines fails"

d="$(fixture nopaths)"; printf -- '---\ndescription: x\n---\nbody\n' >"$d/rules/b.md"
bash "$SCRIPT" "$d" >/dev/null && bad "rule without paths passed" || ok "rule without paths fails"

d="$(fixture emptypaths)"; printf -- '---\ndescription: x\npaths:\n---\nbody\n' >"$d/rules/c.md"
bash "$SCRIPT" "$d" >/dev/null && bad "rule with empty paths passed" || ok "rule with empty paths fails"

d="$(fixture narration)"; echo 'This used to be a separate check.' >>"$d/rules/a.md"
bash "$SCRIPT" "$d" >/dev/null && bad "narrated history passed" || ok "narrated history fails"

# The real tree must pass: the gate is vacuous if it only ever sees fixtures.
bash "$SCRIPT" "$HERE/.." >/dev/null && ok "real tree passes" || bad "real tree fails"

[ "$fail" = 0 ] && echo "check-always-loaded.test: all passed" || echo "check-always-loaded.test: FAILURES"
exit "$fail"
