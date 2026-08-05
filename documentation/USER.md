# Setting up your IDE

*This is the guide for developers. If you administer the proxy, you want
[ADMIN.md](ADMIN.md) instead.*

Your administrator has set up a private AI endpoint for the team. You point your
editor at it and get AI chat, code editing, and autocomplete — without needing a
cloud account, an API subscription, or any credentials of your own.

You should have received two things:

| | Example |
| --- | --- |
| **API base URL** | `https://vibe-proxy-abc123-uc.a.run.app/v1` |
| **Your API key** | `sk-...` |

Your key is yours alone. It carries your own spending limit and your own usage
history, so don't share it with a teammate — ask your admin to issue them their
own.

---

## Before you start: what your admin can see

This proxy records every request, and depending on how your admin configured
it, that may include the full text of your prompts and the code your editor
sends along with them.

Concretely, when prompt storage is enabled, the following is stored in your
organisation's database:

- what you type into the AI chat box
- the contents of files your editor includes as context, which is often the file
  you have open and sometimes more
- the model's responses

Your admin can search this and can see per-person spending. Assume anything you
send to the AI is visible to your employer.

The practical consequence: **use this endpoint for work.** Don't paste personal
information, credentials, or anything from another employer into it. If you need
an AI assistant for personal projects, use a personal account somewhere else.

If you're unsure whether prompt storage is on for your deployment, ask — it's a
reasonable question and your admin can answer it in one word.

---

## VS Code

The most widely used option is **Continue**, an open-source extension that works
with any OpenAI-compatible endpoint.

**1. Install it.** Open the Extensions panel (`Cmd/Ctrl+Shift+X`), search for
`Continue`, install.

**2. Configure it.** Open `~/.continue/config.yaml` — on Windows,
`%USERPROFILE%\.continue\config.yaml`. Create it if it isn't there. Replace the
URL, key, and model names with the ones your admin gave you:

```yaml
name: work-proxy
version: 0.0.1
schema: v1

models:
  - name: Gemini Flash
    provider: openai
    model: gemini-3.6-flash
    apiBase: https://YOUR-PROXY-URL/v1
    apiKey: sk-YOUR-KEY
    roles:
      - chat
      - edit
      - apply

  - name: Autocomplete
    provider: openai
    model: gemini-3.5-flash-lite
    apiBase: https://YOUR-PROXY-URL/v1
    apiKey: sk-YOUR-KEY
    roles:
      - autocomplete
```

**3. Reload.** `Cmd/Ctrl+Shift+P` → "Developer: Reload Window". Open the Continue
panel and ask it something.

Three details worth getting right:

- **`apiBase` must end in `/v1`.** Without it every request 404s. This is the
  single most common setup mistake.
- **`provider` is `openai` even though the model is Gemini.** The proxy speaks
  the OpenAI protocol and translates. That field describes the wire format, not
  the vendor.
- **Keep the cheap model on autocomplete.** Autocomplete fires constantly as you
  type. Pointing it at the expensive model will burn through your budget in a
  fraction of the time and won't type-ahead noticeably better.

### Which models can I use?

```bash
curl -s https://YOUR-PROXY-URL/v1/models \
  -H "Authorization: Bearer sk-YOUR-KEY" | jq -r '.data[].id'
```

This lists what **your key** may use, not everything the proxy serves. The two
are usually the same and occasionally are not, which matters when a model is
missing:

- **A model you expected isn't listed.** Your key's allowed list is fixed when
  the key is created, so a model your admin added afterwards does not reach you
  automatically. Ask them to run `vibe-admin.sh models grant <model> --users you@example.com`.
- **You can't browse what you're missing.** There is no way to see models you
  have not been granted — that is the point of the allowed list. New models
  arrive by your admin telling you, not by you discovering them.

Asking for anything outside the list returns `400`, not a silent fallback.

### Using more than one model

Give a model the `chat` role and it appears in Continue's model dropdown. List
several and you can switch between them per conversation, which is the cheapest
way to keep an expensive model for hard problems and a cheap one for everything
else.

```yaml
models:
  - name: Gemini Flash
    provider: openai
    model: gemini-3.6-flash
    apiBase: https://YOUR-PROXY-URL/v1
    apiKey: sk-YOUR-KEY
    roles: [chat, edit, apply]

  - name: Qwen Coder            # cheaper, good at code
    provider: openai
    model: qwen3-coder
    apiBase: https://YOUR-PROXY-URL/v1
    apiKey: sk-YOUR-KEY
    roles: [chat, edit]

  - name: Autocomplete
    provider: openai
    model: gemini-3.5-flash-lite
    apiBase: https://YOUR-PROXY-URL/v1
    apiKey: sk-YOUR-KEY
    roles: [autocomplete]
```

Reload the window, and the first two appear in the dropdown at the top of the
Continue panel. Pick one per conversation.

`provider: openai` is correct for all of them, including Qwen — that field
describes the wire format, not the vendor.

**Why bother switching.** On measured traffic from this project, `qwen3-coder`
costs roughly **a sixth** of `gemini-3.6-flash` for the same work, and it was
the only open-weight model tested that produced correct code on the first
attempt. If your budget is the thing limiting you, moving chat to it is the
largest single change you can make on your own. `documentation/COSTS.md`
Annexure A has the measurements.

Autocomplete is a different matter — keep it on the lite model. It fires
constantly and is usually the majority of the bill by volume.

### Don't set a small `max_tokens` on `gemini-3.6-flash`

Most tools don't set one at all, and the default is fine. If yours does, or if
you're calling the proxy from your own script, give it room — **at least 512**.

`gemini-3.6-flash` is a *thinking* model. It reasons before it answers, and that
reasoning is charged against the same output budget as the reply. Set the budget
too low and it spends the whole allowance thinking, never reaches the answer, and
returns **an empty response with no error** — HTTP 200 and nothing in it.

Measured on this proxy, asking it to reply with a single word:

| `max_tokens` | What you get |
| --- | --- |
| 16 | *(empty)* |
| 32 | *(empty)* |
| 64 | the answer |
| 512 | the answer |

The cutoff isn't a fixed number — a real prompt reasons for longer, so a value
that worked once can still come back empty on a harder question. 512 is a safe
floor; leaving it unset is safer still.

`gemini-3.5-flash-lite` doesn't do this. It answers fine at any size.

---

## IntelliJ IDEA and other JetBrains IDEs

Continue supports JetBrains with the same configuration file.

**1.** `Settings → Plugins → Marketplace`, search `Continue`, install, restart.

**2.** Edit the same `~/.continue/config.yaml` shown above. If you already set it
up for VS Code, you're done — both IDEs read the same file.

**3.** Open the Continue tool window from the right sidebar.

---

## Cline, Roo Code, and similar agents

Any extension with an "OpenAI Compatible" provider works. In its settings:

| Field | Value |
| --- | --- |
| API Provider | OpenAI Compatible |
| Base URL | `https://YOUR-PROXY-URL/v1` |
| API Key | your `sk-...` key |
| Model ID | `gemini-3.6-flash` |

A caution specific to agentic tools: they run multi-step loops that can issue
dozens of requests from one instruction, and a loop that gets stuck can consume
your entire budget in minutes. Watch your spend the first few times you use one.

---

## Checking your budget

You have a spending limit that resets periodically. To see where you stand:

```bash
curl -s https://YOUR-PROXY-URL/user/info \
  -H "Authorization: Bearer sk-YOUR-KEY" | jq '.user_info | {spend, max_budget, budget_duration, budget_reset_at}'
```

```json
{
  "spend": 1.4732,
  "max_budget": 10,
  "budget_duration": "30d",
  "budget_reset_at": "2026-08-15T00:00:00Z"
}
```

`spend` is USD used since the last reset. When it reaches `max_budget`, requests
start failing until the reset date — or until your admin raises the limit.

Use `/user/info`, not `/key/info`. Your budget is attached to *you*, not to the
individual key, so `/key/info` reports `max_budget: null` — which reads as
"unlimited" when it means "look somewhere else". If you rotate your key, your
spend and limit follow you.

No `jq`? Drop the `| jq ...` and read the raw JSON.

### Make it a shortcut

Continue's slash commands are prompt templates — they talk to the model, they
don't run shell — so this can't live in `config.yaml`. Two options that work:

A shell alias, in `~/.zshrc` or `~/.bashrc`:

```bash
alias budget='curl -s https://YOUR-PROXY-URL/user/info \
  -H "Authorization: Bearer sk-YOUR-KEY" | jq ".user_info | {spend, max_budget, budget_reset_at}"'
```

Or a VS Code task, in `.vscode/tasks.json`, which you can bind to a key and run
from the command palette without leaving the editor:

```json
{
  "version": "2.0.0",
  "tasks": [
    {
      "label": "Check AI budget",
      "type": "shell",
      "command": "curl -s https://YOUR-PROXY-URL/user/info -H \"Authorization: Bearer $VIBE_KEY\" | jq '.user_info | {spend, max_budget, budget_reset_at}'",
      "presentation": { "reveal": "always", "panel": "dedicated" },
      "problemMatcher": []
    }
  ]
}
```

Put the key in an environment variable rather than the task file if the repo is
shared — `.vscode/tasks.json` is usually committed.

---

## Keeping your costs down

The numbers below come from a real session on this proxy, not a guess.

**Start a new chat when you change task.** This is by far the biggest lever.
Every turn resends the whole conversation, so a long thread costs *quadratically*
more, not linearly. A measured 47-turn session grew from 1,764 tokens on the
first request to 18,161 on the last, and the last ten turns cost more than the
first thirty combined.

Splitting that same work into shorter threads:

| Threads | Turns each | Tokens | Saving |
| --- | --- | --- | --- |
| 1 | 47 | 468,000 | — |
| 2 | ~23 | 271,000 | 42% |
| 4 | ~11 | 173,000 | 63% |

The dollar saving is smaller than the token saving, because a long thread's
stable prefix gets cached at a tenth of the normal rate and a fresh thread starts
cold. It is still the best lever you have.

**Keep autocomplete on the cheap model.** It fires on almost every pause in
typing, so it is usually the majority of the bill by volume. The `roles:` block
in your config is what decides this. If you only want chat, remove the
autocomplete model entirely and set `"continue.enableTabAutocomplete": false`.

**Be deliberate with `@codebase` and `@folder`.** They pull large snippet sets
into the prefix, and — because context accumulates — inflate *every later turn in
that thread*, not just the one you asked on. `@file` with the file you mean is
much cheaper.

**Close editor tabs you aren't using.** Open files are a default context source.

**Short answers from `gemini-3.6-flash` are not cheap.** It thinks before it
answers, and you are billed for that thinking at the full output rate even
though you never see it. Measured on this proxy: asking it to reply with the
single word `OK` cost **159 output tokens** — one of them the answer, the rest
reasoning. A reply that looks like two characters can cost as much as a
paragraph, so "I only asked it something small" is not a reason to expect a small
charge.

`gemini-3.5-flash-lite` doesn't reason first, and its output rate is roughly 3×
lower. For quick questions, lookups, and reformatting, it is dramatically cheaper
for the same visible answer.

**Ask your admin which model you should be on.** Rates differ by roughly 5× for
input between the flagship and the lite models — and more than that on output
once the thinking above is counted. For routine work the cheaper one is often
indistinguishable, and that single choice outweighs everything else on this list.

None of this matters for one afternoon — that measured session cost $0.43. It
matters because the same habits, across a team, are where a budget actually goes.

---

## When something breaks

**`404 Not Found`** — `apiBase` is missing the `/v1` suffix. This is almost
always the cause.

**`401 Unauthorized`** — the key is wrong, or it's been revoked. Check for a
stray space or a missing `sk-` prefix when you pasted it. If it looks right, ask
your admin whether the key is still active.

**`400` naming a model** — you asked for a model your key can't use. See
"Which models can I use?" below; the list that command prints is the definitive
answer, and anything outside it returns this error.

**An empty reply, with no error** — the request succeeded and came back with
nothing in it. Almost always `max_tokens` set too low on `gemini-3.6-flash`: it
is a thinking model, and it spent the whole output budget reasoning without ever
reaching the answer. Raise `max_tokens` to at least 512, remove it entirely, or
send that request to `gemini-3.5-flash-lite`, which doesn't behave this way.
There is no error to look for — the status is 200 and the content is simply
absent.

**`Budget exceeded` / `429`** — you've hit either your spending cap or your
rate limit. Check with the `/user/info` call above. If it's spend, wait for the
reset or ask for more; if it's rate, you're sending requests faster than the
per-minute allowance, which usually means an agent loop is running hot.

**The first request of the day takes several seconds** — expected. The proxy
scales to zero when idle to save money, so the first request wakes it up.
Subsequent ones are fast. Mention it to your admin if it's disruptive; it's a
one-setting fix on their side that costs a little money.

**Everything hangs, then times out** — usually a cold start colliding with a
short client timeout. Retry once. If it persists, the proxy may be down; tell
your admin.

---

## Good habits

**Autocomplete is where the money goes.** It fires on almost every keystroke
pause. Keeping it on the cheap model is the difference between a budget that
lasts a month and one that lasts a week.

**Smaller context, better answers.** Sending your entire repository as context
costs more *and* usually produces worse results than sending the two files that
actually matter.

**Watch agents.** Autonomous multi-step agents are the fastest way to exhaust a
budget. Give them bounded tasks.

**If your key leaks, say so immediately.** Your admin can revoke it in seconds
and issue you a new one. An unreported leaked key spends your organisation's
money until someone notices.
