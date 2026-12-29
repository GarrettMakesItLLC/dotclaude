---
name: finishing-work
description: 'Use when wrapping up a coding task, before claiming done, opening a PR or handing back: definition-of-done checklist, PR body, clean workspace. Not for mid-task checkpoints.'
allowed-tools: Bash(git status:*), Bash(git diff:*), Bash(git worktree:*), Bash(git branch:*), Bash(git checkout:*), Bash(git pull:*), mcp__github-rest__pr_create, mcp__github-rest__pr_update, mcp__github-rest__pr_view, mcp__github-rest__pr_checks, mcp__github-rest__issue_open, mcp__github-rest__issue_set_status
---

# Finishing work

The verification, no-pipe, synthesized-completion and destructive-git rules are in CLAUDE.md; this holds what they don't.

## 1. Definition of done

Run against the actual diff, don't assume. Any box you can't check goes in the summary explicitly; never present unverified work as done.

**For a feature, all four layers land in the same PR:**

- **Tests** — unit *and* integration covering the new paths.
- **Docs** — README / architecture / runbook updated in this change.
- **Seed / fixture data** — exercisable in staging with realistic data, and you exercised it there.
- **Observability** — failures surface somewhere the owner would actually see them, and errors are handled rather than swallowed. A kill switch only where it is genuinely warranted (`rules/data-api.md`).

**A local gate that can skip itself is not a gate.** Some pre-commit hooks degrade silently under load (an ESLint wrapper that gates on free memory skips when parallel agents contend for it), so "committed, hooks passed" is truthfully reported and the PR goes red on lint in CI. Before the push, name each local gate the repo runs and whether it can self-skip; run any that can explicitly, in the foreground, on the changed files (`npx eslint <files>`) and read its exit code.

**Push through `bin/git-push.sh` in any repo whose pre-push hook runs the full gate.** git opens the transport before the hook runs, so a multi-minute hook leaves an idle connection that gets dropped: exit 141, ref unmoved, gate already paid for. The wrapper runs the hook first, then pushes, and compares the pushed ref against `git ls-remote`. Same arguments as `git push`; `--no-verify` stays blocked by `git-guard.sh`.

**Before every push, read `git diff --stat origin/<base>...HEAD` — it must list only your files.** Under parallel merging the base moves while you work. Squash against the merge base only (`git reset --soft $(git merge-base origin/<base> HEAD)`), never `git reset --soft origin/<base>`, which folds every sibling merge since you branched into a commit that deletes them. After any rebase that touched `package.json` or the lockfile, reinstall before trusting lint or typecheck; a pulled-in dependency bump shows up as bogus `no-unsafe-*` errors on lines you never touched.

## 2. Look at it as its toughest viewer

For any change a user can see or read, before the PR opens. Tests can't tell that a screen looks unfinished or a number is implausible.

1. **Run the real thing** with realistic data and go through the changed flow: phone and desktop widths, light and dark, plus the empty, loading and error states the change can reach. Open the screenshots and look at them; capturing one is not checking it. For motion or 3D, watch it move and measure the frame rate.
2. **Judge it as the audience the repo's `CLAUDE.md` names.** Ask what a specialist would point at first: a wrong unit or false precision, a claim with no source, uneven spacing, a stutter, generic copy.
3. **Check each new fact, formula and constant against its source**, and put the source where the repo keeps them.
4. **Fix what they would point at**, within what the task touches. A larger improvement is an issue (§4).

If the app can't run here, say so in the PR and name what went unseen.

## 3. Arming auto-merge

- **Arm once the branch is final, not merely when the PR is open.** Arming means "merge the instant checks pass", so every later push races a merge already authorised. They come apart when a reviewer finds a defect after checks clear: a push after arming must re-check it landed on a still-open PR, and if the PR merged first, the correction needs its own PR.
- **One chain.** `mcp__github-rest__pr_auto_merge`; if the MCP is unavailable, the bare `enablePullRequestAutoMerge` mutation via `gh api graphql`; if arming is throttled (GraphQL's secondary limit can refuse it while `rate_limit` still shows thousands remaining, so there is nothing to sleep until), wait for green, then `pr_merge`. Never merge on red or pending, never `gh pr merge --auto` (its extra GraphQL calls trip the secondary limit under concurrent-agent load).
- **Read back the right field.** `pr_auto_merge` returns `armed` (read back, not inferred), `in_merge_queue`, `merge_queue_entry`, `auto_merge_request`, `merge_state_status`; trust `armed`. With a required merge queue, `auto_merge_request` is null for a queued PR by design — `in_merge_queue` is the signal, and reading the wrong one looks exactly like a dropped request. A PR already `CLEAN` and not queued is enqueued by the tool itself; if that fails it reports `armed: false` with the reason. On a repo with no merge queue that is the answer for every clean PR: `pr_merge` it. Off the queue, a request can genuinely vanish: `CLEAN`, all checks green, `auto_merge_request: null`, no event.

## 4. Account for every finding

Each finding from this session is either **in this diff** or **has an issue number**; there is no third bucket (CLAUDE.md: *Finish what you find*). Adjacent and unblocked counts as here. Genuinely out of scope or needing the owner ⇒ file it per **managing-work-with-issues**, batching related findings, and reference it from the PR (`Follow-up: #123`). Don't spawn an agent per follow-up.

Before writing the PR body, state the count: *N findings — M fixed in this diff, K filed as #…*. State it in the PR body too. A finding you can't place in one of the two buckets is one you dropped.

## 5. PR description

What and why in a sentence or two, the test evidence, `Closes #N` / `Follow-up: #N`, screenshots for reviewer-visible changes, a conventional-commit title. Templates live in `~/dotclaude/templates/`.

## 6. Leave the workspace ready

Done is the checkout clean, on the default branch, pulled current, no stray worktrees or branches (`git worktree remove`, `git branch -d`). If the branch was an `issue-<N>-*` claim abandoned without a PR, `claim_release` it so the other machine can pick the issue up. `bin/branch-reap.sh --apply` deletes local branches whose work is already on the trunk (backing names up, keeping any with unlanded commits); the Stop hook `hygiene-stop.sh` names what is outstanding once per session.

## 7. The one come-back after arming

Arming is a request the remote can later revoke (§3). The single generous wakeup the session-owning level schedules after arming (a dispatched subagent arms and stops; its dispatcher comes back) is the one cheap confirmation. For every PR still open when it fires, read the arming back (`pr_auto_merge` or `pr_view`) and re-arm any that is clean, green, not in the queue, and no longer armed. Only then treat a still-open PR as needing a real fix.
