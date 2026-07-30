# ---------------------------------------------------------------------------
# vibe-proxy — root module
#
# Dispatches to a per-cloud module. Everything cloud-specific lives under
# modules/<cloud>/; this file only decides which one runs and passes settings
# through unchanged, so adding AWS later does not disturb the GCP path.
# ---------------------------------------------------------------------------

# Cross-variable checks. These run at plan time so a misconfiguration fails
# with a readable message instead of an opaque provider error partway through
# apply, when half the resources already exist.
resource "terraform_data" "preflight" {
  lifecycle {
    precondition {
      condition     = !(var.cloud_provider == "gcp" && var.gcp_project_id == "")
      error_message = "gcp_project_id is required when cloud_provider = \"gcp\". Run ./setup.sh from the repo root, or set it in terraform.tfvars."
    }

    precondition {
      condition     = !(var.database_mode == "external" && var.database_url == "")
      error_message = <<-EOT
        database_url is required when database_mode = "external".

        Create a free Postgres database (docs/ADMIN.md has a two-minute
        walkthrough) and paste the connection string, or switch database_mode:
          "cloudsql" — Terraform provisions Postgres in your project (~$10-15/mo)
          "none"     — no database, and no per-user keys, budgets, or usage history
      EOT
    }

    precondition {
      condition     = !(var.database_mode == "none" && var.store_prompts_in_spend_logs)
      error_message = "store_prompts_in_spend_logs requires a database. Set database_mode to \"external\", \"cloudsql\", or \"selfhosted\", or set store_prompts_in_spend_logs = false."
    }

    # Caught here rather than only at the module, so it fails before any
    # resource is planned and the message names the fix.
    precondition {
      condition = !(var.database_mode == "selfhosted" &&
      !contains(["us-west1", "us-central1", "us-east1"], var.gcp_region))
      error_message = <<-EOT
        database_mode = "selfhosted" exists to run Postgres inside Compute
        Engine's Always Free tier, which only covers us-west1, us-central1, and
        us-east1. gcp_region is currently "${var.gcp_region}", where the VM
        would be billed at the normal rate — removing the only reason to choose
        this mode over "cloudsql".

        Either set gcp_region to one of the three, or pick a different
        database_mode.
      EOT
    }

    precondition {
      condition     = !(var.enable_scope_guardrail && length(var.scope_denylist_terms) == 0)
      error_message = "enable_scope_guardrail is true but scope_denylist_terms is empty, which would block nothing. Add terms, or leave the guardrail off."
    }

    precondition {
      condition     = var.min_instances <= var.max_instances
      error_message = "min_instances cannot exceed max_instances."
    }
  }
}

module "gcp" {
  count  = var.cloud_provider == "gcp" ? 1 : 0
  source = "./modules/gcp"

  project_id      = var.gcp_project_id
  region          = var.gcp_region
  vertex_location = var.vertex_location
  name_prefix     = var.name_prefix
  labels          = var.labels

  models = var.models

  database_mode                = var.database_mode
  database_url                 = var.database_url
  cloudsql_tier                = var.cloudsql_tier
  cloudsql_deletion_protection = var.cloudsql_deletion_protection

  selfhosted_zone         = var.selfhosted_zone
  selfhosted_machine_type = var.selfhosted_machine_type
  selfhosted_disk_gb      = var.selfhosted_disk_gb
  selfhosted_disk_type    = var.selfhosted_disk_type
  selfhosted_image        = var.selfhosted_image
  selfhosted_subnet_cidr  = var.selfhosted_subnet_cidr

  master_key        = var.master_key
  admin_ui_username = var.admin_ui_username
  admin_ui_password = var.admin_ui_password

  proxy_max_budget_usd        = var.proxy_max_budget_usd
  store_prompts_in_spend_logs = var.store_prompts_in_spend_logs
  spend_log_retention_days    = var.spend_log_retention_days
  prune_schedule              = var.prune_schedule
  prune_schedule_timezone     = var.prune_schedule_timezone

  enable_scope_guardrail = var.enable_scope_guardrail
  scope_denylist_terms   = var.scope_denylist_terms
  scope_denial_message   = var.scope_denial_message

  litellm_image           = var.litellm_image
  min_instances           = var.min_instances
  max_instances           = var.max_instances
  cpu                     = var.cpu
  memory                  = var.memory
  request_timeout_seconds = var.request_timeout_seconds

  billing_account_id  = var.billing_account_id
  monthly_budget_usd  = var.monthly_budget_usd
  budget_alert_emails = var.budget_alert_emails
}

# The AWS backend is not implemented. `cloud_provider` validation rejects "aws"
# before reaching here; this block is the seam it will plug into.
#
# module "aws" {
#   count  = var.cloud_provider == "aws" ? 1 : 0
#   source = "./modules/aws"
#   ...
# }
