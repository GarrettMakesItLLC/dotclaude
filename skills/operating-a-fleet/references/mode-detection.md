# Knowing which mode a repo is in

Everything else in this skill branches on one question — what authorizes a merge — and for a long
time the only way a machine answered it was a human saying so. That fails in the direction that costs
most: a session opens PRs and waits on a gate that was refusing jobs before the session started, and
reads an empty check list as a green one.

`bin/fleet-mode.sh` answers it automatically, per repo, and `hooks/fleet-mode-report.sh` puts the
answer in front of every session at SessionStart. It is silent when CI is healthy and no degraded mode
is declared, because a banner on every session is a banner that gets ignored and then disabled.

## Two facts, two different kinds of source

Conflating these is what makes a marker file go stale exactly when it matters.

| | **Is CI answering?** | **Has degraded mode been authorized?** |
|---|---|---|
| Observable? | Yes, and it changes with nobody editing anything | No — it is a decision, not a state |
| So it is | **probed**, live, every few hours | **declared**, in `.claude/fleet-mode.json`, committed |
| Authority | the probe, always | standing owner policy; the repo declares it |

The declaration is a committed file rather than a gitignored dotfile because the skill's rule holds
here too: coordination lives on the remote. A committed file is remote state — every machine that
pulls reads the same one. What it must never be is the *only* source, which is the next section.

## The probe, and why its signature is specific

**The annotation decides first.** A job of a recent failed run that executed zero steps and is
annotated "recent account payments have failed or your spending limit needs to be increased" is a
refusal, however many earlier or concurrent runs executed: a stop can begin mid-window, or reach only
the late jobs of one run. The probe reads at most three failed runs among the newest eight. The first
gating run (push, pull request, merge group, manual) that starts after a refused one and succeeds
clears it, which is how coming *out* of a billing stop is detected.

Where no annotation is readable, the shape of the runs stands in. A billing stop does not look like a
test failure. It is recorded in one of two shapes, and the probe reads both:

- **`failure`**: GitHub accepts the run, never hands it to a runner, and marks it failed within a
  couple of seconds of starting, with jobs that executed **zero steps**.
- **`startup_failure`**: the run is rejected before any job exists (an account lock reads
  `path: BuildFailed`, an empty `name`, start == end). It has no duration to test, and it is never a
  test failure, so every one counts as a refusal.

From one page of `repos/<slug>/actions/runs`, the shape is a refusal only when three signals
hold together, because each alone has an innocent explanation:

1. **several** instant failures or startup failures — one fast flaky job does not repeat like that;
2. across **more than one workflow** (workflows are told apart by id, since a refused run can have an
   empty name) — a repo does not break every workflow at once. A run of three or more
   `startup_failure`s satisfies this on its own, so a repo with a single workflow is still detected;
3. and the **most recent** run is one of them — otherwise it is history, not the present.

A repo with a single job that fails in two seconds therefore reads as normal, which is correct: that
is a bug in the repo, not a refused runner. By shape alone, a repo whose newest run executed reads as
healthy even with refusals behind it.

Self-hosted runners keep working through a billing stop, so a refused repo can still show one long
job inside an otherwise-instant run. The refusal test runs first for exactly that reason.

## What a stale declaration looks like

Because the probe is the authority on CI health, a declaration that went stale is **caught rather than
believed**:

- `refused` + declared `degraded` → degraded mode, and the banner says what to do in it.
- `refused` + nothing declared → the trigger, observed. The banner says there is no gate right now,
  that degraded mode is standing owner policy (allowed when the local CI replica passes), and to declare
  it on the coordination issue and proceed.
- `healthy` + declared `degraded` → **stale declaration.** Actions is running jobs again while every
  machine still reads a mode this repo is no longer in. Leaving degraded mode is not automatic — the
  last integrator says so on the coordination issue and restores the rules.
- `healthy` + nothing declared → silence, unless an `owedVerdicts` ledger has unpaid items → **verdicts owed**.
- no workflows and no runs → says so: nothing gates a merge here but what you ran locally.
- unreadable (no `gh`, no network, an unparseable response) → says **unknown**, and never guesses.
  A confidently wrong answer here tells a session to trust a gate that is not running, which is worse
  than no answer at all.

## Detecting it mid-session

The SessionStart banner only covers a session that opened after the refusal. A session already running
meets it as a PR whose checks never post, a run that fails within seconds with zero steps, or a
`startup_failure`. Any of those is the trigger: run `bin/fleet-mode.sh report --dir <repo>` to confirm,
then declare degraded mode and proceed. No one authorizes it — it is standing owner policy, and
`authorized_by` in the declaration records that (`"standing-policy"` when an agent declares it).

## The declaration file

`<repo>/.claude/fleet-mode.json`, committed:

```json
{
  "mode": "degraded",
  "issue": "GarrettMakesItLLC/MuscleBuddy#8137",
  "authorized_by": "garrett",
  "since": "2026-09-20"
}
```

Only `mode` is required (`normal` or `degraded`); `issue` is the standing coordination issue, echoed
into the banner so a session knows where to read and report. `owedVerdicts`, optional, is the
repo-relative path of the ledger of verdicts a degraded window left unmeasured (see `degraded-mode.md`,
"Leaving degraded mode"); the banner lists its unpaid items, and a `normal` repo with any unpaid is not
silent. A named ledger that cannot be read is reported as unreadable, never as nothing owed. Absent, unparseable, or carrying any
other mode value, the file is treated as not declared — a malformed file must never be able to assert
degraded mode by accident.

## Cost

`report` is cache-first. A warm cache is a single small file read — tens of milliseconds, the same
tier as the account-ledger hook. A soft-stale cache (default 30 minutes) is served immediately while a
detached refresh updates it for the next session, so nothing waits. Only a cold cache, or one older than
`FLEET_MODE_STALE_MAX` (default 24 hours), pays the one bounded `gh api` call in the foreground — once per repo, not
once per session.

`status` answers from the cache only while it is younger than `FLEET_MODE_SOFT_TTL`, and otherwise
re-probes in the foreground.

```bash
bin/fleet-mode.sh status          # what this repo is in, human-readable, always prints
bin/fleet-mode.sh --repo OWNER/NAME   # the same for a named repo, from any directory (the action defaults to status)
bin/fleet-mode.sh probe           # force a live re-probe and refresh the cache
bin/fleet-mode.sh probe --json    # the raw verdict
bin/fleet-mode.sh clear           # drop the cached verdict for this repo
```

Environment overrides, for a machine that wants different timing:
`FLEET_MODE_SOFT_TTL`, `FLEET_MODE_STALE_MAX`, `FLEET_MODE_PROBE_TIMEOUT`, `FLEET_MODE_CACHE_DIR`.
