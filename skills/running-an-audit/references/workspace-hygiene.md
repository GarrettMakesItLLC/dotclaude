# Workspace hygiene

The question: **is every checkout on this box current, and is anything left over from finished work?** Staleness is invisible until it costs a wrong base, a slow `git`, or a full disk.

Target is a machine (or the checkouts of one repo on it), not a deployed system. Everything here is read-only to audit (`bin/hygiene-audit.sh --dir <repo>` runs the cache, settings-hook, `repo.json`, branch-remote, salvage-ref and backup checks below in one pass); the fixes are `bin/branch-reap.sh` and `bin/worktree-reap.sh`, both dry-run by default and both keeping anything with uncommitted or unpushed work.

## Checklist
- **Checkout currency.** For each main checkout: `git fetch --prune`, then `git rev-list --count HEAD..origin/<trunk>`. Behind the trunk by more than a day's merges is a finding; a main checkout on a feature branch is one too.
- **Gone branches.** `git branch -vv | grep ': gone]' | wc -l`, and `git branch | wc -l`. Hundreds of local branches slow every ref operation and bury live work. Run `bin/branch-reap.sh` (dry run) and report its KEEP rows: each is a gone branch with commits on no remote, which is salvage, not clutter.
- **Orphaned worktrees.** `git worktree list` against `bin/worktree-reap.sh` (dry run): worktrees whose branch is gone or merged, `.worktrees/*` directories git no longer registers, and worktrees pointing at a path that no longer exists (`git worktree prune --dry-run`).
- **Stale caches.** Size of `~/.npm/_cacache`, each repo's `node_modules/.cache`, `.turbo`, `.next`, `.ci-replica` logs, and `~/.claude` per-session state. A figure in GB with no owner is a finding; the fix is the tool's own clean command, never `rm -rf` of a shared cache while sessions run.
- **Deprecated config.** `~/.claude/settings.json` hooks pointing at files that no longer exist, `.claude/repo.json` keys no script reads, local-only git config (`remote.*.fetch` narrowed, stale `branch.*.remote`).
- **Detached leftovers.** Lock branches of closed issues (`claim_release` candidates), `salvage/*` refs older than the incident that created them, backups under `<git-dir>/branch-reap-backup/` once restored or expired.

## Gates
SessionStart `hooks/hygiene-report.sh` (banner over a gone-branch or behind-trunk threshold); Stop `hooks/hygiene-stop.sh` (once per session: uncommitted or unpushed work, gone-remote worktrees, branches already on the trunk).
