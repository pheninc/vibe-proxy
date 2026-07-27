---
description: Save the current session's context — branch, working tree, deployment state, pending decisions — so a later session can resume without re-deriving it
allowed-tools: Bash(date*), Bash(git rev-parse*), Bash(git status*), Bash(git diff*), Bash(git log*), Bash(ls *), Bash(mkdir -p *), Bash(terraform -chdir=infra/terraform state list*), Bash(terraform -chdir=infra/terraform output*), Bash(grep *), Write
disable-model-invocation: false
---

## Context

- Date/time: !`date -u +"%Y-%m-%dT%H:%M:%SZ"`
- Branch: !`git rev-parse --abbrev-ref HEAD`
- Status: !`git status --short`
- Last commit: !`git log --oneline -1`
- Deployed resources: !`terraform -chdir=infra/terraform state list 2>/dev/null | wc -l | tr -d ' '`
- Database mode: !`grep -E '^\s*database_mode' infra/terraform/terraform.tfvars 2>/dev/null || echo "not configured"`
- Proxy URL: !`terraform -chdir=infra/terraform output -raw proxy_url 2>/dev/null || echo "not deployed"`

## Your task

Write a session note to `.claude/sessions/session-<UTC-timestamp>.md` capturing
what a later session needs to pick this up cold.

```markdown
---
date: <UTC ISO>
branch: <current branch>
issue: <#N, or "none">
---

# Session — <one-line summary>

## What I was doing
<1–3 sentences>

## Repository state
- Branch: <branch>
- Working tree: <clean | dirty — see snapshot below>
- Last commit: <SHA + subject>
- Open PR: <#N, or "none">

## Deployment state
- Configured: <database_mode, region, models — or "not configured">
- Applied: <N resources in state | nothing applied>
- Proxy: <URL | not deployed>
- Last apply: <succeeded | failed at <resource> with <error> | not attempted>

## Pending decisions
- <decision> — <options being weighed, and the leaning>

## Next intended step
<what was about to happen>

## Status snapshot
```
<git status --short>
```

## Diff snapshot (if dirty)
```
<git diff --stat>
```
```

Output the saved path when done.

**Record what is unverified, not just what is done.** Most of this repository
has never run against real infrastructure, and a note claiming something works
when it has only been validated is worse than no note. If a thing passed
`terraform validate` but was never applied, say exactly that.

**Deployment state is the context most expensive to reconstruct.** A partial
apply leaves resources in state that a later session will not expect. If an
apply failed, record which resource it failed on and the error verbatim —
that is usually the whole reason a session is being preserved.

## When to invoke

- End of a working session
- Before a context-heavy detour
- **After a failed or partial apply** — the highest-value moment for this repo,
  since the state and the error together are what the next session needs

## Storage

`.claude/sessions/`, which is gitignored. Sessions are local and per-developer.

That matters more here than in most repositories: this project is public, and a
session note may contain a proxy URL, a project ID, or an error message quoting
a connection string. Never commit one, and redact before pasting into an issue.
