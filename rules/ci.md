---
description: GitHub Actions CI conventions — concurrency, draft/ready gating, required checks, caching, capability gates
paths:
  - "**/.github/workflows/**"
  - "**/action.yml"
  - "**/action.yaml"
---

# CI conventions (GitHub Actions)

## Shared actions (`GarrettMakesItLLC/ci`)

Composite actions and reusable workflows common to the product repos (e.g. `setup-node-workspace`) live in `GarrettMakesItLLC/ci`, tagged `@v1`. Consumers pin `@v1`, never `@main` — there is no staging tier for a shared action, so `@main` would let an in-progress change break every consumer's CI simultaneously. A private repo calling another private repo's `uses:` needs Actions access explicitly granted (repo settings → Actions → Access), or every `uses:` 404s.

## Trigger events

**Validation runs once per change, on the PR.** A `push` re-run against a sha a PR already validated pays twice for one answer.

- **`pull_request` into any branch** — full validation. This is the gate.
- **`merge_group`** — the merge-queue lane (Tier 2). Runs once a PR has already passed the `pull_request` gate and entered the queue, against GitHub's batched merge result. See "Two-tier check model" below.
- **`push` to `main`** — full validation: the post-merge safety net, and it warms the cache for the next branch.
- **`push` to `dev`** — no validation re-run; every commit arrived through a PR that ran the same jobs on the same sha. What a `dev` push *does* trigger is the **staging deploy**, which is a separate workflow.
- **`push` to a release branch** — nothing beyond the PR that opened it, unless a release-only job (artifact build, migration dry-run) genuinely can't run on a feature PR.

Deploy and release workflows are the exception to the concurrency rule below — they queue rather than cancel.

## Two-tier check model

CI splits into two tiers by trigger, so the PR gate stays fast and the slow suites still run before merge — but both tiers report through **one** required check, not two.

- **Tier 1 — PR lane (`pull_request`).** Fast jobs only: path-filtered lint, typecheck, unit tests, PR-title lint — anything that reliably finishes in a few minutes.
- **Tier 2 — merge-queue lane (`merge_group`).** Everything Tier 1 already proved, plus the suites too slow for a PR: e2e, a11y, any other integration-depth job.

**One required check for both: `CI Success`.** GitHub's merge queue re-validates every check listed in a ruleset's `required_status_checks` against the merge group's synthetic commit — a check whose workflow has no `merge_group` trigger simply never posts there, and the queue entry hangs until `check_response_timeout_minutes` expires it. Every repo runs a **single** `ci-success` job, triggered by both `pull_request` and `merge_group` (`if: always() && (github.event_name == 'pull_request' || github.event_name == 'merge_group')`), that `needs:` the full job list (Tier 1 + `lint-pr-title` + Tier 2). Its "did anything skip that shouldn't have" verification step is event-aware:

- On `pull_request`: Tier 1 jobs (and `lint-pr-title`) must not have skipped when they had real work; Tier 2 jobs are *expected* to be skipped (they only run on `merge_group`).
- On `merge_group`: Tier 1 jobs (and `lint-pr-title`) are *expected* to be skipped (already validated before the PR could queue); Tier 2 jobs must not have skipped when they had real work. A repo that re-runs Tier 1 on the queue (see the exception under "Nothing runs twice") treats Tier 1 as must-not-skip here too.

One name, one ruleset entry, no second aggregate to keep in sync, no republish tricks for anything that can be pulled into this job's own `needs:` graph.

A PR entering the queue already passed Tier 1 — that's what let it queue. The queue runs Tier 2 against the batched merge result GitHub is about to produce, which is strictly better signal than PR-branch-only e2e. A queue failure kicks that PR out of the queue; the rest proceed. The author fixes and requeues.

**`merge_group` is a ref-update trigger, not a PR event.** Jobs it triggers don't see `github.event.pull_request` — anything moved into a Tier 2 job that reads PR context (PR number, labels, diff) needs adjusting to read from the merge-queue ref instead.

**A suite too slow for every PR push can move to Tier 2 whole.** MuscleBuddy's PR into `dev` runs typecheck, lint, the engine tests, the whole-repo guards and the server build; its server and web unit suites run in the merge queue, on the combined tree. Two conditions keep that safe: the PR lane checks that a live merge queue exists and runs the suites itself when none does, and a promotion into `main`, which has no queue, runs them. The cost is that a green PR can still be ejected, so its author runs the affected tests before pushing.

**Nothing runs twice.** A suite lives in exactly one tier. A nightly/weekly/post-merge lane that duplicates what the queue now covers should be removed — the queue is faster feedback on the same signal. A lane checking something the queue genuinely can't (real-device smoke, dependency drift, staleness) stays as-is; this is a placement change, not "add more CI everywhere."

**One sanctioned exception: re-running Tier 1 on `merge_group` as the semantic-conflict gate.** A batched queue entry is a tree no PR ever ran: two PRs green on their own can break each other (a renamed export and a new caller of the old name). A repo whose queue batches PRs and has been bitten by that may keep Tier 1 running on `merge_group`, with `ci-success` treating Tier 1 as must-not-skip on both events. MuscleBuddy runs lint, typecheck, the engine tests, the whole-repo guards and the server build on both, and its server and web suites on the queue alone. It costs one extra run of the repeated jobs per queue entry — so it is a decision the repo states in its `ci.yml`, not a default. Cut its cost with verdict reuse (below), never by dropping the re-run silently.

## Reuse a verdict on unchanged inputs

A job's verdict depends only on what it reads. When a job declares its inputs, a green verdict can be keyed by the **content hash** of those inputs in the tree the job would check, and a later run over a byte-identical input set can skip the job instead of paying for it again.

- **Key:** content hash of the declared input paths, plus the lockfile and the workflow file itself. On `merge_group` the hash is taken over the combined tree, so a batch that changes any input re-runs — reuse does not weaken the semantic-conflict gate above.
- **Record and look up:** on success, save a tiny cache entry `verdict-<job>-<hash>`; the cheap gate job does a lookup-only restore and outputs `reuse_<job>`. The heavy job skips on a hit (a skipped job is not billed), and `ci-success` accepts that skip **only** when the lookup output says a verdict exists — every other skip keeps its meaning.
- **Completeness is the whole risk.** An undeclared input makes reuse unsound. Declare generously, keep the declaration in one module both the workflow and a guard test read, and have the guard fail when a path the job's commands read is not covered.
- **The promotion is always a full gate.** A `release/* → main` (or equivalent) run never reuses.
- **A local CI replica never treats reuse as PASS** — it has no verdict cache, and NOT-RUN is not PASS.

Start with the most expensive job whose inputs are easiest to bound (accessibility suites are the usual first win) and extend only where the arithmetic justifies the guard.

Don't wire `merge_group` into `ci-success` until at least one real Tier 2 job exists for it to `needs:` — a job with nothing to need is the same "skipped job satisfies a required check" trap as below, just at the trigger level. Until then, `ci-success` stays `pull_request`-only.

## PR-title lint folds into ci.yml

`lint-pr-title` (`amannn/action-semantic-pull-request`) is a job **inside `ci.yml`**, gated `if: github.event_name == 'pull_request'` (a title cannot change once queued, so it is expected to skip on `merge_group`), and one of `ci-success`'s `needs:`. It is never a separate workflow or a separately required check: a separate required check has the merge-queue re-validation problem `CI Success` exists to avoid, and `needs:` cannot cross workflow files. Squash-merge repos lint the PR title (GitHub uses it verbatim as the squash commit subject), with breaking changes marked `!`; repos that don't squash keep commit-level commitlint.

## Concurrency

Every workflow gets a concurrency group:

```yaml
concurrency:
  group: ${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true   # idempotent test/validate/build workflows
```

State-mutating deploy/release/seed workflows use `cancel-in-progress: false` — queue, never cancel.

## PR gating

- Trigger `types: [opened, synchronize, reopened, ready_for_review]`.
- **The event payload's `draft` field lags the `ready_for_review` transition** — a run created right after "ready" can still see `draft == true` and silently skip gated jobs. Where a *required* check depends on a draft gate, read live state via `gh pr view --json isDraft` and fail open (API hiccup → treat as ready).

## Required checks

**A skipped job satisfies a required status check of the same name** — a path-filtered job that skipped lets a PR merge unverified.

- Require exactly one aggregate `ci-success` job that `needs:` all real jobs (Tier 1 + `lint-pr-title`, plus Tier 2 once it exists — see "Two-tier check model" above), so adding or splitting jobs never means editing the branch ruleset.
- A repo with no Tier 2 job yet: `ci-success` runs only on `pull_request` and **fails if a job that had work to do was `skipped`**.
- A repo running the two-tier model: `ci-success` runs on both `pull_request` and `merge_group`, and its skip-check is event-aware — Tier 1/`lint-pr-title` must not skip on `pull_request` (Tier 2 is expected to skip there); Tier 2 must not skip on `merge_group` (Tier 1/`lint-pr-title` is expected to skip there).

## Change detection

Gate each expensive job on a `dorny/paths-filter` job scoped to what that job can actually be affected by; multiple granularities are fine (`code` / `e2e` / a narrower `a11y`).

## Caching

- Cache **nested workspace `node_modules`** (`apps/*/node_modules`, `packages/*/node_modules`), not just the root — key on the lockfile (+ Prisma schema where relevant); gate install on a cache miss.
- Key the **Playwright browser cache on the lockfile-resolved version**, read from the lockfile — a hardcoded version goes stale silently.
- Give parallel jobs **separate Turbo cache namespaces** (`turbo-lint-*`, `turbo-test-*`).
- Warm the cache on the integration branch with a `push:` trigger; use Turbo remote cache (`TURBO_TOKEN`/`TURBO_TEAM`) for cross-runner reuse.

## Capability gates

A workflow needing not-yet-provisioned secrets or a data-plane ships **off by default** behind a `RUN_*` repo variable (`workflow_dispatch` always runs), with a guard step that fails clearly when the variable is on but the secrets are missing.

## Branch rulesets

Branch protection is org-level, applied automatically to every repo — see `integrations.md` for the exact ruleset breakdown. `allowed_merge_methods` is squash on the default branch, merge-commit only on `main`, so squashing a promotion (which breaks version computation) is structurally impossible rather than a documented hope. A two-tier repo also keeps a thin repo-level ruleset carrying nothing but `merge_queue` — the one rule type that can't live at org level.

## Other

- `timeout-minutes` on long jobs (e2e, a11y).
- A bundled Node service gets a **boot smoke test**: run the built bundle in CI and assert it dies at the env-guard, proving every module initialized. A green build does not prove the bundle boots.
