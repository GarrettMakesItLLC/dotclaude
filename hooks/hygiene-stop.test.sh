#!/usr/bin/env bash
# Self-test for hygiene-stop.sh.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$HERE/hygiene-stop.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export DOTCLAUDE_HYGIENE_STATE_DIR="$TMP/state"
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }
git init -q --bare "$TMP/o.git"; git init -q -b main "$TMP/w"; W="$TMP/w"
G() { git -C "$W" -c user.email=t@t -c user.name=t "$@"; }
G remote add origin "$TMP/o.git"; echo 1 > "$W/a"; G add a; G commit -qm base; G push -q -u origin main
payload() { printf '{"session_id":"%s","cwd":"%s","stop_hook_active":%s}' "$1" "$2" "${3:-false}"; }

out="$(payload s1 "$W" | "$HOOK")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "clean checkout: silent" || bad "clean: rc=$rc $out"

echo x > "$W/dirty"
out="$(payload s2 "$W" | "$HOOK")"
python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["decision"]=="block" and "uncommitted" in d["reason"], d' "$out" \
  && ok "dirty tree: blocks once with the item named" || bad "dirty: $out"
out="$(payload s2 "$W" | "$HOOK")"
[ -z "$out" ] && ok "second Stop in the same session passes" || bad "repeated: $out"
out="$(payload s3 "$W" true | "$HOOK")"
[ -z "$out" ] && ok "stop_hook_active always passes" || bad "active: $out"
rm "$W/dirty"

G checkout -q -b feat; echo y > "$W/b"; G add b; G commit -qm feat
out="$(payload s4 "$W" | "$HOOK")"
grep -q 'not pushed' <<<"$out" && ok "unpushed commits are named" || bad "unpushed: $out"
G checkout -q main

G branch -q merged main
out="$(payload s5 "$W" | "$HOOK")"
grep -q 'already on' <<<"$out" && ok "branches already on the trunk are named" || bad "merged: $out"

out="$(payload s6 "$TMP" | "$HOOK")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "not a repo: silent" || bad "nonrepo: rc=$rc $out"
out="$(printf 'garbage' | "$HOOK")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "malformed input: silent" || bad "garbage: rc=$rc $out"
exit "$fail"
