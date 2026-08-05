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

## Milestones

**Every issue gets a milestone.** Pick it by which milestone's objective the
work serves, not by when you expect to do it.

This includes defects found in already-shipped work. A bug is not a separate
category of thing — it belongs to whichever objective it currently prevents:

| The defect stops... | Milestone |
|---|---|
| a real deployment behaving as verified | M1 — Verified working on a real GCP project |
| an admin operating it day to day | M2 — Admin can run it day to day with confidence |
| the repo being safe to publish | M3 — Safe to make public |
| the AWS backend working | M4 — AWS backend |

Read the milestone's description before assigning. `litellm_image` shipping
unpinned is M1, for instance, not a chore — it is there because it makes every
API shape M1 verified carry no guarantee.

There is no perpetual maintenance milestone, and there should not be. A
milestone that never closes is a label wearing a milestone's clothes: the
progress bar never resolves and the bucket grows forever. If a fix does not
serve any existing objective, that is a signal the objectives are wrong, not
that the fix needs a home.

## Pull requests

**PRs carry no labels and no milestone.** The issue holds both, and duplicating
them means two places to keep in sync and one to forget.

Reference the issue from the **PR body**, not only the commit message. A
closing keyword in a commit does close the issue on merge, but it does not show
in the PR sidebar, so the link is invisible to anyone reading the PR:

- `Closes #12` — the PR completes the issue
- `Refs #12` — the PR advances it but leaves items open

Use `Refs` honestly. A PR that ticks three of five boxes should not close the
issue, and saying so in the body is what keeps the remaining two from being
lost.

## Branches and commits

Branch from `main`, named `<type>-<issue>-<slug>` — `bug-12-cold-start-timeout`,
`feature-20-self-service-budget-page`. Without an issue, a kebab-case slug is
fine.

Commit subjects use conventional-commit shape: `fix(sync): …`, `feat(cli): …`,
`docs(admin): …`.

**Merge commits for work from this repo. Squash only for external
contributions.**

A branch pushed to this repository lands as a merge commit —
`Merge pull request #46: fail the build on internal project references` — so
every commit on it stays in history individually.

That means each commit subject is read on its own, not just the PR title, and
each commit body is where the reasoning lives. Write them for someone running
`git log` or `git blame` a year from now with no access to the PR discussion:
say what was wrong and why the change is right, not what the diff already
shows.

It also means a branch should be a sequence of commits worth keeping. Fold
"fix typo" and "address review" into the commit they belong to before merging.

**A PR from a fork is squashed.** Nobody outside this repo should have to learn
its commit conventions to contribute, and their branch history is theirs — `wip`,
`try again`, a merge from `main` halfway through. Squashing keeps `main` readable
without asking a contributor to rewrite history they had no reason to curate.
The PR title becomes the commit subject, so tidy it before merging; the
`Co-authored-by` trailers GitHub generates preserve attribution.

## Local checks

Run these before pushing; CI runs the same four:

```bash
terraform -chdir=infra/terraform fmt -check -recursive -diff
terraform -chdir=infra/terraform init -backend=false && \
terraform -chdir=infra/terraform validate
shellcheck --severity=warning setup.sh scripts/*.sh
./scripts/check-links.sh
./scripts/check-internal-refs.sh
```

## The internal reference guard

`scripts/check-internal-refs.sh` fails the build when something internal reaches
this public repository. It exists because history is a one-way door: every other
mistake in this project is recoverable, and this one isn't.

It runs two layers.

**Structural patterns** are committed in the script. They match the *shape* of a
real deployment identifier — a 12-digit project number, a billing account ID, a
generated `*.a.run.app` hostname, an RFC1918 host address, a concrete GCP project
ID, a non-`example.com` email, a `template-sync:` frontmatter directive. They
disclose nothing by being written down, so they run for everyone, forks included.

**A literal name list** — sibling project names, retired codenames — is loaded at
run time and is *never* committed. Writing those names into a tracked file would
perform exactly the disclosure the check prevents. The script reads the first of:

| Source | Use |
|---|---|
| `INTERNAL_NAMES_FILE=<path>` | A list kept outside the repo |
| `.internal-names` at the repo root | Local work; gitignored |
| `INTERNAL_NAMES` (comma or newline separated) | CI, from the `INTERNAL_NAMES` repository variable |

One name per line, `#` starts a comment, matching is case-insensitive and
literal. With no list loaded the script says so loudly, runs the structural half,
and passes — a fork has no business knowing the names.

**If it fires,** remove the reference rather than rewording it, and if the commit
is already pushed, say so on the issue. The reference in history is the part that
matters, not the one in the working tree.

**If it's a false positive,** put `internal-refs-allow` on the offending line.
Use it for a doc that has to show a realistic-looking identifier, and never on a
real one. Prefer an obvious placeholder — the existing docs use
`vibe-proxy-abc123-uc.a.run.app` and `YOUR_PROJECT`, both of which the patterns
already ignore by design.

**A `template-sync:` directive is always a finding.** Every file here is authored
in this repo, so a directive means the file arrived from the private template via
`sync.sh pull` — which copies with `cp` and so is invisible to any editor hook.
That is the specific hazard this guard was built for.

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
