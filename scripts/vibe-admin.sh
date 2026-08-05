#!/usr/bin/env bash
#
# vibe-admin.sh — administrator CLI for vibe-proxy.
#
# Manages developer access: minting keys, setting budgets, revoking access, and
# reviewing usage. Everything here talks to the LiteLLM management API using the
# master key, which is read from Secret Manager on demand and never written to
# disk.
#
# Run `./scripts/vibe-admin.sh help` for usage.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TF_DIR="${REPO_ROOT}/infra/terraform"

# ---------------------------------------------------------------------------
# Output helpers
# ---------------------------------------------------------------------------

if [[ -t 1 ]]; then
  BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GREEN=$'\033[32m'
  YELLOW=$'\033[33m'; RESET=$'\033[0m'
else
  BOLD=""; DIM=""; RED=""; GREEN=""; YELLOW=""; RESET=""
fi

info()  { printf '%s\n' "$*"; }
warn()  { printf '%swarning:%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
die()   { printf '%serror:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }
ok()    { printf '%s%s%s\n' "$GREEN" "$*" "$RESET"; }

# ---------------------------------------------------------------------------
# Dependencies
# ---------------------------------------------------------------------------

require() {
  command -v "$1" >/dev/null 2>&1 || die "$1 is required but not installed.${2:+ $2}"
}

require curl
require jq "Install it with: brew install jq  /  apt install jq"

# ---------------------------------------------------------------------------
# Connection details
#
# Resolved from Terraform outputs, then Secret Manager. Override either with an
# environment variable to run this against a deployment you did not apply from
# this working copy.
# ---------------------------------------------------------------------------

PROXY_URL="${VIBE_PROXY_URL:-}"
MASTER_KEY="${VIBE_PROXY_MASTER_KEY:-}"

tf_output() {
  terraform -chdir="$TF_DIR" output -raw "$1" 2>/dev/null || true
}

tf_output_json() {
  terraform -chdir="$TF_DIR" output -json "$1" 2>/dev/null || true
}

resolve_connection() {
  [[ -n "$PROXY_URL" && -n "$MASTER_KEY" ]] && return 0

  require terraform
  [[ -d "${TF_DIR}/.terraform" ]] || die \
    "Terraform has not been initialised in ${TF_DIR}. Deploy first — see documentation/ADMIN.md."

  if [[ -z "$PROXY_URL" ]]; then
    PROXY_URL="$(tf_output proxy_url)"
    [[ -n "$PROXY_URL" ]] || die \
      "Could not read the proxy URL from Terraform outputs. Has \`terraform apply\` completed? You can also set VIBE_PROXY_URL directly."
  fi

  if [[ -z "$MASTER_KEY" ]]; then
    require gcloud
    require_gcloud_auth

    local secret project err
    secret="$(tf_output master_key_secret)"
    project="$(tf_output gcp_project_id)"
    [[ -n "$secret" ]] || die "Could not determine the master key secret name from Terraform outputs."

    # Capture stderr so the failure can name the actual cause. gcloud's own
    # message is usually specific; discarding it and printing a generic
    # "check your auth" is what makes this hard to diagnose.
    err="$(gcloud secrets versions access latest \
      --secret="$secret" ${project:+--project="$project"} 2>&1 >/dev/null)" || {
      printf '%serror:%s could not read secret '\''%s'\''%s\n' \
        "$RED" "$RESET" "$secret" "${project:+ from project $project}" >&2
      [[ -n "$err" ]] && printf '\n%s\n' "$err" >&2
      printf '\nLikely causes:\n' >&2
      printf '  - your account lacks secretmanager.versions.access on this secret\n' >&2
      printf '  - the deployment was applied from a different project\n' >&2
      printf '  - the secret was deleted\n\n' >&2
      printf 'To bypass Secret Manager entirely, set VIBE_PROXY_MASTER_KEY directly.\n' >&2
      exit 1
    }

    MASTER_KEY="$(gcloud secrets versions access latest \
      --secret="$secret" ${project:+--project="$project"} 2>/dev/null)"
  fi
}

# gcloud's user credentials are a different store from the application-default
# credentials Terraform uses. A deploy can succeed on ADC alone and then every
# command here fails, so name that specifically rather than saying "check auth".
require_gcloud_auth() {
  local account
  account="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null | head -1)"
  [[ -n "$account" ]] && return 0

  die "No active gcloud account.

This is separate from the application-default credentials Terraform uses — a
deploy can succeed without it. Run:

  gcloud auth login

Or set VIBE_PROXY_MASTER_KEY to skip Secret Manager entirely."
}

# Reads a Secret Manager secret whose name comes from a Terraform output.
read_secret() {
  local secret="$1" project
  [[ -n "$secret" ]] || return 1
  require gcloud
  project="$(tf_output gcp_project_id)"
  gcloud secrets versions access latest --secret="$secret" ${project:+--project="$project"} 2>/dev/null
}

# Calls the LiteLLM management API. Prints the response body; fails loudly with
# the server's own message rather than a bare status code, because LiteLLM's
# errors are usually specific enough to act on.
api() {
  local method="$1" path="$2" body="${3:-}"
  resolve_connection

  local response status
  if [[ -n "$body" ]]; then
    response="$(curl -sS -w $'\n%{http_code}' -X "$method" \
      "${PROXY_URL}${path}" \
      -H "Authorization: Bearer ${MASTER_KEY}" \
      -H "Content-Type: application/json" \
      -d "$body")"
  else
    response="$(curl -sS -w $'\n%{http_code}' -X "$method" \
      "${PROXY_URL}${path}" \
      -H "Authorization: Bearer ${MASTER_KEY}")"
  fi

  status="$(tail -n1 <<<"$response")"
  body="$(sed '$d' <<<"$response")"

  if [[ "$status" -lt 200 || "$status" -ge 300 ]]; then
    printf '%serror:%s %s %s returned HTTP %s\n' "$RED" "$RESET" "$method" "$path" "$status" >&2
    if jq -e . >/dev/null 2>&1 <<<"$body"; then
      jq -r '.detail.error // .detail // .error.message // .' <<<"$body" >&2
    else
      printf '%s\n' "$body" >&2
    fi
    return 1
  fi

  printf '%s\n' "$body"
}

require_database() {
  local mode
  mode="$(tf_output database_mode)"
  if [[ "$mode" == "none" ]]; then
    die "This deployment was created with database_mode = \"none\", so per-user keys, budgets, and usage history do not exist. Set database_mode to \"external\" or \"cloudsql\" in terraform.tfvars and re-apply."
  fi
}

default_of() {
  local field="$1" fallback="$2" value
  value="$(tf_output_json admin_defaults | jq -r ".${field} // empty" 2>/dev/null || true)"
  printf '%s' "${value:-$fallback}"
}

# ---------------------------------------------------------------------------
# info
# ---------------------------------------------------------------------------

cmd_info() {
  resolve_connection
  local ui_pass=""
  ui_pass="$(read_secret "$(tf_output admin_ui_password_secret)" || true)"

  printf '%sDeployment%s\n' "$BOLD" "$RESET"
  printf '  Proxy URL      %s\n' "$PROXY_URL"
  printf '  IDE apiBase    %s/v1\n' "$PROXY_URL"
  printf '  Admin UI       %s/ui\n' "$PROXY_URL"
  printf '  Database mode  %s\n' "$(tf_output database_mode)"
  printf '\n%sCredentials%s %s(treat as secrets)%s\n' "$BOLD" "$RESET" "$DIM" "$RESET"
  printf '  Master key     %s\n' "$MASTER_KEY"
  [[ -n "$ui_pass" ]] && printf '  Admin UI pass  %s\n' "$ui_pass"
  printf '\n%sModels%s\n' "$BOLD" "$RESET"
  tf_output_json available_models | jq -r '.[] | "  " + .' 2>/dev/null || true
  printf '\n'
  cmd_health || true
}

cmd_health() {
  resolve_connection
  printf '%sHealth%s\n' "$BOLD" "$RESET"
  if curl -sS -f -m 30 "${PROXY_URL}/health/liveliness" >/dev/null 2>&1; then
    ok "  proxy is responding"
  else
    warn "  proxy did not respond. If min_instances = 0 this may be a cold start; retry in ~30s."
    return 1
  fi
}

# ---------------------------------------------------------------------------
# user
# ---------------------------------------------------------------------------

usage_user_add() {
  cat <<'EOF'
usage: vibe-admin.sh user add <email> [options]

  --budget <usd>       Spend cap for this developer (default: from terraform.tfvars)
  --duration <dur>     Budget reset period: 30s, 30m, 30h, 30d. Empty for never.
  --rpm <n>            Requests per minute cap
  --tpm <n>            Tokens per minute cap. The best guard against runaway agent loops.
  --models <a,b>       Comma-separated model allowlist (default: all deployed models)
  --alias <name>       Friendly key name shown in listings

Prints the developer's key. It is shown ONCE and cannot be retrieved again —
if it is lost, rotate with `user rotate`.
EOF
}

cmd_user_add() {
  local email="" budget="" duration="" rpm="" tpm="" models="" alias=""

  # Handle help before touching Terraform, so `--help` works anywhere.
  [[ $# -gt 0 ]] || { usage_user_add; exit 1; }
  case "$1" in
    -h|--help) usage_user_add; exit 0 ;;
    -*) die "Expected an email address, got '$1'." ;;
  esac

  require_database
  email="$1"; shift

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --budget)   budget="${2:?--budget needs a value}"; shift 2 ;;
      --duration) duration="${2:?--duration needs a value}"; shift 2 ;;
      --rpm)      rpm="${2:?--rpm needs a value}"; shift 2 ;;
      --tpm)      tpm="${2:?--tpm needs a value}"; shift 2 ;;
      --models)   models="${2:?--models needs a value}"; shift 2 ;;
      --alias)    alias="${2:?--alias needs a value}"; shift 2 ;;
      -h|--help)  usage_user_add; exit 0 ;;
      *) die "Unknown option '$1'. See: vibe-admin.sh user add --help" ;;
    esac
  done

  budget="${budget:-$(default_of max_budget_usd 10)}"
  duration="${duration:-$(default_of budget_duration 30d)}"
  rpm="${rpm:-$(default_of rpm_limit 120)}"
  tpm="${tpm:-$(default_of tpm_limit 0)}"

  local models_json
  if [[ -n "$models" ]]; then
    models_json="$(jq -cn --arg s "$models" '$s | split(",") | map(gsub("^\\s+|\\s+$";""))')"
  else
    models_json="$(tf_output_json admin_defaults | jq -c '.models // []')"
    [[ -n "$models_json" && "$models_json" != "null" ]] || models_json='[]'
  fi

  # An explicit model allowlist is the strongest scope control available: a key
  # simply cannot reach a model that is not on its list.
  local payload
  payload="$(jq -n \
    --arg email "$email" \
    --arg alias "${alias:-$email}" \
    --arg duration "$duration" \
    --argjson budget "$budget" \
    --argjson rpm "$rpm" \
    --argjson tpm "$tpm" \
    --argjson models "$models_json" \
    '{
       user_email: $email,
       user_id: $email,
       user_alias: $alias,
       user_role: "internal_user",
       max_budget: $budget,
       models: $models
     }
     | if $duration != "" then .budget_duration = $duration else . end
     | if $rpm > 0 then .rpm_limit = $rpm else . end
     | if $tpm > 0 then .tpm_limit = $tpm else . end')"

  local response key
  response="$(api POST /user/new "$payload")" || exit 1
  key="$(jq -r '.key // empty' <<<"$response")"

  [[ -n "$key" ]] || { printf '%s\n' "$response"; die "The proxy did not return a key. Response above."; }

  # api() resolves the connection, but it runs inside $( ), so PROXY_URL is set
  # in a subshell and never reaches here. Without this the apiBase below prints
  # as a bare "/v1" — the one line the developer is meant to copy into their IDE.
  resolve_connection

  printf '\n%sDeveloper created:%s %s\n\n' "$BOLD" "$RESET" "$email"
  printf '  %sAPI key%s   %s%s%s\n' "$BOLD" "$RESET" "$GREEN" "$key" "$RESET"
  printf '  apiBase   %s/v1\n' "$PROXY_URL"
  printf '  Budget    $%s%s\n' "$budget" "${duration:+ per $duration}"
  [[ "$rpm" -gt 0 ]] && printf '  Rate      %s requests/min\n' "$rpm"
  [[ "$tpm" -gt 0 ]] && printf '  Tokens    %s tokens/min\n' "$tpm"
  printf '  Models    %s\n' "$(jq -r 'if length == 0 then "all deployed models" else join(", ") end' <<<"$models_json")"
  printf '\n%sThis key is shown once and is not recoverable.%s Send it to the developer\n' "$YELLOW" "$RESET"
  printf 'over a private channel, along with documentation/USER.md.\n\n'
}

cmd_user_list() {
  require_database
  local response
  # LiteLLM caps page_size at 100 and rejects anything larger with a 422, so
  # asking for more than the maximum returns no users at all rather than more of
  # them. Teams past 100 developers will need real pagination here.
  response="$(api GET "/user/list?page_size=100")" || exit 1

  # Response shape has shifted across LiteLLM versions; accept either a bare
  # array or a paginated object rather than breaking on a minor upgrade.
  jq -r '
    (if type == "array" then . else (.users // .data // []) end)
    | if length == 0 then
        "No developers yet. Create one with: vibe-admin.sh user add <email>"
      else
        (["EMAIL","SPEND","BUDGET","ROLE"] | @tsv),
        (.[] | [
           (.user_email // .user_id // "-"),
           ("$" + ((.spend // 0) * 100 | round / 100 | tostring)),
           (if (.max_budget // null) == null then "unlimited" else "$" + (.max_budget | tostring) end),
           (.user_role // "-")
         ] | @tsv)
      end' <<<"$response" | column -t -s $'\t'
}

cmd_user_show() {
  require_database
  local email="${1:?usage: vibe-admin.sh user show <email>}"
  local response
  response="$(api GET "/user/info?user_id=${email}")" || exit 1

  jq -r '
    .user_info as $u
    | "Email:    " + ($u.user_email // "-"),
      "Role:     " + ($u.user_role // "-"),
      "Spend:    $" + (($u.spend // 0) | tostring),
      "Budget:   " + (if ($u.max_budget // null) == null then "unlimited" else "$" + ($u.max_budget | tostring) end),
      "Resets:   " + ($u.budget_duration // "never"),
      "Models:   " + (if (($u.models // []) | length) == 0 then "all deployed models" else (($u.models // []) | join(", ")) end),
      "",
      "Keys:"
    , (( .keys // [] )[] | "  " + (.key_alias // .key_name // "-")
         + "  spend $" + ((.spend // 0) | tostring)
         + (if .blocked == true then "  [BLOCKED]" else "" end))
  ' <<<"$response"
}

# Blocks every key belonging to a developer. Blocking rather than deleting keeps
# their spend history intact for auditing, and is reversible.
cmd_user_block() {
  require_database
  local email="${1:?usage: vibe-admin.sh user block <email>}"
  _set_block_state "$email" block
}

cmd_user_unblock() {
  require_database
  local email="${1:?usage: vibe-admin.sh user unblock <email>}"
  _set_block_state "$email" unblock
}

_set_block_state() {
  local email="$1" action="$2"
  local response keys count=0
  response="$(api GET "/user/info?user_id=${email}")" || exit 1
  keys="$(jq -r '(.keys // [])[] | .token // .key // empty' <<<"$response")"

  [[ -n "$keys" ]] || die "No keys found for '${email}'. Check the address with: vibe-admin.sh user list"

  while IFS= read -r token; do
    [[ -n "$token" ]] || continue
    api POST "/key/${action}" "$(jq -cn --arg k "$token" '{key: $k}')" >/dev/null || exit 1
    count=$((count + 1))
  done <<<"$keys"

  if [[ "$action" == "block" ]]; then
    ok "Blocked ${count} key(s) for ${email}. Their IDE will start returning auth errors immediately."
    info "${DIM}Spend history is preserved. Reverse with: vibe-admin.sh user unblock ${email}${RESET}"
  else
    ok "Unblocked ${count} key(s) for ${email}."
  fi
}

cmd_user_budget() {
  require_database
  local email="${1:?usage: vibe-admin.sh user budget <email> <usd> [duration]}"
  local amount="${2:?usage: vibe-admin.sh user budget <email> <usd> [duration]}"
  local duration="${3:-}"

  local payload
  payload="$(jq -n --arg u "$email" --argjson b "$amount" --arg d "$duration" \
    '{user_id: $u, max_budget: $b} | if $d != "" then .budget_duration = $d else . end')"

  api POST /user/update "$payload" >/dev/null || exit 1
  ok "Budget for ${email} set to \$${amount}${duration:+ per ${duration}}."
}

cmd_user_delete() {
  require_database
  local email="${1:?usage: vibe-admin.sh user delete <email>}"

  printf 'This permanently deletes %s, all their keys, and their spend history.\n' "$email"
  printf 'To keep the audit trail and only cut off access, use `user block` instead.\n\n'
  read -r -p "Type the email address to confirm deletion: " confirm
  [[ "$confirm" == "$email" ]] || die "Confirmation did not match. Nothing was deleted."

  api POST /user/delete "$(jq -cn --arg u "$email" '{user_ids: [$u]}')" >/dev/null || exit 1
  ok "Deleted ${email}."
}

cmd_user_rotate() {
  require_database
  local email="${1:?usage: vibe-admin.sh user rotate <email>}"
  warn "Rotating blocks the developer's current key. Their IDE stops working until they paste the new one."
  cmd_user_block "$email" >/dev/null 2>&1 || true

  local response key
  response="$(api POST /key/generate "$(jq -cn --arg u "$email" '{user_id: $u}')")" || exit 1
  key="$(jq -r '.key // empty' <<<"$response")"
  [[ -n "$key" ]] || die "Key generation did not return a key."

  printf '\nNew key for %s:\n\n  %s%s%s\n\n' "$email" "$GREEN" "$key" "$RESET"
}

# ---------------------------------------------------------------------------
# models
#
# An empty models array on a user means "no restriction" — every deployed model
# — not "no models". `user show` renders it as "all deployed models". That
# inverts the obvious logic for everything below: granting to an unrestricted
# developer is a no-op, revoking from one has to make the implicit list explicit
# first, and revoking someone's only model would leave an empty array and hand
# them *more* access than they had.
#
# /user/update replaces the array rather than merging, so every operation here
# reads the current list, changes it, and writes the whole thing back. Sending a
# partial list silently removes everything omitted.
# ---------------------------------------------------------------------------

# Every developer record, normalised across LiteLLM response shapes.
_users_json() {
  api GET "/user/list?page_size=100" |
    jq -c '(if type == "array" then . else (.users // .data // []) end)'
}

# _models_of <email> <users-json> -> the user's models array, or nothing if the
# developer does not exist.
_models_of() {
  jq -c --arg u "$1" \
    'map(select((.user_email // .user_id) == $u)) | if length == 0 then empty else (.[0].models // []) end' \
    <<<"$2"
}

# _set_models <email> <json-array>
_set_models() {
  api POST /user/update \
    "$(jq -cn --arg u "$1" --argjson m "$2" '{user_id: $u, models: $m}')" >/dev/null
}

_deployed_models() {
  local d
  d="$(tf_output_json available_models 2>/dev/null)"
  [[ -n "$d" && "$d" != "null" ]] ||
    die "Could not read the deployed model list from Terraform outputs. Run this from the repository root against a deployed stack."
  printf '%s' "$d"
}

# _resolve_targets <all|""> <csv> <users-json>
_resolve_targets() {
  if [[ "$1" == true ]]; then
    jq -r '.[] | (.user_email // .user_id)' <<<"$3"
  else
    tr ',' '\n' <<<"$2" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$'
  fi
}

cmd_models_list() {
  require_database
  local deployed users
  deployed="$(_deployed_models)"
  users="$(_users_json)" || exit 1

  printf '\n%sDeployed models%s\n\n' "$BOLD" "$RESET"
  jq -r '.[] | "  " + .' <<<"$deployed"

  printf '\n%sDeveloper access%s\n\n' "$BOLD" "$RESET"
  jq -r '
    if length == 0 then "  EMAIL\tMODELS\n  (no developers yet)"
    else
      (["  EMAIL","MODELS"] | @tsv),
      (.[] | [ "  " + (.user_email // .user_id // "-"),
               (if ((.models // []) | length) == 0 then "all deployed models"
                else ((.models // []) | join(", ")) end) ] | @tsv)
    end' <<<"$users" | column -t -s $'\t'

  # The reason this command exists. `user add` snapshots the model list at
  # creation time, so a model added later reaches nobody, and neither side sees
  # it: the admin's `info` shows the model, the developer's /v1/models does not.
  local drift
  drift="$(jq -r --argjson d "$deployed" '
    [ .[]
      | select(((.models // []) | length) > 0)
      | {u: (.user_email // .user_id), miss: ($d - (.models // []))}
      | select((.miss | length) > 0)
    ]
    | if length == 0 then empty
      else (.[] | "  " + .u + " — missing " + (.miss | join(", "))) end' <<<"$users")"

  if [[ -n "$drift" ]]; then
    printf '\n%sDeployed but not granted%s\n\n' "$YELLOW" "$RESET"
    printf '%s\n' "$drift"
    printf '\nGrant with: %svibe-admin.sh models grant <model> --all%s\n' "$BOLD" "$RESET"
  fi
  printf '\n'
}

cmd_models_grant() {
  require_database
  local model="${1:?usage: vibe-admin.sh models grant <model> [--all | --users a,b]}"
  shift
  local all=false users_csv=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all) all=true; shift ;;
      --users) users_csv="${2:?--users needs a value}"; shift 2 ;;
      *) die "Unknown option '$1'. See: vibe-admin.sh help" ;;
    esac
  done
  [[ "$all" == true || -n "$users_csv" ]] ||
    die "Specify --all or --users a,b — refusing to guess who this is for."

  local deployed users
  deployed="$(_deployed_models)"
  jq -e --arg m "$model" 'index($m)' <<<"$deployed" >/dev/null 2>&1 || die "'$model' is not deployed, so granting it would let requests through to a model that does not exist.

Deployed: $(jq -r 'join(", ")' <<<"$deployed")

Add it to the models list in terraform.tfvars and re-apply first."

  users="$(_users_json)" || exit 1
  local email cur
  while IFS= read -r email; do
    [[ -n "$email" ]] || continue
    cur="$(_models_of "$email" "$users")"
    if [[ -z "$cur" ]]; then
      warn "  ${email} — no such developer, skipped"
    elif [[ "$(jq -r 'length' <<<"$cur")" == "0" ]]; then
      info "  ${email} — unrestricted already, nothing to change"
    elif jq -e --arg m "$model" 'index($m)' <<<"$cur" >/dev/null 2>&1; then
      info "  ${email} — already has ${model}"
    else
      _set_models "$email" "$(jq -c --arg m "$model" '. + [$m]' <<<"$cur")" || exit 1
      ok "  ${email} — granted ${model}"
    fi
  done < <(_resolve_targets "$all" "$users_csv" "$users")
}

cmd_models_revoke() {
  require_database
  local model="${1:?usage: vibe-admin.sh models revoke <model> [--all | --users a,b]}"
  shift
  local all=false users_csv=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --all) all=true; shift ;;
      --users) users_csv="${2:?--users needs a value}"; shift 2 ;;
      *) die "Unknown option '$1'. See: vibe-admin.sh help" ;;
    esac
  done
  [[ "$all" == true || -n "$users_csv" ]] ||
    die "Specify --all or --users a,b — refusing to guess who this is for."

  local deployed users
  deployed="$(_deployed_models)"
  users="$(_users_json)" || exit 1

  local email cur new
  while IFS= read -r email; do
    [[ -n "$email" ]] || continue
    cur="$(_models_of "$email" "$users")"
    if [[ -z "$cur" ]]; then
      warn "  ${email} — no such developer, skipped"
      continue
    fi

    if [[ "$(jq -r 'length' <<<"$cur")" == "0" ]]; then
      # Unrestricted. Removing one model means writing out the others
      # explicitly; writing an empty array would restore full access.
      new="$(jq -c --arg m "$model" 'map(select(. != $m))' <<<"$deployed")"
    else
      new="$(jq -c --arg m "$model" 'map(select(. != $m))' <<<"$cur")"
    fi

    if [[ "$new" == "$cur" ]]; then
      info "  ${email} — does not have ${model}"
      continue
    fi

    # An empty allowlist means every model, so revoking the last one would grant
    # more access than it removes. Refuse rather than silently invert.
    if [[ "$(jq -r 'length' <<<"$new")" == "0" ]]; then
      warn "  ${email} — refusing: ${model} is their only model, and an empty allowlist means ALL models."
      warn "      To cut off access entirely use: vibe-admin.sh user block ${email}"
      continue
    fi

    _set_models "$email" "$new" || exit 1
    ok "  ${email} — revoked ${model}"
  done < <(_resolve_targets "$all" "$users_csv" "$users")
}

cmd_user_models() {
  require_database
  local email="${1:?usage: vibe-admin.sh user models <email> <a,b,c|all>}"
  # Deliberately not ${2:?...}: an empty string is the argument most in need of
  # a real explanation here, and :? would answer it with a bash usage error.
  [[ $# -ge 2 ]] || die "usage: vibe-admin.sh user models <email> <a,b,c|all>"
  local csv="$2"

  local deployed users cur
  deployed="$(_deployed_models)"
  users="$(_users_json)" || exit 1
  cur="$(_models_of "$email" "$users")"
  [[ -n "$cur" ]] || die "No developer '${email}'. List them with: vibe-admin.sh user list"

  local new
  if [[ "$csv" == "all" ]]; then
    # The literal LiteLLM encoding of "no restriction".
    new='[]'
  else
    new="$(jq -cn --arg s "$csv" '$s | split(",") | map(gsub("^\\s+|\\s+$";"")) | map(select(. != ""))')"
    local unknown
    unknown="$(jq -r --argjson d "$deployed" '. - $d | join(", ")' <<<"$new")"
    [[ -z "$unknown" ]] || die "Not deployed: ${unknown}

Deployed: $(jq -r 'join(", ")' <<<"$deployed")

A key allowed a model that does not exist gets a 400 on every request to it."
    [[ "$(jq -r 'length' <<<"$new")" != "0" ]] ||
      die "An empty list means ALL models in LiteLLM, which is the opposite of what an empty list looks like it means. Pass 'all' if that is what you want, or use \`user block\` to remove access."
  fi

  _set_models "$email" "$new" || exit 1
  ok "Models for ${email}: $(jq -r 'if length == 0 then "all deployed models" else join(", ") end' <<<"$new")"
}

# ---------------------------------------------------------------------------
# usage
# ---------------------------------------------------------------------------

cmd_usage_report() {
  require_database
  local days=7
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --days) days="${2:?--days needs a value}"; shift 2 ;;
      *) die "Unknown option '$1'." ;;
    esac
  done

  local start end
  if date -v-1d >/dev/null 2>&1; then
    start="$(date -u -v-"${days}"d +%Y-%m-%d)"   # BSD/macOS
  else
    start="$(date -u -d "${days} days ago" +%Y-%m-%d)"  # GNU
  fi
  end="$(date -u -d '+1 day' +%Y-%m-%d 2>/dev/null || date -u -v+1d +%Y-%m-%d)"

  printf '%sSpend by developer, last %s day(s)%s\n\n' "$BOLD" "$days" "$RESET"

  local response
  response="$(api GET "/spend/logs?start_date=${start}&end_date=${end}")" || exit 1

  # /spend/logs returns two entirely different shapes, and the date parameters
  # are what switch between them:
  #
  #   without dates: one object per request, with a `user` field
  #   with dates:    one object per DAY — {users: {email: spend}, models: {...},
  #                  spend, startTime} — and no `user` field anywhere
  #
  # Reading the dated response as if it were the undated one silently attributes
  # every developer's spend to "unknown" and counts days as requests, which is
  # wrong in a way that still prints a plausible table. Group over `.users`.
  #
  # Per-request counts are not available in this shape. That is why the columns
  # are spend only: this command reports spend per developer, and a request count
  # taken from the wrong shape is worse than no request count.
  jq -r '
    (if type == "array" then . else (.data // []) end) as $days
    | if ($days | length) == 0 then
        "No requests recorded in this window."
      else
        ([$days[] | (.users // {}) | to_entries[]]
         | group_by(.key)
         | map({ user: .[0].key, spend: (map(.value // 0) | add) })
         | map(select(.spend > 0))
         | sort_by(-.spend)) as $rows
        | if ($rows | length) == 0 then
            "No spend attributed to any developer in this window."
          else
            (["DEVELOPER","SPEND"] | @tsv),
            ($rows[] | [.user, "$" + (.spend * 10000 | round / 10000 | tostring)] | @tsv),
            ("TOTAL\t$" + (($rows | map(.spend) | add) * 10000 | round / 10000 | tostring))
          end
      end' <<<"$response" | column -t -s $'\t'
}

cmd_usage_flagged() {
  require_database
  local days=7 pattern=""
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --days)    days="${2:?--days needs a value}"; shift 2 ;;
      --pattern) pattern="${2:?--pattern needs a value}"; shift 2 ;;
      *) die "Unknown option '$1'." ;;
    esac
  done

  [[ -n "$pattern" ]] || die "usage: vibe-admin.sh usage flagged --pattern <regex> [--days N]

Searches stored prompts for a case-insensitive regex and prints matches with
who sent them and when.

This is a review tool, not a detector. It finds what you already suspect. It
will not tell you what you did not think to search for, and it cannot tell
legitimate work from anything else — a hit on 'resume' is as likely to be a
resume-parsing feature as anything off-topic. Read the surrounding context
before acting on a match.

Requires store_prompts_in_spend_logs = true."

  local start
  if date -v-1d >/dev/null 2>&1; then
    start="$(date -u -v-"${days}"d +%Y-%m-%d)"
  else
    start="$(date -u -d "${days} days ago" +%Y-%m-%d)"
  fi
  local end
  end="$(date -u -d '+1 day' +%Y-%m-%d 2>/dev/null || date -u -v+1d +%Y-%m-%d)"

  # Only the *undated* /spend/logs returns individual rows carrying prompt text.
  # Measured against a live proxy on 2026-07-29:
  #
  #   /spend/logs                        63 individual rows, prompts present in
  #                                      proxy_server_request.messages
  #   /spend/logs?start_date=&end_date=   2 rows — a daily spend aggregate keyed
  #                                      by user and model, with no messages
  #                                      field at all
  #   /spend/logs/v2                     55 individual rows, dated and paginated,
  #                                      but the messages and proxy_server_request
  #                                      keys are absent entirely
  #
  # So passing dates to this endpoint does not narrow the search, it changes the
  # response into a shape that can never match anything. Fetch unfiltered and
  # apply the date window below instead.
  #
  # The cost is that this scales with total request volume rather than with the
  # --days window, and the endpoint does not paginate. See #10.
  local response
  response="$(api GET "/spend/logs")" || exit 1

  local matches
  matches="$(jq -r --arg re "$pattern" --arg start "$start" --arg end "$end" '
    (if type == "array" then . else (.data // []) end)
    | map(
        . as $l
        # ISO-8601 timestamps compare correctly as strings, so a lexicographic
        # window is enough here. $end is already tomorrow, hence the exclusive
        # upper bound.
        | ($l.startTime // $l.created_at // "") as $ts
        | select($ts >= $start and $ts < $end)
        # `//` is the wrong operator for this. It falls through only on null and
        # false, and LiteLLM returns `messages: {}` — an empty object, which is
        # truthy. So the proxy_server_request fallback never fired and every
        # pattern was tested against the literal string "{}". The command
        # reported "no matches" for everything, including patterns that were
        # certainly present. Pick the first candidate that is a non-empty array
        # instead, which still accepts both shapes this parser was written for.
        | ([$l.messages, $l.proxy_server_request.messages]
           | map(select(type == "array" and length > 0))
           | first) as $m
        | (($m // []) | tostring) as $text
        | select($text | test($re; "i"))
        | {
            when: ($l.startTime // $l.created_at // "-"),
            user: ($l.user // $l.end_user // "unknown"),
            excerpt: ($text | .[0:220])
          }
      )
    | if length == 0 then empty else .[] |
        "\(.when)  \(.user)\n    \(.excerpt)\n"
      end' <<<"$response")"

  if [[ -z "$matches" ]]; then
    info "No stored prompts matched /${pattern}/i in the last ${days} day(s)."
    info "${DIM}If you expected matches, confirm store_prompts_in_spend_logs = true and that logs have not been pruned.${RESET}"
  else
    printf '%sPrompts matching /%s/i, last %s day(s)%s\n\n' "$BOLD" "$pattern" "$days" "$RESET"
    printf '%s\n' "$matches"
  fi
}

cmd_usage_prune() {
  require_database
  local days
  days="$(default_of spend_log_retention_days 30)"
  [[ $# -gt 0 && "$1" == "--days" ]] && days="${2:?--days needs a value}"

  # LiteLLM exposes no deletion API for spend logs, so the DELETE has to run
  # against Postgres directly — but not from here. In selfhosted mode the
  # database has no route from outside the VPC at all: no external address, no
  # SSH ingress on its network, and only the Cloud Run subnet permitted to 5432.
  # So the statement runs as a Cloud Run job inside the VPC, over the same
  # connection the proxy itself uses. That also means no psql on this machine.
  require gcloud "Install the Google Cloud SDK: https://cloud.google.com/sdk/docs/install"

  local job region project
  job="$(tf_output prune_job_name)"
  region="$(tf_output gcp_region)"
  project="$(tf_output gcp_project_id)"
  [[ -n "$region" ]] || die "Could not read gcp_region from Terraform outputs."
  [[ -n "$job" ]] || die "Could not find the prune job in Terraform outputs.

It is created by the same apply that deploys the proxy. If this deployment
predates it, run:
  terraform -chdir=infra/terraform apply"

  printf 'Deleting spend logs older than %s days.\n' "$days"
  printf '%sThis destroys audit history permanently.%s\n\n' "$YELLOW" "$RESET"
  read -r -p "Continue? [y/N] " confirm
  [[ "$confirm" =~ ^[Yy]$ ]] || die "Aborted."

  # The job's retention window comes from spend_log_retention_days at apply
  # time. --days here overrides it for this run only, via an env override on the
  # execution, so a one-off prune does not require a Terraform round-trip.
  local args=(run jobs execute "$job" --region "$region" --wait)
  [[ -n "$project" ]] && args+=(--project "$project")
  args+=(--update-env-vars "RETENTION_DAYS=${days}")

  printf '%sRunning %s in %s…%s\n' "$DIM" "$job" "$region" "$RESET"
  gcloud "${args[@]}" 2>&1 | tail -5 || die "The prune job failed. Read its logs with:
  gcloud run jobs executions list --job $job --region $region
  gcloud logging read 'resource.type=cloud_run_job' --limit 50"

  ok "Pruned spend logs older than ${days} days."
  info "${DIM}The job logs the row count it deleted. To read it:${RESET}"
  info "${DIM}  gcloud logging read 'resource.type=cloud_run_job AND resource.labels.job_name=${job}' --limit 10 --format='value(textPayload)'${RESET}"
}

# ---------------------------------------------------------------------------
# Dispatch
# ---------------------------------------------------------------------------

usage() {
  cat <<'EOF'
vibe-admin.sh — administrator CLI for vibe-proxy

  info                              Proxy URL, admin credentials, models, health
  health                            Check the proxy is responding

  user add <email> [options]        Create a developer and mint their key
  user list                         All developers with current spend
  user show <email>                 One developer's limits, spend, and keys
  user budget <email> <usd> [dur]   Change a developer's spend cap
  user block <email>                Revoke access, keep audit history
  user unblock <email>              Restore access
  user rotate <email>               Issue a new key and block the old one
  user models <email> <a,b|all>     Set exactly which models a developer may use
  user delete <email>               Remove the developer and their history

  models list                       Deployed models, who can use each, and gaps
  models grant <m> --all|--users    Add a model to developers' allowlists
  models revoke <m> --all|--users   Remove one

  usage report [--days N]           Spend per developer
  usage flagged --pattern <regex>   Search stored prompts (review tool — read the help)
  usage prune [--days N]            Delete spend logs past the retention window

Adding a model to terraform.tfvars does NOT reach existing developers — their
allowlist is fixed when their key is created, and neither side is told. Run
`models list` to see the gap and `models grant <model> --all` to close it, then
tell them: a developer cannot discover a model they have not been granted.

Connection details come from Terraform outputs and Secret Manager. Override with
VIBE_PROXY_URL and VIBE_PROXY_MASTER_KEY to target another deployment.

Docs: documentation/ADMIN.md
EOF
}

main() {
  local group="${1:-help}"; shift || true

  case "$group" in
    info)   cmd_info ;;
    health) cmd_health ;;
    user)
      local action="${1:-}"; shift || true
      case "$action" in
        add)     cmd_user_add "$@" ;;
        list)    cmd_user_list ;;
        show)    cmd_user_show "$@" ;;
        budget)  cmd_user_budget "$@" ;;
        block)   cmd_user_block "$@" ;;
        unblock) cmd_user_unblock "$@" ;;
        rotate)  cmd_user_rotate "$@" ;;
        models)  cmd_user_models "$@" ;;
        delete)  cmd_user_delete "$@" ;;
        ""|help) usage ;;
        *) die "Unknown user command '$action'. See: vibe-admin.sh help" ;;
      esac
      ;;
    models)
      local action="${1:-}"; shift || true
      case "$action" in
        list)    cmd_models_list ;;
        grant)   cmd_models_grant "$@" ;;
        revoke)  cmd_models_revoke "$@" ;;
        ""|help) usage ;;
        *) die "Unknown models command '$action'. See: vibe-admin.sh help" ;;
      esac
      ;;
    usage)
      local action="${1:-}"; shift || true
      case "$action" in
        report)  cmd_usage_report "$@" ;;
        flagged) cmd_usage_flagged "$@" ;;
        prune)   cmd_usage_prune "$@" ;;
        ""|help) usage ;;
        *) die "Unknown usage command '$action'. See: vibe-admin.sh help" ;;
      esac
      ;;
    help|-h|--help) usage ;;
    *) die "Unknown command '$group'. See: vibe-admin.sh help" ;;
  esac
}

main "$@"
