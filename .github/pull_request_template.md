<!--
Delete the "Closes #" line if this PR doesn't close an issue.
-->

Closes #

## What changed

<!-- Concrete file and surface references. Which module, which script, which doc. -->

## Why

<!-- If this closes an issue, link the motivation there rather than restating it. -->

## Test plan

<!-- Terraform that only `validate`s proves very little — it does not catch a
wrong model ID, a broken container arg, or an IAM permission that's missing at
runtime. Say what you actually ran. -->

- [ ] `terraform fmt -check -recursive` and `terraform -chdir=infra/terraform validate`
- [ ] `shellcheck --severity=warning setup.sh scripts/*.sh`
- [ ] `./scripts/check-links.sh`
- [ ] Applied against a real GCP project
- [ ] Sent a real completion through the proxy from an IDE or curl
- [ ] n/a — doc-only change

Commands run and what they returned:

```
```

## Cost impact

<!-- This project's central claim is near-zero baseline cost. Anything that
adds a standing charge — a warm instance, a managed database, a load balancer —
needs to say so here and be justified. -->

- [ ] No change to baseline cost
- [ ] Adds standing cost: <!-- what, how much per month, why it's worth it -->

## Security impact

- [ ] No change to IAM, secrets handling, or the public endpoint surface
- [ ] Changes one of the above: <!-- what, and what the new blast radius is -->

## Docs

- [ ] `documentation/` updated, or n/a
- [ ] `documentation/USER.md` updated if developer-facing behavior changed
