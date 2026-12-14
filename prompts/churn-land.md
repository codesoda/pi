---
description: Shepherd a draft PR until it is ready to merge
argument-hint: "<github PR link or number>"
---
Shepherd pull request $1 from draft to ready-to-merge. If no PR was supplied, use the open PR for the current branch; if there is none, stop and ask. Confirm the PR belongs to this checkout and that you are on its head branch with a clean tree. If not, stop and explain.

First read the live PR: body, linked issue and posted technical scope, checks, mergeability, every review thread and comment, and the reactions on the PR description. Then call `create_goal` with the objective below, with the repository and PR number filled in. This command is the explicit request to set a goal. Do not paraphrase the objective; it must survive compaction.

**Objective**

PR OWNER/REPO#N is ready to merge, verified in one final audit, taken after the last push, that shows all of these at the current head SHA:

1. The PR is open and not a draft.
2. Every check is complete and passing; none is pending, failed, or cancelled without a recorded reason.
3. GitHub reports no merge conflict with the base branch, and the branch contains the current base head.
4. Every review thread and review comment has a reply from us, and none is left unanswered.
5. Every open-codereview finding is either resolved or carries the bot's 👍 on our fix reply.
6. The open-codereview bot's 🎉 is on the PR description and its 👀 is not, and the 🎉 was placed after the last push.
7. At least two review rounds have completed on this PR, counting the local fresh-eyes pass as one.

Preserve these constraints. Never merge the PR, approve it, resolve a reviewer's thread, add or remove reactions yourself, request reviewers, or force-push over work that is not yours. Never weaken, skip, or retry-until-green a failing check; fix the root cause. Stay inside the posted technical scope of the PR; record out-of-scope findings as follow-ups on the issue instead of fixing them. Follow repository instructions and AGENTS.md.

**Each iteration, do the first item that applies, then re-audit:**

1. PR is still a draft: run the `/fresh-eyes` two-pass review locally, fix what it finds, run the project checks, push, then mark the PR ready. The bot does not review drafts.
2. Merge conflict or stale base: rebase or merge the base per repository convention, resolve, re-run local checks, push.
3. A check failed: read the failing log, fix the cause, run it locally, push.
4. Unanswered feedback: verify each finding against the code. Fix it, or decide no change is needed. Reply in that thread with the change and commit, or the reason. Batch all fixes for one review round into one push, because each push restarts review.
5. A fix reply the bot rejected (no 👍, or a pushback reply): treat it as new feedback.
6. Nothing actionable and something is pending (checks running, 👀 present, or the bot has not yet reviewed this head): wait.

Hand fixes to the `fixer` or `implementer` subagents and lookups to `git-lookup` to keep this context small. Use only OpenAI Codex or Anthropic subscription models. Review their actual diff before pushing.

**Waiting.** Wait with exactly one blocking bash call, tool timeout 270 seconds, that polls quietly and exits early when the PR state changes. Never wait longer than 270 seconds in one call, never use a monitor or background agent to wait, and never end a turn to wait. Print one line only. Between waits write no commentary; if the line says `idle`, call the wait again at once. If it says `error`, check `gh` access once, then wait again; treat three `error` lines in a row as missing access.

```bash
pr=N; f=/tmp/churn-land-$pr.fp; end=$((SECONDS+255))
fp() { gh pr view $pr --json headRefOid,isDraft,mergeable,mergeStateStatus,updatedAt,reviewDecision,reactionGroups,statusCheckRollup \
  --jq '[.headRefOid,.isDraft,.mergeable,.mergeStateStatus,.updatedAt,.reviewDecision,
        ([.reactionGroups[]|"\(.content)=\(.users.totalCount)"]|join(",")),
        ([.statusCheckRollup[]|([.conclusion,.status,.state]|map(select(. != null and . != ""))|first)]|group_by(.)|map("\(.[0])x\(length)")|join(","))]|join(" ")'; }
old=$(cat $f 2>/dev/null); new=; while [ $SECONDS -lt $end ]; do new=$(fp 2>/dev/null) || new=; [ -n "$new" ] && [ "$new" != "$old" ] && break; sleep 30; done
if [ -z "$new" ]; then echo error; elif [ "$new" = "$old" ]; then echo idle; else echo "$new" > $f; echo "changed: $new"; fi
```

After `changed`, run the full audit (threads and reply reactions need the GraphQL `reviewThreads` query) before you act.

**Stop as blocked** instead of looping when: the same check fails three times after three different fixes; the same finding is rejected by the bot three times; ten waits in a row return `idle` with nothing pending on our side; feedback needs a product decision, a scope change, a CI or schema change, or a new dependency; or access is missing. Report the audit table, what you tried, the exact blocker, and the input you need, and tell the user to run `/goal pause`. You cannot pause the goal yourself, and it starts a new turn as soon as this one ends. So on every later turn while still blocked, change nothing: run one wait call, then answer with one line that names the blocker. If the wait reports `changed`, re-audit, and resume the loop if the blocker is gone.

When all seven criteria hold in one audit, mark the goal complete and report: PR URL, head SHA, check summary, review rounds, each thread with its reply and 👍 status, follow-ups recorded, and "ready for you to merge".
