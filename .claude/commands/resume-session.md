---
description: Load the most recent saved session note and restore working context, including what has actually been deployed
allowed-tools: Bash(ls *), Bash(git status*), Bash(git rev-parse*), Bash(git log*), Bash(terraform -chdir=infra/terraform state list*), Bash(terraform -chdir=infra/terraform output*), Read
disable-model-invocation: false
---

## Context

- Available sessions: !`ls -1t .claude/sessions/ 2>/dev/null | head -10`
- Current branch: !`git rev-parse --abbrev-ref HEAD`
- Current status: !`git status --short`
- Recent commits: !`git log --oneline -5`
- Deployed resources: !`terraform -chdir=infra/terraform state list 2>/dev/null | wc -l | tr -d ' '`
- Proxy URL: !`terraform -chdir=infra/terraform output -raw proxy_url 2>/dev/null || echo "not deployed"`

## Your task

1. **Find the session.** If `$ARGUMENTS` names a file, use it. Otherwise take
   the most recent note matching the current branch, falling back to the most
   recent overall.

2. **Read it** with the `Read` tool. Internalize what was being done, the
   pending decisions, and the next intended step.

3. **Compare saved state to now.** Report every delta rather than assuming the
   note is still accurate:

   - **Branch** — if it differs, ask before switching.
   - **Working tree** — saved dirty but now clean means work was committed or
     stashed. Find out which.
   - **Commits since** — list them; the work may already be done.
   - **Deployed resources** — if the count differs from the note, an apply ran
     in between. This is the delta that matters most: a note saying "6 resources,
     apply failed on the service account" is misleading once someone has applied
     again. Trust `terraform state list` over the note.

4. **Output a resumption summary:**

   ```
   ## Resumed session — <date> on <branch>

   **What I was doing:** <1–2 sentences>
   **Where I left off:** <next intended step>
   **Pending decisions:** <list, or "none">
   **Repo delta since save:** <commits, branch, tree — or "none">
   **Deployment delta since save:** <resource count then vs now — or "none">

   Ready to continue from: <next step>
   ```

5. **Do not start working.** End with the summary and let the user confirm.
   A stale note plus an eager assistant is how a partial apply gets made worse.

## Reading a note critically

The note records what a past session *believed*. On this repository that
distinction is load-bearing:

- A note saying a feature "works" may mean it passed `terraform validate` —
  which proves very little here. Check whether it was ever applied.
- A note may predate a fix that has since landed on `main`. Check `git log`.
- Deployment state can have changed outside any session, by a direct
  `terraform apply` or a console edit. The live state is the source of truth.

## When to invoke

- Starting a session after `/preserve-session`
- Returning to a partial deploy, where the last apply's outcome is the context
  you most need and least remember
