# ---------------------------------------------------------------------------
# Cloud selection
# ---------------------------------------------------------------------------

variable "cloud_provider" {
  type        = string
  default     = "gcp"
  description = "Which cloud backs the proxy. Only \"gcp\" is implemented today; \"aws\" (Bedrock + App Runner) is stubbed in modules/aws."

  validation {
    condition     = contains(["gcp", "aws"], var.cloud_provider)
    error_message = "cloud_provider must be \"gcp\" or \"aws\"."
  }

  validation {
    condition     = var.cloud_provider != "aws"
    error_message = "The AWS backend is not implemented yet. See modules/aws/README.md for the module contract it must satisfy, and track it before setting this to \"aws\"."
  }
}

variable "name_prefix" {
  type        = string
  default     = "vibe-proxy"
  description = "Prefix applied to every created resource name. Change it if you deploy more than one instance into the same project."

  validation {
    condition     = can(regex("^[a-z]([-a-z0-9]{0,18}[a-z0-9])?$", var.name_prefix))
    error_message = "name_prefix must be lowercase alphanumeric with hyphens, start with a letter, and be at most 20 characters (Cloud Run service names are length-limited)."
  }
}

# ---------------------------------------------------------------------------
# GCP placement
# ---------------------------------------------------------------------------

variable "gcp_project_id" {
  type        = string
  default     = ""
  description = "GCP project that hosts the proxy and is billed for Vertex AI tokens. Required when cloud_provider = \"gcp\"."
}

variable "gcp_region" {
  type        = string
  default     = "us-central1"
  description = "Region for Cloud Run (and Cloud SQL, if database_mode = \"cloudsql\")."
}

variable "vertex_location" {
  type        = string
  default     = "global"
  description = <<-EOT
    Vertex AI location used for inference. This is independent of gcp_region,
    which is where Cloud Run runs.

    Defaults to "global" because that is where the Gemini 3.x models in `models`
    are actually served. They are 404 NOT_FOUND in every named region, including
    us-central1, while still being *listed* there by Model Garden — so a wrong
    value here applies cleanly and then fails every request.

    Verified 2026-07-28: gemini-3.6-flash, gemini-3.5-flash and
    gemini-3.5-flash-lite are 404 in us-central1 and 200 in global.
    gemini-2.5-flash serves from both.

    Set a named region only if data residency requires it, and then check that
    every model in `models` answers there — by calling it, not by listing it.
  EOT
}

# ---------------------------------------------------------------------------
# Models
# ---------------------------------------------------------------------------

variable "models" {
  type = list(object({
    alias                 = string
    vertex_model          = string
    input_cost_per_token  = optional(number)
    output_cost_per_token = optional(number)
  }))

  default = [
    { alias = "gemini-3.6-flash", vertex_model = "gemini-3.6-flash" },
    { alias = "gemini-3.5-flash-lite", vertex_model = "gemini-3.5-flash-lite" },
  ]

  description = <<-EOT
    Models exposed through the proxy. `alias` is what developers put in their IDE
    config; `vertex_model` is the Vertex AI publisher model ID.

    VERIFY THESE IDs before your first apply — Google's catalog moves fast and a
    stale ID fails at request time with an unhelpful 404. List publisher models
    with:
      gcloud ai model-garden models list --model-filter=gemini
    Note this is `model-garden`, not `gcloud ai models list` — the latter lists
    your own uploaded models and never contains Gemini, so it reports every
    valid ID as missing.

    Keep at least one cheap flash-lite model here for autocomplete, which fires
    constantly and dominates token spend.

    input_cost_per_token / output_cost_per_token override what LiteLLM believes a
    model costs, in dollars per single token. Leave them unset for Gemini, whose
    bundled prices are correct.

    Set them for open-weight MaaS models, whose prices are not. LiteLLM ships
    $1.00/$4.00 per 1M for qwen3-coder against Vertex's actual $0.22/$1.80. This
    changes no bill — Google meters independently — but LiteLLM enforces budgets
    against its own figure, so a $10 cap otherwise stops a developer at roughly
    $2.40 of real spend on input-heavy coding traffic.

    Get the real rate from the billing catalog rather than the pricing page,
    which does not publish open models. See documentation/COSTS.md, Annexure A.
  EOT

  validation {
    condition     = length(var.models) > 0
    error_message = "At least one model must be defined, otherwise the proxy starts with an empty model_list and every request 400s."
  }

  validation {
    condition     = length(distinct([for m in var.models : m.alias])) == length(var.models)
    error_message = "Model aliases must be unique."
  }
}

# ---------------------------------------------------------------------------
# Database — required for per-user keys, budgets, usage history, revocation
# ---------------------------------------------------------------------------

variable "database_mode" {
  type        = string
  default     = "external"
  description = <<-EOT
    Where the LiteLLM control-plane database lives. This is the single biggest
    cost decision in the project.

      "external"   — you supply database_url from any Postgres provider. Free
                     tiers (Neon, Supabase, Aiven) cost $0 and keep the whole
                     deployment at near-zero baseline. This is the default.
      "selfhosted" — Postgres on a Compute Engine e2-micro inside your project,
                     reached over Direct VPC egress. Roughly $1/month, entirely
                     GCP-native, no third party. The catch is that the database
                     is yours to operate: no managed backups, no patching, no
                     failover. See the cost note below.
      "cloudsql"   — Terraform provisions managed Cloud SQL Postgres. Fully
                     self-contained with backups and patching handled for you,
                     at a real monthly floor of roughly $10-15.
      "none"       — no database. The proxy runs on a single shared key with no
                     per-user budgets, no usage history, and no revocation.
                     Costs nothing but gives up what most teams need.

    On "selfhosted" costing ~$1 rather than $0: the e2-micro and its 30 GB
    Standard disk are covered by Compute Engine's Always Free tier, and Direct
    VPC egress has no connector charge. But the VM has no external IP, so it
    needs Cloud NAT to reach Debian mirrors at boot — and a NAT gateway bills
    hourly. That is the entire delta. Giving the VM an external IP instead is
    worse: in-use external IPv4 addresses cost more than the NAT does.
  EOT

  validation {
    condition     = contains(["external", "cloudsql", "selfhosted", "none"], var.database_mode)
    error_message = "database_mode must be one of: external, cloudsql, selfhosted, none."
  }
}

variable "database_url" {
  type        = string
  default     = ""
  sensitive   = true
  description = "Postgres connection string, required when database_mode = \"external\". Format: postgresql://USER:PASSWORD@HOST/DBNAME?sslmode=require"
}

variable "cloudsql_tier" {
  type        = string
  default     = "db-f1-micro"
  description = "Cloud SQL machine tier, used only when database_mode = \"cloudsql\". db-f1-micro is the cheapest and is not covered by the Cloud SQL SLA."
}

variable "cloudsql_deletion_protection" {
  type        = bool
  default     = true
  description = "Block `terraform destroy` from deleting the Cloud SQL instance. Set false before tearing down a test deployment."
}

# ---------------------------------------------------------------------------
# Self-hosted Postgres (database_mode = "selfhosted")
#
# Defaults are chosen to sit inside Compute Engine's Always Free allowance.
# Changing machine type, disk type, or disk size will start costing money;
# preconditions in the module reject the changes that silently do so.
# ---------------------------------------------------------------------------

variable "selfhosted_zone" {
  type        = string
  default     = ""
  description = "Zone for the Postgres VM. Empty derives <gcp_region>-a. Only set this if you need a specific zone within an Always Free region."
}

variable "selfhosted_machine_type" {
  type        = string
  default     = "e2-micro"
  description = "Machine type for the Postgres VM. e2-micro is the only type covered by the Always Free tier — anything larger is billed at the normal rate and removes the reason to use this mode."
}

variable "selfhosted_disk_gb" {
  type        = number
  default     = 30
  description = "Boot disk size in GB. 30 is the Always Free ceiling. With prompt storage enabled this fills over time, so pair it with a short spend_log_retention_days and regular pruning."

  validation {
    condition     = var.selfhosted_disk_gb >= 10 && var.selfhosted_disk_gb <= 30
    error_message = "selfhosted_disk_gb must be between 10 and 30. Above 30 leaves the Always Free allowance; below 10 leaves no room for Postgres plus the OS."
  }
}

variable "selfhosted_disk_type" {
  type        = string
  default     = "pd-standard"
  description = "Boot disk type. Only pd-standard is free. pd-balanced and pd-ssd are billed from the first byte — a module precondition rejects them rather than letting the bill surprise you."
}

variable "selfhosted_image" {
  type        = string
  default     = "debian-cloud/debian-12"
  description = "Boot image for the Postgres VM. The bootstrap script assumes a Debian-family image with apt and systemd."
}

variable "selfhosted_subnet_cidr" {
  type        = string
  default     = "10.8.0.0/24"
  description = "CIDR for the VPC subnet carrying Cloud Run to Postgres. Direct VPC egress consumes an address per Cloud Run instance, so keep this comfortably larger than max_instances. Change it only if it collides with existing VPC ranges in the project."
}

# ---------------------------------------------------------------------------
# Access control
# ---------------------------------------------------------------------------

variable "master_key" {
  type        = string
  default     = ""
  sensitive   = true
  description = "Admin key for the proxy. Grants full control: minting keys, reading everyone's prompts, changing budgets. Leave empty to have Terraform generate one (recommended) and read it back with `scripts/vibe-admin.sh info`. Must start with \"sk-\" if you set it yourself."

  validation {
    condition     = var.master_key == "" || startswith(var.master_key, "sk-")
    error_message = "master_key must start with \"sk-\" (LiteLLM requires this prefix)."
  }
}

variable "admin_ui_password" {
  type        = string
  default     = ""
  sensitive   = true
  description = "Password for the LiteLLM admin UI at <proxy_url>/ui. Leave empty to auto-generate."
}

variable "admin_ui_username" {
  type        = string
  default     = "admin"
  description = "Username for the LiteLLM admin UI."
}

# Network-level IP allowlisting is intentionally not offered. It requires an
# external HTTPS load balancer plus Cloud Armor (~$20+/month before a single
# request), which would defeat the near-zero-cost goal, and it does not fit
# developers working from laptops and home networks. Authentication here is the
# per-developer virtual key; authorization is that key's budget, rate limit, and
# model allowlist. See docs/ARCHITECTURE.md for the threat model.

# ---------------------------------------------------------------------------
# Default limits applied to newly created users
# ---------------------------------------------------------------------------

variable "default_user_max_budget_usd" {
  type        = number
  default     = 10
  description = "Default spend cap per user, in USD, applied by `vibe-admin.sh user add` unless overridden. Requests are refused once a user exceeds it."
}

variable "default_budget_duration" {
  type        = string
  default     = "30d"
  description = "How often a user's spend counter resets. LiteLLM duration string: 30s, 30m, 30h, 30d. Set to empty for a lifetime budget that never resets."
}

variable "default_user_rpm_limit" {
  type        = number
  default     = 120
  description = "Default requests-per-minute cap per user. Tab-autocomplete is bursty, so do not set this too low. 0 disables the limit."
}

variable "default_user_tpm_limit" {
  type        = number
  default     = 0
  description = "Default tokens-per-minute cap per user. 0 disables the limit. A TPM cap is the most effective guard against a runaway agent loop burning budget."
}

variable "proxy_max_budget_usd" {
  type        = number
  default     = 0
  description = "Hard spend ceiling across the entire proxy, in USD. Acts as a circuit breaker if a key leaks: once hit, the proxy refuses ALL requests until you raise it. 0 disables. Set this even if you trust every user — it is the only limit that survives a leaked key."
}

# ---------------------------------------------------------------------------
# Auditing
# ---------------------------------------------------------------------------

variable "store_prompts_in_spend_logs" {
  type        = bool
  default     = true
  description = <<-EOT
    Record full prompt and response text in your Postgres spend logs, so
    `vibe-admin.sh usage flagged` can review what the proxy was actually used
    for. Required for any meaningful content auditing.

    This means you are storing your developers' source code, and whatever else
    they type into a chat box, in a database you control. Tell them — docs/USER.md
    contains a disclosure section written for exactly this purpose, and in several
    jurisdictions notifying employees about this kind of monitoring is not
    optional. It also consumes database storage quickly; see spend_log_retention_days.
  EOT
}

variable "spend_log_retention_days" {
  type        = number
  default     = 30
  description = "How long `vibe-admin.sh usage prune` keeps spend logs. Vibe coding sends whole files on every request, so stored prompts fill a 0.5 GB free-tier database in weeks. Keep this tight and run prune on a schedule."

  validation {
    condition     = var.spend_log_retention_days >= 1
    error_message = "spend_log_retention_days must be at least 1."
  }
}

# ---------------------------------------------------------------------------
# Scope guardrail (best-effort — read the caveats in docs/ADMIN.md)
# ---------------------------------------------------------------------------

variable "enable_scope_guardrail" {
  type        = bool
  default     = false
  description = <<-EOT
    Turn on a pre-call guardrail that refuses requests containing any term in
    scope_denylist_terms.

    Off by default, and deliberately so. Keyword matching cannot reliably tell
    "work coding" from "not work coding": it produces false positives on
    legitimate code (a denylist entry like "resume" blocks anyone editing a
    resume-parser) and is trivially avoided by rephrasing. Model allowlists,
    budgets, and after-the-fact review are the controls that actually hold. Treat
    this as a speed bump that documents intent, not as enforcement.
  EOT
}

variable "scope_denylist_terms" {
  type        = list(string)
  default     = []
  description = "Lowercase substrings that cause a request to be refused when enable_scope_guardrail is true. Matched against prompt text."
}

variable "scope_denial_message" {
  type        = string
  default     = "This proxy is provisioned for work on company projects. If this request was legitimate, ask your administrator to adjust the policy."
  description = "Message returned to the developer when the scope guardrail blocks a request."
}

# ---------------------------------------------------------------------------
# Runtime sizing
# ---------------------------------------------------------------------------

variable "litellm_image" {
  type        = string
  default     = "ghcr.io/berriai/litellm:main-stable"
  description = "Container image for the proxy. Pin to a specific tag (e.g. main-v1.xx.x) for reproducible deployments; main-stable tracks upstream releases and can change under you."
}

variable "min_instances" {
  type        = number
  default     = 0
  description = <<-EOT
    Warm Cloud Run instances. 0 means you pay nothing while idle but the first
    request after a quiet period pays a cold start — the LiteLLM image is large,
    so expect several seconds. That is fine for chat and irritating for
    tab-autocomplete.

    Set to 1 if the delay bothers your team; that is the one setting here that
    converts this from a near-zero-cost deployment into a fixed monthly bill.
  EOT
}

variable "max_instances" {
  type        = number
  default     = 3
  description = "Cap on concurrent Cloud Run instances. Doubles as a crude rate limiter: a leaked key cannot scale your bill past what this many instances can push."
}

variable "cpu" {
  type        = string
  default     = "1"
  description = "vCPU per Cloud Run instance."
}

variable "memory" {
  type        = string
  default     = "2Gi"
  description = "Memory per Cloud Run instance. LiteLLM is not happy below 1Gi once the database client is loaded."
}

variable "request_timeout_seconds" {
  type        = number
  default     = 600
  description = "Cloud Run request timeout. Must comfortably exceed the longest streaming completion you expect, or long agent turns get cut off mid-stream."
}

# ---------------------------------------------------------------------------
# Billing alerts (optional — needs billing-account level permission)
# ---------------------------------------------------------------------------

variable "billing_account_id" {
  type        = string
  default     = ""
  description = "Billing account ID (e.g. 01ABCD-234567-89EFGH) used to create a budget alert. Leave empty to skip. Creating budgets requires roles/billing.costsManager on the BILLING ACCOUNT, which is a separate grant from project ownership — many admins do not have it, so this is opt-in."
}

variable "monthly_budget_usd" {
  type        = number
  default     = 50
  description = "Threshold for the GCP budget alert, when billing_account_id is set. This alert NOTIFIES, it does not cap spend — proxy_max_budget_usd is the setting that actually stops requests."
}

variable "budget_alert_emails" {
  type        = list(string)
  default     = []
  description = "Email addresses notified when budget thresholds are crossed."
}

variable "labels" {
  type        = map(string)
  default     = {}
  description = "Extra labels applied to created resources, merged with the module's own."
}

variable "prune_schedule" {
  type        = string
  default     = "0 4 * * *"
  description = "Cron schedule, in prune_schedule_timezone, for the job that deletes spend logs past spend_log_retention_days. Defaults to 04:00 daily. Set to \"\" to provision no schedule and prune only by hand with `vibe-admin.sh usage prune`."
}

variable "prune_schedule_timezone" {
  type        = string
  default     = "Etc/UTC"
  description = "IANA timezone the prune schedule is interpreted in, e.g. \"Europe/London\". Etc/UTC by default so the schedule does not shift under daylight saving."
}
