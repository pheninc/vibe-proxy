output "proxy_url" {
  description = "Base URL of the deployed proxy. Developers append /v1 to this for their IDE config — see docs/USER.md."
  value       = one(module.gcp[*].proxy_url)
}

output "openai_base_url" {
  description = "The exact value developers put in `apiBase`. The /v1 suffix is required; without it the IDE gets a 404."
  value       = one(module.gcp[*].openai_base_url)
}

output "admin_ui_url" {
  description = "LiteLLM admin UI. Log in with the admin UI username and password to manage keys, budgets, and usage."
  value       = one(module.gcp[*].admin_ui_url)
}

output "available_models" {
  description = "Model aliases developers may reference. Anything not in this list is refused by the proxy."
  value       = [for m in var.models : m.alias]
}

output "master_key_secret" {
  description = "Secret Manager resource holding the admin master key. Read it with `scripts/vibe-admin.sh info`, or gcloud secrets versions access latest --secret=<name>."
  value       = one(module.gcp[*].master_key_secret_name)
}

output "admin_ui_password_secret" {
  description = "Secret Manager resource holding the admin UI password."
  value       = one(module.gcp[*].admin_ui_password_secret_name)
}

output "database_url_secret" {
  description = "Secret Manager resource holding the database connection string, if a database was deployed."
  value       = one(module.gcp[*].database_url_secret_name)
}

output "gcp_project_id" {
  description = "Project the proxy was deployed into. Used by scripts/vibe-admin.sh to target gcloud correctly."
  value       = var.gcp_project_id
}

output "service_account_email" {
  description = "Identity the proxy runs as. It can call Vertex AI for inference and read its own secrets, and nothing else in your project."
  value       = one(module.gcp[*].service_account_email)
}

output "database_mode" {
  description = "Which database backing was deployed. \"none\" means per-user keys, budgets, and usage history are unavailable."
  value       = var.database_mode
}

# Consumed by scripts/vibe-admin.sh so the CLI and Terraform cannot drift on
# what a "default" developer looks like.
output "admin_defaults" {
  description = "Default limits applied to newly created developers, read by scripts/vibe-admin.sh."
  value = {
    max_budget_usd           = var.default_user_max_budget_usd
    budget_duration          = var.default_budget_duration
    rpm_limit                = var.default_user_rpm_limit
    tpm_limit                = var.default_user_tpm_limit
    models                   = [for m in var.models : m.alias]
    spend_log_retention_days = var.spend_log_retention_days
  }
}

output "next_steps" {
  description = "What to do once apply completes."
  value       = <<-EOT

    vibe-proxy is deployed.

      1. Read your admin key:      ./scripts/vibe-admin.sh info
      2. Create a developer:       ./scripts/vibe-admin.sh user add alice@example.com
      3. Send them docs/USER.md along with the key that command prints.

    Developers configure their IDE against:
      apiBase: ${one(module.gcp[*].openai_base_url)}
      models:  ${join(", ", [for m in var.models : m.alias])}

    ${var.database_mode == "none" ? "WARNING: database_mode = \"none\". Every developer shares one key. There are no per-user budgets, no usage history, and no way to revoke one person's access without rotating the key for everyone.\n" : ""}
  EOT
}

output "selfhosted_postgres" {
  description = "Details of the self-hosted Postgres VM when database_mode = \"selfhosted\", otherwise null. Use these with `gcloud compute ssh` or `get-serial-port-output` if the proxy cannot reach its database."
  value = var.database_mode == "selfhosted" ? {
    instance    = one(module.gcp[*].selfhosted_instance_name)
    zone        = one(module.gcp[*].selfhosted_instance_zone)
    internal_ip = one(module.gcp[*].selfhosted_internal_ip)
  } : null
}

output "prune_job_name" {
  description = "Cloud Run job that prunes spend logs. `vibe-admin.sh usage prune` executes this; it runs inside the VPC because in selfhosted mode there is no route to the database from outside it."
  value       = one(module.gcp[*].prune_job_name)
}

output "gcp_region" {
  description = "Region the proxy and its prune job run in. `vibe-admin.sh usage prune` needs it to address the Cloud Run job."
  value       = var.gcp_region
}
