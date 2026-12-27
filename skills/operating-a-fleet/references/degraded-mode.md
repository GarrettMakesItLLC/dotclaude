# Degraded mode: the wave procedure

Degraded mode is what runs when CI cannot be the gate. It is standing owner policy, fleet-wide: allowed
when CI is unavailable or degraded *and* the repo's local CI replica passes, with that output as the
evidence. It is never a license to merge on red.

Work moves in **waves**. A wave is a set of batch PRs, stacked into one integration branch, validated
once, merged once.

## The loop

1. **Integrator takes the lease.** `fleet-lease.sh take integrator --repo OWNER/NAME --ttl 5400 --note "wave N"`.
   No lease, no merging. If the take fails, you are an implementer or a validator this wave.

2. **Integrator builds the integration branch.** `integration/<date>-wN`, cut from the trunk, with each
   batch PR's branch merged in and every conflict resolved. Open it as one PR. The batch PRs stay open
   and unmerged — the integration branch is what lands.

3. **Freeze and announce.** Push nothing more to any branch in the wave. Comment `READY <sha>` on the
   coordination issue. The SHA is the contract: everything downstream is about that SHA and no other.

4. **A validator takes the SHA.** It says so on the issue before starting, because two validators on
   one SHA is pure waste. Check the SHA out in a local-only worktree — never a branch that can be
   pushed — and run `ci-replica.sh` plus whatever the manifest marks as needing a data plane. The job
   list is the BASE branch's manifest: when the wave changes `.claude/ci-replica.json`, run
   `git show origin/<base>:.claude/ci-replica.json > <file>` and `ci-replica.sh --manifest <file>`,
   because a head cannot gate itself on a job list it wrote.

5. **Validator reports.** `## Run N` with the PASS/FAIL/NOT-RUN table. Each failure gets the command,
   the exit code, a log excerpt, and the **owning batch**. A failure with no owner is a failure nobody
   will fix.

6. **Integrator fixes on the integration branch**, pushes, and posts a new `READY <sha>`. The validator
   re-runs what failed plus anything the fix could plausibly touch — and always every local job on
   the final SHA, because a targeted re-run has never been the thing that catches the interaction.
   One full run covers them. When no single machine can run them all (`native` needs `/dev/kvm`),
   split them across machines with `ci-replica.sh --job <name>` runs, every one of them on the final
   SHA; set `CI_REPLICA_MACHINE_ID` where the hostname does not identify the box.

7. **`ALL GREEN @ <sha>`, then `fleet-merge.sh`.** The authorization is the `verdict.json` that
   `ci-replica.sh` writes into its log dir, not the comment. The comment reports it: quote each
   verdict's path and the `sha256=` line its run printed. Merge with
   `fleet-merge.sh <PR> --verdict <logdir>/verdict.json` (it refuses, writing nothing, unless this
   machine holds the repo's integrator lease), repeating `--verdict` once per file when the
   jobs were split across machines. One verdict must come from a full run (no `--job`); a lone `--job`
   verdict refuses and names the local jobs it leaves uncovered. Several verdicts authorize together
   only when every one is for the PR's current head and measured a clean tree, all ran the same
   manifest and it is the base branch's (read from GitHub at merge time; `$`-prefixed notes are ignored), and between them every job
   the base manifest runs locally has an effective result of PASS. A job's effective result is its
   latest PASS or FAIL row across the files, by the row's finish time, FAIL winning a tie: a later
   FAIL overrides an earlier PASS and refuses, a later PASS clears an earlier FAIL. NOT-RUN rows never
   cover a job. The merge output and the verdict comment name the file and machine behind each job's
   result. A promotion whose head changes the manifest alongside the code a command checks cannot pass
   the base's manifest; add `--accept-head-manifest` and a verdict that ran the head's manifest is accepted
   when the two differ only in `commands`/`expect*` of jobs present in both (see `ci-replica-manifest.md`).
   It then lifts every merge-gating ruleset on the base
   (repo and org), merges pinned to that SHA, and restores and reads back each ruleset's
   `bypass_actors`, restoring even when the merge fails. Each lift is also a durable record under
   `${XDG_STATE_HOME:-~/.local/state}/fleet-merge/<owner>-<repo>/` (before-state, pid, PR, time), because
   a SIGKILL skips the restore trap. The next `fleet-merge.sh` restores any record whose pid is dead
   before it does anything else; `fleet-merge.sh --restore-pending [--repo OWNER/NAME]` does it
   explicitly, and the SessionStart banner names any lift still pending.
   On a private free-plan repo GitHub answers the rules endpoint with an "Upgrade to GitHub Pro" 403; that is read as "no gating rulesets", so nothing is lifted and the merge is still pinned to the verdict SHA (any other 403/404 still aborts).
   The merge method defaults to `merge` for a promotion (head `dev`/`develop`/`staging`/`release/*`/`integration/*`
   into `main`/`master`/`production`/`release/*`) and `squash` otherwise, because a squash onto `main`
   shares no history with `dev` and the next promotion conflicts on every file both touched;
   `--method` overrides. Export the credential that has `admin:org` as `FLEET_MERGE_GH_TOKEN`, not
   `GH_TOKEN=`: a profile or `BASH_ENV` can re-export `GH_TOKEN` under the script. The script prints
   which token source it used, and a failed org-ruleset call names the missing scope (GitHub answers
   404, not 403, for an org ruleset the token cannot see). A job carried over from an earlier SHA is
   not a verdict: every local job is measured on the final SHA, by one full run or by `--job` runs
   whose union covers the set.

8. **Reconcile.** `fleet-reconcile.sh --pr <N> --apply`, then release the lease. The wave is not
   over until the tracker matches the code. It deletes a closed issue's lock branch only when every commit on it is in the merged work (an ancestor of the merge or PR head, or identical content on it); a lock branch holding commits from a closed, unmerged PR is kept and reported.

## Leaving degraded mode: repay what the window owes

Every `NOT-RUN` in a window's run reports is a verdict CI still owes: a path-filtered job that the
first post-window PR will skip, a scheduled scan whose next run becomes the new baseline and absorbs the
window's findings unattributed, a nightly lane that is the only enforcement of something. Keep them in
a committed ledger while the window is open, and name it from `.claude/fleet-mode.json`:

```json
{ "mode": "degraded", "issue": "Owner/Repo#N", "owedVerdicts": ".claude/owed-verdicts.json" }
```

The ledger is `{ "items": [ { "id", "verdict", "howToPay", "paid": null } ] }`; a payment records the
run that measured it, the SHA and the result (a red result is a payment when it names the issue it
filed; the debt is the missing measurement, not a pass). `fleet-mode.sh` lists the unpaid ids in the
degraded banner, in the stale-declaration banner once Actions is back, and, after the file says
`normal`, in a `VERDICTS OWED` banner that stays until the ledger is settled.

**Do not set `mode` back to `normal` while an item is unpaid.** The first run that can pay a debt is
the first one after Actions returns, so pay each then (dispatch the lane, record the run), and only
then declare normal. A repo can also make the debt a gate: MuscleBuddy's
`scripts/ci/owed-verdicts.test.ts` fails every CI run ON Actions while its ledger has an unpaid item,
so the first PR after the window is the one that records the payments.

## Traps

Each of these cost a session the first time. They are listed in the order they bite.

**Content-hash pins must be recomputed on the combined tree, never resolved by picking a side.**
A legal-document hash, a lockfile integrity value, a bundle digest: both sides of the conflict are
correct for their own tree and wrong for the merged one. Taking either produces a file that passes
review and fails verification. Rebuild the pin from the merged content.

**Regenerate, never hand-merge.** Migration checksums, generated API docs, sitemap lastmod maps,
compliance registers, component inventories, engine digests — every one of these is derived. A
hand-merge of a derived file is a lie that looks like a resolution. Delete the conflict, run the
generator, commit what it produced.

**Run the compliance verify FIRST.** It is the cheapest check and the one that invalidates the others:
if the register disagrees with the tree, every downstream failure is noise about a tree that was never
consistent. Establish the tree is coherent, then spend the hour on the test suite.

**Re-check migration timestamps across batches.** Two batches, each internally ordered and valid alone,
interleave wrongly when stacked: batch A's `2026-09-12` migration lands after batch B's `2026-09-10`,
and the combined history is out of order even though neither PR was. Check the ordering of the
*combined* set, and renumber in the integration branch.

**Restore a lifted org ruleset with `bypass_actors` only.** Replaying a full backup of the ruleset
JSON 422s on `/conditions`. Capture the ruleset before lifting, but restore by PATCHing back the
`bypass_actors` array you emptied — not the whole document.

**Pin the merge to the validated SHA.** Merge by explicit SHA, not by branch name. A branch name
resolves at merge time, so a late push — an implementer who missed the freeze, an automated commit —
rides in unvalidated and the `ALL GREEN` line now describes a tree that was never merged.

**The duration-budget discriminator.** A job over its wall-clock budget means two different things.
Over budget when run **alone** is structural — the job genuinely got slower, and that is a real
finding. Over budget **only in-suite** is contention: other agents on the box. Re-run the one job by
itself before filing anything, because the two have opposite fixes.

**Never `pkill` by pattern.** Every pattern on a shared box matches a sibling agent. Kill only a PID
you started and recorded.

**Never end a turn waiting on a background task.** A Bash call over 10 minutes is auto-backgrounded and
never notifies a subagent. Run long work detached with an explicit exit-code marker file and poll for
that marker in foreground loops under 9 minutes.

**Chunk eslint.** Above roughly 12 files per invocation it OOMs on these boxes, and an OOM-killed
eslint behind a pipe reports the pipe's exit code. Chunk the file list and read each chunk's own
status.

**Never glob loosely in a shared scratchpad.** Another session's files are in there. A `Closes` census
went from 87 to 176 that way, and the inflated number looked plausible enough to act on. Work in a
subdirectory you named.
