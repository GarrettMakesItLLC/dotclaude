#!/usr/bin/env bash
# Self-test for hygiene-audit.sh against a throwaway HOME and repo.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HA="$HERE/hygiene-audit.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }
export HOME="$TMP/home"; mkdir -p "$HOME/.claude/hooks" "$HOME/.npm/_cacache"
R="$TMP/r"; git init -q -b main "$R"; mkdir -p "$R/.claude"
export CLAUDE_SETTINGS="$HOME/.claude/settings.json"
echo '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"\"$HOME\"/.claude/hooks/present.sh"}]}]}}' > "$CLAUDE_SETTINGS"
: > "$HOME/.claude/hooks/present.sh"
echo '{}' > "$R/.claude/repo.json"

OUT="$("$HA" --dir "$R" 2>&1)"; RC=$?
[ "$RC" = 0 ] && grep -q 'hygiene: clean' <<<"$OUT" && ok "a tidy box reports clean" || bad "clean: rc=$RC $OUT"

dd if=/dev/zero of="$HOME/.npm/_cacache/blob" bs=1M count=3 2>/dev/null
OUT="$(HYGIENE_CACHE_WARN_MB=2 "$HA" --dir "$R" 2>&1)"
grep -q '_cacache is [0-9]* MB' <<<"$OUT" && ok "an oversized cache is flagged with its size" || bad "cache: $OUT"
OUT="$("$HA" --dir "$R" 2>&1)"; grep -q 'clean' <<<"$OUT" && ok "under the threshold is not flagged" || bad "threshold: $OUT"

echo '{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"\"$HOME\"/.claude/hooks/gone.sh"}]}]}}' > "$CLAUDE_SETTINGS"
OUT="$("$HA" --dir "$R" 2>&1)"
grep -q 'missing file: .*gone.sh' <<<"$OUT" && ok "a settings hook naming a missing file is flagged" || bad "hook: $OUT"

echo '{"hooks":{}}' > "$CLAUDE_SETTINGS"
KEY="zz${RANDOM}Unread"
printf '{"%s":1}\n' "$KEY" > "$R/.claude/repo.json"
OUT="$("$HA" --dir "$R" 2>&1)"
grep -q "key '$KEY'" <<<"$OUT" && ok "a repo.json key no script reads is flagged" || bad "key: $OUT"

git -C "$R" config branch.x.remote ghost
OUT="$("$HA" --dir "$R" 2>&1)"
grep -q "remote 'ghost'" <<<"$OUT" && ok "branch config naming a missing remote is flagged" || bad "remote: $OUT"

GIT_COMMITTER_DATE="2020-01-01T00:00:00" git -C "$R" -c user.email=t@t -c user.name=t commit -q --allow-empty -m old
git -C "$R" branch salvage/old
OUT="$("$HA" --dir "$R" 2>&1)"
grep -q 'salvage/old is older than' <<<"$OUT" && ok "an old salvage ref is flagged" || bad "salvage: $OUT"
[ -d "$R/.git/refs/heads/salvage" ] && ok "report-only: nothing was deleted" || bad "salvage ref was removed"
"$HA" --bogus >/dev/null 2>&1; [ "$?" = 1 ] && ok "unknown option rejected" || bad "accepted --bogus"
exit "$fail"
