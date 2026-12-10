import { McpServer } from "@modelcontextprotocol/sdk/server/mcp.js";
import { z } from "zod";
import {
  cacheKey,
  cachedGet,
  errorResult,
  ghGraphQL,
  ghPaginate,
  ghRequest,
  invalidate,
  jsonText,
  repoParam,
  resolveRepo,
} from "../github.js";
import { getChecksSummary } from "../checks.js";
import { setIssueStatus } from "../issue-status.js";
import { actorLogins, pick, slimComment, slimPr, type RawPull } from "../slim.js";

interface PullRequest {
  number: number;
  title: string;
  state: string;
  draft: boolean;
  mergeable: boolean | null;
  mergeable_state: string;
  head: { ref: string; sha: string };
  base: { ref: string };
  html_url: string;
  body: string | null;
}

async function fetchPr(repo: string | undefined, number: number) {
  const { owner, name } = await resolveRepo(repo);
  return ghRequest<PullRequest>(`/repos/${owner}/${name}/pulls/${number}`);
}

export function registerPrTools(server: McpServer): void {
  server.registerTool(
    "pr_list",
    {
      description:
        "List pull requests in a repo (returns up to `limit` items, following pagination).",
      inputSchema: {
        repo: repoParam,
        state: z.enum(["open", "closed", "all"]).default("open"),
        base: z.string().optional().describe("Filter by base branch name."),
        head: z
          .string()
          .optional()
          .describe('Filter by head, formatted "user:ref-name" or "ref-name".'),
        limit: z.number().int().positive().optional().describe("Max items (<=1000, default 30)."),
        fields: z
          .array(z.string())
          .optional()
          .describe(
            "Project each PR down to just these keys (e.g. [\"number\",\"title\",\"state\"]) " +
              "— cuts response size for a dedupe/skim pass across many PRs. Omit for the full " +
              "slimmed shape.",
          ),
      },
    },
    async ({ repo, state, base, head, limit, fields }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const data = await ghPaginate<RawPull>(`/repos/${owner}/${name}/pulls`, {
          query: { state, base, head },
          limit,
        });
        return jsonText(data.map((p) => pick(slimPr(p), fields)));
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_view",
    {
      description: "View a single pull request with merge/branch details.",
      inputSchema: {
        repo: repoParam,
        number: z.number().int().positive().describe("Pull request number."),
      },
    },
    async ({ repo, number }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const pr = await cachedGet(cacheKey("pr", `${owner}/${name}`, number), () =>
          fetchPr(repo, number),
        );
        return jsonText(slimPr(pr, { body: true }));
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_create",
    {
      description: "Create a pull request.",
      inputSchema: {
        repo: repoParam,
        title: z.string().describe("PR title."),
        head: z.string().describe("Branch with your changes."),
        base: z.string().describe("Branch you want to merge into."),
        body: z.string().optional().describe("PR description (markdown)."),
        draft: z.boolean().optional().describe("Open as a draft PR."),
      },
    },
    async ({ repo, title, head, base, body, draft }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const data = await ghRequest<RawPull>(`/repos/${owner}/${name}/pulls`, {
          method: "POST",
          body: { title, head, base, body, draft },
        });
        return jsonText(slimPr(data));
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_update",
    {
      description: "Update a pull request (title, body, base branch, or open/closed state).",
      inputSchema: {
        repo: repoParam,
        number: z.number().int().positive().describe("Pull request number."),
        title: z.string().optional(),
        body: z.string().optional(),
        base: z.string().optional().describe("New base branch."),
        state: z.enum(["open", "closed"]).optional(),
      },
    },
    async ({ repo, number, title, body, base, state }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const data = await ghRequest<RawPull>(`/repos/${owner}/${name}/pulls/${number}`, {
          method: "PATCH",
          body: { title, body, base, state },
        });
        invalidate(cacheKey("pr", `${owner}/${name}`, number));
        return jsonText(slimPr(data));
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_comment",
    {
      description: "Add a comment to a pull request (uses the issues comments endpoint).",
      inputSchema: {
        repo: repoParam,
        number: z.number().int().positive().describe("Pull request number."),
        body: z.string().describe("Comment body (markdown)."),
      },
    },
    async ({ repo, number, body }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const data = await ghRequest<{ id: number; html_url: string; created_at: string }>(
          `/repos/${owner}/${name}/issues/${number}/comments`,
          { method: "POST", body: { body } },
        );
        invalidate(cacheKey("pr", `${owner}/${name}`, number));
        return jsonText(slimComment(data));
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_request_review",
    {
      description: "Request reviewers and/or team reviewers on a pull request.",
      inputSchema: {
        repo: repoParam,
        number: z.number().int().positive().describe("Pull request number."),
        reviewers: z
          .array(z.string())
          .optional()
          .describe("Usernames to request review from."),
        team_reviewers: z
          .array(z.string())
          .optional()
          .describe("Team slugs to request review from."),
      },
    },
    async ({ repo, number, reviewers, team_reviewers }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const data = await ghRequest<RawPull>(
          `/repos/${owner}/${name}/pulls/${number}/requested_reviewers`,
          { method: "POST", body: { reviewers, team_reviewers } },
        );
        invalidate(cacheKey("pr", `${owner}/${name}`, number));
        return jsonText({ number, requested_reviewers: actorLogins(data.requested_reviewers) });
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_open_for_issue",
    {
      description:
        "Open a PR and move its issue to in-review in one call: ensures the PR body closes " +
        "`issue_number` (appending `Closes #N` if not already present) so merging auto-closes it, " +
        "creates the PR, then sets the issue's status to `in-review`. The PR itself is always " +
        "created first; the status move is best-effort — on failure the created PR is still " +
        "returned, annotated with a `_warnings` array.",
      inputSchema: {
        repo: repoParam,
        issue_number: z.number().int().positive().describe("Issue number this PR resolves."),
        head: z.string().describe("Branch with your changes."),
        base: z.string().describe("Branch you want to merge into."),
        title: z.string().describe("PR title."),
        body: z.string().optional().describe("PR description (markdown)."),
        draft: z.boolean().optional().describe("Open as a draft PR."),
      },
    },
    async ({ repo, issue_number, head, base, title, body, draft }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const closesRef = `Closes #${issue_number}`;
        const base_ = body ?? "";
        const alreadyLinked = new RegExp(
          `(?:close[sd]?|fix(?:e[sd])?|resolve[sd]?)\\s+#${issue_number}(?![0-9])`,
          "i",
        ).test(base_);
        const finalBody = alreadyLinked
          ? base_
          : base_
            ? `${base_}\n\n${closesRef}`
            : closesRef;

        const pr = await ghRequest<RawPull>(`/repos/${owner}/${name}/pulls`, {
          method: "POST",
          body: { title, head, base, body: finalBody, draft },
        });

        // The PR is already created at this point — a status-move failure below must not
        // hide that creation behind an errorResult, or a retry would hit a 422 (branch in use).
        const warnings: string[] = [];
        try {
          await setIssueStatus(owner, name, issue_number, "in-review");
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          warnings.push(`issue #${issue_number} not moved to in-review: ${msg}`);
        }

        const slim = slimPr(pr);
        return jsonText(warnings.length ? { ...slim, _warnings: warnings } : slim);
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_merge",
    {
      description:
        "Merge a pull request. Optionally deletes the head branch afterward (skipped, with a " +
        "`_warnings` note, for `main`/`master` or if the delete fails — the merge itself is not " +
        "rolled back).",
      inputSchema: {
        repo: repoParam,
        number: z.number().int().positive().describe("Pull request number."),
        method: z
          .enum(["merge", "squash", "rebase"])
          .default("squash")
          .describe("Merge method."),
        commit_title: z.string().optional().describe("Title for the merge commit."),
        commit_message: z.string().optional().describe("Extra detail for the merge commit."),
        delete_branch: z
          .boolean()
          .default(false)
          .describe("Delete the head branch after a successful merge."),
      },
    },
    async ({ repo, number, method, commit_title, commit_message, delete_branch }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const result = await ghRequest<{ merged: boolean; sha?: string; message?: string }>(
          `/repos/${owner}/${name}/pulls/${number}/merge`,
          {
            method: "PUT",
            body: {
              merge_method: method,
              commit_title,
              commit_message,
            },
          },
        );
        invalidate(cacheKey("pr", `${owner}/${name}`, number));

        const warnings: string[] = [];
        if (delete_branch && result.merged) {
          const pr = await fetchPr(repo, number);
          const ref = pr.head.ref;
          if (ref === "main" || ref === "master") {
            warnings.push(`refused to delete protected branch "${ref}"`);
          } else {
            try {
              await ghRequest(`/repos/${owner}/${name}/git/refs/heads/${ref}`, {
                method: "DELETE",
              });
            } catch (err) {
              const msg = err instanceof Error ? err.message : String(err);
              warnings.push(`branch "${ref}" not deleted: ${msg}`);
            }
          }
        }

        return jsonText(warnings.length ? { ...result, _warnings: warnings } : result);
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_auto_merge",
    {
      description:
        "Enable auto-merge on a pull request (GitHub merges it automatically once required " +
        "checks — and the merge queue, where enabled — clear), then READ BACK the state that " +
        "resulted. Prefer this over `gh pr merge --auto --squash`: that CLI subcommand issues " +
        "extra GraphQL calls beyond the mutation this tool sends, and trips GitHub's secondary " +
        "rate limit under concurrent-agent load in a way a lone mutation does not (#238). " +
        "Returns `armed` (the observed state, not the mutation's say-so), plus " +
        "`in_merge_queue`, `merge_queue_entry`, `auto_merge_request`, and `merge_state_status`. A CLEAN PR that is not queued is enqueued (`enqueuePullRequest`) and, if that fails, reported `armed: false` with the reason; that includes a branch with no queue, where GitHub " +
        "refuses to arm a clean PR (merge it with `pr_merge`). On a branch with a " +
        "required merge queue, `auto_merge_request` stays null even when the PR is enqueued — " +
        "`in_merge_queue` is the signal there, and checking the wrong one reads as a silent " +
        "failure every time (#259).",
      inputSchema: {
        repo: repoParam,
        number: z.number().int().positive().describe("Pull request number."),
        method: z
          .enum(["merge", "squash", "rebase"])
          .default("squash")
          .describe("Merge method to use once auto-merge fires."),
      },
    },
    async ({ repo, number, method }) => {
      try {
        const { owner, name } = await resolveRepo(repo);
        const pr = await ghRequest<{ node_id: string; base: { ref: string } }>(
          `/repos/${owner}/${name}/pulls/${number}`,
        );

        // A branch whose ruleset requires a merge queue pins the merge method,
        // and the mutation rejects any explicit one. Retried without it rather
        // than surfaced, because the caller's `method` is a preference and the
        // queue's is a rule (#259).
        let methodUsed: string | null = method;
        // GitHub refuses to arm a PR with nothing left to wait for. That is a
        // state to read back and report, not a failure of the call (#664).
        let refusal: string | null = null;
        try {
          try {
            await ghGraphQL(
              `mutation($id: ID!, $method: PullRequestMergeMethod!) {
                enablePullRequestAutoMerge(input: { pullRequestId: $id, mergeMethod: $method }) {
                  clientMutationId
                }
              }`,
              { id: pr.node_id, method: method.toUpperCase() },
            );
          } catch (err) {
            const msg = err instanceof Error ? err.message : String(err);
            if (!/merge (strategy|method)/i.test(msg)) throw err;
            methodUsed = null;
            await ghGraphQL(
              `mutation($id: ID!) {
                enablePullRequestAutoMerge(input: { pullRequestId: $id }) {
                  clientMutationId
                }
              }`,
              { id: pr.node_id },
            );
          }
        } catch (err) {
          const msg = err instanceof Error ? err.message : String(err);
          if (!/in clean status/i.test(msg)) throw err;
          refusal = msg;
          methodUsed = null;
        }

        // The mutation returning cleanly is not evidence the PR is armed. It
        // no-ops on a PR not yet eligible to enqueue — checks still running —
        // and the caller is told to arm and stop watching, so a false success
        // leaves the PR unmerged indefinitely with nothing to notice it.
        //
        // Both signals are read because they are different mechanisms:
        // `autoMergeRequest` is populated by the plain auto-merge path and
        // stays NULL for a merge-queue entry, so checking it alone on a
        // queue-required branch is a false negative every time — not just
        // under the vanished-auto-merge failure (#236) it looks identical to.
        type Observed = {
          state: string;
          isInMergeQueue: boolean;
          mergeStateStatus: string;
          autoMergeRequest: { enabledAt: string; mergeMethod: string } | null;
          mergeQueueEntry: { state: string; position: number } | null;
        } | null;
        const readBack = async (): Promise<Observed> => {
          const res = await ghGraphQL<{ repository: { pullRequest: Observed } }>(
            `query($owner: String!, $name: String!, $number: Int!) {
              repository(owner: $owner, name: $name) {
                pullRequest(number: $number) {
                  state
                  isInMergeQueue
                  mergeStateStatus
                  autoMergeRequest { enabledAt mergeMethod }
                  mergeQueueEntry { state position }
                }
              }
            }`,
            { owner, name, number },
          );
          return res.repository?.pullRequest ?? null;
        };
        let observed = await readBack();
        const queuedNow = (o: Observed) => (o?.isInMergeQueue ?? false) || (o?.mergeQueueEntry ?? null) !== null;

        // A PR that is already CLEAN, not queued and not merged is stuck: on a
        // merge-queue branch GitHub keeps `autoMergeRequest` set and never
        // enqueues it, so `armed` from that field alone is a false positive
        // (#588). Enqueue it explicitly; if the branch has no queue the
        // mutation errors, and the PR is reported as the unarmed state it is.
        let enqueueError: string | null = null;
        if (observed && observed.state === "OPEN" && observed.mergeStateStatus === "CLEAN" && !queuedNow(observed)) {
          try {
            await ghGraphQL(
              `mutation($id: ID!) {
                enqueuePullRequest(input: { pullRequestId: $id }) {
                  mergeQueueEntry { state position }
                }
              }`,
              { id: pr.node_id },
            );
            observed = await readBack();
          } catch (err) {
            enqueueError = err instanceof Error ? err.message : String(err);
            observed = await readBack();
          }
        }

        const inQueue = queuedNow(observed);
        const merged = observed?.state === "MERGED";
        const autoMerge = observed?.autoMergeRequest ?? null;
        const stuck = !merged && !inQueue && observed?.mergeStateStatus === "CLEAN";
        // A plain auto-merge request on a CLEAN PR that is neither queued nor
        // merged is not going to fire; every other request is waiting on checks.
        const armed = merged || inQueue || (autoMerge !== null && !stuck);

        const result: Record<string, unknown> = {
          number,
          armed,
          in_merge_queue: inQueue,
          merge_queue_entry: observed?.mergeQueueEntry ?? null,
          auto_merge_request: autoMerge,
          merge_state_status: observed?.mergeStateStatus ?? null,
          method: methodUsed,
        };
        if (merged) result.merged = true;
        if (!armed) {
          const why = stuck
            ? `PR #${number} is mergeable (CLEAN) but neither queued nor merging` +
              (autoMerge ? ", although an auto-merge request is set" : "") +
              (enqueueError ? `; enqueue failed: ${enqueueError}` : "") +
              ". It will not merge on its own: merge it (`pr_merge`), or enqueue it, then re-check."
            : refusal
              ? `PR #${number} is not armed: ${refusal} (mergeStateStatus now: ` +
                `${observed?.mergeStateStatus ?? "unknown"}). Re-check the PR before merging.`
              : `The mutation succeeded but PR #${number} is not armed: neither queued nor carrying ` +
              `an auto-merge request (mergeStateStatus: ${observed?.mergeStateStatus ?? "unknown"}). ` +
              "GitHub no-ops this on a PR not yet eligible — most often checks still running — " +
              "rather than erroring. Call again once checks finish; do NOT treat this as armed " +
              "and stop watching.";
          result._warnings = [why];
        }

        // The read-back can name another method than the one asked for. Whether
        // that matters depends on the base branch: a merge queue merges by its
        // own rule, and without one the recorded method is what happens (#643).
        const recorded = autoMerge?.mergeMethod;
        if (recorded && recorded !== method.toUpperCase()) {
          const base = pr.base.ref;
          let note: string;
          try {
            const rules = await ghRequest<{ type: string; parameters?: { merge_method?: string } }[]>(
              `/repos/${owner}/${name}/rules/branches/${base}`,
            );
            const queue = rules.find((r) => r.type === "merge_queue");
            note = queue
              ? `\`${base}\` has a merge queue, which merges by ${queue.parameters?.merge_method ?? "its own method"} whatever the request records.`
              : `\`${base}\` has no merge queue, so the PR will merge by ${recorded}.`;
          } catch (err) {
            note = `The rules of \`${base}\` could not be read: ${err instanceof Error ? err.message : String(err)}`;
          }
          result._warnings = [
            ...((result._warnings as string[] | undefined) ?? []),
            `Asked for ${method.toUpperCase()}, the auto-merge request records ${recorded}. ${note}`,
          ];
        }
        return jsonText(result);
      } catch (err) {
        return errorResult(err);
      }
    },
  );

  server.registerTool(
    "pr_checks",
    {
      description:
        "Summarize CI for a PR: resolves the head sha, then merges the combined commit status and check-runs into one overall state with per-check name/status/conclusion.",
      inputSchema: {
        repo: repoParam,
        number: z.number().int().positive().describe("Pull request number."),
      },
    },
    async ({ repo, number }) => {
      try {
        const ref = await resolveRepo(repo);
        const pr = await ghRequest<{ head: { sha: string } }>(
          `/repos/${ref.owner}/${ref.name}/pulls/${number}`,
        );
        const summary = await getChecksSummary(ref, pr.head.sha);
        return jsonText(summary);
      } catch (err) {
        return errorResult(err);
      }
    },
  );
}
