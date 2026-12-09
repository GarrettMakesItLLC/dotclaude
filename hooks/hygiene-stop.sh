#!/usr/bin/env bash
# dotclaude hygiene-stop — Stop hook.
#
# When the agent is about to finish, says ONCE per session what workspace hygiene
# is outstanding in the checkout it ended in: local branches already on the trunk,
# worktrees whose branch is gone from the remote, uncommitted changes, commits
# not on any remote. Silent when clean.
#
# A Stop hook can only reach the agent by declining to stop, so a finding blocks
# exactly once: a per-session marker makes the next Stop pass, and
# `stop_hook_active` (the retry the block caused) always passes. It deletes
# nothing and runs no network call; every question is answered from local refs.
#
# Fail-open: no python3, no git, not a repo, malformed input -> exit 0 silently.
set -uo pipefail

input="$(cat)"
# Prefilter: the retry a previous block caused carries stop_hook_active=true.
case "$input" in
  *'"stop_hook_active":true'* | *'"stop_hook_active": true'*) exit 0 ;;
esac
command -v python3 >/dev/null 2>&1 || exit 0

fields="$(INPUT="$input" python3 -c '
import json, os
try:
    d = json.loads(os.environ["INPUT"])
except Exception:
    raise SystemExit(0)
print(d.get("session_id") or "")
print(d.get("cwd") or "")' 2>/dev/null)" || exit 0
sid="$(sed -n 1p <<<"$fields")"; cwd="$(sed -n 2p <<<"$fields")"
[ -n "$sid" ] || exit 0
[ -n "$cwd" ] || cwd="${CLAUDE_PROJECT_DIR:-$PWD}"
git -C "$cwd" rev-parse --git-dir >/dev/null 2>&1 || exit 0

marker="${DOTCLAUDE_HYGIENE_STATE_DIR:-${TMPDIR:-/tmp}}/dotclaude-hygiene-stop-${sid//[^A-Za-z0-9_-]/_}"
[ -e "$marker" ] && exit 0

HOOK_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
CLI="$(dirname "$HOOK_DIR")/bin/branch-reap.sh"

items=()
# Bounded: a huge tree's untracked scan is the slow step; on timeout the count is skipped.
dirty="$(timeout 5 git -C "$cwd" status --porcelain 2>/dev/null | wc -l)"
[ "$dirty" -gt 0 ] && items+=("$dirty uncommitted change(s) in this checkout")
branch="$(git -C "$cwd" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
if [ -n "$branch" ]; then
  if git -C "$cwd" rev-parse --abbrev-ref '@{u}' >/dev/null 2>&1; then
    ahead="$(git -C "$cwd" rev-list --count '@{u}..HEAD' 2>/dev/null || echo 0)"
  else
    ahead="$(git -C "$cwd" rev-list --count HEAD --not --remotes 2>/dev/null || echo 0)"
  fi
  [ "$ahead" -gt 0 ] && items+=("$ahead commit(s) on $branch not pushed to any remote")
fi
# Worktrees (other than this one) whose branch's remote is gone.
gone_branches="$(git -C "$cwd" for-each-ref --format='%(refname:short) %(upstream:track)' refs/heads 2>/dev/null | sed -n 's/ \[gone\]$//p')"
if [ -n "$gone_branches" ]; then
  stale=0
  wt_branches="$(git -C "$cwd" worktree list --porcelain 2>/dev/null)"
  while IFS= read -r b; do
    [ "$b" = "$branch" ] && continue
    grep -qx "branch refs/heads/$b" <<<"$wt_branches" && stale=$((stale + 1))
  done <<<"$gone_branches"
  [ "$stale" -gt 0 ] && items+=("$stale worktree(s) whose branch is gone from the remote (\`worktree-reap.sh\`)")
fi
if [ -x "$CLI" ]; then
  line="$(timeout 5 "$CLI" --nudge --dir "$cwd" 2>/dev/null || true)"
  [ -n "$line" ] && items+=("$line")
fi
[ "${#items[@]}" -gt 0 ] || exit 0

mkdir -p "$(dirname "$marker")" 2>/dev/null; : > "$marker" 2>/dev/null || exit 0
reason="Workspace hygiene outstanding (shown once this session; finish or hand off, then stop):"
for i in "${items[@]}"; do reason+=$'\n- '"$i"; done
REASON="$reason" python3 -c '
import json, os
print(json.dumps({"decision": "block", "reason": os.environ["REASON"]}))'
exit 0
