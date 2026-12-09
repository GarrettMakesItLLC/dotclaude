#!/usr/bin/env bash
# check-always-loaded — keeps the always-loaded instruction text small and the
# path-scoped rules actually scoped. Run from a dotclaude checkout (or pass the
# root as $1). Exits 1 listing every violation.
#
#   CLAUDE.md          <= CLAUDE_MAX_BYTES (19000) bytes and CLAUDE_MAX_LINES (150) lines
#   rules/*.md         each has a non-empty `paths:` frontmatter list, so none loads at launch
#   rules/*.md, CLAUDE.md  no incident narration ("used to be", "once exhausted")
set -uo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
MAX_BYTES="${CLAUDE_MAX_BYTES:-19000}"
MAX_LINES="${CLAUDE_MAX_LINES:-150}"
fail=0
bad() { echo "✗ $*"; fail=1; }

bytes="$(wc -c <"$ROOT/CLAUDE.md")"
lines="$(wc -l <"$ROOT/CLAUDE.md")"
[ "$bytes" -le "$MAX_BYTES" ] || bad "CLAUDE.md is $bytes bytes (budget $MAX_BYTES) — move procedure into a skill or a paths-scoped rule"
[ "$lines" -le "$MAX_LINES" ] || bad "CLAUDE.md is $lines lines (budget $MAX_LINES)"

for f in "$ROOT"/rules/*.md; do
  [ -e "$f" ] || continue
  n="$(awk '/^---$/{c++; next} c==1 && /^paths:/{p=1; next} c==1 && p && /^  - /{k++} END{print k+0}' "$f")"
  [ "$n" -gt 0 ] || bad "${f#"$ROOT"/} has no \`paths:\` entries — it would load on every session"
done

narr="$(grep -n -i -E "used to be|once exhausted|, once,|[Ii]t was once" "$ROOT"/CLAUDE.md "$ROOT"/rules/*.md 2>/dev/null | cut -c1-200)"
[ -z "$narr" ] || bad "narrated history (state the constraint, not the incident):
$narr"

[ "$fail" = 0 ] && echo "✓ always-loaded config within budget ($bytes B, $lines lines; every rule path-scoped)"
exit "$fail"
