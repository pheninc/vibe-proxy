#!/usr/bin/env bash
#
# setup.sh — first-run bootstrap for vibe-proxy.
#
# Asks for the handful of things that cannot be guessed, writes
# infra/terraform/terraform.tfvars, and offers to deploy. Safe to re-run: it never
# overwrites an existing tfvars without asking.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TF_DIR="${REPO_ROOT}/infra/terraform"
TFVARS="${TF_DIR}/terraform.tfvars"

if [[ -t 1 ]]; then
  BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GREEN=$'\033[32m'
  YELLOW=$'\033[33m'; RESET=$'\033[0m'
else
  BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; RESET=""
fi

die()  { printf '%serror:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }
head2() { printf '\n%s%s%s\n' "$BOLD" "$*" "$RESET"; }
note() { printf '%s%s%s\n' "$DIM" "$*" "$RESET"; }

ask() {
  # ask <prompt> <default> -> echoes the answer
  local prompt="$1" default="${2:-}" reply
  if [[ -n "$default" ]]; then
    read -r -p "$prompt [$default]: " reply </dev/tty
    printf '%s' "${reply:-$default}"
  else
    read -r -p "$prompt: " reply </dev/tty
    printf '%s' "$reply"
  fi
}

confirm() {
  local reply
  read -r -p "$1 [y/N] " reply </dev/tty
  [[ "$reply" =~ ^[Yy]$ ]]
}

# ---------------------------------------------------------------------------

cat <<EOF
${BOLD}vibe-proxy setup${RESET}

Provisions a private, OpenAI-compatible LLM endpoint your developers can point
an IDE at, without any of them holding cloud credentials. You control who has
access, what each of them may spend, and what you can see about how it is used.

EOF

command -v terraform >/dev/null 2>&1 || die "terraform is required. https://developer.hashicorp.com/terraform/install"
command -v gcloud    >/dev/null 2>&1 || die "gcloud is required. https://cloud.google.com/sdk/docs/install"

# curl and jq are checked here even though this script barely needs them, because
# the alternative is discovering they are missing at the worst possible moment.
#
#   curl — the quota-project preflight and the model probe both call it. Without
#          it they do not fail, they *skip*, so the two checks most likely to
#          catch a doomed deploy quietly do not run.
#   jq   — this script never calls it. scripts/vibe-admin.sh calls it constantly
#          and dies without it. Left unchecked, the missing package surfaces
#          after a successful apply, at the first attempt to add a developer.
#
# Both are listed as requirements in README.md and documentation/GCP-SETUP.md.
command -v curl      >/dev/null 2>&1 || die "curl is required. Install it with your package manager."
command -v jq        >/dev/null 2>&1 || die "jq is required by scripts/vibe-admin.sh. Install it with: brew install jq  /  apt install jq"

# The module uses resource preconditions, which need >= 1.5. An older binary
# fails deep in a plan with a parse error rather than saying so up front.
TF_VERSION="$(terraform version -json 2>/dev/null |
  sed -n 's/.*"terraform_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
if [[ -n "$TF_VERSION" ]] &&
  [[ "$(printf '%s\n1.5.0\n' "$TF_VERSION" | sort -V | head -1)" != "1.5.0" ]] &&
  [[ "$TF_VERSION" != "1.5.0" ]]; then
  die "terraform >= 1.5 is required (found $TF_VERSION). https://developer.hashicorp.com/terraform/install"
fi
[[ -n "$TF_VERSION" ]] && note "terraform $TF_VERSION"

# gcloud keeps two independent credential stores and this project needs both.
# Checking only one lets an operator get all the way through a successful apply
# and then fail on the first admin command, which is a miserable way to find out.
#
#   gcloud auth login                     → user credentials, used by the gcloud
#                                           CLI itself. scripts/vibe-admin.sh
#                                           needs this to read the master key
#                                           out of Secret Manager.
#   gcloud auth application-default login → ADC, used by Terraform.

ACTIVE_ACCOUNT="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null | head -1)"
if [[ -z "$ACTIVE_ACCOUNT" ]]; then
  printf '%sNo active gcloud account.%s Run:\n\n' "$YELLOW" "$RESET"
  printf '  gcloud auth login\n\n'
  printf 'Without this, the deploy may succeed but `vibe-admin.sh` cannot read\n'
  printf 'your admin key from Secret Manager afterwards.\n\n'
  confirm "Continue anyway?" || exit 1
else
  note "Authenticated as $ACTIVE_ACCOUNT"
fi

if ! gcloud auth application-default print-access-token >/dev/null 2>&1; then
  printf '\n%sNo application-default credentials.%s Terraform authenticates with\n' "$YELLOW" "$RESET"
  printf 'these, separately from the account above. Run:\n\n'
  printf '  gcloud auth application-default login\n\n'
  printf '%sIf you authenticate another way — GOOGLE_APPLICATION_CREDENTIALS, or an\n' "$DIM"
  printf 'impersonated service account — this warning is expected.%s\n\n' "$RESET"
  confirm "Continue anyway?" || exit 1
fi

# Reads a string value out of an existing terraform.tfvars.
tfvar() {
  [[ -f "$TFVARS" ]] || return 1
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\\([^\"]*\\)\".*/\\1/p" "$TFVARS" | head -1
}

# Every tfvars key this script asks about and writes. Anything else in the file
# was put there by hand, and option 2 regenerates the file from the questions —
# so it would be dropped.
SETUP_MANAGED_KEYS="cloud_provider gcp_project_id gcp_region vertex_location
models database_mode database_url proxy_max_budget_usd
default_user_max_budget_usd default_budget_duration store_prompts_in_spend_logs
spend_log_retention_days min_instances max_instances"

# Top-level assignments in an existing tfvars that this script does not manage.
# Values are indented, so anchoring to column zero picks up keys and not list
# elements or map entries.
unmanaged_tfvars_keys() {
  [[ -f "$TFVARS" ]] || return 0
  local k
  while read -r k; do
    [[ -n "$k" ]] || continue
    case " $(printf '%s' "$SETUP_MANAGED_KEYS" | tr '\n' ' ') " in
      *" $k "*) ;;
      *) printf '%s\n' "$k" ;;
    esac
  done < <(grep -oE '^[a-z_]+' "$TFVARS" | sort -u)
}

# A failed first apply is normal — an API not yet propagated, a quota project
# pointing elsewhere, a wrong model ID. Resuming has to be the easy path, and it
# has to re-run the environment checks rather than skip them, since those are
# usually what diagnoses the failure.
RESUME=false
if [[ -f "$TFVARS" ]]; then
  printf '\n%s%s already exists.%s\n\n' "$BOLD" "${TFVARS/#$REPO_ROOT\//}" "$RESET"
  printf '  1) Re-check and deploy with it %s(resume a failed or partial apply)%s\n' "$DIM" "$RESET"
  printf '  2) Reconfigure from scratch %s(overwrites it)%s\n' "$DIM" "$RESET"
  printf '  3) Exit\n\n'

  case "$(ask "Choose 1, 2, or 3" "1")" in
    1) RESUME=true; note "Keeping the existing configuration; re-running environment checks." ;;
    2)
      # Asked here rather than at write time, which is a dozen questions later.
      # Being told what you are about to lose is only useful while you can still
      # decline it.
      DROPPED="$(unmanaged_tfvars_keys)"
      if [[ -n "$DROPPED" ]]; then
        printf '\n%sReconfiguring will drop these hand-set values:%s\n\n' "$YELLOW" "$RESET"
        printf '%s\n' "$DROPPED" | sed 's/^/  /'
        cat <<EOF

This script only writes the settings it asks about, so anything else in the file
is regenerated away. Each will revert to its module default.

${BOLD}Worth checking before you continue${RESET} — these revert silently and matter:

  enable_scope_guardrail   the scope guardrail switches OFF
  selfhosted_*, name_prefix  can force a resource to be REPLACED, which for the
                           database VM means losing its data
  litellm_image            unpins the image, and its bundled price table with it

The file is backed up either way, and option 1 re-deploys without touching it.

EOF
        confirm "Continue and overwrite?" || exit 1
      fi
      ;;
    3) exit 0 ;;
    *) die "Invalid choice." ;;
  esac
fi

# ---------------------------------------------------------------------------
head2 "1. Google Cloud project"

if [[ "$RESUME" == true ]]; then
  PROJECT_ID="$(tfvar gcp_project_id || true)"
  [[ -n "$PROJECT_ID" ]] || die "Could not read gcp_project_id from ${TFVARS/#$REPO_ROOT\//}. Re-run and choose option 2 to reconfigure."
  note "Project: $PROJECT_ID (from existing configuration)"
else
  note "Vertex AI token charges land on this project's billing account."

  DEFAULT_PROJECT="$(gcloud config get-value project 2>/dev/null || true)"
  [[ "$DEFAULT_PROJECT" == "(unset)" ]] && DEFAULT_PROJECT=""
  PROJECT_ID="$(ask "GCP project ID" "$DEFAULT_PROJECT")"
  [[ -n "$PROJECT_ID" ]] || die "A project ID is required."
fi

gcloud projects describe "$PROJECT_ID" >/dev/null 2>&1 \
  || die "Cannot access project '$PROJECT_ID'. Check the ID and that you are logged in with an account that has access."

# `projects describe` succeeds on a project with billing disabled, so it proves
# less than it looks. Without billing, Terraform gets partway through enabling
# APIs and then fails — leaving resources half-created and an error that does
# not name billing as the cause.
BILLING_ENABLED="$(gcloud billing projects describe "$PROJECT_ID" \
  --format='value(billingEnabled)' 2>/dev/null || true)"

case "$BILLING_ENABLED" in
  True|true)
    note "Billing is enabled."
    ;;
  False|false)
    die "Billing is not enabled on '$PROJECT_ID'.

Cloud Run, Vertex AI, and Secret Manager all require it. Enable billing, then
re-run:

  https://console.cloud.google.com/billing/linkedaccount?project=$PROJECT_ID"
    ;;
  *)
    note "Could not verify billing — needs the billing.projects.get permission."
    note "If billing is off, Terraform will fail partway through enabling APIs."
    ;;
esac

# ---------------------------------------------------------------------------
# Quota project
#
# Credentials carry their own quota project, and Google attributes API *quota*
# to it — independent of the project Terraform manages. When that project has
# Cloud Resource Manager disabled, apply fails with a 403 naming a project you
# are not deploying to. Genuinely baffling the first time you meet it.
#
# Two things make this worth *probing* rather than comparing strings:
#
#   1. The value has more than one source, and the file is the weakest of them.
#      GOOGLE_CLOUD_QUOTA_PROJECT overrides it, so `gcloud auth
#      application-default set-quota-project` can succeed, write the file, print
#      success, and change nothing at all. A check that reads only the file then
#      reports a match while every call is billed somewhere else — a green light
#      on the exact condition it exists to catch.
#   2. A mismatch is not automatically fatal. A different quota project with CRM
#      enabled works fine. Warning on difference alone cries wolf.
#
# So resolve the value the way the SDK does, then make the call Terraform opens
# with and believe the result. Resolution still matters — curl has no ADC logic
# of its own, and we need it to explain and to fix — but the verdict is the
# API's, not ours.
# ---------------------------------------------------------------------------

QUOTA_PROJECT=""
QUOTA_SOURCE=""

# Whether the checks below left the deployment in a state that can actually
# apply. Carried all the way to the deploy prompt: a warning printed here scrolls
# off screen behind the remaining checks, and the operator then answers "deploy?"
# with no sign that this run is already known to fail.
QUOTA_OK=true

# Mirrors the provider's precedence: environment first, ADC file second. This
# ordering is not a preference — it is a copy of what the SDK does, because the
# point is to predict it.
resolve_quota_project() {
  QUOTA_PROJECT=""
  QUOTA_SOURCE=""
  if [[ -n "${GOOGLE_CLOUD_QUOTA_PROJECT:-}" ]]; then
    QUOTA_PROJECT="$GOOGLE_CLOUD_QUOTA_PROJECT"
    QUOTA_SOURCE="env"
    return 0
  fi
  local f="${GOOGLE_APPLICATION_CREDENTIALS:-${CLOUDSDK_CONFIG:-$HOME/.config/gcloud}/application_default_credentials.json}"
  [[ -f "$f" ]] || return 0
  QUOTA_PROJECT="$(sed -n 's/.*"quota_project_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$f" | head -1)"
  [[ -n "$QUOTA_PROJECT" ]] && QUOTA_SOURCE="file"
  return 0
}

# The first call any apply makes. 200 means the run can start; 403 means it
# cannot, and the body names the project responsible. Echoes the HTTP status,
# leaves the response in $PROBE_BODY.
PROBE_BODY=""
probe_crm() {
  local token args=()
  token="$(gcloud auth application-default print-access-token 2>/dev/null)" || return 1
  [[ -n "$token" ]] || return 1
  args=(-H "Authorization: Bearer $token")
  # Send the header only when we resolved something, matching an SDK that omits
  # it when no quota project is configured.
  [[ -n "$QUOTA_PROJECT" ]] && args+=(-H "x-goog-user-project: $QUOTA_PROJECT")
  curl -sS --max-time 20 -o "$PROBE_BODY" -w '%{http_code}' "${args[@]}" \
    "https://cloudresourcemanager.googleapis.com/v1/projects/${PROJECT_ID}" 2>/dev/null
}

# The project a 403 blames, which is not always the one we resolved.
probe_blamed_project() {
  sed -n 's/.*"containerInfo"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PROBE_BODY" | head -1
}

# 403 covers more than one thing. A quota problem carries SERVICE_DISABLED and
# names a container; a project you cannot see is a bare PERMISSION_DENIED. The
# status code alone would have us diagnose the second as the first.
probe_error_reason() {
  sed -n 's/.*"reason"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$PROBE_BODY" | head -1
}

quota_origin() {
  case "$QUOTA_SOURCE" in
    env)  printf 'the GOOGLE_CLOUD_QUOTA_PROJECT environment variable' ;;
    file) printf 'your application default credentials' ;;
    *)    printf 'an unknown source' ;;
  esac
}

resolve_quota_project

if ! command -v curl >/dev/null 2>&1; then
  note "curl not found — skipping the quota-project check."
else
  PROBE_BODY="$(mktemp)"
  trap 'rm -f "$PROBE_BODY"' EXIT
  PROBE_CODE="$(probe_crm || true)"

  # This is the one failure worth stopping for: it is exactly what apply will
  # hit, several minutes later and with less context.
  if [[ "$PROBE_CODE" == "403" && "$(probe_error_reason)" == "SERVICE_DISABLED" ]]; then
    BLAMED="$(probe_blamed_project)"
    printf '\n%sCloud Resource Manager rejected a test call.%s\n\n' "$YELLOW" "$RESET"
    printf 'API quota is billed to %s,\n' "${BLAMED:-an unnamed project}"
    printf 'from %s.\n' "$(quota_origin)"
    printf 'Cloud Resource Manager is not enabled there, so apply fails the same way.\n\n'

    QUOTA_OK=false

    if [[ "$QUOTA_SOURCE" == "env" ]]; then
      # set-quota-project writes a file this environment overrides. Offering it
      # here is how an operator loses an afternoon to a fix that already worked.
      printf '%sGOOGLE_CLOUD_QUOTA_PROJECT overrides your credentials file, so\n' "$DIM"
      printf 'set-quota-project cannot help — it would write a value nothing reads.%s\n\n' "$RESET"
      if confirm "Ignore it for this run?"; then
        unset GOOGLE_CLOUD_QUOTA_PROJECT
        resolve_quota_project
        PROBE_CODE="$(probe_crm || true)"
        if [[ "$PROBE_CODE" == "200" ]]; then
          note "Quota now billed to ${QUOTA_PROJECT:-$PROJECT_ID}, and the call succeeds."
          QUOTA_OK=true
        else
          note "Still failing (HTTP ${PROBE_CODE:-no response}). Export the variable again if you need it: export GOOGLE_CLOUD_QUOTA_PROJECT=$BLAMED"
        fi
      else
        note "Continuing. Apply will 403 naming ${BLAMED:-that project}."
      fi
    elif [[ "$BLAMED" == "$PROJECT_ID" ]]; then
      note "The blamed project is the one you are deploying to — the bootstrap check below fixes this."
      QUOTA_OK=true
    else
      if confirm "Point credentials at $PROJECT_ID?"; then
        gcloud auth application-default set-quota-project "$PROJECT_ID" 2>&1 | tail -2
        resolve_quota_project
        PROBE_CODE="$(probe_crm || true)"
        if [[ "$PROBE_CODE" == "200" ]]; then
          QUOTA_OK=true
        else
          note "Still failing (HTTP ${PROBE_CODE:-no response}). Enabling CRM on $BLAMED would also work."
        fi
      else
        note "Continuing. Apply will 403 naming ${BLAMED:-that project}."
      fi
    fi

  elif [[ "$PROBE_CODE" == "200" ]]; then
    if [[ -n "$QUOTA_PROJECT" && "$QUOTA_PROJECT" != "$PROJECT_ID" ]]; then
      # Works, so not worth a warning — but worth saying out loud, since the
      # bill lands somewhere other than the project being built.
      note "Quota billed to $QUOTA_PROJECT (from $(quota_origin)); calls succeed."
    else
      note "Quota project checks out (${QUOTA_PROJECT:-$PROJECT_ID})."
    fi

  elif [[ -z "$PROBE_CODE" ]]; then
    note "Could not reach Cloud Resource Manager — skipping the quota-project check."
  else
    # A bare PERMISSION_DENIED, 401, 429 and friends. Not ours to interpret, so
    # hand back what the API said rather than guessing at a cause.
    printf '\n%sCloud Resource Manager returned HTTP %s for %s.%s\n' \
      "$YELLOW" "$PROBE_CODE" "$PROJECT_ID" "$RESET"
    sed -n 's/.*"message"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/  \1/p' "$PROBE_BODY" | head -1
    if [[ "$PROBE_CODE" == "403" || "$PROBE_CODE" == "404" ]]; then
      printf '\n%sUsually a mistyped project ID, or an account without access to it.%s\n' \
        "$DIM" "$RESET"
    fi
    printf '\n'
    confirm "Continue anyway?" || exit 1
  fi
fi

# ---------------------------------------------------------------------------
# Bootstrap APIs
#
# Terraform enables everything it needs — but it cannot make that first call
# without Cloud Resource Manager and Service Usage already enabled on the quota
# project. Chicken-and-egg, and the resulting error points at the API rather
# than at this cause.
# ---------------------------------------------------------------------------

BOOTSTRAP_APIS="cloudresourcemanager.googleapis.com serviceusage.googleapis.com"
MISSING_APIS=""
if ENABLED="$(gcloud services list --enabled --project="$PROJECT_ID" \
  --format='value(config.name)' 2>/dev/null)"; then
  for api in $BOOTSTRAP_APIS; do
    grep -qx "$api" <<<"$ENABLED" || MISSING_APIS="$MISSING_APIS $api"
  done

  if [[ -n "$MISSING_APIS" ]]; then
    printf '\n%sTerraform cannot start without these enabled:%s\n' "$YELLOW" "$RESET"
    for api in $MISSING_APIS; do printf '  %s\n' "$api"; done
    printf '\n'
    if confirm "Enable them now?"; then
      # shellcheck disable=SC2086
      gcloud services enable $MISSING_APIS --project="$PROJECT_ID" 2>&1 | tail -3
    else
      note "Apply will fail at the first google_project_service without these."
    fi
  else
    note "Bootstrap APIs are enabled."
  fi
else
  note "Could not list enabled APIs — continuing."
fi

# Pulls the vertex_model values out of an existing tfvars, in order. Resuming
# has to check the models too — a wrong location is exactly the failure someone
# is resuming from — and on that path they were never asked for them.
tfvar_model_at() {
  sed -n 's/.*vertex_model[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$TFVARS" |
    sed -n "$1p"
}

# Declared here rather than in the models section because the resume path skips
# that section entirely and still has to have something to probe.
MODEL_IDS=()
MODEL_ALIASES=()
MODEL_IN_COSTS=()
MODEL_OUT_COSTS=()

if [[ "$RESUME" == true ]]; then
  REGION="$(tfvar gcp_region || true)"
  VERTEX_LOCATION="$(tfvar vertex_location || true)"
  [[ -n "$REGION" ]] || die "Could not read gcp_region from ${TFVARS/#$REPO_ROOT\//}. Re-run and choose option 2 to reconfigure."
  # Every model, not the first two. Resuming with a third configured by hand and
  # silently dropping it from the checks is how a deployment reaches apply with
  # a model nobody verified.
  while IFS= read -r _m; do
    [[ -n "$_m" ]] && MODEL_IDS+=("$_m")
  done < <(sed -n 's/.*vertex_model[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' "$TFVARS")
  MODEL_CHAT="$(tfvar_model_at 1)"
  MODEL_FAST="$(tfvar_model_at 2)"
  note "Region: $REGION   Vertex: ${VERTEX_LOCATION:-$REGION}"
else
  REGION="$(ask "Cloud Run region" "us-central1")"
  VERTEX_LOCATION="$(ask "Vertex AI region for inference" "$REGION")"
fi

# ---------------------------------------------------------------------------
if [[ "$RESUME" == true ]]; then
  note "Reusing the existing configuration — skipping the setup questions."
else

head2 "2. Database"
cat <<EOF
Per-developer keys, spend limits, usage history, and the ability to revoke one
person's access all live in a Postgres database. Without one you get a single
shared key and none of those controls.

  1) External Postgres    ${GREEN}free${RESET} — any provider's free tier. Simplest to stand up.
  2) Self-hosted in GCP   ~\$1/month — Postgres on a free-tier VM in your project.
                          Nothing leaves your cloud, but you operate the database.
  3) Cloud SQL            ~\$10-15/month — managed, in your project.
  4) None                 free, but no per-user controls at all.

EOF

DB_CHOICE="$(ask "Choose 1, 2, 3, or 4" "1")"
DATABASE_URL=""
case "$DB_CHOICE" in
  1)
    DATABASE_MODE="external"
    cat <<EOF

Create a free Postgres database and paste its connection string. Providers with
a genuine free tier include Neon, Supabase, and Aiven. You want the URL that
looks like:

  postgresql://user:password@host/dbname?sslmode=require

EOF
    DATABASE_URL="$(ask "Connection string" "")"
    [[ -n "$DATABASE_URL" ]] || die "A connection string is required for the external database mode."
    [[ "$DATABASE_URL" == postgres* ]] || die "That does not look like a Postgres URL — it should start with postgresql:// or postgres://."
    note "Free tiers are storage-limited. Stored prompts fill them quickly; keep spend_log_retention_days tight."
    ;;
  2)
    DATABASE_MODE="selfhosted"
    cat <<EOF

Postgres runs on a Compute Engine e2-micro inside your project, reached from
Cloud Run over Direct VPC egress. The VM and its 30 GB disk are covered by the
Always Free tier; the ~\$1/month is the Cloud NAT gateway the VM needs to fetch
packages at boot, since it has no public address.

${YELLOW}You operate this database.${RESET} No managed backups, no patching, no failover.
It stores your virtual keys and, with prompt auditing on, your team's code.
Cloud SQL costs more because someone else does that work.

EOF
    # Always Free covers Compute Engine only in these three regions. Region was
    # already chosen above, so offer to correct it rather than failing later.
    case "$REGION" in
      us-west1 | us-central1 | us-east1)
        note "Region $REGION is covered by the Always Free tier."
        ;;
      *)
        printf '%sRegion %s is not covered by the Always Free tier.%s\n' "$YELLOW" "$REGION" "$RESET"
        printf 'Only us-west1, us-central1, and us-east1 are — elsewhere the VM is\n'
        printf 'billed normally, which removes the reason to choose this option.\n\n'
        if confirm "Switch the deployment region to us-central1?"; then
          REGION="us-central1"
          note "Region set to us-central1. Vertex stays at $VERTEX_LOCATION."
        else
          die "Aborted. Re-run and choose an Always Free region, or pick option 3 (Cloud SQL)."
        fi
        ;;
    esac
    confirm "Continue with self-hosted Postgres?" || die "Aborted. Re-run and pick another option."
    ;;
  3)
    DATABASE_MODE="cloudsql"
    printf '\n%sThis carries a standing monthly cost even when idle.%s\n' "$YELLOW" "$RESET"
    confirm "Continue with Cloud SQL?" || die "Aborted. Re-run and pick option 1 or 2 for a cheaper database."
    ;;
  4)
    DATABASE_MODE="none"
    printf '\n%sWithout a database you cannot:%s\n' "$YELLOW" "$RESET"
    printf '  - give each developer their own key or budget\n'
    printf '  - see who spent what\n'
    printf '  - revoke one person without rotating everyone else\n\n'
    confirm "Continue without a database?" || die "Aborted. Re-run and pick option 1."
    ;;
  *) die "Invalid choice '$DB_CHOICE'." ;;
esac

# ---------------------------------------------------------------------------
head2 "3. Models"
cat <<EOF
The proxy exposes a model for chat and edits, one for inline autocomplete, and
optionally more.

${BOLD}Autocomplete dominates the bill.${RESET} It fires on almost every pause in typing,
generating far more requests than chat does. Keeping it on a lite tier matters
more than anything else you will set here.

Open-weight models — Qwen, gpt-oss, Gemma, DeepSeek — are also offered below.
They are served by Vertex the same way Gemini is, with nothing to host, and the
coding-focused ones are several times cheaper. See documentation/COSTS.md,
Annexure A, for measured prices and which ones actually generate usable code.

EOF

# Reads the live publisher-model catalog. This is `model-garden`, not
# `gcloud ai models list` — the latter returns the project's Model Registry
# (models you uploaded yourself) and never contains Gemini.
# --billing-project is not redundant with --project. The catalog lives behind
# aiplatform.googleapis.com, which bills the *quota* project, and user ADC
# frequently has none set — in which case gcloud charges its own default client
# project and the call fails with SERVICE_DISABLED. Without this the list comes
# back empty and the picker silently falls back to built-in suggestions.
fetch_models() {
  gcloud ai model-garden models list \
    --model-filter=gemini --limit=200 --project="$PROJECT_ID" \
    --billing-project="$PROJECT_ID" 2>/dev/null |
    grep -oiE 'gemini[a-z0-9._-]*' |
    tr '[:upper:]' '[:lower:]' |
    sed 's/[._-]*$//' |
    # The catalog answers "which IDs start with gemini", not "which of these can
    # hold a conversation". Embedding, text-to-speech, image, live-audio,
    # computer-use and robotics variants are all in there, and an IDE
    # configured with one fails on every request.
    #
    # The probe is not a backstop for this. Measured 2026-08-05: an embedding
    # model 404s on the chat endpoint, but deepseek-ocr returns 200 with real
    # content — a vision model that accepts text looks healthy to any check
    # short of judging the output. Filtering the list is the control.
    #
    # fetch_open_models already excludes the same classes. Leaving this half
    # unfiltered is what made the two disagree.
    grep -viE '(embedding|-tts|-image|native-audio|computer-use|robotics|-ocr)' |
    sort -u
}

# Open-weight models served through Vertex Model-as-a-Service. Their IDs carry a
# publisher prefix and an @version suffix — `qwen/qwen3-coder-...-maas@001` — and
# the version is dropped because Vertex resolves the bare ID.
#
# OCR and embedding models are filtered out: they are in the same catalog, they
# are not chat models, and offering them here would only produce a deployment
# that 400s on every IDE request.
fetch_open_models() {
  gcloud ai model-garden models list \
    --model-filter=maas --limit=200 --project="$PROJECT_ID" \
    --billing-project="$PROJECT_ID" 2>/dev/null |
    awk '{ print $1 }' |
    grep -E '^[a-z0-9.-]+/[a-z0-9._-]+-maas' |
    sed 's/@[0-9]*$//' |
    grep -viE '(-ocr-|e5-|embedding)' |
    sort -u
}

# Vertex AI in the Cloud Billing catalog. Stable ID; the catalog is public and
# the same for every project.
VERTEX_BILLING_SERVICE="services/C7E2-9256-1C43"

# fetch_model_price <vertex-id> -> echoes "<input_per_token> <output_per_token>"
#
# LiteLLM computes spend from a price table bundled in its image, and that table
# is wrong for Vertex MaaS models — it carries $1.00/$4.00 per 1M for qwen3-coder
# where Vertex charges $0.22/$1.80. No bill changes as a result, because Google
# meters independently, but LiteLLM enforces per-user budgets against its own
# figure. Left alone, a $10 cap stops a developer at roughly $2.40 of real spend.
#
# So read the real rate rather than asking the admin to know this. The billing
# catalog is authoritative and needs no extra credentials; the public pricing
# page does not publish open-model rates at all.
#
# Matching is fuzzy because SKU descriptions are not model IDs — "Qwen3
# coder-480b-a35b-instruct Input Token" against
# qwen/qwen3-coder-480b-a35b-instruct-maas. Both sides are reduced to
# alphanumerics and tested for containment. Some SKUs are abbreviated past the
# point of matching (gemma-4-26b-a4b-it bills as plain "Gemma-4"), which is why
# a miss has to be reported rather than guessed at.
#
# Batch and cached SKUs are excluded: they are different rates for different
# request shapes, and picking one up here would be worse than finding nothing.
fetch_model_price() {
  local id="$1" needle token page resp hits all="" in out
  needle="$(printf '%s' "${id#*/}" | sed 's/-maas$//' |
    tr '[:upper:]' '[:lower:]' | tr -cd '[:alnum:]')"
  [[ -n "$needle" ]] || return 1
  token="$(gcloud auth print-access-token 2>/dev/null)" || return 1
  [[ -n "$token" ]] || return 1

  page=""
  while :; do
    resp="$(curl -sS --max-time 40 \
      -H "Authorization: Bearer $token" \
      -H "X-Goog-User-Project: $PROJECT_ID" \
      "https://cloudbilling.googleapis.com/v1/${VERTEX_BILLING_SERVICE}/skus?pageSize=5000&pageToken=${page}" \
      2>/dev/null)" || return 1
    hits="$(printf '%s' "$resp" | jq -r --arg n "$needle" '
      def norm: ascii_downcase | gsub("[^a-z0-9]"; "");
      def rate: .pricingInfo[0].pricingExpression.tieredRates[0].unitPrice
                | ((.units // "0" | tonumber) + ((.nanos // 0) / 1000000000));
      .skus[]
      | select(.description | test("Model as a Service"))
      | select(.description | test("Batch|Cached") | not)
      | select((.description | norm) | contains($n))
      | if (.description | test("Input Token")) then "in \(rate)"
        elif (.description | test("Output Token")) then "out \(rate)"
        else empty end' 2>/dev/null)"
    [[ -n "$hits" ]] && all="$all$hits"$'\n'
    # Input and output SKUs routinely land on different pages, so both have to
    # be accumulated before deciding anything.
    page="$(printf '%s' "$resp" | jq -r '.nextPageToken // empty' 2>/dev/null)"
    [[ -n "$page" ]] || break
  done

  in="$(printf '%s' "$all" | awk '$1=="in"  {print $2; exit}')"
  out="$(printf '%s' "$all" | awk '$1=="out" {print $2; exit}')"
  [[ -n "$in" && -n "$out" ]] || return 1
  # The API returns exponent notation. Terraform accepts it, but a tfvars an
  # admin has to read and sanity-check against a pricing page should not.
  printf '%s %s' "$(to_decimal "$in")" "$(to_decimal "$out")"
}

# 9e-08 -> 0.00000009. Ten places covers the smallest per-token rate in the
# catalog with room to spare.
to_decimal() {
  awk -v v="$1" 'BEGIN { s = sprintf("%.10f", v); sub(/0+$/, "", s); print s }'
}

MODEL_LIST="$(fetch_models || true)"
OPEN_MODEL_LIST="$(fetch_open_models || true)"

# The catalog sits behind aiplatform.googleapis.com, which is not enabled on a
# fresh project. Rather than fall back to a hardcoded list that goes stale —
# precisely the failure this step exists to catch — offer to enable it.
# Terraform enables the same API during apply, so this only moves it earlier.
if [[ -z "$MODEL_LIST" ]]; then
  note "The Vertex AI API is not enabled on $PROJECT_ID yet, so the live model"
  note "catalog cannot be read. Terraform enables it during apply anyway."
  printf '\n'
  if confirm "Enable it now, so this can show you the real list?"; then
    printf 'Enabling aiplatform.googleapis.com (this can take a minute)...\n'
    if gcloud services enable aiplatform.googleapis.com --project="$PROJECT_ID" 2>&1 | tail -3; then
      MODEL_LIST="$(fetch_models || true)"
      [[ -n "$MODEL_LIST" ]] && note "Catalog read successfully."
    else
      note "Could not enable it — continuing with built-in suggestions."
    fi
    printf '\n'
  fi
fi

if [[ -n "$MODEL_LIST" ]]; then
  printf '%sModels available in %s:%s\n\n' "$BOLD" "$PROJECT_ID" "$RESET"
else
  MODEL_LIST="gemini-3.6-flash
gemini-3.5-flash
gemini-3.1-pro
gemini-3.5-flash-lite
gemini-2.5-flash-lite"
  printf '%sShowing built-in suggestions, not your live catalog.%s\n' "$YELLOW" "$RESET"
  printf 'Google changes the model list often, so verify these after deploying.\n\n'
fi

# Open models go after the Gemini ones so the numbering of the common choices
# does not shift for anyone following the README. If the catalog could not be
# read there is deliberately no built-in fallback list: availability varies far
# more by project than Gemini's does, and a stale suggestion here would be
# offering something that cannot be deployed.
if [[ -n "$OPEN_MODEL_LIST" ]]; then
  MODEL_LIST="$MODEL_LIST
$OPEN_MODEL_LIST"
fi

# Numbered picker. Accepts an index or any model ID typed directly, since the
# catalog is not guaranteed to be complete.
#
# The menu goes to stderr and only the chosen ID to stdout — the caller reads
# this through command substitution, which would otherwise swallow the menu
# into the variable and display nothing.
choose_model() {
  local prompt="$1" default="$2" reply m i=1
  local -a opts=()
  while IFS= read -r m; do [[ -n "$m" ]] && opts+=("$m"); done <<<"$MODEL_LIST"

  for m in "${opts[@]}"; do
    case "$m" in
      */*coder*) printf '  %2d) %-44s %sopen-weight — cheapest that codes well%s\n' "$i" "$m" "$DIM" "$RESET" >&2 ;;
      */*) printf '  %2d) %-44s %sopen-weight%s\n' "$i" "$m" "$DIM" "$RESET" >&2 ;;
      # Anchored to the end rather than matching anywhere in the ID. The loose
      # form recommended `gemini-3.1-flash-lite-image` — an image model — as the
      # best choice for autocomplete. The filter in fetch_models now removes
      # that particular ID, but a hint that reads a substring will find another
      # one eventually.
      *-lite | *-lite-preview) printf '  %2d) %-44s %scheapest — best for autocomplete%s\n' "$i" "$m" "$DIM" "$RESET" >&2 ;;
      *-pro | *-pro-preview) printf '  %2d) %-44s %shighest quality, several times the cost%s\n' "$i" "$m" "$DIM" "$RESET" >&2 ;;
      *) printf '  %2d) %s\n' "$i" "$m" >&2 ;;
    esac
    i=$((i + 1))
  done
  printf '\n' >&2

  local _try
  for _try in 1 2 3; do
    reply="$(ask "$prompt — number, or type any model ID" "$default")"

    if [[ "$reply" =~ ^[0-9]+$ ]]; then
      if ((reply >= 1 && reply <= ${#opts[@]})); then
        printf '%s' "${opts[$((reply - 1))]}"
        return 0
      fi
      # A bare number is never a valid model ID, so this is a mis-key rather
      # than someone naming a model we haven't listed.
      printf '  %sNo option %s — pick 1-%d, or type a model ID.%s\n' \
        "$YELLOW" "$reply" "${#opts[@]}" "$RESET" >&2
      continue
    fi

    [[ -n "$reply" ]] && { printf '%s' "$reply"; return 0; }
    printf '  %sEnter a number or a model ID.%s\n' "$YELLOW" "$RESET" >&2
  done

  die "No valid model selected after 3 attempts."
}

# For Gemini the alias and the Vertex ID are the same string, so nothing has to
# be asked. Open-weight IDs are not: `qwen/qwen3-coder-480b-a35b-instruct-maas`
# is what Vertex needs and not something anyone wants to type into an IDE every
# day, so the two are carried separately from here on.
model_default_alias() {
  local n="${1#*/}" # drop the publisher prefix
  n="${n%-maas}"    # and the MaaS suffix
  # Most of what remains is parameter counts and variant tags. The first two
  # segments are the part a human recognises: qwen3-coder, gpt-oss, glm-4.7.
  case "$n" in
    *-*-*) printf '%s' "$(printf '%s' "$n" | cut -d- -f1,2)" ;;
    *) printf '%s' "$n" ;;
  esac
}

# add_model <vertex-id>
add_model() {
  local id="$1" alias="$1" existing
  if [[ "$id" == */* ]]; then
    alias="$(ask "  Alias developers will type for it" "$(model_default_alias "$id")")"
    [[ -n "$alias" ]] || alias="$(model_default_alias "$id")"
  fi

  # Aliases are the keys LiteLLM routes on, so two models sharing one is not a
  # cosmetic problem — it is a config where one of them is unreachable. The
  # derived alias collides readily: qwen3-next-80b-a3b-instruct and
  # qwen3-next-80b-a3b-thinking both shorten to "qwen3-next".
  for existing in ${MODEL_ALIASES+"${MODEL_ALIASES[@]}"}; do
    if [[ "$existing" == "$alias" ]]; then
      printf '  %sAlias "%s" is already used by another model.%s\n' \
        "$YELLOW" "$alias" "$RESET"
      alias="$(ask "  A different alias for it" "${alias}-2")"
      break
    fi
  done

  local in_cost="" out_cost="" price=""
  if [[ "$id" == */* ]]; then
    printf '  %sreading the real rate from the billing catalog...%s\n' "$DIM" "$RESET"
    if price="$(fetch_model_price "$id")"; then
      in_cost="${price%% *}"
      out_cost="${price##* }"
      printf '  %s✓%s $%s in / $%s out per 1M tokens\n' "$GREEN" "$RESET" \
        "$(awk -v v="$in_cost" 'BEGIN{printf "%.2f", v*1000000}')" \
        "$(awk -v v="$out_cost" 'BEGIN{printf "%.2f", v*1000000}')"
    else
      # Two different failures hide behind one symptom here, and they break in
      # opposite directions — so the warning names both rather than guessing.
      #
      # If LiteLLM has a price for this model, it may be wrong: four of the
      # twelve checkable MaaS entries are, by up to 4.55x, which throttles
      # developers early.
      #
      # If LiteLLM has no price, cost calculation raises, the logging path
      # catches it, records the failure at debug level and returns None. The
      # request then succeeds having contributed nothing to anyone's budget.
      # That is the worse outcome and the one with no failure surface at all —
      # not an error, not a warning, not even a non-zero spend row.
      cat <<EOF

  ${YELLOW}Could not find this model in the billing catalog.${RESET}

  Its rate could not be verified, so no price override will be written and
  LiteLLM will fall back to its own table. One of two things follows, and
  which one cannot be determined from here:

    ${BOLD}LiteLLM has a price${RESET}  — it may be wrong. Four of the twelve MaaS
                          entries checked are, by up to 4.55x. Budgets then
                          deplete faster than real spend.
    ${BOLD}LiteLLM has none${RESET}     — cost calculation fails silently and the model
                          ${BOLD}consumes no budget at all${RESET}. Per-user caps stop
                          applying to it, and nothing reports this.

  Set input_cost_per_token / output_cost_per_token by hand in tfvars to remove
  the doubt. documentation/COSTS.md Annexure A has the rates and how to read
  them from the catalog yourself.

EOF
      confirm "  Add $id without a verified price?" ||
        die "Stopped at your request.

Either pick a model whose rate resolves, or add this one by hand afterwards
with an explicit price:

  {
    alias                 = \"$alias\"
    vertex_model          = \"$id\"
    input_cost_per_token  = 0.00000015
    output_cost_per_token = 0.0000006
  }

Those two numbers are examples — read the real ones from the billing catalog,
as documented in documentation/COSTS.md Annexure A."
    fi
  fi

  MODEL_IDS+=("$id")
  MODEL_ALIASES+=("$alias")
  MODEL_IN_COSTS+=("$in_cost")
  MODEL_OUT_COSTS+=("$out_cost")
  printf '  selected: %s%s\n' "$id" \
    "$([[ "$alias" != "$id" ]] && printf ' (as "%s")' "$alias")"
}

MODEL_CHAT="$(choose_model "Chat / edit model" "gemini-3.6-flash")"
add_model "$MODEL_CHAT"
printf '\n'

printf '%sAutocomplete — keep this on a lite tier.%s\n\n' "$BOLD" "$RESET"
MODEL_FAST="$(choose_model "Autocomplete model" "gemini-3.5-flash-lite")"
add_model "$MODEL_FAST"

# A third slot covers the common case this script previously could not express:
# keeping Gemini for autocomplete while putting chat — or a second opinion — on
# a cheaper open-weight model. Adding it here rather than by hand matters,
# because a hand-added entry is discarded the next time this script runs.
printf '\n'
if [[ -n "$OPEN_MODEL_LIST" ]] && confirm "Add another model?"; then
  printf '\n'
  # Defaulted rather than left blank: choose_model dies after three empty
  # answers, and dying here would discard every question already answered.
  OPEN_DEFAULT="$(printf '%s\n' "$OPEN_MODEL_LIST" | grep -m1 'coder' ||
    printf '%s\n' "$OPEN_MODEL_LIST" | head -1)"
  MODEL_EXTRA="$(choose_model "Additional model" "$OPEN_DEFAULT")"
  [[ -n "$MODEL_EXTRA" ]] && add_model "$MODEL_EXTRA"
fi

# ---------------------------------------------------------------------------
head2 "4. Spending limits"

PROXY_BUDGET="$(ask "Hard cap across the whole proxy, USD (0 = none)" "50")"
USER_BUDGET="$(ask "Default cap per developer, USD" "10")"
BUDGET_DURATION="$(ask "How often each developer's cap resets" "30d")"

if [[ "$PROXY_BUDGET" == "0" ]]; then
  printf '\n%sNo proxy-wide cap.%s If a key leaks, spend is bounded only by per-user\n' "$YELLOW" "$RESET"
  printf 'budgets and max_instances. Consider setting one.\n'
fi

# ---------------------------------------------------------------------------
head2 "5. Auditing"
cat <<EOF
Storing prompts lets you review what the proxy is actually used for. It also
means recording your developers' source code and anything else they type.

Tell your team if you enable this. documentation/USER.md contains a disclosure section
written for that purpose, and in many places notifying people about monitoring
of this kind is a legal requirement, not a courtesy.

EOF

STORE_PROMPTS="false"
if [[ "$DATABASE_MODE" != "none" ]]; then
  if confirm "Store prompts and responses for auditing?"; then
    STORE_PROMPTS="true"
  fi
else
  note "Skipped — prompt storage requires a database."
fi

RETENTION="$(ask "Days to keep usage logs" "30")"

# ---------------------------------------------------------------------------
head2 "6. Cold starts"
cat <<EOF
With no warm instance you pay nothing while idle, but the first request after a
quiet spell waits several seconds. That is fine for chat and noticeable during
tab-autocomplete.

EOF

MIN_INSTANCES=0
if confirm "Keep one instance warm? (removes the delay, adds a fixed monthly cost)"; then
  MIN_INSTANCES=1
fi

# ---------------------------------------------------------------------------
head2 "Writing configuration"

# Regenerating the file drops anything this script does not ask about, so keep
# the old one. Timestamped rather than a single .bak, because the reconfigure
# that loses a setting is often followed by another before anyone notices.
if [[ -f "$TFVARS" ]]; then
  TFVARS_BACKUP="${TFVARS}.backup-$(date -u +%Y%m%dT%H%M%SZ)"
  cp "$TFVARS" "$TFVARS_BACKUP"
  chmod 600 "$TFVARS_BACKUP"
  note "Backed up the previous configuration to ${TFVARS_BACKUP##*/}"
fi

{
  printf '# Generated by setup.sh on %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  printf '# Edit freely; re-running setup.sh will ask before overwriting.\n\n'
  printf 'cloud_provider  = "gcp"\n'
  printf 'gcp_project_id  = "%s"\n' "$PROJECT_ID"
  printf 'gcp_region      = "%s"\n' "$REGION"
  printf 'vertex_location = "%s"\n\n' "$VERTEX_LOCATION"
  printf 'models = [\n'
  for _i in "${!MODEL_IDS[@]}"; do
    if [[ -n "${MODEL_IN_COSTS[$_i]}" && -n "${MODEL_OUT_COSTS[$_i]}" ]]; then
      # Read from the billing catalog at selection time. Present because
      # LiteLLM's bundled price table is wrong for these models and is what
      # per-user budgets are enforced against.
      printf '  {\n'
      printf '    alias                 = "%s"\n' "${MODEL_ALIASES[$_i]}"
      printf '    vertex_model          = "%s"\n' "${MODEL_IDS[$_i]}"
      printf '    input_cost_per_token  = %s\n' "${MODEL_IN_COSTS[$_i]}"
      printf '    output_cost_per_token = %s\n' "${MODEL_OUT_COSTS[$_i]}"
      printf '  },\n'
    else
      printf '  { alias = "%s", vertex_model = "%s" },\n' \
        "${MODEL_ALIASES[$_i]}" "${MODEL_IDS[$_i]}"
    fi
  done
  printf ']\n\n'
  printf 'database_mode = "%s"\n' "$DATABASE_MODE"
  [[ -n "$DATABASE_URL" ]] && printf 'database_url  = "%s"\n' "$DATABASE_URL"
  printf '\n'
  printf 'proxy_max_budget_usd        = %s\n' "$PROXY_BUDGET"
  printf 'default_user_max_budget_usd = %s\n' "$USER_BUDGET"
  printf 'default_budget_duration     = "%s"\n\n' "$BUDGET_DURATION"
  printf 'store_prompts_in_spend_logs = %s\n' "$STORE_PROMPTS"
  printf 'spend_log_retention_days    = %s\n\n' "$RETENTION"
  printf 'min_instances = %s\n' "$MIN_INSTANCES"
  printf 'max_instances = 3\n'
} > "$TFVARS"

chmod 600 "$TFVARS"
printf '%sWrote %s%s %s(mode 600, gitignored)%s\n' "$GREEN" "${TFVARS/#$REPO_ROOT\//}" "$RESET" "$DIM" "$RESET"

fi # end of the "configure from scratch" questions

# ---------------------------------------------------------------------------
head2 "Checking model availability"
note "A wrong model ID deploys fine and then fails on every request, so check now."

# Listing the catalog is not enough. `gcloud ai model-garden models list` reports
# every Gemini ID the project can see, including ones the configured region
# cannot actually serve — gemini-3.x is listed under us-central1 and returns 404
# NOT_FOUND on every request there. A membership test passes and the deploy then
# fails on all traffic.
#
# So make the call. One generateContent against the exact location the proxy
# will use answers the only question that matters, and its 404 distinguishes
# "wrong ID" from "right ID, wrong region" — which a listing never can.

# Output budget for the probe. Deliberately not 1: reasoning models spend their
# budget on thinking tokens before emitting any text, so a tight limit returns a
# 200 carrying nothing and the probe passes a model that cannot answer. Measured
# on gemini-3.6-flash the cutoff sits between 32 and 64 for a trivial prompt, and
# a real prompt reasons longer — 256 buys headroom for a few cents a run.
PROBE_MAX_TOKENS=256

vertex_host() {
  [[ "$1" == "global" ]] && printf 'aiplatform.googleapis.com' ||
    printf '%s-aiplatform.googleapis.com' "$1"
}

# probe_model <location> <model> -> echoes the HTTP status
#
# Two model families, two request shapes. Gemini answers on the publisher
# endpoint with `contents`; open-weight MaaS models answer on the shared
# OpenAI-compatible endpoint with `messages`, and probing one with the other's
# shape fails in a way that looks exactly like the model not existing.
#
# The open-weight branch also reports its unavailability differently: HTTP 400
# with "not available in region" or "only available via global endpoint", where
# Gemini returns a plain 404. Both are mapped to 404 below so the existing
# wrong-region recovery — which is the same recovery — can handle them.
probe_model() {
  # Not named `status`: that is read-only in zsh, and this file gets sourced by
  # hand often enough that the assignment failing silently is a real cost.
  local loc="$1" m="$2" token host body http_status
  token="$(gcloud auth application-default print-access-token 2>/dev/null)" || return 1
  [[ -n "$token" ]] || return 1
  host="$(vertex_host "$loc")"

  if [[ "$m" != */* ]]; then
    body="$(curl -sS --max-time 25 -w '\n%{http_code}' \
      -H "Authorization: Bearer $token" \
      -H "Content-Type: application/json" \
      -H "x-goog-user-project: $PROJECT_ID" \
      "https://${host}/v1/projects/${PROJECT_ID}/locations/${loc}/publishers/google/models/${m}:generateContent" \
      -d "{\"contents\":[{\"role\":\"user\",\"parts\":[{\"text\":\"ping\"}]}],\"generationConfig\":{\"maxOutputTokens\":${PROBE_MAX_TOKENS}}}" \
      2>/dev/null)" || return 1
    http_status="$(printf '%s' "$body" | tail -1)"
    if [[ "$http_status" == 200 ]] &&
      ! printf '%s' "$body" | grep -q '"text"'; then
      printf 'empty'
      return 0
    fi
    printf '%s' "$http_status"
    return 0
  fi

  body="$(curl -sS --max-time 40 -w '\n%{http_code}' \
    -H "Authorization: Bearer $token" \
    -H "Content-Type: application/json" \
    -H "x-goog-user-project: $PROJECT_ID" \
    "https://${host}/v1/projects/${PROJECT_ID}/locations/${loc}/endpoints/openapi/chat/completions" \
    -d "$(printf '{"model":"%s","messages":[{"role":"user","content":"ping"}],"max_tokens":%s}' "$m" "$PROBE_MAX_TOKENS")" \
    2>/dev/null)" || return 1

  http_status="$(printf '%s' "$body" | tail -1)"
  if [[ "$http_status" == 400 ]] &&
    printf '%s' "$body" | grep -qiE 'not available in region|only available via global'; then
    printf '404'
    return 0
  fi
  # A 200 carrying no content is the failure this check exists to catch. Some
  # models spend the whole budget on reasoning tokens and return
  # "content": null with a populated reasoning_content — a success by every
  # measure except the only one that matters.
  # sed '$d' drops the status line curl appended, so jq is handed the JSON body
  # alone. Without it jq fails to parse, reports no content, and every model
  # looks broken.
  if [[ "$http_status" == 200 ]] &&
    ! printf '%s' "$body" | sed '$d' |
    jq -e '(.choices[0].message.content // "") | length > 0' >/dev/null 2>&1; then
    printf 'empty'
    return 0
  fi
  printf '%s' "$http_status"
}

MODELS_OK=true
GLOBAL_WORKS=false
MODELS_EMPTY=false
if ! command -v curl >/dev/null 2>&1; then
  note "  Skipped — curl not found."
else
  for m in "${MODEL_IDS[@]}"; do
    # A tfvars with a single model leaves the second empty on the resume path.
    [[ -n "$m" ]] || continue
    CODE="$(probe_model "$VERTEX_LOCATION" "$m" || true)"
    case "$CODE" in
      200)
        printf '  %s✓%s %s — serves from %s\n' "$GREEN" "$RESET" "$m" "$VERTEX_LOCATION"
        ;;
      empty)
        # Serves, authenticates, bills — and returns nothing. Not a region
        # problem, so it deliberately does not feed the global recovery below.
        printf '  %s⚠%s %s — answered with no content in %s tokens\n' \
          "$YELLOW" "$RESET" "$m" "$PROBE_MAX_TOKENS"
        printf '      %sa reasoning model that spends its whole budget thinking. It will\n' "$DIM"
        printf '      return empty replies to any IDE that sets a small max_tokens.%s\n' "$RESET"
        MODELS_EMPTY=true
        ;;
      404)
        printf '  %s✗%s %s — not served from %s\n' "$RED" "$RESET" "$m" "$VERTEX_LOCATION"
        MODELS_OK=false
        # Distinguishes the two causes. Same ID, different endpoint.
        if [[ "$VERTEX_LOCATION" != "global" ]] &&
          [[ "$(probe_model global "$m" || true)" == "200" ]]; then
          GLOBAL_WORKS=true
          printf '      %sthe same ID does serve from global%s\n' "$DIM" "$RESET"
        fi
        ;;
      401 | 403)
        note "  Skipped — Vertex AI is not reachable yet (HTTP $CODE), which is expected"
        note "  on a new project. Terraform enables it during apply."
        MODELS_OK=true
        break
        ;;
      "")
        note "  Skipped — could not reach Vertex AI."
        break
        ;;
      *)
        printf '  %s?%s %s — HTTP %s\n' "$YELLOW" "$RESET" "$m" "$CODE"
        MODELS_OK=false
        ;;
    esac
  done
fi

if [[ "$MODELS_OK" != true ]]; then
  if [[ "$GLOBAL_WORKS" == true ]]; then
    printf '\n%sThe model IDs are right; the region is not.%s Gemini 3.x is served only\n' \
      "$YELLOW" "$RESET"
    printf 'from the global endpoint. Cloud Run itself stays in %s either way.\n\n' "$REGION"
    if confirm "Set vertex_location to global?"; then
      TMP_TFVARS="$(mktemp)"
      sed 's/^\([[:space:]]*vertex_location[[:space:]]*=[[:space:]]*\).*/\1"global"/' \
        "$TFVARS" >"$TMP_TFVARS"
      mv "$TMP_TFVARS" "$TFVARS"
      chmod 600 "$TFVARS"
      VERTEX_LOCATION="global"
      note "vertex_location = \"global\""
      # Every failing model was probed at global and answered, which is what
      # GLOBAL_WORKS records — so the configuration is now good.
      MODELS_OK=true
    else
      note "Left as $VERTEX_LOCATION. Every request will 404 until this changes."
    fi
  else
    cat <<EOF

${YELLOW}At least one model is not usable as configured.${RESET} This applies cleanly and
then fails every request, so it is worth correcting now — edit models or
vertex_location in ${TFVARS/#$REPO_ROOT\//} before applying.
EOF
  fi
fi

# ---------------------------------------------------------------------------
head2 "Deploy"

# Repeat any failed check here. The warnings above are separated from this
# prompt by every remaining check, so on a normal terminal they have scrolled
# out of view by the time the question is asked — which is how an operator ends
# up answering "deploy?" for a run that is already known to fail.
# Separate from the failure block below: a model that answers with no content
# deploys and serves. It is a bad choice, not a broken configuration, and
# reporting it as "expected to fail" would be wrong.
if [[ "$MODELS_EMPTY" == true ]]; then
  cat <<EOF
${YELLOW}At least one model returned no content.${RESET} It will deploy and serve, but a
developer whose IDE sets a small max_tokens gets an empty reply and is billed
for the reasoning tokens that produced it.

Either raise max_tokens in the IDE config you hand out, or pick a model that
answers without a long think. documentation/COSTS.md Annexure A records which
ones do.

EOF
fi

if [[ "$QUOTA_OK" != true || "$MODELS_OK" != true ]]; then
  printf '%sThis deployment is expected to fail:%s\n\n' "$YELLOW" "$RESET"
  [[ "$QUOTA_OK" == true ]] ||
    printf '  %s✗%s API quota is billed to a project without Cloud Resource Manager.\n     Apply will 403 naming a project you are not deploying to.\n' "$RED" "$RESET"
  [[ "$MODELS_OK" == true ]] ||
    printf '  %s✗%s At least one model does not serve from %s.\n     Apply will succeed and every request will 404.\n' "$RED" "$RESET" "$VERTEX_LOCATION"
  printf '\n'
fi

cat <<EOF
Next:

  terraform -chdir=infra/terraform init
  terraform -chdir=infra/terraform apply

Then create your first developer:

  ./scripts/vibe-admin.sh user add someone@example.com

EOF

if confirm "Run init and apply now?"; then
  terraform -chdir="$TF_DIR" init -input=false || die "terraform init failed. Fix the error above and re-run ./setup.sh."

  # Apply is retried rather than abandoned. The most common first-deploy
  # failure is API enablement that has not finished propagating, which fixes
  # itself on a second run — and Terraform is idempotent, so a retry resumes
  # from whatever already succeeded rather than starting over.
  attempt=1
  until terraform -chdir="$TF_DIR" apply; do
    printf '\n%sApply failed (attempt %d).%s\n\n' "$YELLOW" "$attempt" "$RESET"
    cat <<EOF
Most first-run failures are one of these:

  ${BOLD}An API that is still propagating${RESET}
    Google enables APIs asynchronously. Retrying usually just works.

  ${BOLD}A 403 naming a project you are not deploying to${RESET}
    That is the quota project. Check the environment before the credentials
    file — it wins, so set-quota-project would write a value nothing reads:
      echo \$GOOGLE_CLOUD_QUOTA_PROJECT     # if set, unset it
      gcloud auth application-default set-quota-project $PROJECT_ID

  ${BOLD}A model ID that does not exist in your region${RESET}
    Edit models in ${TFVARS/#$REPO_ROOT\//} and retry.

Terraform is idempotent — a retry resumes from what already succeeded.

EOF
    if ((attempt >= 3)); then
      die "Apply failed three times. Re-run ./setup.sh and choose 1 to resume once the underlying issue is resolved."
    fi
    confirm "Retry apply?" || {
      note "Stopping. Re-run ./setup.sh and choose option 1 to resume — your configuration is saved."
      exit 1
    }
    attempt=$((attempt + 1))
  done

  printf '\n%sDeployed.%s\n\n' "$GREEN" "$RESET"
  printf 'Create your first developer:\n\n'
  printf '  ./scripts/vibe-admin.sh user add someone@example.com\n\n'
  printf 'Then send them that key along with documentation/USER.md.\n\n'
  terraform -chdir="$TF_DIR" output -raw next_steps 2>/dev/null || true
else
  note "Nothing deployed. Re-run ./setup.sh and choose option 1 to deploy without"
  note "answering these questions again."
fi
