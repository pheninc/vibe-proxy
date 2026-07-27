# Security policy

## Reporting a vulnerability

Report privately through
[GitHub Security Advisories](https://github.com/pheninc/vibe-proxy/security/advisories/new).
Please don't open a public issue — this project provisions cloud IAM, handles
API keys, and stores prompt logs, so a public report is directly actionable
against anyone running it.

Include the deployment shape (`database_mode`, whether prompt storage is on),
what an attacker gains, and a reproduction if you have one. Expect an
acknowledgement within a few days.

## What this project's security actually rests on

Worth stating plainly, because the deployment looks alarming in one specific
way and is fine in another that people miss.

**The Cloud Run endpoint is public on purpose.** It's deployed with `allUsers`
as invoker. The alternative — IAM-authenticated invocation — would require
every developer to hold a Google identity in your project and run `gcloud`
locally, which is the exact thing this project exists to avoid. Authentication
is the per-developer virtual key; authorization is that key's budget, rate
limit, and model allowlist.

**The blast radius is bounded by IAM, not by network position.** The runtime
service account holds a custom role with two permissions:
`aiplatform.endpoints.predict` and `aiplatform.endpoints.computeTokens`. A
fully compromised proxy can generate text on your bill. It cannot read a
bucket, touch a dataset, or enumerate the project. No service-account JSON key
is created anywhere in this project.

**Assume developer keys leak.** They live in a plaintext config file on a
laptop by design. That's why `proxy_max_budget_usd` matters more than any other
setting — it's the only control that still holds when a key is out. Per-key
budgets, TPM limits, and `max_instances` bound the rest.

**The master key is the credential that matters.** It can mint keys, change
budgets, and read every stored prompt — which is to say, your team's source
code. It lives in Secret Manager, is never written to disk by any script here,
and should be read on demand rather than exported into a shell profile.

## Things that are not vulnerabilities

- **The endpoint being reachable without Google credentials.** Documented and
  deliberate; see above.
- **A developer using their key for something other than work.** There's no
  technical control for this and the docs say so. See
  [the enforcement section](documentation/ADMIN.md#what-you-can-and-cannot-enforce).
- **The scope guardrail being bypassable.** It ships off by default and is
  documented as a speed bump, not enforcement.

## If you enable prompt storage

`store_prompts_in_spend_logs` writes your developers' prompts — and the source
code their editor sends as context — into your database. Tell the people being
logged; [documentation/USER.md](documentation/USER.md) opens with a disclosure
written for them to read. In many jurisdictions that notification is a legal
requirement rather than a courtesy.

Keep `spend_log_retention_days` tight and prune on a schedule. A log you never
read is a liability with no upside.

## Supported versions

Pre-1.0 and not yet verified against a live deployment. Fixes land on `main`;
there are no maintained release branches yet.
