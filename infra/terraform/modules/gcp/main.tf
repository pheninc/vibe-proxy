# ---------------------------------------------------------------------------
# vibe-proxy — GCP backend
#
# Deploys LiteLLM on Cloud Run in front of Vertex AI, with per-developer
# virtual keys, budgets, and usage auditing.
#
# Single-file per the canonical module shape (main.tf + variables.tf +
# outputs.tf + README.md). Sections below in dependency order:
#
#   1. Locals and API enablement
#   2. Generated credentials
#   3. Identity and IAM
#   4. Database — Cloud SQL, or self-hosted Postgres on an Always Free VM
#   5. Secrets
#   6. Cloud Run service
#   7. Billing alert (optional)
# ---------------------------------------------------------------------------

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 6.0, < 8.0"
    }
    random = {
      source  = "hashicorp/random"
      version = ">= 3.5"
    }
  }
}

# ═══ 1-2. Locals, APIs, generated credentials ═══════════════════════════
locals {
  name = var.name_prefix

  labels = merge({
    managed-by = "terraform"
    component  = "vibe-proxy"
  }, var.labels)

  has_database   = var.database_mode != "none"
  use_cloudsql   = var.database_mode == "cloudsql"
  use_selfhosted = var.database_mode == "selfhosted"

  # Both managed and self-hosted modes generate their own password.
  generates_db_password = local.use_cloudsql || local.use_selfhosted

  db_name = "litellm"
  db_user = "litellm"

  # Cloud SQL is reached over a unix socket mounted by Cloud Run, so the host
  # portion of the URL is the socket directory rather than a hostname.
  cloudsql_database_url = local.use_cloudsql ? format(
    "postgresql://%s:%s@localhost/%s?host=/cloudsql/%s",
    google_sql_user.litellm[0].name,
    random_password.database[0].result,
    google_sql_database.litellm[0].name,
    google_sql_database_instance.litellm[0].connection_name,
  ) : ""

  # Self-hosted Postgres is reached over the VPC on its internal IP. Traffic
  # never leaves the network and the VM has no public address.
  selfhosted_database_url = local.use_selfhosted ? format(
    "postgresql://%s:%s@%s:5432/%s",
    local.db_user,
    random_password.database[0].result,
    google_compute_instance.postgres[0].network_interface[0].network_ip,
    local.db_name,
  ) : ""

  effective_database_url = (
    local.use_cloudsql ? local.cloudsql_database_url :
    local.use_selfhosted ? local.selfhosted_database_url :
    var.database_url
  )

  # Compute Engine's Always Free allowance covers one e2-micro per month, and
  # only in these regions. Deploying elsewhere silently forfeits the entire
  # point of this mode, so it is validated rather than documented.
  always_free_regions = ["us-west1", "us-central1", "us-east1"]

  selfhosted_zone = var.selfhosted_zone != "" ? var.selfhosted_zone : "${var.region}-a"

  # Pruning can only be scheduled if there is a database to prune.
  schedule_prune = local.has_database && var.prune_schedule != ""
}

# ---------------------------------------------------------------------------
# APIs
# ---------------------------------------------------------------------------

locals {
  required_apis = concat(
    [
      "run.googleapis.com",
      "iam.googleapis.com",
      "aiplatform.googleapis.com",
      "secretmanager.googleapis.com",
      "cloudresourcemanager.googleapis.com",
    ],
    local.use_cloudsql ? ["sqladmin.googleapis.com"] : [],
    local.use_selfhosted ? ["compute.googleapis.com"] : [],
    local.schedule_prune ? ["cloudscheduler.googleapis.com"] : [],
    # cloudbilling is needed alongside billingbudgets: the budget reads its
    # currency from the billing account, and that lookup goes through the Cloud
    # Billing API. Without it the apply fails on a 403 naming cloudbilling
    # rather than anything to do with budgets.
    var.billing_account_id != "" ? [
      "billingbudgets.googleapis.com",
      "cloudbilling.googleapis.com",
    ] : [],
  )
}

resource "google_project_service" "required" {
  for_each = toset(local.required_apis)

  project = var.project_id
  service = each.value

  # Leave APIs enabled on destroy. Disabling them can break unrelated workloads
  # in a shared project, which is not this module's call to make.
  disable_on_destroy = false
}

# ---------------------------------------------------------------------------
# Generated credentials
#
# Nothing here is ever written to disk. Values land in Secret Manager and are
# read back by scripts/vibe-admin.sh on demand.
# ---------------------------------------------------------------------------

resource "random_password" "master_key" {
  length  = 40
  special = false
}

resource "random_password" "salt_key" {
  length  = 40
  special = false
}

resource "random_password" "admin_ui" {
  length  = 24
  special = false
}

locals {
  master_key = var.master_key != "" ? var.master_key : "sk-${random_password.master_key.result}"
  ui_password = (
    var.admin_ui_password != "" ? var.admin_ui_password : random_password.admin_ui.result
  )
}

# ═══ 3. Identity and IAM ════════════════════════════════════════════════
# ---------------------------------------------------------------------------
# Identity for the proxy.
#
# The design goal: if the proxy's master key leaks, the blast radius is capped
# at "someone can burn Vertex AI tokens on your bill" — never at "someone can
# read your buckets, your source, or your other data".
#
# No service-account JSON keys are created or downloaded anywhere in this
# project. Cloud Run supplies credentials to the container via the attached
# identity, which is both safer and one fewer secret to rotate.
# ---------------------------------------------------------------------------

resource "google_service_account" "proxy" {
  project      = var.project_id
  account_id   = "${local.name}-sa"
  display_name = "vibe-proxy runtime identity"
  description  = "Runs the LiteLLM proxy on Cloud Run. Can invoke Vertex AI inference and read its own secrets; nothing else."

  depends_on = [google_project_service.required]
}

# roles/aiplatform.user carries 90+ permissions, including creating and deleting
# training jobs, pipelines, and datasets. Inference needs two permissions. This
# custom role grants exactly those.
resource "google_project_iam_custom_role" "vertex_inference" {
  project = var.project_id
  role_id = replace("${local.name}_inference", "-", "_")
  title   = "vibe-proxy Vertex Inference"
  stage   = "GA"

  description = "Minimum permissions to run inference against Vertex AI publisher models. Deliberately excludes training, tuning, dataset, and pipeline access."

  permissions = [
    # Serves generateContent / streamGenerateContent against publisher models,
    # and countTokens with it — the token counting several IDE clients do before
    # a request, to size their context window.
    #
    # There is no second permission to add here. aiplatform.endpoints.computeTokens
    # reads like the obvious one and does not exist; asking for it fails role
    # creation outright with "Permission ... is not valid", 400. Confirm any
    # addition against the live list before adding it:
    #   gcloud iam list-testable-permissions \
    #     "//cloudresourcemanager.googleapis.com/projects/PROJECT_ID" \
    #     --filter="name:aiplatform.endpoints"
    "aiplatform.endpoints.predict",
  ]
}

resource "google_project_iam_member" "proxy_inference" {
  project = var.project_id
  role    = google_project_iam_custom_role.vertex_inference.id
  member  = "serviceAccount:${google_service_account.proxy.email}"
}

resource "google_project_iam_member" "proxy_cloudsql" {
  count = local.use_cloudsql ? 1 : 0

  project = var.project_id
  role    = "roles/cloudsql.client"
  member  = "serviceAccount:${google_service_account.proxy.email}"
}

# ---------------------------------------------------------------------------
# Public invocation.
#
# The endpoint is deliberately reachable without Google credentials: the whole
# point is that developers configure an IDE plugin with a URL and a key, with no
# gcloud install and no GCP identity of their own. Authentication is the LiteLLM
# virtual key, and authorization is that key's budget, rate limit, and model
# allowlist.
#
# What actually protects you here is not network reachability, it is that every
# key is individually budgeted and individually revocable. Keep
# proxy_max_budget_usd set.
# ---------------------------------------------------------------------------

resource "google_cloud_run_v2_service_iam_member" "public" {
  project  = var.project_id
  location = google_cloud_run_v2_service.proxy.location
  name     = google_cloud_run_v2_service.proxy.name
  role     = "roles/run.invoker"
  member   = "allUsers"
}

# ═══ 4. Database ════════════════════════════════════════════════════════
# ---------------------------------------------------------------------------
# Optional Cloud SQL backing (database_mode = "cloudsql").
#
# Only created when the admin explicitly opts in. The default path is an
# external free-tier Postgres, which keeps the deployment at near-zero baseline
# cost; Cloud SQL exists for orgs whose policy forbids a third-party database.
# ---------------------------------------------------------------------------

resource "random_password" "database" {
  count = local.generates_db_password ? 1 : 0

  length = 32
  # No special characters: the password is interpolated into a Postgres URL and
  # percent-encoding it correctly across every consumer is not worth the risk.
  special = false
}

resource "google_sql_database_instance" "litellm" {
  count = local.use_cloudsql ? 1 : 0

  project          = var.project_id
  name             = "${local.name}-db"
  region           = var.region
  database_version = "POSTGRES_16"

  deletion_protection = var.cloudsql_deletion_protection

  settings {
    # Must be stated. Left unset, the API now picks ENTERPRISE_PLUS, which
    # rejects every shared-core tier — the default cloudsql_tier of
    # db-f1-micro fails the create outright:
    #
    #   Error 400: Invalid request: Invalid Tier (db-f1-micro) for
    #   (ENTERPRISE_PLUS) Edition. Use a predefined Tier like
    #   db-perf-optimized-N-* instead.
    #
    # ENTERPRISE is also the edition this project's cost estimates assume.
    # ENTERPRISE_PLUS starts at db-perf-optimized-N-2 (2 vCPU / 16 GB), which
    # is an order of magnitude above the ~$10-15/month documented for this mode.
    edition           = "ENTERPRISE"
    tier              = var.cloudsql_tier
    availability_type = "ZONAL"
    disk_size         = 10
    disk_type         = "PD_HDD"
    disk_autoresize   = true

    ip_configuration {
      # Cloud SQL refuses to create an instance with no connectivity at all:
      #
      #   Error 400: Invalid request: At least one of Public IP or Private IP
      #   or PSC connectivity must be enabled.
      #
      # This block previously set ipv4_enabled = false with private_network =
      # null, on the assumption that the unix-socket connector made an IP
      # unnecessary. It does not — the connector still dials the instance's IP,
      # it just does so with IAM authentication and TLS rather than exposing a
      # raw Postgres port. So an address has to exist.
      ipv4_enabled = true

      # What actually keeps this closed is the empty authorized-networks list
      # below, not the absence of an address. With no authorized network, the
      # instance accepts no direct connections from anywhere; the only way in
      # is the Cloud SQL connector, which authenticates as the service account
      # and is granted by roles/cloudsql.client. Adding an entry here would be
      # the thing that opens it up.
      #
      # Private IP remains deliberately unused: it needs VPC peering, which
      # costs money and complicates first-run considerably.
      private_network = null
      ssl_mode        = "ENCRYPTED_ONLY"
    }

    backup_configuration {
      enabled                        = true
      start_time                     = "03:00"
      point_in_time_recovery_enabled = false
      backup_retention_settings {
        retained_backups = 7
      }
    }

    maintenance_window {
      day  = 7
      hour = 4
    }

    user_labels = local.labels
  }

  depends_on = [google_project_service.required]
}

resource "google_sql_database" "litellm" {
  count = local.use_cloudsql ? 1 : 0

  project  = var.project_id
  name     = "litellm"
  instance = google_sql_database_instance.litellm[0].name
}

resource "google_sql_user" "litellm" {
  count = local.use_cloudsql ? 1 : 0

  project  = var.project_id
  name     = "litellm"
  instance = google_sql_database_instance.litellm[0].name
  password = random_password.database[0].result
}

# ---------------------------------------------------------------------------
# Self-hosted Postgres on an Always Free e2-micro (database_mode = "selfhosted").
#
# Compute Engine's Always Free tier covers one e2-micro per month plus 30 GB of
# Standard persistent disk, in us-west1 / us-central1 / us-east1. Cloud Run
# reaches it over Direct VPC egress, which — unlike a Serverless VPC Access
# connector at roughly $11/month — has no standing charge and scales to zero.
# Together that is a Postgres inside your own project at no monthly cost.
#
# The trade you are making: this database is yours to operate. Nobody patches
# it, nobody takes backups, nobody pages when the disk fills. It stores virtual
# keys and, if prompt storage is on, your developers' source code. Cloud SQL
# costs money precisely because someone else does that work.
#
# Two things that silently cost money if you get them wrong, both guarded:
#   - a region outside the Always Free list
#   - a disk type other than pd-standard
# ---------------------------------------------------------------------------

resource "google_compute_network" "postgres" {
  count = local.use_selfhosted ? 1 : 0

  project                 = var.project_id
  name                    = "${local.name}-net"
  auto_create_subnetworks = false
  description             = "Carries Cloud Run to the vibe-proxy Postgres instance. No internet gateway is needed in either direction."

  depends_on = [google_project_service.required]
}

resource "google_compute_subnetwork" "postgres" {
  count = local.use_selfhosted ? 1 : 0

  project       = var.project_id
  name          = "${local.name}-subnet"
  region        = var.region
  network       = google_compute_network.postgres[0].id
  ip_cidr_range = var.selfhosted_subnet_cidr

  # Direct VPC egress allocates an address per Cloud Run instance out of this
  # range, so it must comfortably exceed max_instances. A /24 is free and
  # removes the failure mode entirely.
  private_ip_google_access = true
}

# Only Cloud Run may reach Postgres, and only on 5432. The VM has no external
# address at all, so this is defence in depth rather than the sole control.
resource "google_compute_firewall" "postgres_from_cloudrun" {
  count = local.use_selfhosted ? 1 : 0

  project     = var.project_id
  name        = "${local.name}-allow-postgres"
  network     = google_compute_network.postgres[0].name
  description = "Cloud Run (Direct VPC egress) to Postgres."
  direction   = "INGRESS"

  source_ranges = [var.selfhosted_subnet_cidr]
  target_tags   = ["${local.name}-postgres"]

  allow {
    protocol = "tcp"
    ports    = ["5432"]
  }
}

# Identity for the VM. It exists so the instance can pull its Postgres password
# from Secret Manager at boot rather than receiving it through instance
# metadata, which is readable by anyone holding compute.instances.get.
resource "google_service_account" "postgres" {
  count = local.use_selfhosted ? 1 : 0

  project      = var.project_id
  account_id   = "${local.name}-db-sa"
  display_name = "vibe-proxy Postgres VM"
  description  = "Runs the self-hosted Postgres instance. Reads only its own database password."

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret" "db_password" {
  count = local.use_selfhosted ? 1 : 0

  project   = var.project_id
  secret_id = "${local.name}-db-password"
  labels    = local.labels

  replication {
    user_managed {
      dynamic "replicas" {
        for_each = local.secret_replication_regions
        content {
          location = replicas.value
        }
      }
    }
  }

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret_version" "db_password" {
  count = local.use_selfhosted ? 1 : 0

  secret      = google_secret_manager_secret.db_password[0].id
  secret_data = random_password.database[0].result
}

resource "google_secret_manager_secret_iam_member" "postgres_vm" {
  count = local.use_selfhosted ? 1 : 0

  project   = var.project_id
  secret_id = google_secret_manager_secret.db_password[0].secret_id
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.postgres[0].email}"
}

resource "google_compute_instance" "postgres" {
  count = local.use_selfhosted ? 1 : 0

  project      = var.project_id
  name         = "${local.name}-db"
  zone         = local.selfhosted_zone
  machine_type = var.selfhosted_machine_type
  tags         = ["${local.name}-postgres"]
  labels       = local.labels

  # Guards the two settings that quietly forfeit the Always Free allowance.
  lifecycle {
    precondition {
      condition     = contains(local.always_free_regions, var.region)
      error_message = "database_mode = \"selfhosted\" targets Compute Engine's Always Free tier, which only covers us-west1, us-central1, and us-east1. Region '${var.region}' would be billed at the normal rate, defeating the purpose of this mode — set gcp_region to one of the three, or use database_mode = \"cloudsql\"."
    }

    precondition {
      condition     = var.selfhosted_disk_type == "pd-standard"
      error_message = "Only pd-standard is covered by the Always Free 30 GB disk allowance. Balanced and SSD disks are billed from the first byte."
    }

    precondition {
      condition     = var.selfhosted_disk_gb <= 30
      error_message = "The Always Free tier covers 30 GB of Standard persistent disk. Larger disks are billed for the excess."
    }
  }

  boot_disk {
    initialize_params {
      image = var.selfhosted_image
      size  = var.selfhosted_disk_gb
      type  = var.selfhosted_disk_type
    }
  }

  network_interface {
    network    = google_compute_network.postgres[0].id
    subnetwork = google_compute_subnetwork.postgres[0].id
    # Deliberately no access_config block — the VM gets no external IP and is
    # unreachable from the internet. Package installation at boot goes through
    # the Cloud NAT below.
  }

  service_account {
    email  = google_service_account.postgres[0].email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  metadata = {
    # Password is fetched from Secret Manager by the startup script, not passed
    # here — instance metadata is readable by anyone with compute.instances.get.
    db-password-secret = google_secret_manager_secret.db_password[0].secret_id
    db-name            = local.db_name
    db-user            = local.db_user
    allowed-cidr       = var.selfhosted_subnet_cidr
    enable-oslogin     = "TRUE"
  }

  metadata_startup_script = templatefile("${path.module}/templates/postgres-bootstrap.sh.tftpl", {
    db_name      = local.db_name
    db_user      = local.db_user
    allowed_cidr = var.selfhosted_subnet_cidr
    secret_id    = google_secret_manager_secret.db_password[0].secret_id
    project_id   = var.project_id
  })

  # Instances stopped by maintenance should come back on their own; this
  # database has no replica to fail over to.
  scheduling {
    automatic_restart   = true
    on_host_maintenance = "MIGRATE"
    preemptible         = false
  }

  allow_stopping_for_update = true

  depends_on = [
    google_project_service.required,
    google_secret_manager_secret_iam_member.postgres_vm,
    google_compute_router_nat.postgres,
  ]
}

# The VM has no external IP, so it needs NAT to reach the Debian package mirrors
# during first boot. NAT gateways bill hourly, but only while the mode is in use
# — and without it the instance boots with no Postgres installed.
resource "google_compute_router" "postgres" {
  count = local.use_selfhosted ? 1 : 0

  project = var.project_id
  name    = "${local.name}-router"
  region  = var.region
  network = google_compute_network.postgres[0].id
}

resource "google_compute_router_nat" "postgres" {
  count = local.use_selfhosted ? 1 : 0

  project = var.project_id
  name    = "${local.name}-nat"
  region  = var.region
  router  = google_compute_router.postgres[0].name

  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  subnetwork {
    name                    = google_compute_subnetwork.postgres[0].id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }
}

# ═══ 5. Secrets ═════════════════════════════════════════════════════════
# ---------------------------------------------------------------------------
# Secrets.
#
# The LiteLLM config file is delivered as a Secret Manager volume rather than
# baked into a container image. That keeps the deployment to a single
# `terraform apply` with no docker build, no Artifact Registry, and no image to
# rebuild when you change a model or a guardrail — and it means the config is
# versioned and access-controlled like any other secret.
# ---------------------------------------------------------------------------

locals {
  secret_replication_regions = [var.region]

  litellm_config = templatefile("${path.module}/templates/litellm-config.yaml.tftpl", {
    models                      = var.models
    project_id                  = var.project_id
    vertex_location             = var.vertex_location
    has_database                = local.has_database
    store_prompts_in_spend_logs = var.store_prompts_in_spend_logs
    proxy_max_budget_usd        = var.proxy_max_budget_usd
    request_timeout_seconds     = var.request_timeout_seconds
    enable_scope_guardrail      = var.enable_scope_guardrail
    scope_denylist_terms        = var.scope_denylist_terms
    scope_denial_message        = var.scope_denial_message
  })
}

resource "google_secret_manager_secret" "config" {
  project   = var.project_id
  secret_id = "${local.name}-config"
  labels    = local.labels

  replication {
    user_managed {
      dynamic "replicas" {
        for_each = local.secret_replication_regions
        content {
          location = replicas.value
        }
      }
    }
  }

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret_version" "config" {
  secret      = google_secret_manager_secret.config.id
  secret_data = local.litellm_config
}

resource "google_secret_manager_secret" "master_key" {
  project   = var.project_id
  secret_id = "${local.name}-master-key"
  labels    = local.labels

  replication {
    user_managed {
      dynamic "replicas" {
        for_each = local.secret_replication_regions
        content {
          location = replicas.value
        }
      }
    }
  }

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret_version" "master_key" {
  secret      = google_secret_manager_secret.master_key.id
  secret_data = local.master_key
}

# Encrypts provider credentials that LiteLLM persists in its database. It must
# stay stable for the life of the deployment: rotating it makes every previously
# stored credential undecryptable.
resource "google_secret_manager_secret" "salt_key" {
  project   = var.project_id
  secret_id = "${local.name}-salt-key"
  labels    = local.labels

  replication {
    user_managed {
      dynamic "replicas" {
        for_each = local.secret_replication_regions
        content {
          location = replicas.value
        }
      }
    }
  }

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret_version" "salt_key" {
  secret      = google_secret_manager_secret.salt_key.id
  secret_data = random_password.salt_key.result

  lifecycle {
    # Regenerating the salt orphans every encrypted value already in the
    # database, so never let a diff here trigger a replacement. Not using
    # prevent_destroy: that would also block `terraform destroy`, which people
    # evaluating this repo legitimately need to do.
    ignore_changes = [secret_data]
  }
}

resource "google_secret_manager_secret" "admin_ui_password" {
  project   = var.project_id
  secret_id = "${local.name}-admin-ui-password"
  labels    = local.labels

  replication {
    user_managed {
      dynamic "replicas" {
        for_each = local.secret_replication_regions
        content {
          location = replicas.value
        }
      }
    }
  }

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret_version" "admin_ui_password" {
  secret      = google_secret_manager_secret.admin_ui_password.id
  secret_data = local.ui_password
}

resource "google_secret_manager_secret" "database_url" {
  count = local.has_database ? 1 : 0

  project   = var.project_id
  secret_id = "${local.name}-database-url"
  labels    = local.labels

  replication {
    user_managed {
      dynamic "replicas" {
        for_each = local.secret_replication_regions
        content {
          location = replicas.value
        }
      }
    }
  }

  depends_on = [google_project_service.required]
}

resource "google_secret_manager_secret_version" "database_url" {
  count = local.has_database ? 1 : 0

  secret      = google_secret_manager_secret.database_url[0].id
  secret_data = local.effective_database_url
}

# ---------------------------------------------------------------------------
# Grant the runtime identity read access to exactly these secrets — not to
# Secret Manager project-wide.
# ---------------------------------------------------------------------------

locals {
  proxy_secret_ids = concat(
    [
      google_secret_manager_secret.config.secret_id,
      google_secret_manager_secret.master_key.secret_id,
      google_secret_manager_secret.salt_key.secret_id,
      google_secret_manager_secret.admin_ui_password.secret_id,
    ],
    local.has_database ? [google_secret_manager_secret.database_url[0].secret_id] : [],
  )
}

resource "google_secret_manager_secret_iam_member" "proxy_access" {
  for_each = toset(local.proxy_secret_ids)

  project   = var.project_id
  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.proxy.email}"
}

# ═══ 6. Cloud Run ═══════════════════════════════════════════════════════
resource "google_cloud_run_v2_service" "proxy" {
  project  = var.project_id
  name     = local.name
  location = var.region
  labels   = local.labels

  ingress             = "INGRESS_TRAFFIC_ALL"
  deletion_protection = false

  template {
    service_account = google_service_account.proxy.email

    # Requests are long-lived streaming completions, so a low concurrency and a
    # generous timeout matter more here than raw throughput.
    max_instance_request_concurrency = 40
    timeout                          = "${var.request_timeout_seconds}s"

    scaling {
      min_instance_count = var.min_instances
      max_instance_count = var.max_instances
    }

    # Direct VPC egress — no Serverless VPC Access connector. A connector would
    # add roughly $11/month of always-on compute whether or not anything is
    # using it, which is the charge that historically made a self-hosted
    # database on GCP pointless. Direct egress bills network traffic only and
    # scales to zero with the service.
    #
    # PRIVATE_RANGES_ONLY keeps public traffic (Vertex AI) on the default path
    # and sends only RFC-1918 destinations through the VPC.
    dynamic "vpc_access" {
      for_each = local.use_selfhosted ? [1] : []
      content {
        egress = "PRIVATE_RANGES_ONLY"
        network_interfaces {
          network    = google_compute_network.postgres[0].id
          subnetwork = google_compute_subnetwork.postgres[0].id
        }
      }
    }

    dynamic "volumes" {
      for_each = local.use_cloudsql ? [1] : []
      content {
        name = "cloudsql"
        cloud_sql_instance {
          instances = [google_sql_database_instance.litellm[0].connection_name]
        }
      }
    }

    volumes {
      name = "litellm-config"
      secret {
        secret = google_secret_manager_secret.config.secret_id
        items {
          version = "latest"
          path    = "config.yaml"
        }
      }
    }

    containers {
      image = var.litellm_image

      # The image entrypoint is the `litellm` CLI, so these are its flags.
      args = [
        "--config", "/etc/litellm/config.yaml",
        "--port", "4000",
      ]

      ports {
        container_port = 4000
      }

      resources {
        limits = {
          cpu    = var.cpu
          memory = var.memory
        }
        # Cold starts on this image are slow enough to be felt during
        # autocomplete. The boost is free and meaningfully reduces it.
        startup_cpu_boost = true
        cpu_idle          = var.min_instances == 0
      }

      volume_mounts {
        name       = "litellm-config"
        mount_path = "/etc/litellm"
      }

      dynamic "volume_mounts" {
        for_each = local.use_cloudsql ? [1] : []
        content {
          name       = "cloudsql"
          mount_path = "/cloudsql"
        }
      }

      env {
        name = "LITELLM_MASTER_KEY"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.master_key.secret_id
            version = "latest"
          }
        }
      }

      env {
        name = "LITELLM_SALT_KEY"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.salt_key.secret_id
            version = "latest"
          }
        }
      }

      env {
        name  = "UI_USERNAME"
        value = var.admin_ui_username
      }

      env {
        name = "UI_PASSWORD"
        value_source {
          secret_key_ref {
            secret  = google_secret_manager_secret.admin_ui_password.secret_id
            version = "latest"
          }
        }
      }

      dynamic "env" {
        for_each = local.has_database ? [1] : []
        content {
          name = "DATABASE_URL"
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.database_url[0].secret_id
              version = "latest"
            }
          }
        }
      }

      # Lets the admin UI persist model changes, so an admin can add a model
      # without a Terraform round-trip.
      dynamic "env" {
        for_each = local.has_database ? [1] : []
        content {
          name  = "STORE_MODEL_IN_DB"
          value = "True"
        }
      }

      env {
        name  = "GOOGLE_CLOUD_PROJECT"
        value = var.project_id
      }

      # Opt out of upstream's anonymous usage reporting. An admin deploying an
      # access-control proxy should not have to discover this after the fact.
      env {
        name  = "LITELLM_DONT_SHOW_FEEDBACK_BOX"
        value = "True"
      }

      startup_probe {
        # LiteLLM runs database migrations on first boot, which on a cold
        # free-tier Postgres can take a while. Failing the deploy because the
        # default 4-second probe expired is a bad first-run experience.
        initial_delay_seconds = 15
        period_seconds        = 10
        timeout_seconds       = 5
        failure_threshold     = 24

        tcp_socket {
          port = 4000
        }
      }

      liveness_probe {
        period_seconds    = 30
        timeout_seconds   = 5
        failure_threshold = 3

        http_get {
          path = "/health/liveliness"
          port = 4000
        }
      }
    }
  }

  depends_on = [
    google_project_service.required,
    google_secret_manager_secret_iam_member.proxy_access,

    # Every secret this service reads is pinned to version "latest", which does
    # not resolve until a version actually exists. Referencing the secret gives
    # Terraform an edge to the container but not to its contents, so each
    # version has to be named here. Miss one and the graph is free to create the
    # service first, which fails with "versions/latest was not found" — and it
    # fails by timing, so it can pass on a slow run and fail on a fast one.
    google_secret_manager_secret_version.config,
    google_secret_manager_secret_version.master_key,
    google_secret_manager_secret_version.salt_key,
    google_secret_manager_secret_version.admin_ui_password,
    google_secret_manager_secret_version.database_url,
  ]

  lifecycle {
    # Cloud Run rewrites client-side annotations on deploy; ignoring them keeps
    # plans clean between applies.
    ignore_changes = [
      client,
      client_version,
      template[0].annotations["run.googleapis.com/operation-id"],
    ]
  }
}

# ---------------------------------------------------------------------------
# Log pruning.
#
# Deletes spend logs past the retention window. This runs as a Cloud Run job
# rather than as psql on an administrator's machine, because in selfhosted mode
# there is no route from a laptop to the database: the VM has no external
# address, its network carries no SSH ingress, and only the Cloud Run subnet is
# permitted to 5432. Pruning is the documented mitigation for a database filling
# up and taking the proxy down, so it cannot depend on a path that does not
# exist.
#
# Running it here also removes psql as a dependency for administrators, and
# reuses the exact database route the proxy itself already uses — the same VPC
# egress for selfhosted, the same socket for Cloud SQL — so there is no second
# connectivity path to keep working.
#
# The job is not scheduled. Invoke it with `vibe-admin.sh usage prune`, which
# waits for the execution and reports what was deleted.
# ---------------------------------------------------------------------------

resource "google_cloud_run_v2_job" "prune" {
  count = local.has_database ? 1 : 0

  project  = var.project_id
  name     = "${local.name}-prune"
  location = var.region
  labels   = local.labels

  # Defaults to true on this resource, which is wrong for a job that holds no
  # state. Left unset, Terraform refuses to replace or destroy it: a first apply
  # that fails partway leaves the job tainted, and every retry then dies on
  #
  #   Error: cannot destroy job without setting deletion_protection=false
  #
  # with no way forward. `terraform destroy` fails for the same reason. The
  # Cloud Run service above sets false for exactly this reason; this resource
  # should have followed it. Nothing is protected by guarding a stateless job —
  # the data lives in Postgres, which has its own protection.
  deletion_protection = false

  template {
    template {
      service_account = google_service_account.proxy.email
      max_retries     = 1
      timeout         = "900s"

      containers {
        # Chosen for having psql and nothing else. The job runs one statement
        # and exits; it never serves traffic.
        image   = "postgres:16-alpine"
        command = ["/bin/sh", "-c"]

        # RETENTION_DAYS is validated as a number by the variable, so it cannot
        # carry SQL. The identifiers are quoted because Prisma created them
        # camel-cased, and an unquoted "startTime" folds to lowercase and fails.
        args = [
          "set -e; echo \"pruning spend logs older than $RETENTION_DAYS days\"; psql \"$DATABASE_URL\" -v ON_ERROR_STOP=1 -c \"DELETE FROM \\\"LiteLLM_SpendLogs\\\" WHERE \\\"startTime\\\" < NOW() - INTERVAL '$RETENTION_DAYS days'\""
        ]

        env {
          name = "DATABASE_URL"
          value_source {
            secret_key_ref {
              secret  = google_secret_manager_secret.database_url[0].secret_id
              version = "latest"
            }
          }
        }

        env {
          name  = "RETENTION_DAYS"
          value = tostring(var.spend_log_retention_days)
        }

        dynamic "volume_mounts" {
          for_each = local.use_cloudsql ? [1] : []
          content {
            name       = "cloudsql"
            mount_path = "/cloudsql"
          }
        }
      }

      dynamic "vpc_access" {
        for_each = local.use_selfhosted ? [1] : []
        content {
          egress = "PRIVATE_RANGES_ONLY"
          network_interfaces {
            network    = google_compute_network.postgres[0].id
            subnetwork = google_compute_subnetwork.postgres[0].id
          }
        }
      }

      dynamic "volumes" {
        for_each = local.use_cloudsql ? [1] : []
        content {
          name = "cloudsql"
          cloud_sql_instance {
            instances = [google_sql_database_instance.litellm[0].connection_name]
          }
        }
      }
    }
  }

  depends_on = [google_project_service.required]
}

# ---------------------------------------------------------------------------
# Scheduled pruning.
#
# Without this, bounding retention depends on an administrator remembering to
# run a command — which is a guarantee that it eventually does not happen. The
# failure is not just an unbounded window over developers' source code: stored
# prompts are whole files on every request, and a full database takes the proxy
# down.
#
# Cloud Scheduler invokes the job above through the Cloud Run Admin API. The
# manual `vibe-admin.sh usage prune` stays as the escape hatch and shares the
# same job, so there is one deletion path rather than two that can disagree.
#
# LiteLLM has native retention (general_settings.maximum_spend_logs_retention_
# period) which would replace all of this with one config line. It is not used
# here for two reasons: its documentation states it requires an Enterprise
# licence, which this project deliberately does not depend on; and tying
# retention to a config key means an upstream change in a moving image tag can
# silently stop enforcing it. A schedule owned by Terraform cannot drift that
# way.
#
# Cost: Cloud Scheduler bills per job-day with the first 93 per month free
# (SKU A5D6-43A2-28A7, verified 2026-07-30). One daily job is 31, so this is
# free. The allowance is per billing account rather than per project, so an org
# already running three schedulers pays roughly $0.10/month for this one.
# ---------------------------------------------------------------------------

resource "google_service_account" "scheduler" {
  count = local.schedule_prune ? 1 : 0

  project      = var.project_id
  account_id   = "${local.name}-scheduler"
  display_name = "vibe-proxy prune scheduler"
  description  = "Invokes the log-pruning job on a schedule. Can run that one job and nothing else."

  depends_on = [google_project_service.required]
}

# Scoped to the single job rather than granted at project level: this identity
# exists to trigger one deletion and must not be able to invoke anything else.
resource "google_cloud_run_v2_job_iam_member" "scheduler_invokes_prune" {
  count = local.schedule_prune ? 1 : 0

  project  = var.project_id
  location = google_cloud_run_v2_job.prune[0].location
  name     = google_cloud_run_v2_job.prune[0].name
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.scheduler[0].email}"
}

resource "google_cloud_scheduler_job" "prune" {
  count = local.schedule_prune ? 1 : 0

  project     = var.project_id
  region      = var.region
  name        = "${local.name}-prune"
  description = "Deletes spend logs older than ${var.spend_log_retention_days} days."
  schedule    = var.prune_schedule
  time_zone   = var.prune_schedule_timezone

  # A missed run is not worth retrying hard: the next scheduled run deletes the
  # same rows plus a day's worth. Retrying aggressively against a database that
  # is already struggling is the wrong instinct.
  retry_config {
    retry_count = 1
  }

  http_target {
    http_method = "POST"
    uri         = "https://${var.region}-run.googleapis.com/apis/run.googleapis.com/v1/namespaces/${var.project_id}/jobs/${google_cloud_run_v2_job.prune[0].name}:run"

    # OAuth rather than OIDC: the target is a googleapis.com endpoint, which
    # authenticates with an access token. OIDC is for invoking a Cloud Run
    # service's own URL and is rejected here.
    oauth_token {
      service_account_email = google_service_account.scheduler[0].email
    }
  }

  depends_on = [
    google_project_service.required,
    google_cloud_run_v2_job_iam_member.scheduler_invokes_prune,
  ]
}

# ═══ 7. Billing alert ═══════════════════════════════════════════════════
# ---------------------------------------------------------------------------
# Optional GCP budget alert.
#
# This NOTIFIES, it does not cap. Google budget alerts are asynchronous and can
# lag actual spend by hours — they are a smoke detector, not a circuit breaker.
# The setting that actually stops requests is proxy_max_budget_usd, which is
# enforced by the proxy itself before a token is ever billed.
#
# Requires roles/billing.costsManager on the BILLING ACCOUNT, which is a
# separate grant from project ownership. That is why this is opt-in: many
# admins running this repo will not have it, and a hard failure here would
# block an otherwise working deployment.
# ---------------------------------------------------------------------------

resource "google_monitoring_notification_channel" "budget" {
  for_each = var.billing_account_id != "" ? toset(var.budget_alert_emails) : toset([])

  project      = var.project_id
  display_name = "vibe-proxy budget alert (${each.value})"
  type         = "email"

  labels = {
    email_address = each.value
  }

  depends_on = [google_project_service.required]
}

resource "google_billing_budget" "proxy" {
  count = var.billing_account_id != "" ? 1 : 0

  billing_account = var.billing_account_id
  display_name    = "${local.name} monthly budget"

  budget_filter {
    projects = ["projects/${data.google_project.current[0].number}"]

    # Scope the alert to Vertex AI spend so it tracks the proxy rather than
    # unrelated activity in a shared project.
    #
    # This previously read C1F0-5E42-9F0B, which is not a Google Cloud service
    # ID at all — a pull of all 1,777 services from the Cloud Billing Catalog
    # API returned no entry with that ID, and none beginning with C1F0. A filter
    # naming a nonexistent service cannot match spend, so the budget would have
    # tracked $0 forever and never alerted. Verified 2026-07-29 against
    # https://cloudbilling.googleapis.com/v1/services — "Vertex AI" is
    # C7E2-9256-1C43. Note the catalog also lists "Vertex AI Search"
    # (74B1-77CF-C302) and "Vertex AI Vision" (E5FE-878F-FECE); neither is what
    # this proxy spends on.
    services = ["services/C7E2-9256-1C43"] # Vertex AI
  }

  amount {
    specified_amount {
      # Must match the billing account's own currency. A mismatch is rejected
      # with a bare `400 Request contains an invalid argument` that names no
      # field and lists no details, so it is close to undiagnosable from the
      # error alone — verified 2026-07-29 against an INR-denominated account,
      # where every USD payload failed and an otherwise identical one with no
      # currency succeeded.
      #
      # Read it from the account rather than taking it as input: an operator
      # cannot supply the wrong value, and USD is not a safe default. Google
      # bills in the currency chosen when the account was created.
      currency_code = data.google_billing_account.budget[0].currency_code
      units         = tostring(var.monthly_budget_usd)
    }
  }

  threshold_rules {
    threshold_percent = 0.5
  }
  threshold_rules {
    threshold_percent = 0.9
  }
  threshold_rules {
    threshold_percent = 1.0
  }

  dynamic "all_updates_rule" {
    for_each = length(var.budget_alert_emails) > 0 ? [1] : []
    content {
      monitoring_notification_channels = [
        for c in google_monitoring_notification_channel.budget : c.id
      ]
      disable_default_iam_recipients = false
    }
  }

  depends_on = [google_project_service.required]
}

# Only the budget resource needs the project number, so this is gated to match.
# Left ungated it forces a resourcemanager.projects.get on every plan, including
# deployments that never enable budget alerts.
data "google_project" "current" {
  count = var.billing_account_id != "" ? 1 : 0

  project_id = var.project_id
}

# Supplies the budget's currency. Gated the same way, for the same reason.
#
# depends_on is load-bearing, not decorative: without it Terraform resolves this
# during plan, before cloudbilling.googleapis.com has been enabled, and a first
# deploy fails on a 403 for an API the same apply is in the middle of turning
# on. Declaring the dependency defers the read to apply time.
data "google_billing_account" "budget" {
  count = var.billing_account_id != "" ? 1 : 0

  billing_account = var.billing_account_id

  depends_on = [google_project_service.required]
}
