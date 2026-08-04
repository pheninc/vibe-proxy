#!/usr/bin/env bash
#
# check-internal-refs.sh — fail the build if internal references reach this
# public repository.
#
# Public git history is a one-way door. This repo follows an upstream template's
# conventions and may sync from it, and `sync.sh pull` copies files with `cp`,
# which no editor hook can see. Without this check, a routine pull months from
# now could land internal content in a public repo with nobody reading the diff.
#
# Note that this script is excluded from its own scan — it necessarily contains
# the patterns it looks for. Its prose is therefore unguarded. Keep names out.
#
# Two independent layers:
#
#   1. Structural patterns, committed below. These describe the *shape* of a
#      real deployment identifier — a project number, a billing account, a
#      generated Cloud Run hostname, a private IP — so they disclose nothing by
#      living here, and they run for every contributor, forks included.
#
#   2. A literal name list, loaded at run time and never committed. Sibling
#      project names and retired codenames are precisely what this repo must not
#      publish, so writing them into a tracked file would perform the disclosure
#      this check exists to prevent. See CONTRIBUTING.md for where to put it.
#
# Only tracked files are scanned; binary files are skipped.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

# A line carrying this marker is exempt. For the rare doc that has to show a
# realistic-looking identifier. Use it sparingly and never on a real one.
ALLOW_MARKER='internal-refs-allow'

# This script necessarily contains the patterns it searches for.
EXCLUDES=(':(exclude)scripts/check-internal-refs.sh')

fail=0

# scan <label> <ere> [placeholder-filter-ere]
#
# The optional third argument drops lines that matched the shape but are
# obviously documentation placeholders.
scan() {
  local label="$1" pattern="$2" placeholders="${3:-}"
  local hits

  hits="$(git grep -I -n -E -e "$pattern" -- . "${EXCLUDES[@]}" || true)"
  [[ -n "$hits" ]] || return 0

  hits="$(printf '%s\n' "$hits" | grep -vF "$ALLOW_MARKER" || true)"
  if [[ -n "$placeholders" ]]; then
    hits="$(printf '%s\n' "$hits" | grep -vE "$placeholders" || true)"
  fi
  [[ -n "$hits" ]] || return 0

  printf '\n%s:\n' "$label" >&2
  printf '%s\n' "$hits" | sed 's/^/  /' >&2
  fail=1
}

# --- Layer 1: structural patterns -------------------------------------------

# A GCP project number is 12 digits. The boundaries keep it from matching
# digits inside a provider lock-file hash.
scan 'GCP project number' \
  '(^|[^0-9A-Za-z_])[0-9]{12}([^0-9A-Za-z_]|$)'

# Billing account IDs are three uppercase hex groups of six.
scan 'billing account ID' \
  '(^|[^0-9A-Za-z-])[0-9A-Fa-f]{6}-[0-9A-Fa-f]{6}-[0-9A-Fa-f]{6}([^0-9A-Za-z-]|$)'

# Cloud Run generates a 10-character hash into the hostname. Shorter middle
# segments are how the docs write their placeholders.
scan 'deployed Cloud Run hostname' \
  '[a-z0-9][a-z0-9-]*-[a-z0-9]{9,}-[a-z]{2}\.a\.run\.app'

# RFC1918 host addresses. CIDR ranges are configuration, not a leak, so a
# trailing / disqualifies the match.
scan 'private IP address' \
  '(^|[^0-9.])(10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}|192\.168\.[0-9]{1,3}\.[0-9]{1,3}|172\.(1[6-9]|2[0-9]|3[01])\.[0-9]{1,3}\.[0-9]{1,3})([^0-9./]|$)'

# A concrete project ID in a GCP context. Real IDs are lowercase; every
# placeholder in this repo is uppercase or an interpolation, so requiring a
# lowercase first character does most of the work.
scan 'concrete GCP project ID' \
  '(projects/|--project[= ]|gcloud config set project )[a-z][a-z0-9-]{5,}|[a-z][a-z0-9-]{5,}\.iam\.gserviceaccount\.com' \
  'your|example|sample|placeholder|my-project|acme'

# Anything addressable that is not a documentation address.
scan 'real email address' \
  '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' \
  '@example\.(com|org|net)|@users\.noreply\.github\.com'

# Files here are authored in this repo, so none of them is managed by
# `sync.sh pull`. A frontmatter directive means a file arrived from the private
# template — along with whatever else that file carries.
scan 'template-sync directive (this repo authors its own files)' \
  '^[[:space:]]*template-sync:[[:space:]]*[^[:space:]]'

# --- Layer 2: the literal name list -----------------------------------------

names_file=''
names_source=''

if [[ -n "${INTERNAL_NAMES_FILE:-}" ]]; then
  if [[ ! -r "$INTERNAL_NAMES_FILE" ]]; then
    printf 'INTERNAL_NAMES_FILE is set to %s, which cannot be read.\n' \
      "$INTERNAL_NAMES_FILE" >&2
    exit 2
  fi
  names_file="$INTERNAL_NAMES_FILE"
  names_source="INTERNAL_NAMES_FILE=$INTERNAL_NAMES_FILE"
elif [[ -r "$REPO_ROOT/.internal-names" ]]; then
  names_file="$REPO_ROOT/.internal-names"
  names_source='.internal-names'
elif [[ -n "${INTERNAL_NAMES:-}" ]]; then
  names_file="$(mktemp)"
  trap 'rm -f "$names_file"' EXIT
  printf '%s\n' "${INTERNAL_NAMES//,/$'\n'}" >"$names_file"
  names_source='INTERNAL_NAMES environment variable'
fi

names_checked=0

if [[ -n "$names_file" ]]; then
  while IFS= read -r name || [[ -n "$name" ]]; do
    name="${name%%#*}"
    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"
    [[ -n "$name" ]] || continue

    names_checked=$((names_checked + 1))

    hits="$(git grep -I -n -i -F -e "$name" -- . "${EXCLUDES[@]}" || true)"
    hits="$(printf '%s\n' "$hits" | grep -vF "$ALLOW_MARKER" || true)"
    [[ -n "$hits" ]] || continue

    printf '\ninternal name "%s":\n' "$name" >&2
    printf '%s\n' "$hits" | sed 's/^/  /' >&2
    fail=1
  done <"$names_file"
fi

# --- Result ------------------------------------------------------------------

if [[ "$fail" -ne 0 ]]; then
  cat >&2 <<'EOF'

Internal references found in tracked files.

This repository is public. Remove the reference rather than rewording it — if
it has already been pushed, say so on the issue, because history is the part
that matters. If the match is a false positive, see the guard section in
CONTRIBUTING.md.
EOF
  exit 1
fi

if [[ -z "$names_file" ]]; then
  cat >&2 <<'EOF'
WARNING: no internal-name list was loaded, so only the structural patterns ran.

Sibling project names and codenames were NOT checked. This is expected on a
fork. If you are a maintainer, see CONTRIBUTING.md.
EOF
  printf 'Structural patterns clean; name list not loaded.\n'
  exit 0
fi

printf 'No internal references found (structural patterns + %d names from %s).\n' \
  "$names_checked" "$names_source"
