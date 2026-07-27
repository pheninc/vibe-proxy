# Contributing

Thanks for looking. This project provisions cloud infrastructure that other
people run on their own accounts and bills, so the bar for changes is a little
different from a typical library — the notes below are the parts that actually
matter.

## Before you start

**Open an issue first** for anything that changes IAM, the public endpoint
surface, baseline cost, or the shape of a Terraform module. Small fixes — a
typo, a broken link, a wrong flag in a doc — go straight to a PR.

**`terraform validate` proves almost nothing here.** It won't catch a wrong
Vertex model ID, a broken container argument, a missing IAM permission, or a
LiteLLM config key that changed upstream. Every one of those applies cleanly and
fails at runtime. If your change touches the deployed surface, say in the PR
what you actually ran against a real project.

## Labels

| Family | Values |
|---|---|
| `type:` | `bug` `feature` `chore` `docs` `test` `infra` `security` `spike` |
| `area:` | `terraform` `litellm` `admin-cli` `docs` `ci` `aws` |
| `cloud:` | `gcp` `aws` |
| `prio:` | `critical` `high` `medium` `low` |
| `size:` | `S` `M` `L` |
| `status:` | `blocked` `needs-review` |

## Branches and commits

Branch from `main`, named `<type>-<issue>-<slug>` — `bug-12-cold-start-timeout`,
`feature-20-self-service-budget-page`. Without an issue, a kebab-case slug is
fine.

Commit subjects use conventional-commit shape: `fix(sync): …`, `feat(cli): …`,
`docs(admin): …`. Squash merge is the default, so the PR title is what lands in
history — make it read well on its own.

## Local checks

Run these before pushing; CI runs the same three:

```bash
terraform -chdir=infra/terraform fmt -check -recursive -diff
terraform -chdir=infra/terraform init -backend=false && \
terraform -chdir=infra/terraform validate
shellcheck --severity=warning setup.sh scripts/*.sh
./scripts/check-links.sh
```

## Things this project deliberately does not do

Please don't send PRs re-adding these without opening an issue first. Each was a
considered decision, and the reasoning is in
[documentation/ARCHITECTURE.md](documentation/ARCHITECTURE.md).

**Service-account JSON keys.** The container authenticates through its attached
Cloud Run identity. There is no key file to leak, rotate, or commit.

**A derived container image.** The LiteLLM config ships as a Secret Manager
volume, so deploying is `terraform apply` with no Docker build, no registry, and
no rebuild when a model changes.

**IP allowlisting on the endpoint.** It needs an external load balancer plus
Cloud Armor — $20+/month before a single request — and it doesn't fit developers
on laptops and home networks. Authentication is the virtual key.

**Broader Vertex IAM.** The custom role grants two permissions. If something
needs more, that's a design discussion, not a patch.

**Stronger claims about the scope guardrail.** Keyword matching cannot separate
work from non-work. It ships off by default and the docs say why. Improvements
that make it more useful are welcome; framing that implies it enforces anything
is not.

## Cost is a feature

The central claim is that baseline infrastructure costs roughly $0.30/month and
you pay for model tokens. Anything that adds a standing charge — a warm
instance, a managed database, a load balancer — needs to be opt-in, off by
default, and documented in [documentation/COSTS.md](documentation/COSTS.md).

## Docs

If behavior changes for the person deploying, update
[documentation/ADMIN.md](documentation/ADMIN.md). If it changes for the
developer using it from an IDE, update
[documentation/USER.md](documentation/USER.md) — that file gets handed to people
who will never read this repo, so it has to stand alone.

## Security

Don't open a public issue. See [SECURITY.md](SECURITY.md).
