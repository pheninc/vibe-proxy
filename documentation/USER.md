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

Your key has a spending limit that resets periodically. To see where you stand:

```bash
curl -s https://YOUR-PROXY-URL/key/info \
  -H "Authorization: Bearer sk-YOUR-KEY" | jq '.info | {spend, max_budget, budget_reset_at}'
```

```json
{
  "spend": 1.4732,
  "max_budget": 10,
  "budget_reset_at": "2026-08-15T00:00:00Z"
}
```

`spend` is USD used since the last reset. When it reaches `max_budget`, requests
start failing until the reset date — or until your admin raises the limit.

No `jq`? Drop the `| jq ...` and read the raw JSON.

---

## When something breaks

**`404 Not Found`** — `apiBase` is missing the `/v1` suffix. This is almost
always the cause.

**`401 Unauthorized`** — the key is wrong, or it's been revoked. Check for a
stray space or a missing `sk-` prefix when you pasted it. If it looks right, ask
your admin whether the key is still active.

**`400` naming a model** — you asked for a model the proxy doesn't serve, or one
your key isn't allowed to use. Your admin can tell you which models your key
covers. To see what the proxy offers:

```bash
curl -s https://YOUR-PROXY-URL/v1/models \
  -H "Authorization: Bearer sk-YOUR-KEY" | jq '.data[].id'
```

**`Budget exceeded` / `429`** — you've hit either your spending cap or your
rate limit. Check with the `/key/info` call above. If it's spend, wait for the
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
