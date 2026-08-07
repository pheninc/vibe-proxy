# Administrator guide

*Setting up your own IDE as a developer? See [USER.md](USER.md).*

---

## What you get

One `terraform apply` produces a private, OpenAI-compatible endpoint backed by
Vertex AI, plus the controls to run it as a shared team resource:

- **Per-developer keys.** Each person gets their own; nobody touches a cloud
  credential.
- **Per-developer budgets** that reset on a schedule you choose. Requests are
  refused at the cap.
- **Rate limits** per person, in requests and tokens per minute.
- **Model allowlists** per person — a key cannot reach a model not on its list.
- **Usage history** by person, and optionally the prompt text itself.
- **Instant revocation**, without disturbing anyone else.
- **A proxy-wide spend ceiling** that holds even if a key leaks.

Baseline infrastructure cost is effectively zero. You pay for model tokens.
[COSTS.md](COSTS.md) has the arithmetic.

---

## Prerequisites

> **New to Google Cloud, or don't have a project yet?**
> [GCP-SETUP.md](GCP-SETUP.md) walks through it from nothing — installing
> `gcloud`, creating a project, linking billing, and the two logins. About ten
> minutes. Come back here after.

- A GCP project with billing enabled
- `terraform` ≥ 1.5, `gcloud`, `jq`, `curl`
- On your GCP project: `roles/owner`, or the combination of `roles/run.admin`,
  `roles/iam.admin`, `roles/secretmanager.admin`, and `roles/serviceusage.admin`
  (plus `roles/cloudsql.admin` for `database_mode = "cloudsql"`)

Authenticate. Both commands are needed — `gcloud` keeps two independent
credential stores, and this project uses each of them:

```bash
gcloud auth login                      # gcloud CLI itself — vibe-admin.sh reads
                                       # your master key from Secret Manager
gcloud auth application-default login  # Terraform
gcloud config set project YOUR_PROJECT_ID
```

Running only the second one is the common mistake: `terraform apply` succeeds,
and then the first `vibe-admin.sh` command fails because it cannot reach Secret
Manager. `setup.sh` checks for both.

---

## Deploy

```bash
git clone https://github.com/pheninc/vibe-proxy.git
cd vibe-proxy
./setup.sh
```

`setup.sh` asks for what can't be guessed, writes `infra/terraform/terraform.tfvars`,
and offers to apply. To skip the prompts, copy
`infra/terraform/terraform.tfvars.example` to `infra/terraform/terraform.tfvars`, edit it,
and run Terraform yourself:

```bash
terraform -chdir=infra/terraform init
terraform -chdir=infra/terraform apply
```

First apply takes a few minutes, mostly waiting on API enablement.

### The database decision

This is the one choice that determines both your cost and your capabilities.

Per-developer keys, budgets, usage history, and revocation all live in Postgres.
Without one, LiteLLM runs on a single shared key and none of those exist.

**`external` (default, free).** You supply a connection string from any Postgres
provider. Several have genuine free tiers — Neon, Supabase, and Aiven among them.
Sign up, create a database, copy the connection string, paste it into
`database_url`. Two minutes, no card, $0.

The catch is storage. Free tiers are typically well under a gigabyte, and vibe
coding sends whole files on every request, so stored prompts accumulate fast.
Keep `spend_log_retention_days` tight and prune on a schedule — see
[Managing log growth](#managing-log-growth).

**`selfhosted` (~$1/month).** Postgres on a Compute Engine `e2-micro` inside
your project, reached from Cloud Run over Direct VPC egress. The VM and its
30 GB Standard disk are covered by Compute Engine's Always Free tier, and Direct
VPC egress has no connector charge — the roughly $1 is the Cloud NAT gateway the
VM needs to fetch packages at boot, since it has no public address.

Only available in `us-west1`, `us-central1`, or `us-east1` — the Always Free
regions. A precondition rejects anything else rather than letting you discover
the bill later, and the same guard rejects a non-Standard disk or one over 30 GB.

The trade is real: **you operate this database.** No managed backups, no
patching, no failover, nobody paged when the disk fills. It holds your virtual
keys and, with prompt auditing on, your team's source code. Cloud SQL costs more
precisely because someone else does that work. Take backups.

Also worth knowing: the Always Free `e2-micro` allowance is **per billing
account**. If you already run one elsewhere, this VM is billed normally and the
cost advantage disappears silently.

**`cloudsql` (~$10–15/month).** Terraform provisions managed Postgres inside
your project — backups, patching, and point-in-time recovery handled for you.
Standing monthly cost even when idle. This is the right choice when the database
matters enough that operating it yourself is a liability.

**`none` (free, and limited).** No database. One shared key for everyone, no
budgets, no history, no selective revocation. Fine for a solo experiment; not
for a team.

You can move from `none` to a database later, but existing keys are lost.

### Verifying your model IDs

Google's model catalog changes often, and a wrong ID deploys perfectly and then
fails on every request with an unhelpful 404.

List what Vertex actually offers:

```bash
gcloud ai model-garden models list --model-filter=gemini
```

Use `model-garden`, not `gcloud ai models list` — the latter lists models *you*
uploaded to the Model Registry and never contains Gemini, so it reports every
valid publisher ID as missing.

Then check what your proxy is serving:

```bash
curl -s "$(terraform -chdir=infra/terraform output -raw proxy_url)/v1/models" \
  -H "Authorization: Bearer $(./scripts/vibe-admin.sh info | awk '/Master key/{print $3}')" | jq
```

Or just send a real request through a test key. `/v1/models` only reports what
the proxy is configured to offer — it does not prove Vertex will serve it, so a
real request is the check that counts.

### Adding a model does not reach existing developers

Each developer's allowed model list is written when their key is created and is
never updated afterwards. Add a model to `terraform.tfvars`, apply, and every
developer who already has a key is silently excluded from it.

Nothing surfaces this on its own. You see the new model in `vibe-admin.sh info`;
they see their unchanged list from `/v1/models`; neither view mentions the other.

```bash
./scripts/vibe-admin.sh models list
```

shows the deployed models, who can use each, and any gap between them:

```
Deployed but not granted

  alice@example.com — missing qwen3-coder

Grant with: vibe-admin.sh models grant <model> --all
```

Close it for everyone, or for named people:

```bash
./scripts/vibe-admin.sh models grant qwen3-coder --all
./scripts/vibe-admin.sh models grant qwen3-coder --users alice@example.com,bob@example.com
./scripts/vibe-admin.sh models revoke qwen3-coder --all
./scripts/vibe-admin.sh user models alice@example.com gemini-3.6-flash,qwen3-coder
```

Then **tell them**. A developer cannot discover a model they have not been
granted — `/v1/models` shows only what their key covers, by design — so the new
model exists for them only once you say so.

Two behaviours worth knowing before you use these:

- **An empty allowed list means every model**, not none. `user show` renders it
  as "all deployed models". `models grant` therefore skips such a developer
  rather than pinning them to a narrower list, and `models revoke` will refuse
  to remove someone's last model, because writing an empty list would hand them
  *more* access. Use `user block` to cut off access.
- **`user rotate` does not refresh the list.** A new key inherits the same
  allowed models, so rotating is not a way to pick up a newly added model.

If it 404s, the usual cause is `vertex_location`, not the model ID. The Gemini
3.x models are served only from `global` and return 404 in every named region,
`us-central1` included, while Model Garden still lists them there. `global` is
the default for exactly this reason; if you changed it, change it back before
suspecting the IDs.

---

## Adding your first developer

```bash
./scripts/vibe-admin.sh user add alice@example.com
```

```
Developer created: alice@example.com

  API key   sk-Xf9...
  apiBase   https://vibe-proxy-abc123-uc.a.run.app/v1
  Budget    $10 per 30d
  Rate      120 requests/min
  Models    gemini-3.6-flash, gemini-3.5-flash-lite

This key is shown once and is not recoverable.
```

Send them the key over a private channel along with [USER.md](USER.md).

Override the defaults per person:

```bash
./scripts/vibe-admin.sh user add bob@example.com \
  --budget 25 --duration 30d --rpm 200 --tpm 100000 \
  --models gemini-3.5-flash-lite
```

`--models` is the strongest scoping control available: the key physically cannot
reach anything you leave off the list. Restricting an intern to the cheap model
both bounds spend and removes the temptation to use the expensive one for
autocomplete.

`--tpm` is the most effective protection against a runaway agent loop. Budgets
stop damage after the fact; a token-per-minute cap stops it as it happens. Watch
normal usage for a week, then set it at two or three times observed peak.

---

## Day-to-day

```bash
./scripts/vibe-admin.sh info                        # URL, credentials, health
./scripts/vibe-admin.sh user list                   # everyone, with spend
./scripts/vibe-admin.sh user show alice@example.com # limits, spend, keys
./scripts/vibe-admin.sh usage report --days 7       # spend per person
```

There's also a web UI at `<proxy_url>/ui`, with credentials from
`vibe-admin.sh info`. It covers the same ground and is easier for browsing.

### Changing a budget

```bash
./scripts/vibe-admin.sh user budget alice@example.com 25
./scripts/vibe-admin.sh user budget alice@example.com 25 7d   # and change the reset period
```

### Cutting off access

```bash
./scripts/vibe-admin.sh user block alice@example.com
```

Takes effect on the next request. Their spend history is preserved, and
`user unblock` reverses it. **Prefer this to deletion** — blocking keeps the
audit trail, and you rarely want to destroy usage records at the same moment
you're revoking someone's access.

For a leaked key where the person still needs access:

```bash
./scripts/vibe-admin.sh user rotate alice@example.com
```

To remove someone permanently, along with their history:

```bash
./scripts/vibe-admin.sh user delete alice@example.com
```

---

## Auditing

With `store_prompts_in_spend_logs = true`, prompts and responses are written to
your database alongside spend records.

```bash
./scripts/vibe-admin.sh usage report --days 30
./scripts/vibe-admin.sh usage flagged --pattern 'cover letter|dating profile' --days 30
```

Be clear-eyed about what `usage flagged` is: **a search tool, not a detector.**
It finds what you already thought to look for. It will not surface what you
didn't anticipate, and it cannot distinguish a developer writing a resume-parsing
feature from one writing their own resume. Treat every hit as a prompt to read
the context, never as a finding.

If you want deeper analysis, the data is in your own Postgres and you can query
it however you like:

```sql
SELECT "user", COUNT(*) AS requests, ROUND(SUM(spend)::numeric, 4) AS usd
FROM "LiteLLM_SpendLogs"
WHERE "startTime" > NOW() - INTERVAL '7 days'
GROUP BY "user"
ORDER BY usd DESC;
```

### Tell your team

Prompt storage means recording your developers' source code and whatever else
they type into a chat box. [USER.md](USER.md) opens with a disclosure section
written for exactly this — send it when you hand out keys.

This isn't only etiquette. In many jurisdictions, notifying employees about
workplace monitoring is a legal obligation, and doing it up front is also what
makes the logs useful: people who know usage is reviewed keep personal material
out of the tool, which is the outcome you actually want.

### Managing log growth

Stored prompts grow quickly — whole files, on every request. On a free-tier
database you can hit the storage ceiling in weeks, and a full database takes the
proxy down.

```bash
./scripts/vibe-admin.sh usage prune            # honours spend_log_retention_days
./scripts/vibe-admin.sh usage prune --days 14
```

**This runs automatically.** A Cloud Scheduler job invokes the pruning job at
04:00 UTC daily, deleting anything older than `spend_log_retention_days`. You do
not have to remember. Change it with:

```hcl
prune_schedule          = "0 4 * * *"   # cron; "" provisions no schedule
prune_schedule_timezone = "Etc/UTC"     # IANA zone
```

`Etc/UTC` by default so the schedule does not shift twice a year under daylight
saving.

The manual command below stays available as an escape hatch — for pruning
harder than the retention window before a migration, or for confirming the
mechanism works without waiting for 04:00.

`usage prune` does not connect to the database from your machine. It executes a
Cloud Run job that runs the deletion from inside your project, over the same
connection the proxy itself uses. That matters because with
`database_mode = "selfhosted"` there is no route to the database from outside the
VPC at all: the VM has no external address, its network carries no SSH ingress,
and only the Cloud Run subnet is permitted to reach port 5432. Running the
deletion inside the VPC is the only path that exists, and it means you do not
need `psql` installed.

Consequences worth knowing:

- **You need `gcloud`, not `psql`.** The command runs `gcloud run jobs execute`
  and waits for the result.
- **The row count is in the job's logs**, not in the command's output. The
  command prints the exact `gcloud logging read` line to see it.
- **`--days` overrides the window for one run only**, via an environment
  override on that execution. The persistent default is
  `spend_log_retention_days` in your tfvars.
- **A deployment created before this existed has no job.** Re-run
  `terraform -chdir=infra/terraform apply` to create it; the command says so if
  it cannot find it.
- **`--days` affects only that one run.** It is an execution-scoped override, so
  it cannot change what the nightly schedule deletes. Verified: a manual run with
  `--days 3650` leaves the job's own retention at `spend_log_retention_days`, and
  a scheduled run immediately afterwards still used 30.

To confirm the schedule works without waiting for 04:00:

```bash
gcloud scheduler jobs run vibe-proxy-prune --location=YOUR-REGION
gcloud run jobs executions list --job=vibe-proxy-prune --region=YOUR-REGION --limit=1
```

The execution's logs report the row count it deleted.

---

## What you can and cannot enforce

Requirement-by-requirement honesty, because the gap between these two lists is
where deployments go wrong.

**Enforced by the system. These hold.**

| Control | How |
| --- | --- |
| Who has access | Per-developer keys; block or delete revokes instantly |
| How much each person spends | Per-key budgets; requests refused at the cap |
| How fast they spend it | RPM and TPM limits |
| Which models they reach | Per-key model allowlist |
| Total exposure if a key leaks | `proxy_max_budget_usd`, plus `max_instances` |
| What the proxy can touch in your cloud | Custom IAM role: two Vertex permissions, nothing else |

**Not enforceable. Don't plan around these.**

*Restricting usage to work topics.* There is no reliable technical control for
this. `enable_scope_guardrail` does keyword matching on prompts, and keyword
matching cannot tell work from non-work: it blocks legitimate code that happens
to mention a term, and anyone who wants to route around it can rephrase. It is
off by default deliberately. What actually works is the combination of a stated
policy, disclosed logging, and small budgets — a $10 monthly cap bounds misuse
more effectively than any filter, because it bounds *everything*.

*Detecting misuse automatically.* Nothing here flags anything on its own.
`usage flagged` searches for patterns you supply. Reviewing usage is a thing you
do, not a thing the system does for you.

*Preventing a determined user from exfiltrating their key.* The key sits in a
config file on their laptop. Assume it can leave. This is why per-key budgets and
a proxy-wide ceiling matter more than any other control here: they cap the damage
rather than trying to prevent the event.

---

## Cost control

Layered, in the order they take effect:

1. **`proxy_max_budget_usd`** — the proxy refuses all requests past this. The
   only limit that survives a leaked key. Set it.
2. **Per-user budgets** — bound each person independently.
3. **TPM limits** — stop a runaway loop while it's running.
4. **`max_instances`** — caps how fast a leak can scale.
5. **Model allowlists** — keep autocomplete on the cheap model.
6. **GCP budget alerts** (`billing_account_id`) — notification only, and can lag
   real spend by hours. A smoke detector, not a circuit breaker.

The single highest-leverage setting is putting autocomplete on a flash-lite
model. It fires constantly and will otherwise dominate your bill.

### Budget alerts: two things that catch people

**They need a grant you may not have.** Creating the budget requires
`roles/billing.costsManager` **on the billing account**, which is separate from
owning the project. Plenty of people running this repo will have project
ownership and not this. That is why `billing_account_id` is opt-in and empty by
default — a hard failure here would block an otherwise working deployment over
a notification-only feature.

If you set it without the grant, `apply` fails on
`google_billing_budget.proxy`. Leave the variable empty and everything else
deploys normally; you simply have no alert.

**`monthly_budget_usd` is not in dollars.** It is in whatever currency the
billing account is denominated in, because a budget amount must match the
account's currency — a mismatch is rejected with a bare `400` that names no
field.

On an INR-denominated account, `monthly_budget_usd = 5` creates a **₹5** budget,
about $0.06. Verified on a live resource: the API reports
`{'currencyCode': 'INR', 'units': '5'}`.

Set the number in your billing account's currency and ignore the `_usd` in the
name. Getting this wrong is quiet and unhelpful in the same direction — a budget
set far too low fires every threshold immediately and permanently, and alerts
that always fire get muted, which leaves you with no alert at all.

Check what actually got created rather than trusting the value you set:

```bash
BA=$(gcloud billing projects describe YOUR_PROJECT \
      --format='value(billingAccountName)' | sed 's|billingAccounts/||')
curl -s -H "Authorization: Bearer $(gcloud auth print-access-token)" \
     -H "X-Goog-User-Project: YOUR_PROJECT" \
  "https://billingbudgets.googleapis.com/v1/billingAccounts/${BA}/budgets" |
  jq '.budgets[] | {displayName, amount, services: .budgetFilter.services}'
```

The `services` filter should read `services/C7E2-9256-1C43` — Vertex AI. A
filter naming a service that does not exist matches no spend and reports $0
forever while looking perfectly healthy, which is how this was broken before
2026-07-29.

---

## Troubleshooting

**Proxy won't start / revision fails health checks.** Almost always the database.
Check the connection string, confirm the database is reachable, and confirm the
provider hasn't suspended it for inactivity:

```bash
gcloud run services logs read vibe-proxy --region=us-central1 --limit=100
```

**Every request 404s with a model error.** Almost always `vertex_location`, not
the model ID. Gemini 3.x serves only from `global`; it is 404 in every named
region even though Model Garden lists it there. Confirm which it is by calling
Vertex directly — 200 means the model will serve, 404 means it will not,
whatever any catalog says:

```bash
curl -s -X POST -H "Authorization: Bearer $(gcloud auth print-access-token)" \
  -H "Content-Type: application/json" \
  "https://aiplatform.googleapis.com/v1/projects/YOUR_PROJECT/locations/global/publishers/google/models/gemini-3.6-flash:generateContent" \
  -d '{"contents":[{"role":"user","parts":[{"text":"ping"}]}]}' \
  -o /dev/null -w '%{http_code}\n'
```

Swap `global` for the location you configured to see the difference.

**403 from Vertex.** The custom IAM role may not have propagated yet — it can
take a minute or two after first apply. If it persists past five minutes, confirm
the binding:

```bash
gcloud projects get-iam-policy YOUR_PROJECT_ID \
  --flatten="bindings[].members" \
  --filter="bindings.members:vibe-proxy-sa@"
```

**First request each morning is slow.** Cold start with `min_instances = 0`.
Working as designed. Set `min_instances = 1` to trade money for latency.

**`vibe-admin.sh` can't find the deployment.** It reads Terraform outputs, so run
it from the repo root of the working copy you applied from. Otherwise set
`VIBE_PROXY_URL` and `VIBE_PROXY_MASTER_KEY` directly.

**A developer says their key stopped working.** Check `user show <email>` for
`[BLOCKED]` and for spend against budget. Those two cover most cases.

---

## Upgrading

`litellm_image` defaults to `main-stable`, which moves. For predictable
deployments, pin a specific tag:

```hcl
litellm_image = "ghcr.io/berriai/litellm:main-v1.80.0"
```

Cloud Run keeps the previous revision, so a bad upgrade is one rollback away in
the console.

---

## Tearing down

```bash
terraform -chdir=infra/terraform destroy
```

Removes everything Terraform created. With `database_mode = "cloudsql"`, set
`cloudsql_deletion_protection = false` and re-apply first, or the instance
survives on purpose. An external database is not touched — delete it at your
provider.
