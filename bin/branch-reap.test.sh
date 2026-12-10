#!/usr/bin/env bash
# Self-test for branch-reap.sh against a real throwaway repo + bare origin.
#   bash bin/branch-reap.test.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BR="$HERE/branch-reap.sh"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail=0
# No network: only the merged-PR cases below provide an answering `gh`.
mkdir -p "$TMP/nogh"; printf '#!/bin/sh\nexit 1\n' >"$TMP/nogh/gh"; chmod +x "$TMP/nogh/gh"
export PATH="$TMP/nogh:$PATH"
ok()  { echo "  ok: $1"; }
bad() { echo "  FAIL: $1"; fail=1; }

git init -q --bare "$TMP/origin.git"
git init -q -b main "$TMP/w"; W="$TMP/w"
G() { git -C "$W" -c user.email=t@t -c user.name=t "$@"; }
G remote add origin "$TMP/origin.git"
echo 1 > "$W/a"; G add a; G commit -qm base; G push -q origin main
G fetch -q origin; G branch -q --set-upstream-to=origin/main main

mkbranch() {  # mkbranch <name> <file> : a branch with one commit, pushed, upstream set
  G checkout -q -b "$1" main; echo "$1" > "$W/$2"; G add "$2"; G commit -qm "$1"
  G push -q -u origin "$1"; G checkout -q main
}
mkbranch landed f1     # squash-merged into main (same content, new sha), remote deleted
mkbranch unmerged f2   # remote deleted, work never reached main
mkbranch live f3       # remote still exists
mkbranch wt f4         # remote deleted, checked out in a worktree
G checkout -q main; echo landed > "$W/f1"; G add f1; G commit -qm "squash landed"
G branch -q ancestor main~1   # local-only, tip is an ancestor of main
G push -q origin main
for b in landed unmerged wt; do git -C "$W" push -q origin --delete "$b"; done
G worktree add -q "$TMP/wt" wt 2>/dev/null

OUT="$("$BR" --dir "$W" 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "dry run exits 0" || bad "rc=$RC $OUT"
G rev-parse -q --verify landed >/dev/null && ok "dry run deletes nothing" || bad "dry run deleted: $OUT"
grep -q 'WOULD  delete landed' <<<"$OUT" && ok "a squash-landed gone branch is a candidate" || bad "$OUT"
grep -q 'WOULD  delete ancestor' <<<"$OUT" && ok "a local-only branch merged into the trunk is a candidate" || bad "$OUT"
grep -q 'KEEP   unmerged' <<<"$OUT" && ok "a gone branch with unlanded commits is kept, with the reason" || bad "$OUT"
grep -q 'KEEP   wt — checked out' <<<"$OUT" && ok "a branch checked out in a worktree is kept" || bad "$OUT"
grep -q 'live' <<<"$OUT" && bad "a branch with a live remote was considered: $OUT" || ok "a branch with a live remote is ignored"

OUT="$("$BR" --dir "$W" --apply 2>&1)"; RC=$?
[ "$RC" = 0 ] && ok "apply exits 0" || bad "rc=$RC $OUT"
G rev-parse -q --verify landed >/dev/null && bad "landed not deleted" || ok "landed deleted"
G rev-parse -q --verify ancestor >/dev/null && bad "ancestor not deleted" || ok "ancestor deleted"
for b in unmerged live wt main; do G rev-parse -q --verify "$b" >/dev/null && ok "$b survives" || bad "$b was deleted"; done
BK="$(ls "$W"/.git/branch-reap-backup/*.tsv 2>/dev/null | head -1)"
grep -q '^landed	' "$BK" 2>/dev/null && ok "a name->sha backup was written first" || bad "no backup: $BK"

echo "  (summary)"
[ -z "$("$BR" --dir "$W" --summary)" ] && ok "summary is silent when tidy" || bad "summary not silent"
mkbranch g1 g1f; git -C "$W" push -q origin --delete g1
G fetch -q --prune origin
OUT="$(BRANCH_REAP_WARN_GONE=1 "$BR" --dir "$W" --summary 2>&1)"
grep -q 'WORKSPACE HYGIENE' <<<"$OUT" && ok "summary names the clutter once over the threshold" || bad "summary: $OUT"
echo "  (merged pull requests)"
# The trunk moved past the file after the squash merge, so content cannot tell;
# the merged PR's head can. A stub gh answers per commit.
mkbranch pr-tip p1; mkbranch pr-ancestor p2; mkbranch pr-elsewhere p3
G checkout -q pr-ancestor; echo more >> "$W/p2"; G commit -qam more; head2="$(G rev-parse HEAD)"
G reset -q --hard HEAD~1; G checkout -q main
for b in pr-tip pr-ancestor pr-elsewhere; do git -C "$W" push -q origin --delete "$b"; done
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<S
#!/bin/sh
case "\$2" in
  */commits/$(G rev-parse pr-tip)/pulls) echo "main $(G rev-parse pr-tip)" ;;
  */commits/$(G rev-parse pr-ancestor)/pulls) echo "main $head2" ;;
  */commits/$(G rev-parse pr-elsewhere)/pulls) echo "some-feature $(G rev-parse pr-elsewhere)" ;;
esac
S
chmod +x "$TMP/bin/gh"
OUT="$(PATH="$TMP/bin:$PATH" "$BR" --dir "$W" 2>&1)"
grep -q 'WOULD  delete pr-tip' <<<"$OUT" && ok "a tip that is a merged PR's head is landed" || bad "$OUT"
grep -q 'WOULD  delete pr-ancestor' <<<"$OUT" && ok "so is an ancestor of one" || bad "$OUT"
grep -q 'KEEP   pr-elsewhere' <<<"$OUT" && ok "a PR merged into another branch lands nothing" || bad "$OUT"
grep -q 'KEEP   unmerged' <<<"$OUT" && ok "a branch with no merged PR is still kept" || bad "$OUT"

"$BR" --bogus >/dev/null 2>&1; [ "$?" = 1 ] && ok "unknown option is rejected" || bad "accepted --bogus"

[ "$fail" = 0 ] && echo "branch-reap: all cases passed"
exit "$fail"
