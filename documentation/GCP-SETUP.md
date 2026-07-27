# Getting a GCP project ready

*From nothing to "ready to run `./setup.sh`". Takes about ten minutes.*

Skip this if you already have a GCP project with billing enabled and `gcloud`
authenticated — go straight to [ADMIN.md](ADMIN.md).

Everything below happens **once**, before you deploy anything. `setup.sh`
verifies all of it and refuses to start if something is missing.

---

## 1. Install the tools

**`gcloud`** — Google's CLI.

```bash
# macOS
brew install --cask google-cloud-sdk

# Debian / Ubuntu — see the link below; the apt repo needs adding first
# Windows — download the installer
```

Full instructions for every platform:
<https://cloud.google.com/sdk/docs/install>

**`terraform`** ≥ 1.5 — <https://developer.hashicorp.com/terraform/install>

**`jq`** and **`curl`** — `brew install jq` / `apt install jq`. `curl` is
usually already present.

Verify:

```bash
gcloud --version && terraform version && jq --version && curl --version | head -1
```

---

## 2. Sign in

You need a Google account. A personal `@gmail.com` account works; so does a
Workspace account.

```bash
gcloud auth login
```

A browser opens. Pick the account that should own this deployment.

---

## 3. Create a project

**Use a dedicated project.** Don't deploy this into a project that runs
something else.

Three reasons, all of which bite later:

- **Cost attribution.** Vertex AI token charges land on whichever project runs
  them. Mixed in with other work, your budget alerts and cost reports become
  impossible to read.
- **Clean teardown.** Removing a dedicated project is one command and is
  guaranteed complete. Unpicking this deployment from a shared project means
  trusting `terraform destroy` to catch everything.
- **Blast radius.** Enabling APIs, creating service accounts, and running
  `terraform destroy` all operate at project scope.

```bash
PROJECT_ID="my-org-vibe-proxy"    # see the naming rules below

gcloud projects create "$PROJECT_ID" --name="vibe-proxy"
```

### Project ID rules — worth reading, because it's permanent

- 6–30 characters, lowercase letters, digits, and hyphens; must start with a
  letter
- **Globally unique across all of Google Cloud** — not just your account. Common
  names are long gone, so prefix with your org.
- **Cannot be changed after creation**, and cannot be reused even after the
  project is deleted

The display name (`--name`) is cosmetic and *can* be changed. The ID cannot.

---

## 4. Link a billing account

The project needs billing enabled. Cloud Run, Vertex AI, and Secret Manager all
refuse to work without it, and API enablement fails partway through — which is a
confusing error if you don't know this is the cause.

List what you have access to:

```bash
gcloud billing accounts list
```

```
ACCOUNT_ID            NAME                  OPEN
0X0XXX-XXXXXX-XXXXXX  My Billing Account    True
```

Link it:

```bash
gcloud billing projects link "$PROJECT_ID" --billing-account=0X0XXX-XXXXXX-XXXXXX
```

No billing account yet? Create one at
<https://console.cloud.google.com/billing> — it needs a card. New Google Cloud
customers are typically offered trial credits that would cover this deployment
outright for the trial period; check the console for current terms.

**Billing enabled does not mean you'll be charged much.** In the default
configuration this project's infrastructure costs roughly $0.30/month and you
pay for model tokens. See [COSTS.md](COSTS.md).

---

## 5. Point your tools at the project

Three settings, and they're genuinely different things — this is the step people
get wrong.

```bash
# Which project the gcloud CLI acts on
gcloud config set project "$PROJECT_ID"

# Credentials for Terraform and other client libraries
gcloud auth application-default login

# Which project is billed for API quota by those libraries
gcloud auth application-default set-quota-project "$PROJECT_ID"
```

### Why two logins?

`gcloud` keeps **two independent credential stores**, and this project uses
both:

| Command | Who reads it | Used here for |
|---|---|---|
| `gcloud auth login` | the `gcloud` CLI itself | `vibe-admin.sh` reading your master key from Secret Manager |
| `gcloud auth application-default login` | client libraries, via Application Default Credentials | `terraform apply` |

Terraform is a Go binary using Google's client libraries. It has no idea you ran
`gcloud auth login` — it looks for Application Default Credentials in a fixed
order: the `GOOGLE_APPLICATION_CREDENTIALS` environment variable, then
`~/.config/gcloud/application_default_credentials.json`, then an attached
service account if running on GCP.

Running only one of the two is the most common setup mistake. It's survivable
but annoying: `terraform apply` succeeds, then your first `vibe-admin.sh`
command fails.

### What `set-quota-project` actually does

It writes one value into the ADC file that decides **which project is billed for
API quota** when a client library makes a call.

It does *not* grant or revoke access to anything, and it does *not* change which
project Terraform manages — that's `gcp_project_id` in `terraform.tfvars`.

It's a single machine-wide setting, so if you use other GCP projects from the
same machine you may want to switch it back later, or override per shell:

```bash
export GOOGLE_CLOUD_QUOTA_PROJECT=some-other-project
```

If you skip it, Terraform may emit a quota-project warning. It's usually
harmless.

---

## 6. Check your permissions

If you created the project yourself, you're already Owner and can skip this.

Otherwise you need `roles/owner`, or all of: `roles/run.admin`,
`roles/iam.admin`, `roles/secretmanager.admin`, `roles/serviceusage.admin`. Plus
`roles/cloudsql.admin` if you plan to use `database_mode = "cloudsql"`.

```bash
gcloud projects get-iam-policy "$PROJECT_ID" \
  --flatten="bindings[].members" \
  --filter="bindings.members:$(gcloud config get-value account)" \
  --format="value(bindings.role)"
```

---

## 7. Verify everything

```bash
echo "account:  $(gcloud auth list --filter=status:ACTIVE --format='value(account)')"
echo "project:  $(gcloud config get-value project)"
echo "billing:  $(gcloud billing projects describe "$(gcloud config get-value project)" --format='value(billingEnabled)')"
gcloud auth application-default print-access-token >/dev/null 2>&1 \
  && echo "ADC:      present" || echo "ADC:      MISSING"
```

You want an account, a project, `billing: True`, and `ADC: present`.

---

## You're ready

```bash
git clone https://github.com/pheninc/vibe-proxy.git
cd vibe-proxy
./setup.sh
```

`setup.sh` re-checks all of the above and stops with a specific message if
anything is missing. It does **not** enable APIs — Terraform does that, so a
brand-new project is fine.

One expected warning: on a new project, `setup.sh`'s model-availability check
will say it couldn't list models, because the Vertex AI API isn't enabled yet.
That's fine — Terraform enables it during `apply`.

---

## When something goes wrong

**A 403 naming a project you are not deploying to.** The error looks like this,
and the project ID in it is *not* your target:

```
Error 403: Cloud Resource Manager API has not been used in project
some-other-project before or it is disabled.
```

This is the ADC quota project. Terraform authenticates with Application Default
Credentials, and Google attributes API **quota** to whatever project those
credentials name — independent of the project Terraform is managing. If your
quota project is left pointing at some earlier project, every call is billed
against it, and any API not enabled *there* fails with this message.

Check and fix:

```bash
grep quota_project_id ~/.config/gcloud/application_default_credentials.json
gcloud auth application-default set-quota-project YOUR_PROJECT_ID
```

Then re-run `terraform apply` — it is idempotent and resumes from what already
succeeded. `setup.sh` checks for this mismatch before applying.

**`PERMISSION_DENIED` enabling services** — billing isn't linked, or the link
hasn't propagated. Re-check step 4 and wait a minute.

**`SERVICE_DISABLED` for `cloudresourcemanager` or `serviceusage` on your own
project** — chicken-and-egg. Terraform enables everything it needs, but cannot
make the first call without those two already on:

```bash
gcloud services enable cloudresourcemanager.googleapis.com \
  serviceusage.googleapis.com --project=YOUR_PROJECT_ID
```

`setup.sh` offers to do this for you.

**`The project to be billed is associated with an absent billing account`** —
the billing account was closed or unlinked. `gcloud billing accounts list` and
re-link.

**Terraform can't find credentials** — you ran `gcloud auth login` but not
`gcloud auth application-default login`. Step 5.

**`gcloud: command not found` after installing on macOS** — the installer needs
a new shell, or the SDK's `path.bash.inc` / `path.zsh.inc` sourced from your
shell profile.

**Quota-project warnings from Terraform** — run the `set-quota-project` command
in step 5, or ignore them.

**Your org blocks ADC user credentials.** Some Workspace organizations require
service-account impersonation or workload identity federation instead.
`setup.sh` warns rather than blocking, so you can proceed with whatever
credential mechanism your org mandates.

---

## Removing everything afterwards

If this was an evaluation, deleting the project is the cleanest teardown —
it removes every resource, not just the ones Terraform tracked:

```bash
gcloud projects delete "$PROJECT_ID"
```

Recoverable for 30 days, permanent after that. The project ID can never be
reused.

To keep the project and remove only what this deployed, see
[ADMIN.md](ADMIN.md#tearing-down).
