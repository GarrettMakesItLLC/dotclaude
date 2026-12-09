#!/usr/bin/env bash
# dot-sync-auto — keep dotclaude, dotfiles and the fleet current without anyone
# remembering to. Called from the shell layer (dotfiles/shell/sync.sh), never
# from a Claude session.
#
#   dot-sync-auto.sh pre-claude    fast-forward the two dot repos, in the
#                                  foreground, before `claude` starts, so the
#                                  session loads current settings/hooks/skills.
#                                  Throttled to once per hour; seconds at most.
#   dot-sync-auto.sh background    the heavy remainder, detached: dot-sync.sh
#                                  --fix --build-mcp --kb plus the fleet sweep.
#                                  Throttled to once per 6 hours, one at a time.
#   dot-sync-auto.sh status        last result and whether anything needs a human.
#
# Always exits 0: a sync must never be the reason a shell or claude won't start.
# Skipped entirely inside a Claude Code process (CLAUDECODE set) — every Bash
# tool call there initializes a shell, and agents share this machine.
# `npm ci`/`--deps` is never run automatically: it deletes node_modules out from
# under any running session. `dfAll` does that by hand.
#
# Env: DOT_SYNC_AUTO_OFF=1 disables; DOT_SYNC_STATE_DIR (default
# ~/.cache/dot-sync); DOT_SYNC_PRE_TTL / DOT_SYNC_BG_TTL seconds (3600 / 21600).
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE="${DOT_SYNC_STATE_DIR:-$HOME/.cache/dot-sync}"
PRE_TTL="${DOT_SYNC_PRE_TTL:-3600}"
BG_TTL="${DOT_SYNC_BG_TTL:-21600}"
DOT_SYNC="${DOT_SYNC_BIN:-$HERE/dot-sync.sh}"
mode="${1:-}"

mkdir -p "$STATE" 2>/dev/null || exit 0

# Fresh when the stamp exists and is younger than the TTL.
fresh() {
  local stamp="$1" ttl="$2" now mtime
  [ -f "$stamp" ] || return 1
  now="$(date +%s)"
  mtime="$(stat -c %Y "$stamp" 2>/dev/null)" || return 1
  [ $((now - mtime)) -lt "$ttl" ]
}

case "$mode" in
  status)
    if [ -f "$STATE/needs-human" ]; then
      cat "$STATE/needs-human"
    else
      echo "dot-sync-auto: nothing needs a human (log: $STATE/background.log)"
    fi
    exit 0 ;;
  pre-claude|background) ;;
  *) echo "usage: dot-sync-auto.sh pre-claude|background|status" >&2; exit 0 ;;
esac

[ "${DOT_SYNC_AUTO_OFF:-0}" = 1 ] && exit 0
[ -n "${CLAUDECODE:-}" ] && exit 0

if [ "$mode" = pre-claude ]; then
  fresh "$STATE/pre.stamp" "$PRE_TTL" && exit 0
  # Another shell's sync is mid-flight: don't queue behind it, claude can start.
  exec 8>"$STATE/pre.lock"
  flock -n 8 || exit 0
  timeout 30 bash "$DOT_SYNC" --skip-checks --no-repos >"$STATE/pre.log" 2>&1
  touch "$STATE/pre.stamp"
  exit 0
fi

# background
fresh "$STATE/bg.stamp" "$BG_TTL" && exit 0
(
  exec 9>"$STATE/bg.lock"
  flock -n 9 || exit 0
  # Re-check under the lock: a sibling shell may have just finished.
  fresh "$STATE/bg.stamp" "$BG_TTL" && exit 0
  if timeout 1500 bash "$DOT_SYNC" --fix --build-mcp --kb >"$STATE/background.log" 2>&1; then
    rm -f "$STATE/needs-human"
  else
    printf 'dot-sync: needs a human — see %s/background.log (run: dot-sync.sh)\n' "$STATE" >"$STATE/needs-human"
  fi
  touch "$STATE/bg.stamp"
) >/dev/null 2>&1 </dev/null &
disown 2>/dev/null || true
exit 0
