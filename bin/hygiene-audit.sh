#!/usr/bin/env bash
# hygiene-audit.sh — report-only: stale caches and deprecated config on this box.
#
#   hygiene-audit.sh [--dir REPO]    default REPO: the current directory
#
# Reports (never changes anything):
#   - cache sizes: ~/.npm/_cacache, and in REPO: node_modules/.cache, .turbo,
#     .next, .ci-replica; any over HYGIENE_CACHE_WARN_MB (default 2048) is flagged
#   - settings hooks (~/.claude/settings.json) whose command names a file that is gone
#   - REPO/.claude/repo.json top-level keys that no script in dotclaude's bin/ or hooks/ reads
#   - `branch.<name>.remote` config naming a remote that does not exist
#   - `salvage/*` refs older than HYGIENE_SALVAGE_DAYS (default 30)
#   - branch-reap backups older than HYGIENE_SALVAGE_DAYS
# Exit 0 always; a clean box prints "hygiene: clean".
set -uo pipefail

dir="$PWD"
while (($#)); do
  case "$1" in
    --dir) dir="${2:-}"; shift ;;
    -h | --help) sed -n '2,/^set -/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "hygiene-audit: unknown option '$1'" >&2; exit 1 ;;
  esac
  shift
done
HERE="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
DOT="$(dirname "$HERE")"
warn_mb="${HYGIENE_CACHE_WARN_MB:-2048}"
days="${HYGIENE_SALVAGE_DAYS:-30}"
found=0
say() { found=1; echo "  $*"; }

size_mb() { du -sm "$1" 2>/dev/null | cut -f1; }
for c in "$HOME/.npm/_cacache" "$dir/node_modules/.cache" "$dir/.turbo" "$dir/.next" "$dir/.ci-replica"; do
  [ -d "$c" ] || continue
  mb="$(size_mb "$c")"
  [ "${mb:-0}" -ge "$warn_mb" ] && say "cache $c is ${mb} MB (>= ${warn_mb}); clear with the tool's own command, never while sessions run"
done

cfg="${CLAUDE_SETTINGS:-$HOME/.claude/settings.json}"
if [ -f "$cfg" ] && command -v python3 >/dev/null 2>&1; then
  while IFS= read -r m; do [ -n "$m" ] && say "settings hook points at a missing file: $m"; done < <(
    CFG="$cfg" HOMEDIR="$HOME" python3 -c '
import json, os, re
d = json.load(open(os.environ["CFG"]))
for groups in d.get("hooks", {}).values():
    for g in groups:
        for h in g.get("hooks", []):
            for m in re.findall(r"\"?\$HOME\"?(/[^\s\"]+)|(~/[^\s\"]+)", h.get("command", "")):
                p = m[0] or m[1][1:]
                p = os.environ["HOMEDIR"] + p
                if not os.path.exists(p):
                    print(p)' 2>/dev/null)
fi

manifest="$dir/.claude/repo.json"
if [ -f "$manifest" ] && command -v python3 >/dev/null 2>&1; then
  while IFS= read -r k; do
    [ -n "$k" ] || continue
    grep -rqF -- "\"$k\"" "$DOT/bin" "$DOT/hooks" "$DOT/docs" 2>/dev/null || grep -rqF -- "$k" "$DOT/bin" "$DOT/hooks" 2>/dev/null \
      || say "$manifest key '$k' is read by no dotclaude script or documented in docs/"
  done < <(python3 -c 'import json,sys; [print(k) for k in json.load(open(sys.argv[1]))]' "$manifest" 2>/dev/null)
fi

if git -C "$dir" rev-parse --git-dir >/dev/null 2>&1; then
  remotes="$(git -C "$dir" remote)"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    r="${line#* }"
    [ "$r" = . ] && continue
    grep -qxF "$r" <<<"$remotes" || say "git config ${line%% *} names remote '$r', which does not exist"
  done < <(git -C "$dir" config --get-regexp '^branch\..*\.remote$' 2>/dev/null)
  cutoff=$(( $(date +%s) - days * 86400 ))
  while read -r ref ts; do
    [ -n "$ref" ] && [ "${ts:-0}" -lt "$cutoff" ] && say "$ref is older than $days days: restore what you need, then delete it"
  done < <(git -C "$dir" for-each-ref --format='%(refname:short) %(committerdate:unix)' refs/heads/salvage refs/remotes/origin/salvage 2>/dev/null)
  common="$(git -C "$dir" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"
  if [ -d "$common/branch-reap-backup" ]; then
    old="$(find "$common/branch-reap-backup" -name '*.tsv' -mtime +"$days" 2>/dev/null | wc -l)"
    [ "$old" -gt 0 ] && say "$old branch-reap backup(s) older than $days days in $common/branch-reap-backup"
  fi
fi

[ "$found" = 1 ] || echo "hygiene: clean"
exit 0
