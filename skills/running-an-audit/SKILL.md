---
name: running-an-audit
description: Use when running or scoping an audit, gap analysis or compliance review (a11y, privacy, security, perf, UX, data integrity) and deciding its depth. Not for reviewing a working diff.
---

# Running an audit

An audit is **a scoped question, answered against a named target, with evidence, whose every finding lands somewhere.** Miss any of those four and it isn't an audit — it's an opinion that will be re-derived next quarter.

The method is here. The realm checklists are in `references/` — load only the realms in scope:

| Realm | Reference |
|---|---|
| Accessibility (WCAG 2.2 AA; physical space ADA/ASTM/IBC) | `references/accessibility.md` |
| Privacy & data processing (GDPR Art. 30, consent, retention) | `references/privacy-data-processing.md` |
| Legal & consumer protection (FTC, ROSCA, COPPA, DMCA, CPRA) | `references/legal-compliance.md` |
| Security, authz & tenant isolation | `references/security-access-control.md` |
| Feature completeness & gap analysis | `references/feature-completeness.md` |
| Competitor & market analysis | `references/competitor-analysis.md` |
| Data integrity & safety-critical paths | `references/data-integrity-safety.md` |
| Performance & operability (server side) | `references/performance-ops.md` |
| Client delivery & perceived performance | `references/web-delivery-performance.md` |
| Resilience & dependency concentration | `references/resilience-dependencies.md` |
| UX coherence | `references/ux-coherence.md` |
| Responsive & mobile | `references/responsive-mobile.md` |
| Site hygiene & launch tells | `references/site-hygiene-launch-tells.md` |
| SEO & metadata | `references/seo-metadata.md` |
| Answer-engine visibility (GEO) | `references/answer-engine-visibility.md` |
| Growth, ads & conversion instrumentation | `references/growth-ads-conversion.md` |
| Email & sending-domain deliverability | `references/email-deliverability.md` |
| Off-site presence (social accounts, ad accounts, analytics property, listings) | `references/offsite-presence.md` |
| Visual anti-slop (product/design counterpart to `avoiding-ai-slop`) | `references/visual-anti-slop.md` |
| Architecture & code health (boundaries, duplication, docs drift) | `references/architecture-code-health.md` |
| Test & CI gate integrity (which green checks can go red) | `references/test-ci-gate-integrity.md` |
| Database & migrations (migration safety, catalog drift, indexes) | `references/database-migrations.md` |
| Native app (Capacitor wrapper, store compliance) | `references/native-app.md` |
| Developer experience & agent tooling | `references/developer-experience-agent-tooling.md` |
| Workspace hygiene (stale checkouts, gone branches, orphaned worktrees, caches) | `references/workspace-hygiene.md` |
| Domain-science validity (formulas, thresholds, cited sources) | `references/domain-science-validity.md` |
| Observability & cost | `references/observability-cost.md` |
| Product & spec coherence (tiers, flags, invariants) | `references/product-spec-coherence.md` |
| Business-logic claim fulfilment (claims × situations, end to end) | `references/business-logic-claims.md` |
| User journeys (persona x situation, shared-surface ownership) | `references/user-journeys.md` |
| i18n, units & time | `references/i18n-units-time.md` |
| API contract quality | `references/api-contract-quality.md` |

A realm not listed still runs on this method — write the checklist as you go and add the reference file in the same PR. **The table is the index: a file in `references/` missing from it, or a row pointing at no file, is drift and gets fixed in the PR that finds it.**

Several realms deliberately share a surface and must not each re-derive it. Where two files name the same finding, file it once in the more severe realm and tag the other — the pairs that recur are client-rendered marketing pages (`web-delivery-performance` / `seo-metadata` / `answer-engine-visibility`), consent-gated tags (`growth-ads-conversion` / `privacy-data-processing`), conversion events defined on-site and keyed/bid on in the ad and analytics accounts (`growth-ads-conversion` / `offsite-presence`), fabricated proof and metrics (`visual-anti-slop` / `legal-compliance` / `data-integrity-safety`), and icon-button naming (`accessibility` / `ux-coherence`).

## The two laws

**1. Gate it, or it recurs.** A finding whose fix ships without a check that fails on its return will be found again by the next audit — and the fix will be written again, slightly differently, next to the last one. Every finding's issue names its gate: the test, the lint rule, the CI job, or the generated-artifact drift check that makes the finding un-reintroducible. Where a finding genuinely cannot be gated (owner action, a judgement call, an external dashboard), the issue says so explicitly. "Fixed" without a gate is a deferral dressed as a resolution.

**2. Verify the guard fires, against the real regression.** A guard that exists and never runs is the most expensive outcome available: it converts an open problem into a false pass. Before trusting any check — existing or newly added — confirm it goes red. Restore the genuine defect to do it: `git checkout <sha-that-had-the-bug> -- <path>`, or `git checkout origin/<trunk> -- <path>` where the defect predates the branch. A hand-written approximation can be strictly *easier* than the real thing — unused where the original was used, shallower where it was nested, synthetic where it interacted with a second file — and passing it proves nothing. If the guard does not fire on your hand-written break, the first hypothesis is that the break is wrong, not the guard. **Commit before you break anything on purpose**, so the revert cannot take unrelated uncommitted work with it.

**A pass is only evidence once a known-bad input has been shown to fail.** Two ways a green result means nothing, both observed:

- **The subject was exempt.** Many guards carry a legitimate exemption — a config repo whose own files are the live config, a path allow-list, a branch filter. Running the check against an exempted subject returns a pass that says nothing about the check, and reads exactly like "does not reproduce."
- **The subject was stale.** A hook, skill, shared action, or vendored config that is behind its source produces failures that look like defects in the thing under test. **`git log -1 -- <the file that misbehaved>` is the one-line disproof**, and it is the same check as comparing an installed version against the lockfile — pointed at your tooling instead of your dependencies. Run it before reporting any tool as broken; a correct diagnosis of a stale artifact is still a wrong finding. Specifically look for `continue-on-error`, a job that isn't a required check, a lint override whose glob doesn't match the files, an invariant with no enabled-path coverage, and a report generator whose every severity bucket is empty.

The general shape, which is not limited to CI: **a valid, well-formed, correctly-sized artifact whose content is absent, where nothing failed.** It is worth checking for by name, because every instance looks like success:

- A guard that reads a parsed corpus — the *correct* design — and scans zero fields, because a heading was renamed or a glob stopped matching.
- A reachability check that asserts a route is *registered* while its built artifact is missing.
- A permission guard that is implemented, correct, and covered by passing tests, and attached to no production route.
- A rewrite that answers `200` with the homepage for a path that does not exist, so `llms.txt` and `sitemap.xml` return success and HTML.
- An error path that converts every failure into a silent `false`, making the `catch` blocks downstream of it unreachable.
- A media pipeline returning a correctly-sized, correctly-encoded, silent audio buffer.

**The same shape occurs across an API boundary, where it is harder to see and the only available check is different.** A write to an external system can be accepted, answered `200`, and not do what it was asked:

- A provisioning endpoint that accepts a field its own SDK documents, returns a well-formed object, and silently drops it — creating the resource in the opposite state from the one requested.
- A configuration write whose success response reports the value sent rather than the value stored.

So for any step that writes to a system you do not control — DNS, an ESP, an ad platform, a payment provider, a hosting API — the question is: **does the write API confirm the field it accepted?** A mutation *reporting* success is not evidence. Only a read-back is. Where an audit's own remediation includes a provisioning step, the step is not complete until re-read.

**And the sharper form of the rule: ask whether the expected size is derived from something the same edit cannot change.** A non-empty assertion is not enough — the worst instances are *partially* vacuous, where a real corpus is scanned and one field is missed, so no count looks wrong. A floor typed into the test is a floor someone lowers when it fails; a floor read from the filename, from a declaration inside the document, or from the router breaks that loop. Prefer an expectation the change under test cannot reach.

## Scope before you look

Write these four down before reading any code. An audit that starts by reading code produces a list of whatever happened to be interesting.

- **The question**, in one sentence, answerable yes/no or as a gap list.
- **The target**, nameable and pinnable: `origin/<branch> @ <sha>`, a deploy URL, a released artifact — not "the app". A finding against an unnamed target can't be reproduced or retired. **Name the branch, and resolve the sha from that branch explicitly** — a repo's default branch is often `dev`, so `commits/HEAD` gives you `origin/dev` while you write `origin/main`, and every finding then points at a tree the reader cannot check out. Verify the sha is on the branch you claim before dispatching.
- **The realms** in scope, and the ones deliberately out.
- **The depth**, below.

State the scope in the epic body. Half the re-scoping cost is that nobody could tell what the last audit covered.

## Depth

| Depth | Shape | Output |
|---|---|---|
| **sweep** | One realm, one pass, inline. Answers "is this broadly OK?" | Findings in the reply; an issue for each that survives verification. No epic, no milestone. |
| **realm** | One realm, exhaustive: enumerate the entire surface (every route, every form, every outbound call), then check each. Dispatch one auditor per sub-surface when the surface is wide. | Epic as index + issue per finding. Milestone if the findings are a batch of work. |
| **launch-readiness** | Every user-facing and compliance realm, one dispatched auditor per realm, in parallel. Reproduce what can be reproduced. Adversarial self-check on every finding. | Dated milestone (`Pre-Launch Audit (YYYY-MM-DD)`), epic index with severity buckets, one issue per finding. |
| **full-spectrum** | Every realm in the index, engineering-health realms included (architecture, test/CI gate integrity, database & migrations, API contracts, DX & agent tooling, observability, i18n/PWA/realtime). Same dispatch shape as launch-readiness. | Dated milestone (`Full-Spectrum Audit (YYYY-MM-DD)`), same epic contract. |

Depth rungs are named by coverage, not by business milestone — "launch-readiness" reads as a scope to the person asking for "deep and wide, every area", and it is narrower than that.

Escalate depth for anything gating a launch, a legal position, or a claim made to users. Default to **sweep** when the question is "did I break something" — that's a review, and `/code-review` is cheaper.

## Dispatching auditors

For **realm**, **launch-readiness** and **full-spectrum** depth, fan out with the `domain-auditor` agent — one per realm or sub-surface, in a single batch. Its standing instructions cover evidence, adversarial self-check, and returning findings rather than fixes. Give each auditor: the target ref, its realm's reference file, the scope boundary, and the dedupe source (below). Never let two auditors share a surface — overlapping findings cost more to reconcile than they cost to find.

**File the epic shell before dispatching, and hand every auditor its number.** The epic body is the live dedupe list — auditors that read it deduped; auditors handed a skip-list in a scratchpad file re-found wave-1 findings anyway. On a second wave, the brief says `skip #A–#B` and points at the epic again.

**Long reports do not survive the return channel.** A final result over a few thousand characters comes back as `[result truncated — ask the agent for the rest via SendMessage]`. `domain-auditor` has no `Write` tool: the brief mandates delivery via `SendMessage` in numbered parts of ≤6,000 characters, then a one-paragraph summary as the final reply. The lead saves each part to a named file in its scratchpad (or the repo's audit directory) as it arrives; auditors never write the file themselves.

**An auditor that reads production gets exactly one query helper, written by the lead.** Use the direct (session) database URL, with each query wrapped in `BEGIN READ ONLY; …; ROLLBACK`. Left to themselves, auditors write their own helpers, and the "safe" one they reach for is a session-level `default_transaction_read_only` on the transaction-pooler URL. A pooler shares backends across clients, so that setting leaks into the production app's own connections and fails its writes. Auditors never write a connection string to a file.

**A fan-out is resumable or it is re-run from scratch.** Auditors share one failure domain (the account limit, a harness restart), and they all stop in the same minute. Persist each report to durable storage as it arrives, and keep one `STATE.md` per audit with a row per realm — `complete` / `partial` / `missing`, plus merge decisions — so an interruption costs a re-dispatch of the missing rows with the skip range, not the whole batch. A second independent pass over a realm often finds the deeper class of defect; both blockers in one audit came from wave two.

## Dedupe before filing

This is what goes wrong most, and it's what makes an audit feel like a re-run.

- **Dedupe against closed issues, not just open ones.** A code-scanning pass re-derives every gap from the absence of code, so completed work is invisible to it unless you look for the closure.
- **Grep the owner-action ledger** (`docs/owner/completed-external-actions.md`, or the repo's equivalent) before filing anything about an external or dashboard-configured action. Registering an agent, standing up a monitor, setting a provider setting — none of these leave a trace in the repo, and re-asking for them is the single most common false finding.
- **Never infer "missing" from the absence of code for anything configured outside the repo.** Check the platform (Vercel/Railway/Supabase/Stripe MCPs), or file it as owner action with the literal steps.
- **Two audits that would overlap become one epic with sub-tracks.** Noticing the overlap and running them separately anyway is the failure — the reconciliation lands on whoever triages.

## A finding

```
Severity: 🔴 blocker | 🟠 high | 🟡 medium | 🟢 quality | 👤 owner action
Problem:    what is wrong, in one sentence, in terms of consequence
Evidence:   path/to/file.ts:120 — and, where the code runs, a reproduction
Fix:        the change, specific enough to estimate
Gate:       the check that fails if this returns — or why it can't be gated
Source:     <realm> audit, <target ref>
Confidence: high | medium — and what would raise it
```

- **Evidence is a `file:line`, a reproduction, or a cited clause. Otherwise it isn't a finding**, it's a suspicion — either verify it or report it as an open question.
- **Truncated output proves presence, never absence.** A listing cut by `head`, `tail`, or a result limit can confirm the thing you saw is there; it cannot establish that anything is missing — `git ls-tree … | head -40` once "proved" a whole package had not shipped because `packages/` sorted after the cut. Negative findings are the ones acted on destructively (closed, deleted, re-scoped), so they need a command whose completeness is guaranteed: `wc -l` first, `grep -c`, `test -e`, `ls-tree <specific path>` — not a capped list read as exhaustive.
- **Reproduce before filing** anything you can run. A finding that survives contact with the actual engine is worth ten that were reasoned about.
- **Every cited figure traces to published text**, read not recalled. A number in a compliance finding that can't be traced to its source is a bug, not a default.
- **Undecidable from available data ⇒ report it as undecidable, naming the criterion's own exception clause.** Do not apply the conservative figure and flag it anyway: over-flagging teaches the owner to ignore the rule, which costs more than the miss.
- **Batch the low-severity tail into one issue** with lettered sub-findings, each carrying its own `file:line`. Fifty issues of frontend polish is a tracker denial-of-service.

## Output contract

Findings land as tracked work — see **managing-work-with-issues** for the epic/milestone axes and the status rules. `blocked` findings need their `## ⛔ Owner action required` steps; `waiting` findings need `## ⏳ Waiting on #N`.

The epic is the index, and it carries four sections an audit is not finished without:

1. **Findings**, in severity buckets, each linking its issue.
2. **Verified safe, no change needed** — what was checked and held. Without this, the next audit re-checks everything, and a later regression can't be dated.
3. **Not verified** — what the method could not reach. Live-app behavior, external dashboards, anything a static read can't settle. State it plainly; an unstated limit reads as coverage.
4. **Findings that did not become issues** — deduped-away, deliberately declined, or judged not worth building, each with its evidence chain. A decision *not* to build something is the most expensive thing to re-litigate; record it here so it isn't.

## Generated audit artifacts

A compliance record, evidence file, or coverage report that is generated must be regenerated by CI and drift-checked — otherwise it silently goes stale, and then blocks unrelated work the day someone notices. **But shape the artifact for parallel change**: one whole-repo file that every PR regenerates (a single OpenAPI document, a sitemap, a numbered spec section) becomes a global lock under N concurrent PRs — each merge invalidates every other PR's copy, no merge ref means no CI, no CI means no auto-merge, and the orchestrator ends up serially rebasing a chain at ten minutes a landing. Prefer one snapshot file per unit (per route, per model) so disjoint changes touch disjoint files, or a regenerate-on-merge job; and when a sweep dispatches many PRs that all touch a shared artifact, name it in the brief and stagger the merges on purpose. Pair it with the inverse check too: an entry in the register that the published policy no longer discloses is as much a finding as one the policy discloses and the register omits.

And **evidence expires.** A control passing on a pull request proves something about that pull request — not that the system was compliant on any date. Where a date matters (legal, certification), the evidence lane is scheduled, writes one dated artifact per run to a durable location, and **records red days rather than skipping them**: a failed run is the finding.
