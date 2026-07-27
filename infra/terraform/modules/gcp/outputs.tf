output "proxy_url" {
  description = "Cloud Run service URL."
  value       = google_cloud_run_v2_service.proxy.uri
}

output "openai_base_url" {
  description = "OpenAI-compatible base URL for IDE clients."
  value       = "${google_cloud_run_v2_service.proxy.uri}/v1"
}

output "admin_ui_url" {
  description = "LiteLLM admin UI."
  value       = "${google_cloud_run_v2_service.proxy.uri}/ui"
}

output "master_key_secret_name" {
  description = "Secret Manager secret ID holding the admin master key."
  value       = google_secret_manager_secret.master_key.secret_id
}

output "admin_ui_password_secret_name" {
  description = "Secret Manager secret ID holding the admin UI password."
  value       = google_secret_manager_secret.admin_ui_password.secret_id
}

output "database_url_secret_name" {
  description = "Secret Manager secret ID holding the database connection string."
  value       = local.has_database ? google_secret_manager_secret.database_url[0].secret_id : null
}

output "service_account_email" {
  description = "Runtime identity of the proxy."
  value       = google_service_account.proxy.email
}

output "custom_role_id" {
  description = "Custom IAM role granting only Vertex inference permissions."
  value       = google_project_iam_custom_role.vertex_inference.role_id
}

output "cloudsql_connection_name" {
  description = "Cloud SQL connection name, when database_mode = \"cloudsql\"."
  value       = local.use_cloudsql ? google_sql_database_instance.litellm[0].connection_name : null
}
