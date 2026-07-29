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

# Configured even when cloud_provider = "aws"; with no google resources in the
# graph an unconfigured project is harmless.
provider "google" {
  project = var.gcp_project_id != "" ? var.gcp_project_id : null
  region  = var.gcp_region

  # billingbudgets.googleapis.com refuses any call that does not carry an
  # explicit quota project, and the provider only sends the X-Goog-User-Project
  # header when user_project_override is on. Without these two lines, setting
  # billing_account_id fails with:
  #
  #   Error 403: Your application is authenticating by using local Application
  #   Default Credentials. The billingbudgets.googleapis.com API requires a
  #   quota project, which is not set by default.
  #
  # This is not a permissions problem and setting the ADC quota project does not
  # fix it — verified 2026-07-29 holding roles/billing.admin, with
  # quota_project_id already correct in the ADC file. The apply fails partway,
  # after the notification channel is created and before the budget is.
  user_project_override = true
  billing_project       = var.gcp_project_id != "" ? var.gcp_project_id : null
}
