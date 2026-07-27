# vibe-proxy

**Give your team AI coding assistants in their IDE, on your cloud account,
without handing anyone cloud credentials.**

One `terraform apply` deploys a private, OpenAI-compatible LLM endpoint backed by
Google Vertex AI. Each developer gets their own key with their own budget. You
control who has access, what they can spend, and what you can see.

Baseline infrastructure cost is about **$0.30/month**. You pay for model tokens.

```bash
git clone https://github.com/pheninc/vibe-proxy.git
cd vibe-proxy
./setup.sh
```

---

## What it does

Developers point VS Code, IntelliJ, or any OpenAI-compatible extension at a URL
with a key. No `gcloud`, no cloud identity, no API subscription of their own.

You get, per developer:

- **A private key**, revocable in one command without touching anyone else
- **A spending cap** that resets on your schedule; requests refused at the limit
- **Rate limits** in requests and tokens per minute
- **A model allowlist** — a key cannot reach a model you left off it
- **Usage history**, and optionally the prompt text, in a database you own

Plus a proxy-wide spend ceiling that holds even if a key leaks, and a runtime
identity scoped to exactly two Vertex permissions — so a full compromise of the
proxy still cannot reach anything else in your cloud.

---

## How it fits together

```
IDE (Continue, Cline, …) ──OpenAI protocol──► Cloud Run (LiteLLM) ──► Vertex AI
                                                     │
                                              Postgres: keys,
                                              budgets, usage
```

The proxy speaks the OpenAI protocol so the whole IDE-plugin ecosystem works
unmodified, and translates to Vertex on the way out. [ARCHITECTURE.md](documentation/ARCHITECTURE.md)
covers the design decisions and the threat model.

---

## Requirements

- A GCP project with **billing enabled**
- `terraform` ≥ 1.5, `gcloud`, `jq`, `curl`
- Authenticated with **both** `gcloud auth login` and
  `gcloud auth application-default login` — they are separate credential stores
  and this project uses each
- A Postgres database. Four options, all one flag apart: any provider's free
  tier (~$0, the default), Postgres on an Always Free GCP VM (~$1/month, nothing
  leaves your cloud, but you operate it), managed Cloud SQL (~$10–15/month), or
  none at all (loses per-user keys and budgets).

**Never used Google Cloud, or don't have a project yet?**
[GCP-SETUP.md](documentation/GCP-SETUP.md) takes you from nothing to ready in
about ten minutes — installing `gcloud`, creating a project, linking billing,
and why there are two different login commands.

`setup.sh` re-checks all of it and stops before changing anything if something
is missing.

---

## Documentation

| | |
| --- | --- |
| [**GCP-SETUP.md**](documentation/GCP-SETUP.md) | First time on Google Cloud — install, project, billing, auth |
| [**ADMIN.md**](documentation/ADMIN.md) | Deploy, add developers, set budgets, revoke access, audit usage |
| [**USER.md**](documentation/USER.md) | IDE setup for developers — hand this to your team |
| [**ARCHITECTURE.md**](documentation/ARCHITECTURE.md) | Design decisions and threat model |
| [**COSTS.md**](documentation/COSTS.md) | What you actually pay, with worked examples |

---

## A few things stated plainly

**Autocomplete dominates your bill.** It fires on nearly every keystroke pause.
Keep it on a flash-lite model — that one choice matters more than everything else
in [COSTS.md](documentation/COSTS.md) combined.

**You cannot technically restrict usage to "work topics."** Keyword filtering
blocks legitimate code and is trivially rephrased around. There's an opt-in
guardrail for teams that want the speed bump, off by default because it doesn't
hold. Small budgets, disclosed logging, and a stated policy are what actually
bound misuse. See [the enforcement section](documentation/ADMIN.md#what-you-can-and-cannot-enforce).

**Prompt auditing means storing your developers' code.** If you enable it, tell
your team — [USER.md](documentation/USER.md) opens with a disclosure written for that
purpose, and in many jurisdictions the notification is a legal requirement rather
than a courtesy.

**Model IDs go stale.** Google's catalog moves quickly, and a wrong ID deploys
perfectly then fails on every request. Verify before handing out keys;
[ADMIN.md](documentation/ADMIN.md#verifying-your-model-ids) shows how.

---

## Multi-cloud

`cloud_provider = "gcp"` is implemented. AWS (Bedrock) is specified but not
built — [infra/terraform/modules/aws/README.md](infra/terraform/modules/aws/README.md)
records the module contract and the two places the AWS path genuinely differs.
Contributions welcome; open an issue about the compute choice first, since App
Runner's lack of scale-to-zero would break this project's cost goal.

---

## License

MIT — see [LICENSE](LICENSE).

Built on [LiteLLM](https://github.com/BerriAI/litellm). This project uses only
LiteLLM's open-source features; nothing here requires an Enterprise license.
