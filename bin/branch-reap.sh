#!/usr/bin/env bash
# branch-reap.sh — prune local branches whose work is already on the trunk, and
# report how stale this checkout is. Sibling of worktree-reap.sh (worktrees).
#
# A repo that squash-merges and deletes head branches leaves every finished local
# branch behind with an upstream marked `[gone]`; one checkout reached 1143
# branches (936 gone) and 56 worktrees. Nothing swept them.
#
#   branch-reap.sh                 dry run: list what would be deleted and what is kept, and why
#   branch-reap.sh --apply         delete them (name -> sha backup written first)
#   branch-reap.sh --summary       one line for a SessionStart banner; silent when tidy
#   branch-reap.sh --nudge         one line when branches are deletable now (the Stop hook's input); silent otherwise
#   branch-reap.sh --no-fetch      do not `git fetch --prune origin` first
#   branch-reap.sh --dir PATH      the repo to act on (default: the current directory)
#
# A branch is DELETED only when it is gone from the remote (or fully merged into
# the trunk) AND every commit on it is accounted for: its tip is an ancestor of
# the trunk, or every file it changed has identical content on the trunk (a
# squash merge), or it is the head, or an ancestor of the head, of a pull request
# merged into the trunk or main (asked of GitHub through `gh`; not in --summary
# or --nudge, which stay offline). Anything else is KEPT and the reason printed: commits that
# exist nowhere else are never deleted. Also kept always: a branch checked out in
# any worktree, the trunk and protected names (main, master, dev, develop, trunk,
# release/*, hotfix/*). Deleted tips are recorded in
# `<git-dir>/branch-reap-backup/<UTC time>.tsv`; `git branch <name> <sha>` restores one.
#
# Exit 0 always for a report; 1 on a usage or git error.
set -uo pipefail

apply=0 summary=0 nudge=0 fetch=1 dir="$PWD"
while (($#)); do
  case "$1" in
    --apply) apply=1 ;;
    --summary) summary=1 ;;
    --nudge) summary=1; nudge=1 ;;
    --no-fetch) fetch=0 ;;
    --dir) dir="${2:-}"; shift ;;
    -h | --help) sed -n '2,/^set -/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "branch-reap: unknown option '$1'" >&2; exit 1 ;;
  esac
  shift
done

g() { git -C "$dir" "$@"; }
g rev-parse --git-dir >/dev/null 2>&1 || { echo "branch-reap: $dir is not a git checkout" >&2; exit 1; }
common="$(g rev-parse --path-format=absolute --git-common-dir)"

if [ "$fetch" = 1 ] && [ "$summary" = 0 ]; then g fetch --quiet --prune origin 2>/dev/null || true; fi

trunk="${BRANCH_REAP_TRUNK:-}"
if [ -z "$trunk" ]; then
  if g show-ref --verify --quiet refs/remotes/origin/dev; then trunk=dev
  else
    trunk="$(g symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"; trunk="${trunk#origin/}"
    [ -n "$trunk" ] || trunk=main
  fi
fi
trunk_ref="refs/remotes/origin/$trunk"
g show-ref --verify --quiet "$trunk_ref" || { [ "$summary" = 1 ] && exit 0; echo "branch-reap: no $trunk_ref; fetch first" >&2; exit 1; }
tsha="$(g rev-parse "$trunk_ref")"

protected() {
  case "$1" in main | master | dev | develop | trunk | "$trunk" | release/* | hotfix/*) return 0 ;; *) return 1 ;; esac
}

# Branches checked out in any worktree are live.
checked_out="$(g worktree list --porcelain 2>/dev/null | sed -n 's|^branch refs/heads/||p')"

# on_trunk <sha>: every commit accounted for on the trunk.
on_trunk() {
  local b="$1" mb f
  g merge-base --is-ancestor "$b" "$tsha" 2>/dev/null && return 0
  mb="$(g merge-base "$b" "$tsha" 2>/dev/null)" || return 1
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    [ "$(g rev-parse -q --verify "$b:$f" 2>/dev/null)" = "$(g rev-parse -q --verify "$tsha:$f" 2>/dev/null)" ] || return 1
  done < <(g diff --name-only "$mb" "$b" 2>/dev/null)
  return 0
}

# landed_by_pr <sha>: a merged pull request's head holds this tip. The trunk may
# have moved past every file it touched, which on_trunk cannot see through.
landed_by_pr() {
  local sha="$1" base head
  [ "$summary" = 0 ] && command -v gh >/dev/null 2>&1 || return 1
  while read -r base head; do
    [ "$base" = "$trunk" ] || [ "$base" = main ] || continue
    [ "$head" = "$sha" ] && return 0
    if g cat-file -e "$head^{commit}" 2>/dev/null; then
      g merge-base --is-ancestor "$sha" "$head" 2>/dev/null && return 0
    else
      case "$(cd "$dir" && gh api "repos/{owner}/{repo}/compare/$sha...$head" --jq .status 2>/dev/null)" in
        ahead | identical) return 0 ;;
      esac
    fi
  done < <(cd "$dir" && gh api "repos/{owner}/{repo}/commits/$sha/pulls" \
    --jq '.[] | select(.merged_at != null) | "\(.base.ref) \(.head.sha)"' 2>/dev/null)
  return 1
}

gone=0 delete=() keep=()
while IFS=$'\t' read -r name sha track; do
  [ -n "$name" ] || continue
  protected "$name" && continue
  is_gone=0; [[ "$track" == *"[gone]"* ]] && is_gone=1
  merged=0; g merge-base --is-ancestor "$sha" "$tsha" 2>/dev/null && merged=1
  [ "$is_gone" = 1 ] && gone=$((gone + 1))
  # A branch with a live upstream that is not merged is someone's work in flight.
  [ "$is_gone" = 1 ] || [ "$merged" = 1 ] || continue
  # A merged branch that still tracks a live remote branch is the remote's to delete.
  if [ "$is_gone" = 0 ] && g config --get "branch.$name.remote" >/dev/null 2>&1; then continue; fi
  if grep -qxF "$name" <<<"$checked_out"; then keep+=("$name|checked out in a worktree"); continue; fi
  if on_trunk "$sha" || landed_by_pr "$sha"; then delete+=("$name|$sha"); else
    n="$(g rev-list --count "$tsha..$sha" 2>/dev/null || echo '?')"
    keep+=("$name|$n commit(s) not on $trunk (remote branch is gone: this may be the only copy)")
  fi
done < <(g for-each-ref --format='%(refname:short)%09%(objectname)%09%(upstream:track)' refs/heads)

behind="$(g rev-list --count "HEAD..$trunk_ref" 2>/dev/null || echo 0)"
nwt="$(g worktree list --porcelain 2>/dev/null | grep -c '^worktree ' || true)"

if [ "$nudge" = 1 ]; then
  [ "${#delete[@]}" -gt 0 ] && echo "${#delete[@]} local branch(es) already on $trunk (\`branch-reap.sh --apply\` deletes them)"
  exit 0
fi
if [ "$summary" = 1 ]; then
  # Quiet unless worth acting on: a banner on every session gets ignored.
  if [ "$gone" -ge "${BRANCH_REAP_WARN_GONE:-25}" ] || [ "$behind" -ge "${BRANCH_REAP_WARN_BEHIND:-25}" ]; then
    echo "WORKSPACE HYGIENE: $(basename "$(g rev-parse --show-toplevel)") has $gone local branches whose remote is gone, is $behind commits behind $trunk, $nwt worktrees. Run \`branch-reap.sh --apply\` and \`worktree-reap.sh --apply\` (both keep anything with uncommitted or unpushed work), then fast-forward the checkout."
  fi
  exit 0
fi

echo "branch-reap: $(g rev-parse --show-toplevel) ($([ "$apply" = 1 ] && echo APPLY || echo 'dry run')); trunk $trunk; checkout $behind behind; $nwt worktrees; $gone branches with a gone upstream"
for e in "${keep[@]+"${keep[@]}"}"; do echo "  KEEP   ${e%%|*} — ${e#*|}"; done
if [ "$apply" = 1 ] && [ "${#delete[@]}" -gt 0 ]; then
  bdir="$common/branch-reap-backup"; mkdir -p "$bdir"
  bfile="$bdir/$(date -u +%Y%m%dT%H%M%SZ).tsv"
  for e in "${delete[@]}"; do printf '%s\t%s\n' "${e%%|*}" "${e#*|}"; done > "$bfile"
  echo "  backup $bfile"
fi
rc=0
for e in "${delete[@]+"${delete[@]}"}"; do
  b="${e%%|*}"
  if [ "$apply" = 1 ]; then
    if g branch -D "$b" >/dev/null 2>&1; then echo "  DELETE $b"; else echo "  FAILED $b"; rc=1; fi
  else
    echo "  WOULD  delete $b"
  fi
done
[ "${#delete[@]}" -gt 0 ] || echo "  nothing to delete"
[ "$apply" = 1 ] || [ "${#delete[@]}" = 0 ] || echo "dry run. Re-run with --apply to delete."
exit "$rc"
