# The CI replica manifest

`bin/ci-replica.sh` reads `.claude/ci-replica.json` from the repo root. The manifest exists so that
the gate is a thing two validators read identically, instead of two agents each interpreting `ci.yml`.

The manifest is **not** generated from `ci.yml` — some CI jobs have no local equivalent and some local
checks are worth running that CI does not. It is hand-written, reviewed, and kept honest by the same
rule as any other config: when it drifts from `ci.yml`, the drift is a finding.

A worked example is in this directory as `ci-replica.example.json`. Copy it, delete what does not
apply, and keep the `"local": false` entries — those are the honest record of what your box cannot
measure.

## Top level

| Field | Type | Required | Meaning |
|---|---|---|---|
| `version` | integer | yes | Schema version. Currently `1`. The script refuses anything else rather than guessing. |
| `jobs` | array | yes | The jobs, in the order they should run. |
| `logDir` | string | no | Where per-job logs are written, relative to the repo root. Default `.ci-replica`. Gitignore it. |
| `env` | object | no | Environment applied to every job. Job-level `env` wins on a key collision. |
| `allowEnv` | array of string | no | Variables passed from the caller's environment to every job, on top of the built-in allow-list below. |
| `unset` | array of string | no | Names on an allow-list that no job may see. Wins over `allowEnv`. |

**Set `"env": {"CI": "true"}` at the top level.** Actions sets `CI=true` in every job, and tools pick
their defaults by it: Vitest fails a stray `.only` and an obsolete snapshot only under CI, Playwright
turns on retries and `forbidOnly`. A replica job without it runs the permissive branch and passes what
CI fails. If the repo caches task results (turbo), make `CI` part of the cache key too, or a result
computed without it is replayed for a run with it.

### What a job can see

A runner starts from an empty environment, so a job does too. It gets these names when the caller has
them set, then the manifest's `env`; every other variable and exported shell function is removed.

- `PATH HOME USER LOGNAME SHELL LANG LC_* TERM TMPDIR XDG_*`
- `NVM_DIR ANDROID_* JAVA_HOME`, and `LD_LIBRARY_PATH`: a box without root keeps there the shared
  libraries a runner installs system-wide, and Chromium does not start without them
- `NODE_AUTH_TOKEN GH_TOKEN GITHUB_TOKEN`
- `CI_REPLICA_BASE`
- `with-check-lock.sh`'s `CHECK_*` knobs, bare or under a repo's `envPrefix`, and the lease names
  `FLEET_HOLDER FLEET_LEASE_* SANDBOX_LEASE_HOLDER`
- `npm_config_registry` and `npm_config_replace_registry_host`, only when the registry is a
  `127.0.0.1` mirror (`degraded-registry.md`)

A credential an agent shell exports is absent, so a module that throws without it fails here as it does
in CI, and no job reaches a live service by accident. `BASH_ENV` is absent too, so a `bash -c` step
cannot re-source a profile and point a run at another product's database. Allowed values are inherited,
never passed as arguments, so a token does not show in `ps`. The manifest's `env` values do, so a
secret belongs in `allowEnv`, not `env`.

A job that needs something else names it in `allowEnv`, globally or on the job: a sandbox-minting
token, or a knob for this box (`A11Y_WORKERS`). Prefer the job, so the others stay clean. Every
`requiresEnv` name is allowed implicitly. Do not list a name just because a job failed without it: if
CI does not set it either, the failure is the finding.

## A job

| Field | Type | Required | Meaning |
|---|---|---|---|
| `name` | string | yes | Unique. What `--job` selects and what the table and log file are named after. |
| `commands` | array of string | yes | Run in order, in the repo root. A non-zero exit fails the job and skips its remaining commands. Empty for a `"local": false` job. |
| `env` | object | no | Job-scoped environment, merged over the top-level `env`. |
| `allowEnv` | array of string | no | Job-scoped names, added to the top-level `allowEnv`. |
| `unset` | array of string | no | Job-scoped unsets, added to the top-level `unset`. |
| `local` | boolean | no | Default `true`. `false` means this job **cannot** run here — a macOS runner, a hosted scanner. Reported NOT-RUN every run. |
| `localReason` | string | when `local` is `false` | Why, and where it is verified instead. Printed in the table so the gap is visible, not inferred. |
| `needsDataPlane` | boolean | no | Default `false`. The job talks to a real database or a shared test branch. Skipped as NOT-RUN unless `--data-plane` is passed. |
| `dataPlaneReason` | string | when `needsDataPlane` | What it touches and how to provision it. |
| `budgetSeconds` | integer | no | Wall-clock expectation. Over it, the job is still PASS but is flagged `over budget`. |
| `mutatesTree` | array of glob | no | Paths this job is ALLOWED to leave changed in the working tree. Anything else it changes fails it — see below. |
| `withoutFiles` | array of path | no | Paths that must be ABSENT while this job runs. The runner moves each aside before the job's commands and puts it back afterwards, including when the job fails or the run is interrupted. Repo-relative; an absolute path or one escaping the root is refused. |
| `requiresEnv` | array of string | no | Variables the job cannot measure anything without, such as an ops-channel API key. Absent or empty in the runner's environment, the job is NOT-RUN with `not run: <VAR> is unset`, never a PASS. Source the key before running; the check reads the runner's own environment. Implies `allowEnv`. |
| `unmeasuredExitCodes` | array of integer | no | Exit codes a command uses to mean "could not read the thing" rather than "read it and it is wrong" (an unreachable API). A command exiting with one makes the job NOT-RUN (`unmeasured: exit N`), which `fleet-merge.sh` refuses unless `--allow-not-run` names it. Every other non-zero exit stays a FAIL. |

A command containing a newline is rejected at load: the plan is one command per line, and a multi-line
entry would silently run only its first line. Put a multi-step sequence in a repo script and name the
script here.

## The tree guard

Every job runs against **one** working tree, in sequence. A job that writes into
it silently changes what every later job measures, and GitHub Actions cannot see
this class of failure at all, because it gives each job its own checkout.

It is not hypothetical. MuscleBuddy's `build:budget` gained a `prebuild` step so
the gate would measure the catalogue Vercel compiles in; it did, and then left
the fetched catalogue in the tree. `marketing-budgets` runs before `a11y`, so the
axe sweep scanned show routes the committed tree does not have and reported a
WCAG violation on a page that exists in no commit. Two validators read that as a
real accessibility regression before anyone found the cause.

So the runner snapshots `git status --porcelain -uall` before each job and again
after, and a job that leaves an undeclared change fails with exit 91:

```
    ! tree-guard: marketing-budgets changed undeclared files:
        apps/web/src/data/db-shows.generated.ts
        Every later job now measures a tree no commit describes.
        Restore them, or declare them in this job's `mutatesTree`.
```

Three things about it are deliberate:

- **It runs after a FAILING job too.** Otherwise the first red job hides the dirt
  it left for the next one — and a timed-out or half-finished command is exactly
  when a tree gets left mid-write.
- **`-uall`, not plain `--porcelain`.** Git collapses a newly created directory
  to `gen/`, and then no file-level pattern in `mutatesTree` can ever match what
  is inside it.
### `withoutFiles` — a file whose mere presence changes the answer

Some jobs are only meaningful against a tree that does NOT contain a given
file. Two of MuscleBuddy's did, for unrelated reasons: an authenticated axe
scan inherited a live Supabase session from `apps/web/.env.local` and hung on
the sign-in screen, and a native build declared `VITE_API_URL` to mirror CI
while the same `.env.local` said `localhost`, so the repo's ambient-env guard
failed the job on the disagreement in about seven seconds.

Both were carried as prose in `$localDeviations` — "move the file aside, run,
put it back" — which is not enforcement. A validator who forgot got a failure
whose message pointed somewhere else entirely; the native one read as a stray
shell export.

```json
{
  "name": "native",
  "withoutFiles": ["apps/web/.env.local"],
  "commands": ["npm run build:native"]
}
```

The move and the restore belong to the runner, not to a human's memory. The
restore runs after a FAILING job and on SIGINT/SIGTERM too — a run that aborts
leaving a repo's `.env.local` renamed is worse than the problem the field
solves. It also runs before the working-tree check, so a moved-aside file never
reads as the job having deleted it.

Name the field for the mechanism, not the case: `.env.local` is simply the
first path that needed it.

- **An intentional write is DECLARED, beside `local` and `needsDataPlane`.** A
  job that is supposed to write says so in the manifest, which makes it
  reviewable rather than discovered. Entries are `fnmatch` globs against the
  repo-relative path.

`--no-tree-guard` turns it off for a run. That is for debugging the guard itself;
a job that legitimately writes wants `mutatesTree`, because the flag disables the
check for every job at once.

## The base a diff is measured against

A PR's diff-scoped checks (a secret scan over `base..HEAD`, a conflict-marker grep, a migration-order
check) read the PR's base, which a local run does not have. The runner's `--base REF` exports
`CI_REPLICA_BASE=REF` to every job; a manifest reads it with its own default:

```json
"commands": [
  "base=$(git merge-base \"${CI_REPLICA_BASE:-origin/dev}\" HEAD) && n=$(git rev-list --count \"$base..HEAD\") && [ \"$n\" -gt 0 ]",
  "base=$(git merge-base \"${CI_REPLICA_BASE:-origin/dev}\" HEAD); gitleaks detect --log-opts=\"$base..HEAD\" --exit-code 1"
]
```

The first command is the one that matters. A promotion head sits ON its default base, so the range is
empty, and every scan of an empty range reports clean having read nothing. Refuse a zero count the
way CI does, and gate a promotion with `--base origin/main`. The runner refuses a `--base` that does
not resolve, so a missing fetch fails the run rather than every diff check.

## Step-level parity: `$ciSteps`

Matching job names catches a new CI job and misses a new STEP in an existing one, which is how CI grows
most of the time. The runner ignores every `$`-prefixed key, so a repo can record, per job, how each
named CI step is replicated:

```json
"$ciSteps": {
  "Typecheck": { "by": "turbo run typecheck" },
  "Upload coverage": { "notRun": "An artifact upload; nothing is judged." }
}
```

`by` names a substring of one of the job's commands; `notRun` says why the step has no local twin. A
repo test then asserts, per runnable job, that the set of named steps in the workflow equals the keys
of `$ciSteps` in both directions, that every `by` matches a command, and that every repo script the
CI step's `run:` invokes appears in the job's commands (or in a script they call). MuscleBuddy's
`scripts/ci/ci-replica-coverage.test.ts` is the worked version, and it reads a reusable workflow
(`uses: ./.github/workflows/x.yml`) for the job that calls one.

## Reading the result

`PASS` and `FAIL` mean what they say. **`NOT-RUN` never means PASS** — it means the gate has a hole,
and the summary names each hole so the validator's report on the coordination issue can carry it.
A wave merged on a table containing a `NOT-RUN` job is a wave merged with that job unverified, which
may be entirely fine and must be stated rather than assumed. Stating it does not repay it: a
window's NOT-RUN jobs are debts, and they are listed in an owed-verdicts ledger (see
`degraded-mode.md`) so the first run that can pay them does.

### `verdict.json`

Every run, full or `--job`, writes `<logDir>/verdict.json` and prints its path and `sha256=`. It is
the merge authorization in degraded mode, so its fields are a contract with `bin/fleet-merge.sh`:

| Field | Meaning |
|---|---|
| `schema` | `2`. Schema-1 files (no `machine`, no `selectedJobs`, no per-job times) are still read. |
| `sha`, `treeClean` | The HEAD the run started from, and whether the working tree was clean then. |
| `machine` | `CI_REPLICA_MACHINE_ID`, else the hostname. |
| `full`, `selectedJobs` | `full` is true with no `--job`; otherwise `selectedJobs` lists the names selected. |
| `manifestSha256` | sha256 of the manifest file the run read. |
| `finishedAt` | UTC time the run ended. |
| `jobs[]` | Per job in manifest order: `name`, `result` (PASS/FAIL/NOT-RUN), `local`, `needsDataPlane`, `selected`, `detail`, and `startedAt`/`finishedAt` (UTC, null for a job that did not run). |
| `exit` | 1 if any job FAILed, else 0. |

`fleet-merge.sh` accepts one full verdict alone, or several verdicts (`--verdict` repeated) whose
union covers every job the base branch's manifest runs locally. Every file must carry the PR head's
`sha`, `treeClean: true` and the same `manifestSha256`, equal to the base's manifest; one file that
fails any of these refuses the set. Per job, the latest PASS or FAIL row across the files wins,
ordered by the row's `finishedAt` (else the file's), FAIL winning a tie. NOT-RUN rows never cover a
job and never override a result. The merge refuses on any effective FAIL and on any local job with no
effective PASS, naming it, unless `--allow-not-run` excuses it.

`$`-prefixed keys, at the top level and on a job, are documentation nothing reads, so both comparisons
ignore them: a head manifest that differs from the base's only in notes is the same gate and needs no
flag. `ci-replica.sh --base REF` without `--manifest` compares the two the same way before the first
job and warns when they differ, so a run `fleet-merge.sh` would refuse is known up front.

A promotion whose head changes the manifest together with the code a command checks cannot pass the
base's manifest. `--accept-head-manifest` lets the verdict carry the head's hash instead, only when
the two manifests differ solely in `commands` and `expect*` fields of jobs present in both: no job
added or removed, no other field changed (`local`, `needsDataPlane`, `requiresEnv`, ...), and no job
whose commands the head emptied. The job list still comes from the base, and the published comment
records both hashes. Any other difference refuses.

An `over budget` flag is ambiguous on its own: over budget when run **alone** is structural, over
budget only **in-suite** is contention from sibling agents. Re-run the one job with `--job <name>`
before treating it as a finding.

## A check the workflow delegates to a shared action

When a consumer's workflow runs a check through a `GarrettMakesItLLC/ci` composite action
(`uses: GarrettMakesItLLC/ci/actions/check-action-pins@v1`) instead of a repo script, the replica
still has to run that check, or the job reads PASS over nothing. `bin/run-shared-action.sh` runs the
action locally at the ref the workflow pins, through ci's `scripts/run-composite.py`:

```json
"commands": ["~/dotclaude/bin/run-shared-action.sh check-action-pins --ref v1 --input workflow-dir=.github/workflows"]
```

It refuses an action it cannot run faithfully (a nested `uses:`, a step `if:`) before executing any
step, so an unsupported action fails the job rather than passing it.

## Where the manifest lives

One per repo, at `.claude/ci-replica.json`, committed. It is config, not scratch — a validator on
another machine reads the same file, which is the whole point.
