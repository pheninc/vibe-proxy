# Architecture

## The shape of it

```
Developer's IDE                  Your GCP project
┌─────────────────┐              ┌──────────────────────────────────────┐
│ VS Code /       │              │                                      │
│ IntelliJ        │   HTTPS      │   Cloud Run                          │
│                 │   OpenAI     │   ┌────────────────────────────┐     │
│ Continue        ├──protocol───►│   │ LiteLLM proxy              │     │
│   apiBase: .../v1              │   │  · validates the key       │     │
│   apiKey:  sk-… │              │   │  · checks budget & rate    │     │
└─────────────────┘              │   │  · checks model allowlist  │     │
                                 │   │  · translates to Vertex    │     │
                                 │   └─────┬──────────────┬───────┘     │
                                 │         │              │             │
                                 │   ┌─────▼──────┐  ┌────▼──────────┐  │
                                 │   │ Vertex AI  │  │ Secret Manager│  │
                                 │   │ (Gemini)   │  │  config, keys │  │
                                 │   └────────────┘  └───────────────┘  │
                                 └─────────┬────────────────────────────┘
                                           │
                                     ┌─────▼──────────────┐
                                     │ Postgres           │
                                     │  keys, budgets,    │
                                     │  spend, prompts    │
                                     └────────────────────┘
```

The developer holds a URL and a key. Nothing else. No `gcloud`, no cloud
identity, no SDK.

---

## Decisions worth explaining

### The proxy speaks OpenAI, not Vertex

Every IDE plugin worth using — Continue, Cline, Roo, Aider — can target an
arbitrary OpenAI-compatible endpoint. Almost none speak Vertex's native protocol.
Translating at the proxy means the entire ecosystem works unmodified, and it
leaves you free to change model vendors later without touching a single
developer's config.

### Config ships as a Secret Manager volume, not a container image

The obvious approach is to bake `config.yaml` into a derived image. That would
mean an Artifact Registry repository, a Docker build in the deployment path, and
a rebuild-and-push cycle for every model or guardrail change.

Instead the rendered config is stored as a secret and mounted into Cloud Run at
`/etc/litellm/config.yaml`. Deployment is `terraform apply` and nothing else — no
Docker, no registry, no build step. Changing a model is a variable edit and a
re-apply. As a bonus, the config is versioned and access-controlled like any
other secret, which matters because it describes your entire model surface.

### No service account keys, anywhere

The container authenticates to Vertex through the identity attached to its Cloud
Run revision. There is no JSON key file to download, store, rotate, or
accidentally commit — `.gitignore` blocks the usual filenames as a backstop, but
the design means one should never exist.

### The IAM role grants two permissions

`roles/aiplatform.user` carries over ninety permissions, including creating and
deleting training jobs, pipelines, and datasets. Inference needs
`aiplatform.endpoints.predict` and `aiplatform.endpoints.computeTokens`. The
module defines a custom role with exactly those.

This is the control that bounds the worst case. If the proxy is fully
compromised, the attacker can generate text on your bill. They cannot read a
bucket, touch a dataset, or enumerate your project.

### The endpoint is public, on purpose

Cloud Run is deployed with `allUsers` as invoker. That looks alarming and is the
correct trade-off here.

The alternative is IAM-authenticated invocation, which requires every developer
to hold a Google identity in your project and run `gcloud` locally — precisely
the thing this project exists to avoid. Network-level restriction via Cloud Armor
means an external load balancer at $20+/month before a single request, and it
doesn't fit people working from laptops and home networks.

So authentication is the virtual key, and authorization is that key's budget,
rate limit, and model allowlist. See the threat model below for what that
actually buys.

### Postgres is external by default

Cloud SQL's cheapest instance runs ~$10–15/month, standing, idle or not. That is
more than a small team's actual token spend, and it would make the project's cost
story dishonest.

Free-tier Postgres from a serverless provider costs nothing and is sufficient for
a control plane holding keys and spend records. `database_mode = "cloudsql"`
exists for organisations whose policy forbids a third-party database — an
explicit trade, not a default.

### Scale to zero, and what it costs you

`min_instances = 0` means no charge while idle. It also means the first request
after a quiet period waits several seconds for a cold start on a large image.
Fine for chat, irritating during autocomplete. `min_instances = 1` fixes it and
turns a near-zero bill into a fixed monthly one. The default optimises for cost
because that's this project's stated goal; flip it if your team disagrees.

---

## Threat model

**What a leaked developer key gets an attacker.** Text generation against your
Vertex bill, bounded by that key's budget, its rate limit, its model allowlist,
and `proxy_max_budget_usd` across the deployment. It gets them nothing else —
not your cloud, not your data, not other developers' history. Revocation is one
command and takes effect on the next request.

**What a leaked master key gets an attacker.** Full control of the proxy: minting
keys, changing budgets, and reading every stored prompt — which is to say, your
team's source code. This is the credential that matters. It lives in Secret
Manager, is never written to disk by any script here, and should be read on
demand rather than exported into a shell profile.

**What full compromise of the container gets an attacker.** Whatever the runtime
identity can do: call Vertex inference, read the proxy's own secrets. The custom
IAM role is what makes this list short.

**What none of this defends against.** A developer who wants to use their key for
something other than work. The key is on their laptop, in a plaintext config
file, by design. The controls that matter here are economic and social — a small
budget, disclosed logging, a stated policy — not technical. See the enforcement
discussion in [ADMIN.md](ADMIN.md#what-you-can-and-cannot-enforce).

---

## Repository layout

```
vibe-proxy/
├── setup.sh                    Interactive first run
├── scripts/
│   ├── vibe-admin.sh           Day-2 operations
│   └── check-links.sh          Documentation link check (runs in CI)
├── infra/terraform/
│   ├── main.tf                 Preflight checks, dispatch by cloud
│   ├── variables.tf            Every knob, with the reasoning
│   ├── outputs.tf              URLs, secret names, admin defaults
│   └── modules/
│       ├── gcp/                Cloud Run, Vertex, IAM, secrets, database
│       └── aws/                Specification only — see its README
└── documentation/
    ├── ADMIN.md                Deployment and operations
    ├── USER.md                 IDE setup, for developers
    ├── ARCHITECTURE.md         This file
    └── COSTS.md                What you actually pay
```

`infra/terraform/` and `documentation/` follow the layout convention shared
across Pheninc projects, which leaves room for `apps/` surfaces later without
reorganizing. Nobody deploying this types those paths — `setup.sh` and
`vibe-admin.sh` resolve them.

Each module ships the canonical 4-file shape: `main.tf`, `variables.tf`,
`outputs.tf`, `README.md`. The GCP module's `main.tf` is long as a result, and
that is the trade — one predictable surface per module beats seven files whose
names you have to learn.

Everything cloud-specific lives inside a module. The root decides which one runs
and passes settings through unchanged, so adding AWS is writing a module rather
than restructuring the project. `infra/terraform/modules/aws/README.md` records the
contract it must satisfy and the two places where the AWS path will genuinely
differ — Bedrock's manual model-access step, and App Runner's lack of
scale-to-zero.
