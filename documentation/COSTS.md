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

---

# Annexure A — Open-weight models on Vertex MaaS

*Measured 2026-08-04 against a live project. Prices from the Cloud Billing
Catalog API (`services/C7E2-9256-1C43`), not the pricing pages, which do not
publish an open-model table. Behaviour from real API calls, not documentation.*

Vertex AI serves open-weight models — Qwen, DeepSeek, gpt-oss, Gemma, GLM and
others — as **Model as a Service**: a serverless per-token API with nothing to
host. They are reachable through this proxy exactly like a Gemini model, by
adding an entry to the `models` list.

**None of them are free.** Every MaaS model bills per token from the first
request. There is no free tier and no zero-cost SKU. The only free thing on
Vertex is the $300 new-account credit.

## Everything worth having runs at `global`

This is the single most useful fact here, and it is not documented anywhere
obvious. Asking for these models in `us-central1` returns **HTTP 400**:

```
gemma-4-26b-a4b-it-maas  → "only available via global endpoint"
minimax-m2-maas          → "only available via global endpoint"
qwen3-next-80b-a3b       → "not available in region 'us-central1'"
qwen3-235b / qwen3-coder → "not available in region 'us-central1'"
glm-4.7-maas             → "not available in region 'us-central1'"
```

All of them return **200 at `global`** — the same endpoint the Gemini 3.x models
already require. So an open model can sit in the `models` list **alongside
Gemini with no change to `vertex_location`**.

The exception is the older generation: `deepseek-r1-0528-maas` serves from
`us-central1` and 404s at `global`. It is also the most expensive model on the
list. If you were avoiding open models because they seemed to need a different
region than Gemini, that was true only of the one you would not choose anyway.

## Prices, per 1M tokens

| Model | In | Out | Cached in |
| --- | --- | --- | --- |
| `openai/gpt-oss-120b-maas` | $0.09 | $0.36 | — |
| `google/gemma-4-26b-a4b-it-maas` | $0.15 | $0.60 | $0.01 |
| `qwen/qwen3-next-80b-a3b-instruct-maas` | $0.15 | $1.20 | — |
| `qwen/qwen3-235b-a22b-instruct-2507-maas` | $0.22 | $0.88 | — |
| `qwen/qwen3-coder-480b-a35b-instruct-maas` | $0.22 | $1.80 | $0.02 |
| `minimaxai/minimax-m2-maas` | $0.30 | $1.20 | $0.03 |
| `deepseek-ai/deepseek-v3.2-maas` | $0.56 | $1.68 | — |
| `zai-org/glm-4.7-maas` | $0.60 | $2.20 | $0.06 |
| `meta/llama-3.3-70b-instruct-maas` | $0.72 | $0.72 | — |
| `zai-org/glm-5-maas` | $1.00 | $3.20 | $0.10 |
| `deepseek-ai/deepseek-r1-0528-maas` | $1.35 | $5.40 | — |

DeepSeek R1 is roughly 2.5× the price of DeepSeek's own API for the same model.

## Caching is what actually decides the bill

Coding traffic is enormously input-heavy — a measured real session ran at a
**44:1 input-to-output ratio**, because every request carries file context. On
that shape, the cached input rate matters more than the headline rate.

Sending an identical 7.8k-token request twice, and reading `cached_tokens` back:

| Model | Cached on 2nd call | Cost, call 1 → call 2 |
| --- | --- | --- |
| `qwen3-coder-480b` | 7,834 / 7,836 | $0.00223 → **$0.00067** (−70%) |
| `minimax-m2` | 7,908 / 7,910 | $0.00342 → $0.00116 (−66%) |
| `glm-4.7` | 7,744 / 7,772 | $0.00906 → $0.00488 (−46%) |
| `gpt-oss-120b` | **0** | no change |
| `qwen3-next-80b` | **0** | no change |
| `gemma-4-26b` | 4 | no change |
| `qwen3-235b` | 2 | no change |

**A missing cached-input SKU in the table above predicts no caching in
practice.** `gpt-oss-120b` has the lowest list price of any model here and never
caches, which erases most of its advantage on this workload.

## Cheapest on paper is not cheapest in practice

Projected on the measured session (458,946 in / 10,353 out) at a 55% cache hit
rate, the rate observed on real Gemini traffic:

| Model | Projected session | Measured per call, cache warm |
| --- | --- | --- |
| `gpt-oss-120b` | $0.045 | $0.00118 |
| **`qwen3-coder-480b`** | **$0.069** | **$0.00067** |
| `gemma-4-26b` | $0.075 | $0.00158 |
| `minimax-m2` | $0.082 | $0.00116 |
| *gemini-3.5-flash-lite* | *$0.164* | — |
| *gemini-3.6-flash (actual bill)* | *$0.43* | — |

`gpt-oss-120b` wins on the projection and loses on the measurement. It emitted
**1,300–2,000 output tokens** on a task where `qwen3-coder` used **284**, nearly
all of it internal reasoning you pay for and never see. Cheap rate, expensive
habits.

## Generated-code quality, tested rather than assumed

Each model was given this repository's own `scripts/vibe-admin.sh` (7.8k tokens)
and asked for a new function in house style. Output was then syntax-checked with
`bash -n`, compiled with `jq`, and **executed against sample data**.

| Model | bash | jq | Ran correctly | |
| --- | --- | --- | --- | --- |
| `qwen3-coder-480b` | pass | pass | **yes** | ✅ |
| `minimax-m2` | pass | pass | yes | ⚠️ leaks `<think>` into content |
| `gpt-oss-120b` | pass | pass | plausible | ⚠️ wrong naming, heavy reasoning |
| `qwen3-235b` | pass | pass | **no** — limit silently ignored | ❌ |
| `qwen3-next-80b` | pass | pass | **no** — `jq: Could not open file n=2` | ❌ |
| `gemma-4-26b` | pass | **fail** | hallucinated `enumerate/0` | ❌ |
| `glm-4.7` | — | — | **produced no output at all** | ❌ |

All seven correctly used real helpers from the script (`require_database`,
`api`, `die`, `$BOLD`) — none invented a project API. They separated entirely on
`jq` correctness.

Note the failure mode in the middle rows: code that passes every static check and
then quietly ignores an argument. A syntax check is not evidence a model can
code.

## Recommendation

**`qwen/qwen3-coder-480b-a35b-instruct-maas`** — roughly **6× cheaper than
gemini-3.6-flash** and **2.4× cheaper than flash-lite** on this workload, the
only model that produced correct code on the first attempt, a 99.97% cache hit
rate, and ~3s responses. Nothing here is free; this is the cheap one that works.

## Models to avoid for IDE use

Both of these look fine until they are in front of a developer. Neither is a
bug in this proxy, and neither will announce itself.

**Do not deploy `zai-org/glm-4.7-maas`.** It returned **empty content on every
attempt**, spending its full 2,000-token budget on reasoning and 42 seconds per
call to produce nothing. It answers HTTP 200 and bills normally while doing it.
`openai/gpt-oss-120b-maas` did the same once out of two runs at
`temperature: 0` — meaning there is no `max_tokens` that is reliably safe for
it, only values that fail less often.

`./setup.sh` now catches this: it asserts on response content rather than a
status code, and reports a model that answers with nothing. That check is the
only thing standing between a reasoning model and a developer receiving silent
empty replies, so do not skip it. Tracked in #47, and in #32 for Gemini.

**Do not deploy `minimaxai/minimax-m2-maas` or `deepseek-ai/deepseek-r1-0528-maas`
for IDE use.** Both emit their chain of thought inside `content`, wrapped in
`<think>` tags, rather than in the separate `reasoning_content` field the other
models use. The response is a normal 200 with `finish_reason: stop`; nothing
marks it as abnormal. An editor renders `content` verbatim, so the model's
internal deliberation arrives as though it were the answer — and in an
autocomplete context it would be inserted into the buffer as code.

Stripping `<think>` would mean rewriting model output, which this proxy has
deliberately avoided. Choosing a different model is the cheaper answer, and
`qwen3-coder` emits no reasoning field at all. Tracked in #48.

## LiteLLM's own prices for MaaS models are wrong

Verified end to end on 2026-08-04 by adding `qwen3-coder` to `terraform.tfvars`
and sending a real request through the proxy.

Everything works: the model string `vertex_ai/qwen/qwen3-coder-480b-a35b-instruct-maas`
is accepted, appears in `/v1/models`, returns clean completions, and is recorded
in the spend logs with `cached_tokens` passed through.

**But the recorded spend is wrong.** `GET /model/info` reports:

| Model | LiteLLM's rate | Actual Vertex rate |
| --- | --- | --- |
| `gemini-3.6-flash` | $1.50 / $7.50 | correct |
| `gemini-3.5-flash-lite` | $0.30 / $2.50 | correct |
| **`qwen3-coder`** | **$1.00 / $4.00** | **$0.22 / $1.80** |

**This is not a billing error.** Google meters and bills independently of the
proxy, at the real rate. The invoice is correct. What is wrong is LiteLLM's own
accounting — the spend it writes to the database, reports through
`vibe-admin.sh usage report`, and **enforces budgets against**.

The size of the error depends on the traffic shape, because input is overstated
4.55× and output only 2.2×. Coding traffic is heavily input-weighted, so the
input error dominates:

| Workload | Real Vertex | LiteLLM records | Overstated |
| --- | --- | --- | --- |
| 33 in / 78 out (a trivial probe) | $0.000148 | $0.000343 | 2.3× |
| 458,946 in / 10,353 out (a real session) | $0.120 | $0.500 | **4.2×** |

Consequences, in the order they will bite:

- **Per-user budgets deplete ~4× too fast on real traffic.** A $10 cap stops a
  developer at roughly $2.40 of actual spend. This fails safe, but the cap means
  much less than it says — size budgets accordingly, or override the price.
- **`vibe-admin.sh usage report` will not reconcile against the GCP invoice**
  for any MaaS model, and the gap is not a constant factor.
- **The projections in this annexure are the real rates**, not what the proxy
  reports. Do not use `usage report` to check the numbers above.

This is an upstream data bug, not image drift. LiteLLM's current
`model_prices_and_context_window.json` on `main` carries $1.00/$4.00 for
`vertex_ai/qwen/qwen3-coder-480b-a35b-instruct-maas`, while the *same file*
prices the identical model correctly at $0.22/$1.80 under its Bedrock key. The
same table also lists one Qwen entry at $100,000 per 1M tokens, so this is a
data-quality problem rather than a single stale row.

### How widespread: one model in three

Every MaaS model compared against the billing catalog, 2026-08-05. Prices per
1M tokens, input/output:

| Model | LiteLLM | Catalog | |
| --- | --- | --- | --- |
| `qwen3-coder-480b-a35b-instruct` | 1.00 / 4.00 | **0.22 / 1.80** | in ×4.55, out ×2.22 |
| `deepseek-v3.1` | 1.35 / 5.40 | **0.60 / 1.70** | in ×2.25, out ×3.18 |
| `gpt-oss-120b` | 0.15 / 0.60 | **0.09 / 0.36** | in ×1.67, out ×1.67 |
| `qwen3-235b-a22b-instruct-2507` | 0.25 / 1.00 | **0.22 / 0.88** | in ×1.14, out ×1.14 |
| `deepseek-r1-0528` | 1.35 / 5.40 | 1.35 / 5.40 | correct |
| `deepseek-v3.2` | 0.56 / 1.68 | 0.56 / 1.68 | correct |
| `minimax-m2` | 0.30 / 1.20 | 0.30 / 1.20 | correct |
| `kimi-k2-thinking` | 0.60 / 2.50 | 0.60 / 2.50 | correct |
| `qwen3-next-80b-a3b-instruct` | 0.15 / 1.20 | 0.15 / 1.20 | correct |
| `qwen3-next-80b-a3b-thinking` | 0.15 / 1.20 | 0.15 / 1.20 | correct |
| `glm-4.7` | 0.60 / 2.20 | 0.60 / 2.20 | correct |
| `glm-5` | 1.00 / 3.20 | 1.00 / 3.20 | correct |
| `llama-3.3-70b-instruct` | **absent** | 0.72 / 0.72 | see below |
| `gemma-4-26b-a4b-it` | 0.15 / 0.60 | *unmatched* | SKU reads "Gemma-4" |
| `llama-4-maverick-17b-128e` | 0.35 / 1.15 | *unmatched* | SKU naming differs |

**Four of the twelve comparable models are wrong.** Note `deepseek-v3.1` carries
R1's exact rate — 1.35/5.40 against both — which reads as a copy-paste in the
upstream table rather than stale pricing.

The last two are a limit of matching SKU descriptions to model IDs, not a
demonstrated LiteLLM error; they are unverified either way.

**`llama-3.3-70b-instruct` has no entry at all**, which fails in the opposite
direction: with no price, spend records as zero and the model consumes no
budget. Under-counting is worse than over-counting here — over-counting throttles
early and is visible, under-counting means the cap silently does not apply.

Two things follow. Check any model added to `tfvars` against the billing
catalog — the Gemini entries happen to be right, which makes the failure easy
to miss. And prefer a per-model override in the config template to trusting the
bundled table:

```yaml
  - model_name: qwen3-coder
    litellm_params:
      model: vertex_ai/qwen/qwen3-coder-480b-a35b-instruct-maas
      input_cost_per_token: 0.00000022
      output_cost_per_token: 0.0000018
```

Until that exists, treat MaaS spend figures from the proxy as an upper bound.

## Reproducing this

Prices, region availability and model behaviour all drift. To re-derive rather
than trust the table:

```sh
# what this project can actually see
gcloud ai model-garden models list --model-filter=maas \
  --billing-project=YOUR_PROJECT

# authoritative prices — the pricing pages omit open models entirely
curl -s -H "Authorization: Bearer $(gcloud auth print-access-token)" \
     -H "X-Goog-User-Project: YOUR_PROJECT" \
  "https://cloudbilling.googleapis.com/v1/services/C7E2-9256-1C43/skus?pageSize=5000" \
  | jq -r '.skus[] | select(.description | test("Model as a Service")) | .description'
```

Availability in the catalog is **not** evidence a model answers.
`llama-3.3-70b-instruct-maas` lists as predictable and returns 404 when called.
Always confirm with a real request before committing a model to `tfvars`.
