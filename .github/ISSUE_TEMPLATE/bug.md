---
name: Bug
about: Something in vibe-proxy doesn't work as documented
title: ''
labels: ['type:bug']
assignees: ''
---

<!--
Before filing: if the proxy returns a 404 on a model name, check the model ID
and vertex_location first — that accounts for most reports. See
documentation/ADMIN.md#verifying-your-model-ids.

Never paste a master key, a developer key, or a database URL into an issue.
Redact them.
-->

## What happened

<!-- Include error output verbatim, redacted. -->

```
<error output>
```

## What you expected

## Reproduction

- Deployed with: <!-- ./setup.sh, or terraform apply directly -->
- `database_mode`: <!-- external / cloudsql / none -->
- `cloud_provider`: <!-- gcp -->
- Models configured:
- Command or IDE action that triggered it:

```bash
# e.g.
./scripts/vibe-admin.sh user add someone@example.com
```

## Environment

- terraform: <!-- terraform version -->
- google provider: <!-- from .terraform.lock.hcl -->
- `litellm_image`: <!-- the tag you deployed -->
- OS:

## Cloud Run logs

<!-- Often decisive, especially for startup failures. Redact anything sensitive. -->

```bash
gcloud run services logs read vibe-proxy --region=<region> --limit=100
```

```
<logs>
```

## Root cause / proposed fix

<!-- Optional. Skip if you haven't dug in. -->
