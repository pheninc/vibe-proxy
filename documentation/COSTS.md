# What this actually costs

The goal of the default configuration is that you pay for model tokens and
essentially nothing else.

> Every price below was accurate when written and will drift. Treat the
> arithmetic as the useful part and check current rates at
> [Vertex AI pricing](https://cloud.google.com/vertex-ai/pricing) and
> [Cloud Run pricing](https://cloud.google.com/run/pricing) before committing to
> a budget.

---

## Baseline infrastructure — default configuration

| Component | Cost | Why |
| --- | --- | --- |
| Cloud Run | **$0** | Scales to zero; a small team's traffic fits inside the monthly free tier |
| Postgres (external free tier) | **$0** | Neon, Supabase, Aiven and others offer genuine no-card free tiers |
| Secret Manager | **~$0.30** | Five secret versions at ~$0.06 each per month |
| Cloud Logging | **$0** | Well inside the free allotment at this volume |
| Vertex AI | **tokens only** | The real bill |

**Baseline: roughly $0.30/month.** Everything above that is model usage.

---

## Where the money actually goes

Token spend, and within token spend, autocomplete.

Autocomplete fires on almost every pause in typing. A developer working a full
day generates hundreds to low thousands of completion requests, each carrying
surrounding file context. Chat, by comparison, is a few dozen requests a day.

**Autocomplete is typically the majority of the bill.** The single most effective
cost decision in this project is putting it on a flash-lite model — a
five-to-tenfold difference in rate, on the workload that dominates volume.

The `models` list in `terraform.tfvars` and the `roles:` block in each
developer's Continue config are what enforce this. Getting them right matters
more than any other tuning.

---

## A worked example

Two interns, working days, typical mixed use — chat plus autocomplete, with
autocomplete on flash-lite and chat on flash.

| | Requests/month | Avg tokens in | Avg tokens out |
| --- | --- | --- | --- |
| Autocomplete (flash-lite) | ~15,000 | 2,000 | 50 |
| Chat / edit (flash) | ~1,200 | 8,000 | 700 |

At illustrative rates of $0.30/$2.50 per million tokens for flash-lite and
$1.50/$7.50 for flash:

```
Autocomplete:  in  15,000 × 2,000 =  30.0M × $0.30/M  =  $9.00
               out 15,000 ×    50 =   0.75M × $2.50/M =  $1.88
Chat:          in   1,200 × 8,000 =   9.6M × $1.50/M  = $14.40
               out  1,200 ×   700 =   0.84M × $7.50/M =  $6.30
                                                        -------
                                                        ~$31.58
```

**Roughly $30–35/month for two developers**, against ~$0.30 of infrastructure.

Set `default_user_max_budget_usd` from a number like this rather than guessing:
give each person a cap comfortably above expected use, then tighten once you have
a week of real data from `vibe-admin.sh usage report`.

---

## Choices that change the picture

**`min_instances = 1`** — eliminates cold starts. A continuously running Cloud
Run instance at 1 vCPU / 2 GiB costs roughly **$15–25/month** depending on region
and CPU allocation. This is the setting that converts a near-zero baseline into a
real fixed bill. Worth it if your team finds the morning delay disruptive;
otherwise leave it at 0.

**`database_mode = "selfhosted"`** — adds roughly **$1/month**. The `e2-micro`
and its 30 GB Standard disk fall inside Compute Engine's Always Free tier, and
Direct VPC egress carries no connector charge. What you do pay for is the Cloud
NAT gateway: the VM has no external IP, so it needs NAT to reach Debian mirrors
at boot, and NAT bills hourly.

Two ways this quietly stops being ~$1:

- **A region outside `us-west1` / `us-central1` / `us-east1`.** The VM is then
  billed normally, around $6–7/month. A Terraform precondition rejects this.
- **You already use your Always Free `e2-micro` elsewhere.** The allowance is
  per *billing account*, not per project. Nothing detects this — the VM is
  simply billed. Check before assuming the saving.

Giving the VM an external IP instead of NAT is worse, not better: in-use
external IPv4 addresses are billed hourly at a higher rate than the NAT gateway.

**`database_mode = "cloudsql"`** — adds roughly **$10–15/month** for the cheapest
shared-core instance plus storage, idle or not. Note that `db-f1-micro` carries
no SLA. You are buying managed backups, patching, and recovery — which is worth
more than the price difference the first time you need any of them.

**Putting chat on a Pro-tier model** — several times the flash rate. Reasonable
for occasional hard problems, expensive as a default. If you want it available,
add it as a third model and leave it off the interns' `--models` allowlist so it
requires a deliberate request.

**Agentic tools (Cline, Roo, autonomous loops)** — these issue many requests per
instruction and can consume a monthly budget in an afternoon when a loop gets
stuck. This is what `--tpm` limits are for.

---

## Free-tier limits worth knowing

**Cloud Run** includes a monthly free allotment of requests, vCPU-seconds, and
memory-GiB-seconds. A small team stays inside it. Long streaming responses
consume memory-seconds faster than request count suggests, so watch the GiB-second
dimension rather than the request count if you approach the edge.

**Free Postgres tiers** cap storage — often around half a gigabyte — and compute
hours. Storage is the binding constraint here: with
`store_prompts_in_spend_logs = true`, whole-file prompts fill it in weeks, and a
full database takes the proxy down.

Keep `spend_log_retention_days` tight and run `vibe-admin.sh usage prune` on a
schedule. If you want long-lived audit history, budget for a paid database tier
rather than hoping the free one holds.

---

## Keeping it bounded

In descending order of effectiveness:

1. **Autocomplete on the cheapest model.** Largest single lever, by a distance.
2. **`proxy_max_budget_usd`.** A hard stop across the deployment. The only limit
   that survives a leaked key — set it even if you trust everyone.
3. **Per-user budgets.** Bound each person independently.
4. **TPM limits.** Stop a runaway loop while it is running, rather than after.
5. **`max_instances`.** Caps how fast anything can scale.
6. **GCP budget alerts.** Notification only, and can lag actual spend by hours.
   Useful, but not a control.

Review `vibe-admin.sh usage report --days 7` for the first few weeks. Real usage
patterns are rarely what anyone predicts, and one week of data beats any estimate
on this page.
