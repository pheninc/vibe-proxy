# AWS backend — not implemented

Setting `cloud_provider = "aws"` is rejected by a validation rule in
`infra/terraform/variables.tf`. This directory documents the contract an AWS
implementation must satisfy so the root module can call it without changes.

Nothing here is deployable yet. It is a specification, not a stub that
half-works — a half-working cloud backend in an infrastructure repo is worse
than an honest gap.

## Why the root module is already split

`modules/gcp/` and this directory are called from `infra/terraform/main.tf` behind a
`count` on `var.cloud_provider`. Everything cloud-specific lives inside the
module; the root passes settings through unchanged. Adding AWS means writing
this module and uncommenting the `module "aws"` block — no restructuring.

## Service mapping

| Concern | GCP (implemented) | AWS (planned) |
| --- | --- | --- |
| Models | Vertex AI (Gemini) | Amazon Bedrock |
| Serverless container | Cloud Run | App Runner, or ECS Fargate |
| Runtime identity | Service account, no keys | IAM task role, no access keys |
| Config delivery | Secret Manager volume mount | Secrets Manager, or an SSM parameter |
| Generated secrets | Secret Manager | Secrets Manager |
| Optional database | Cloud SQL Postgres | RDS Postgres, or Aurora Serverless v2 |
| Budget alert | `google_billing_budget` | AWS Budgets |

## Required outputs

The root module's outputs read from whichever child module ran, so an AWS
implementation must expose the same names:

- `proxy_url`
- `openai_base_url` — must include the `/v1` suffix
- `admin_ui_url`
- `master_key_secret_name`
- `admin_ui_password_secret_name`
- `service_account_email` — the IAM role ARN is the natural analogue

## Required inputs

Accept the same variables `modules/gcp` does, minus `project_id`,
`vertex_location`, `cloudsql_*`, and plus `aws_region` and `bedrock_region`.
The `models` list changes shape: `vertex_model` becomes `bedrock_model`, holding
a Bedrock model ID such as `us.anthropic.claude-haiku-4-5-20251001-v1:0`.

## Things that will differ, and will bite

**Model access is not automatic.** Unlike Vertex, where enabling the API is
enough, Bedrock requires explicitly requesting access to third-party model
families in each region through the console before any call succeeds. Some
grants are not instant. Terraform cannot fully automate this today, so the AWS
path will have a manual prerequisite step that the GCP path does not — this
should be stated plainly in the README rather than discovered at first request.

**App Runner has no scale-to-zero.** Its minimum provisioned instance carries a
standing monthly cost, which breaks the near-zero-cost property that makes the
GCP path attractive. ECS Fargate with scale-to-zero behind a Lambda function
URL, or Lambda with response streaming, are closer analogues to Cloud Run and
should be evaluated before defaulting to App Runner.

**Least privilege is coarser.** The GCP module grants two permissions via a
custom role. The Bedrock equivalent is `bedrock:InvokeModel` and
`bedrock:InvokeModelWithResponseStream`, which should be scoped with a
`Resource` list of specific model ARNs rather than `*` — the commonly posted
policy uses `*` and grants more than it needs.

## Contributing

An AWS implementation is welcome. Open an issue describing the compute choice
and its idle cost before writing Terraform, since that decision determines
whether the AWS path can honour this project's cost goal at all.
