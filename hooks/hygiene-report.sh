#!/usr/bin/env bash
# dotclaude hygiene-report — SessionStart hook.
#
# Says so when the session's checkout has drifted: many local branches whose
# remote is gone, or far behind the trunk (`bin/branch-reap.sh --summary`).
# Silent when tidy, and never blocks: no repo, no git, a slow disk — exit 0.
set -uo pipefail

HOOK_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
CLI="$(dirname "$HOOK_DIR")/bin/branch-reap.sh"
[ -x "$CLI" ] || exit 0
command -v python3 >/dev/null 2>&1 || exit 0

banner="$(timeout 10 "$CLI" --summary --dir "${CLAUDE_PROJECT_DIR:-$PWD}" 2>/dev/null || true)"
[ -n "$banner" ] || exit 0

BANNER="$banner" python3 -c '
import json, os
print(json.dumps({"hookSpecificOutput": {"hookEventName": "SessionStart",
                                          "additionalContext": os.environ["BANNER"]}}))
'
exit 0
