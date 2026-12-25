---
description: Shepherd a draft PR until it is ready to merge
argument-hint: "<github PR link or number>"
---
Shepherd pull request $1 from draft to ready-to-merge. If no PR was supplied, use the open PR for the current branch; if there is none, stop and ask. Confirm the PR belongs to this checkout and that you are on its head branch with a clean tree. If not, stop and explain.

Load the `pr-watch` skill first. It says how to handle a report, record your own commits and replies, and acknowledge a batch. Where this prompt differs, follow this prompt.

Then read the live PR: body, linked issue and posted technical scope, checks, mergeability, every review thread and comment, and the reactions on the PR description. Next call `create_goal` with the objective below, with the repository and PR number filled in. This command is the explicit request to set a goal. Do not paraphrase the objective; it must survive compaction.

**Objective**

PR OWNER/REPO#N is ready to merge, verified in one final audit, taken after the last push, that shows all of these at the current head SHA:

1. The PR is open and not a draft.
2. Every check is complete and passing; none is pending, failed, or cancelled without a recorded reason.
3. GitHub reports no merge conflict with the base branch, and the branch contains the current base head.
4. Every review thread and review comment has a reply from us, and none is left unanswered.
5. Every open-codereview finding is either resolved or carries the bot's 👍 on our fix reply.
6. The open-codereview bot's 🎉 is on the PR description and its 👀 is not, and the 🎉 was placed after the last push. The bot's 👍 on the PR description, also placed after the last push, counts instead of 🎉 only if every review thread is resolved, at least one finding is an accepted risk, and the user has confirmed that every "Needs human verification" question from the bot on this PR, if there is one, is settled.
7. At least two review rounds have completed on this PR, counting the local fresh-eyes pass as one.

Preserve these constraints. Never merge the PR, approve it, resolve a reviewer's thread, add or remove reactions yourself, request reviewers, or force-push over work that is not yours. Never weaken, skip, or retry-until-green a failing check; fix the root cause. Stay inside the posted technical scope of the PR; record out-of-scope findings as follow-ups on the issue instead of fixing them. Follow repository instructions and AGENTS.md.

**Each iteration, do the first item that applies, then re-audit:**

1. PR is still a draft: run the `/fresh-eyes` two-pass review locally, fix what it finds, run the project checks, push, then mark the PR ready. The bot does not review drafts.
2. Merge conflict or stale base: rebase or merge the base per repository convention, resolve, re-run local checks, push.
3. A check failed: read the failing log, fix the cause, run it locally, push.
4. Unanswered feedback: verify each finding against the code. Fix it, or decide no change is needed. Reply in that thread with the change and commit, or the reason. Batch all fixes for one review round into one push, because each push restarts review. Record each commit before you push it and each reply as soon as you post it, with `pr-watch.sh mine`.
5. A fix reply the bot rejected (no 👍, or a pushback reply): treat it as new feedback.
6. Nothing actionable and something is pending (checks running, 👀 present, or the bot has not yet reviewed this head): wait.

Hand fixes to the `fixer` or `implementer` subagents and lookups to `git-lookup` to keep this context small. Use only OpenAI Codex or Anthropic subscription models. Review their actual diff before pushing.

**Waiting.** Launch one `pr-watcher` agent for the PR with `run_in_background: false`, and let it watch for every change. Do not launch it in the background or end a turn to wait: the active goal starts a new turn at once. If a watcher from this session is already running, wait for it with `get_subagent_result` and `wait: true`. If another session owns the watcher, stop as blocked. Write no commentary between waits.

When the watcher returns, run the full audit before you act (threads and reply reactions need the GraphQL `reviewThreads` query). If the report has a batch ID, handle every event, then acknowledge it with `pr-watch.sh ack`. Unacknowledged events make the next watcher return at once. Timeout and error results have no batch to acknowledge.

The watcher does not report reactions. When only a 👍, 🎉 or 👀 change is outstanding and no check is running, do not launch it. Run `sleep 240` in bash and audit again, up to ten times in a row.

A neutral check is not a pass. If the bot's check on this head is neutral because its review did not finish, the bot may retry. Use the same `sleep 240` wait, but at most three times in a row. If the review still has not restarted, stop as blocked.

The bot's 👍 on the PR description has two meanings: the review finished with an accepted risk, or a person must verify something. Criterion 6 accepts only the first. A finding is an accepted risk if the bot replied "recording this as an accepted risk", or if a person, not the bot, resolved its thread. If the bot has posted a "Needs human verification" comment, do not guess what the 👍 means. Unless 🎉 replaces it, stop as blocked, show the user the question and ask whether it is settled.

**Stop as blocked** instead of looping when: the same check fails three times after three different fixes; the same finding is rejected by the bot three times; the watcher returns `timeout`, or ten reaction waits in a row change nothing, with nothing pending on our side; the bot's review did not finish and has not restarted after three waits; the bot's 👍 may mean that a person must verify something; feedback needs a product decision, a scope change, a CI or schema change, or a new dependency; access is missing; or the PR was merged or closed. Report the audit table, what you tried, the exact blocker, and the input you need, and tell the user to run `/goal pause`. For an unfinished review, ask the user to choose: merge without it, or get the bot to review again. If the PR was merged or closed, tell the user to run `/goal clear` instead, because the goal can no longer complete. You cannot pause or clear the goal yourself, and it starts a new turn as soon as this one ends. So on every later turn while still blocked, change nothing: wait once as above (use the `sleep 240` wait if a watcher cannot run or the PR is merged or closed, because a watcher then returns at once), re-audit, and resume the loop if the blocker is gone. Otherwise answer with one line that names the blocker.

When all seven criteria hold in one audit, mark the goal complete and report: PR URL, head SHA, check summary, review rounds, each thread with its reply and 👍 status, each accepted risk with the reason, follow-ups recorded, and "ready for you to merge".
