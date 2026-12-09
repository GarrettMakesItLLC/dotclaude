#!/usr/bin/env bash
# dotclaude agent-creds-sync — SessionStart hook.
#
# THE PROBLEM THIS SOLVES
#   App runtime secrets live in per-app `.env` files or a cloud project (Vercel /
#   Railway); an agent's ad-hoc shell (curl, a one-off script, a psql-equivalent)
#   sees none of that unless something exports it first. Left manual, a freshly
#   added secret only reaches a machine when someone remembers to re-pull it, and
#   agents burn a turn concluding "I can't do that" when they simply couldn't see
#   the key.
#
# WHAT THIS DOES
#   Two opt-in scripts, run IF the repo opted in — this hook is inert otherwise.
#   A repo with a `.claude/repo.json` manifest (docs/repo-manifest.md) gets
#   dotclaude's shared bin/agent-env-build.sh (when the manifest has a
#   `credentials` block) and bin/ops-pull.sh (when it has an `ops` block). A repo
#   without one gets its own bin/ copies, if it has them:
#     • bin/agent-env-build.sh — regenerates the local-cred file from the repo's
#       own `.env` files. Local + cheap (no network), so it runs every session and
#       picks up any `.env` edit for free.
#     • bin/ops-pull.sh — syncs secrets from wherever the repo keeps them (Vercel,
#       Railway, ...). A network round-trip, so it's gated behind a 12h staleness
#       stamp kept in the repo's OWN git dir (`ops-pull-stamp`, gitignored by
#       construction, private per machine) — this hook doesn't need to know the
#       repo's actual secrets-file path or naming convention, only whether it was
#       asked to sync recently.
#   Both scripts are expected to be idempotent, side-effect their own home-dir
#   output, and be safe to run from any worktree — this hook resolves the MAIN
#   checkout via the shared git common dir so a session opened in a linked
#   worktree still finds and runs the repo's real scripts.
#
# ALWAYS exits 0 — a refresh must never block a session. Offline, an unlinked
# cloud project, or a missing script just leaves the last-good creds in place.
set -uo pipefail

MAX_AGE_SECS=$((12 * 3600))

repo_dir="${CLAUDE_PROJECT_DIR:-$PWD}"
common_dir="$(git -C "$repo_dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
[ -z "$common_dir" ] && exit 0
main_tree="$(dirname "$common_dir")"

self_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
shared_bin="$(cd "$self_dir/../bin" 2>/dev/null && pwd || true)"
build_script="$main_tree/bin/agent-env-build.sh"
pull_script="$main_tree/bin/ops-pull.sh"
manifest="$main_tree/.claude/repo.json"
if [ -f "$manifest" ] && [ -n "$shared_bin" ] && command -v python3 >/dev/null 2>&1; then
  has() { python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get(sys.argv[2]) else 1)' "$manifest" "$1" 2>/dev/null; }
  build_script=""; pull_script=""
  has credentials && build_script="$shared_bin/agent-env-build.sh"
  has ops && pull_script="$shared_bin/ops-pull.sh"
fi

# 1. Regenerate local-cred file every session (cheap, offline, idempotent).
[ -n "$build_script" ] && [ -x "$build_script" ] && ( cd "$main_tree" && timeout 30 bash "$build_script" ) >/dev/null 2>&1 || true

# 2. Refresh cloud-synced ops secrets only when stale or never pulled (network).
#    A failed pull leaves a separate stamp so it is not retried for FAIL_TTL_SECS
#    and says so once via additionalContext.
FAIL_TTL_SECS=3600
age() { local m; m=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0); echo $(( $(date +%s) - m )); }
if [ -n "$pull_script" ] && [ -x "$pull_script" ]; then
  stamp="$common_dir/ops-pull-stamp"
  fail_stamp="$common_dir/ops-pull-fail-stamp"
  stale=1
  [ -f "$stamp" ] && [ "$(age "$stamp")" -lt "$MAX_AGE_SECS" ] && stale=0
  [ -f "$fail_stamp" ] && [ "$(age "$fail_stamp")" -lt "$FAIL_TTL_SECS" ] && stale=0
  if [ "$stale" = 1 ]; then
    out="$(cd "$main_tree" && timeout 60 bash "$pull_script" 2>&1)"; rc=$?
    if [ "$rc" -eq 0 ]; then
      touch "$stamp" 2>/dev/null || true
      rm -f "$fail_stamp" 2>/dev/null || true
    else
      touch "$fail_stamp" 2>/dev/null || true
      tail="$(printf '%s' "$out" | tail -n 1 | cut -c1-200)"
      msg="agent-creds-sync: ops-pull failed (exit $rc), not retrying for 1h; last good creds kept. ${tail}"
      python3 -c 'import json,sys; m=sys.argv[1]; print(json.dumps({"systemMessage":m,"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":m}}))' "$msg" 2>/dev/null || true
    fi
  fi
fi

exit 0
