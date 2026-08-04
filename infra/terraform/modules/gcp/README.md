# `gcp` — LiteLLM proxy on Cloud Run, backed by Vertex AI

Deploys a private, OpenAI-compatible LLM endpoint into a GCP project, with
per-developer virtual keys, spend budgets, rate limits, model allowlists, and
usage auditing.

Baseline infrastructure cost is roughly $0.30/month in the default
configuration. Model tokens are the real bill.

> **Not synced from an upstream template.** This module is authored in vibe-proxy,
> so its files deliberately carry no `template-sync:` directive — claiming one
> would signal that `sync.sh pull` manages them, which it does not. The
> canonical 4-file shape (`main.tf` + `variables.tf` + `outputs.tf` +
> `README.md`) is followed because it earns its keep: a predictable surface and
> a greppable audit target.

## What it creates

| Resource | Purpose |
|---|---|
| `google_cloud_run_v2_service` | The proxy. Scales to zero by default. |
| `google_service_account` | Runtime identity. No JSON key is ever created. |
| `google_project_iam_custom_role` | Exactly two Vertex permissions — see below. |
| `google_secret_manager_secret` ×4–5 | Rendered config, master key, salt key, admin UI password, and the database URL when one exists. |
| `google_sql_database_instance` | Only when `database_mode = "cloudsql"`. No public IP. |
| `google_compute_instance` + VPC, subnet, firewall, router, NAT | Only when `database_mode = "selfhosted"`. Postgres on an Always Free `e2-micro`, no external IP. |
| `google_billing_budget` | Only when `billing_account_id` is set. |

### Least privilege

`roles/aiplatform.user` carries 90+ permissions including creating and deleting
training jobs, pipelines, and datasets. Inference needs two. The custom role
grants `aiplatform.endpoints.predict` and `aiplatform.endpoints.computeTokens`
and nothing else, so a fully compromised proxy can generate text on your bill
and cannot touch anything else in the project.

### Config delivery

The LiteLLM config is rendered from `templates/litellm-config.yaml.tftpl` into
a Secret Manager secret and mounted into the container at
`/etc/litellm/config.yaml`. There is no derived image, no Artifact Registry, and
no Docker build in the deployment path — changing a model is a variable edit and
a re-apply.

## Inputs

| Name | Type | Description |
|---|---|---|
| `project_id` | `string` | Project hosting every resource; billed for Vertex tokens. |
| `region` | `string` | Cloud Run, Secret Manager replicas, Cloud SQL. |
| `vertex_location` | `string` | Vertex inference region. `"global"` works for several Gemini models. |
| `name_prefix` | `string` | Prefix for every resource name. |
| `labels` | `map(string)` | Merged into the module's own labels. |
| `models` | `list(object({alias, vertex_model}))` | Models exposed by the proxy. |
| `database_mode` | `string` | `external` / `selfhosted` / `cloudsql` / `none`. |
| `database_url` | `string` (sensitive) | Connection string when `database_mode = "external"`. |
| `cloudsql_tier` | `string` | Machine tier when `database_mode = "cloudsql"`. |
| `cloudsql_deletion_protection` | `bool` | Blocks `terraform destroy` on the instance. |
| `selfhosted_zone` | `string` | Zone for the Postgres VM. Empty derives `<region>-a`. |
| `selfhosted_machine_type` | `string` | Only `e2-micro` is Always Free. |
| `selfhosted_disk_gb` | `number` | 30 is the free ceiling; a precondition rejects more. |
| `selfhosted_disk_type` | `string` | Only `pd-standard` is free; a precondition rejects others. |
| `selfhosted_image` | `string` | Debian-family; the bootstrap assumes apt and systemd. |
| `selfhosted_subnet_cidr` | `string` | Must exceed `max_instances` — Direct VPC egress takes an IP per instance. |
| `master_key` | `string` (sensitive) | Admin key. Empty generates one. |
| `admin_ui_username` | `string` | Admin UI login. |
| `admin_ui_password` | `string` (sensitive) | Admin UI password. Empty generates one. |
| `proxy_max_budget_usd` | `number` | Hard proxy-wide spend ceiling. `0` disables. |
| `store_prompts_in_spend_logs` | `bool` | Persist prompt/response text for auditing. |
| `enable_scope_guardrail` | `bool` | Render the best-effort denylist guardrail. |
| `scope_denylist_terms` | `list(string)` | Substrings that trigger a refusal. |
| `scope_denial_message` | `string` | Message returned on refusal. |
| `litellm_image` | `string` | Proxy container image. |
| `min_instances` | `number` | Warm instances. `0` = scale to zero. |
| `max_instances` | `number` | Concurrency ceiling. |
| `cpu` | `string` | vCPU per instance. |
| `memory` | `string` | Memory per instance. Below `1Gi` is unstable. |
| `request_timeout_seconds` | `number` | Cloud Run timeout and LiteLLM request timeout. |
| `billing_account_id` | `string` | Enables the budget alert. Empty skips it. |
| `monthly_budget_usd` | `number` | Budget alert threshold. Notifies only. |
| `budget_alert_emails` | `list(string)` | Notified on threshold crossings. |

## Outputs

| Name | Description |
|---|---|
| `proxy_url` | Cloud Run service URL. |
| `openai_base_url` | What developers put in `apiBase`. Includes the required `/v1`. |
| `admin_ui_url` | LiteLLM admin UI. |
| `master_key_secret_name` | Secret Manager secret ID holding the admin key. |
| `admin_ui_password_secret_name` | Secret Manager secret ID holding the UI password. |
| `database_url_secret_name` | Secret holding the connection string, or `null`. |
| `service_account_email` | Runtime identity. |
| `custom_role_id` | The Vertex-inference-only custom role. |
| `cloudsql_connection_name` | Connection name, or `null` when not using Cloud SQL. |
| `selfhosted_instance_name` | Postgres VM name, or `null`. |
| `selfhosted_instance_zone` | Zone — needed for `gcloud compute ssh` and serial-port output. |
| `selfhosted_internal_ip` | Internal VPC address. Not reachable from the internet. |

No output exposes the master key or the database URL directly — both are read
from Secret Manager on demand by `scripts/vibe-admin.sh`.

## Worked example

```hcl
module "proxy" {
  source = "./modules/gcp"

  project_id      = "my-project"
  region          = "us-central1"
  vertex_location = "us-central1"
  name_prefix     = "vibe-proxy"
  labels          = {}

  models = [
    { alias = "gemini-3.6-flash", vertex_model = "gemini-3.6-flash" },
    { alias = "gemini-3.5-flash-lite", vertex_model = "gemini-3.5-flash-lite" },
  ]

  # Free-tier Postgres keeps the baseline at ~$0.
  database_mode                = "external"
  database_url                 = var.database_url
  cloudsql_tier                = "db-f1-micro"
  cloudsql_deletion_protection = true

  master_key        = ""      # generate
  admin_ui_username = "admin"
  admin_ui_password = ""      # generate

  proxy_max_budget_usd        = 50
  store_prompts_in_spend_logs = true

  enable_scope_guardrail = false
  scope_denylist_terms   = []
  scope_denial_message   = "This proxy is provisioned for work on company projects."

  litellm_image           = "ghcr.io/berriai/litellm:main-stable"
  min_instances           = 0
  max_instances           = 3
  cpu                     = "1"
  memory                  = "2Gi"
  request_timeout_seconds = 600

  billing_account_id  = ""
  monthly_budget_usd  = 50
  budget_alert_emails = []
}
```

## Notes that will bite

**Model IDs go stale.** Google's catalog moves quickly and a wrong ID applies
cleanly, then fails every request with a 404. Verify against `/v1/models` before
handing out keys. If a known-good ID 404s, the region is the usual culprit — try
`vertex_location = "global"`.

**`selfhosted` means you operate a database.** No managed backups, no patching,
no failover. It holds virtual keys and, with prompt storage on, your team's
source code. Its Always Free allowance is also per *billing account* — if you
already run an `e2-micro` elsewhere, this one is billed and nothing warns you.
Preconditions guard the region, disk type, and disk size, because those are the
settings that silently forfeit the free tier.

**`database_mode = "none"` disables most of the product.** No per-developer
keys, budgets, usage history, or selective revocation. It exists for solo
experiments.

**Cold starts are real.** With `min_instances = 0` the first request after a
quiet period waits several seconds on a large image. Fine for chat, irritating
during tab-autocomplete. `min_instances = 1` fixes it and converts a near-zero
bill into a fixed monthly one.

**The salt key must never rotate.** `LITELLM_SALT_KEY` encrypts credentials
LiteLLM persists in its database; regenerating it orphans every stored value.
The secret version carries `ignore_changes = [secret_data]` for that reason.
`prevent_destroy` is deliberately *not* set — it would also block
`terraform destroy`, which people evaluating this repo legitimately need.

**The endpoint is public by design.** Cloud Run is deployed with `allUsers` as
invoker, because the entire point is that developers need no cloud identity.
Authentication is the virtual key; authorization is that key's budget, rate
limit, and model allowlist. Keep `proxy_max_budget_usd` set — it is the control
that bounds a leaked key.
