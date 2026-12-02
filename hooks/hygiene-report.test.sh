#!/usr/bin/env bash
# Self-test for hygiene-report.sh: silent when tidy, a SessionStart envelope when not.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOOK="$HERE/hygiene-report.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

git init -q --bare "$TMP/o.git"; git init -q -b main "$TMP/w"
G() { git -C "$TMP/w" -c user.email=t@t -c user.name=t "$@"; }
G remote add origin "$TMP/o.git"; echo 1 > "$TMP/w/a"; G add a; G commit -qm base; G push -q origin main; G fetch -q origin
for i in 1 2 3; do
  G checkout -q -b "b$i" main; echo "$i" > "$TMP/w/f$i"; G add "f$i"; G commit -qm "b$i"; G push -q -u origin "b$i"; G checkout -q main
  git -C "$TMP/w" push -q origin --delete "b$i"
done
G fetch -q --prune origin

out="$(CLAUDE_PROJECT_DIR="$TMP/w" "$HOOK")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "silent below the threshold" || bad "rc=$rc out=$out"
out="$(CLAUDE_PROJECT_DIR="$TMP/w" BRANCH_REAP_WARN_GONE=2 "$HOOK")"; rc=$?
[ "$rc" = 0 ] && python3 -c '
import json,sys; d=json.loads(sys.argv[1]); h=d["hookSpecificOutput"]
assert h["hookEventName"]=="SessionStart" and "3 local branches whose remote is gone" in h["additionalContext"], d' "$out" \
  && ok "a SessionStart envelope naming the gone-branch count over the threshold" || bad "rc=$rc out=$out"
out="$(CLAUDE_PROJECT_DIR="$TMP" "$HOOK")"; rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "outside a repo: silent, exit 0" || bad "non-repo rc=$rc out=$out"
exit "$fail"
