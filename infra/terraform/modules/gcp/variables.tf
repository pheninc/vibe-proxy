# ---------------------------------------------------------------------------
# Inputs for the GCP backend.
#
# The root module owns operator-facing guidance and validation; these
# descriptions cover what each value does *inside* this module. See
# ../../variables.tf for what an operator reads when configuring a deployment.
# ---------------------------------------------------------------------------

variable "project_id" {
  type        = string
  description = "GCP project that hosts every resource and is billed for Vertex AI tokens."
}

variable "region" {
  type        = string
  description = "Region for the Cloud Run service, Secret Manager replicas, and Cloud SQL when enabled."
}

variable "vertex_location" {
  type        = string
  description = "Vertex AI region used for inference, written into the rendered LiteLLM config. Model availability is uneven across regions; \"global\" is accepted for several Gemini models."
}

variable "name_prefix" {
  type        = string
  description = "Prefix for every created resource name, so multiple instances can coexist in one project."
}

variable "labels" {
  type        = map(string)
  description = "Labels merged into the module's own defaults and applied to labelable resources."
}

variable "models" {
  type = list(object({
    alias                 = string
    vertex_model          = string
    input_cost_per_token  = optional(number)
    output_cost_per_token = optional(number)
  }))
  description = "Models exposed by the proxy. `alias` is what developers reference from their IDE; `vertex_model` is the Vertex AI publisher model ID. Rendered into model_list in the LiteLLM config. The optional per-token costs override LiteLLM's bundled price table, which is wrong for several Vertex MaaS models and is what budgets are enforced against."
}

variable "database_mode" {
  type        = string
  description = "Control-plane database backing: \"external\" (caller supplies database_url), \"cloudsql\" (managed Postgres), \"selfhosted\" (Postgres on an Always Free e2-micro reached over Direct VPC egress), or \"none\" (no per-user keys, budgets, or usage history)."

  validation {
    condition     = contains(["external", "cloudsql", "selfhosted", "none"], var.database_mode)
    error_message = "database_mode must be one of: external, cloudsql, selfhosted, none."
  }
}

variable "database_url" {
  type        = string
  sensitive   = true
  description = "Postgres connection string used when database_mode = \"external\". Stored in Secret Manager and injected into the container; never written to disk."
}

variable "cloudsql_tier" {
  type        = string
  description = "Cloud SQL machine tier when database_mode = \"cloudsql\". Shared-core tiers such as db-f1-micro are cheapest and carry no SLA."
}

variable "cloudsql_deletion_protection" {
  type        = bool
  description = "Block `terraform destroy` from deleting the Cloud SQL instance. Must be false before tearing down a deployment that provisioned one."
}

variable "master_key" {
  type        = string
  sensitive   = true
  description = "Admin key for the proxy. Empty means generate one. Grants full control including reading every stored prompt, so it lands in Secret Manager rather than a plain output."
}

variable "admin_ui_username" {
  type        = string
  description = "Username for the LiteLLM admin UI at <proxy_url>/ui."
}

variable "admin_ui_password" {
  type        = string
  sensitive   = true
  description = "Password for the LiteLLM admin UI. Empty means generate one."
}

variable "proxy_max_budget_usd" {
  type        = number
  description = "Hard spend ceiling across the whole proxy in USD, enforced by LiteLLM before a token is billed. 0 disables it. The only limit that still holds if a developer key leaks."
}

variable "store_prompts_in_spend_logs" {
  type        = bool
  description = "Persist prompt and response text in the spend-logs table so usage can be audited. Records developers' source code — requires a database, and disclosure to the people being logged."
}

variable "enable_scope_guardrail" {
  type        = bool
  description = "Render a pre-call custom_code guardrail that refuses requests matching scope_denylist_terms. Best-effort only; substring matching cannot separate work from non-work."
}

variable "scope_denylist_terms" {
  type        = list(string)
  description = "Lowercase substrings that cause a request to be refused when enable_scope_guardrail is true."
}

variable "scope_denial_message" {
  type        = string
  description = "Message returned to the developer when the scope guardrail blocks a request."
}

variable "litellm_image" {
  type        = string
  description = "Container image for the proxy. Pin a specific tag for reproducible deploys; main-stable tracks upstream and can change between applies."
}

variable "min_instances" {
  type        = number
  description = "Warm Cloud Run instances. 0 costs nothing while idle but pays a multi-second cold start on the first request after a quiet period."
}

variable "max_instances" {
  type        = number
  description = "Maximum concurrent Cloud Run instances. Doubles as a ceiling on how fast a leaked key can scale spend."
}

variable "cpu" {
  type        = string
  description = "vCPU limit per Cloud Run instance."
}

variable "memory" {
  type        = string
  description = "Memory limit per Cloud Run instance. LiteLLM is unstable below 1Gi once the database client loads."
}

variable "request_timeout_seconds" {
  type        = number
  description = "Cloud Run request timeout, also written into the LiteLLM config. Must exceed the longest streaming completion expected, or long agent turns are cut off mid-stream."
}

variable "billing_account_id" {
  type        = string
  description = "Billing account ID for the budget alert. Empty skips it. Creating budgets needs roles/billing.costsManager on the billing account, which is separate from project ownership."
}

variable "monthly_budget_usd" {
  type        = number
  description = "Threshold for the GCP budget alert. Notifies only — it does not cap spend; proxy_max_budget_usd is what stops requests."
}

variable "budget_alert_emails" {
  type        = list(string)
  description = "Email addresses notified when budget thresholds are crossed."
}

# ---------------------------------------------------------------------------
# Self-hosted Postgres (database_mode = "selfhosted")
# ---------------------------------------------------------------------------

variable "selfhosted_zone" {
  type        = string
  description = "Zone for the Postgres VM. Empty derives <region>-a. Must sit inside an Always Free region for the tier to apply."
}

variable "selfhosted_machine_type" {
  type        = string
  description = "Machine type for the Postgres VM. Only e2-micro is covered by the Always Free allowance; anything larger is billed normally."
}

variable "selfhosted_disk_gb" {
  type        = number
  description = "Boot disk size in GB. The Always Free tier covers 30 GB of Standard persistent disk; a precondition rejects more."
}

variable "selfhosted_disk_type" {
  type        = string
  description = "Boot disk type. Only pd-standard is covered by the free allowance — pd-balanced and pd-ssd are billed from the first byte, so a precondition rejects them."
}

variable "selfhosted_image" {
  type        = string
  description = "Boot image for the Postgres VM. The bootstrap script assumes a Debian-family image with apt."
}

variable "selfhosted_subnet_cidr" {
  type        = string
  description = "CIDR for the VPC subnet carrying Cloud Run to Postgres. Direct VPC egress allocates an address per Cloud Run instance from this range, so it must comfortably exceed max_instances."
}

variable "spend_log_retention_days" {
  type        = number
  description = "How many days of spend logs the prune job keeps. Interpolated into its DELETE statement, so the type constraint is what keeps it from carrying SQL."
}

variable "prune_schedule" {
  type        = string
  description = "Cron schedule for automatic log pruning. Empty provisions no scheduler."
}

variable "prune_schedule_timezone" {
  type        = string
  description = "IANA timezone the prune schedule is interpreted in."
}
