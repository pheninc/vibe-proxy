#!/usr/bin/env bash
#
# check-links.sh — verify that relative Markdown links point at files that exist.
#
# Catches the common documentation failure of referencing a file that was
# renamed or never written. External URLs are not fetched.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

fail=0

while IFS= read -r file; do
  dir="$(dirname "$file")"

  # Extract the target of every [text](target), dropping any #anchor.
  while IFS= read -r link; do
    [[ -n "$link" ]] || continue
    case "$link" in
      http://*|https://*|mailto:*|'#'*) continue ;;
    esac

    target="${link%%#*}"
    [[ -n "$target" ]] || continue

    if [[ ! -e "$dir/$target" && ! -e "$target" ]]; then
      printf 'broken link in %s -> %s\n' "$file" "$link" >&2
      fail=1
    fi
  done < <(grep -oE '\]\([^)]+\)' "$file" | sed -E 's/^\]\(//; s/\)$//')
done < <(find . -name '*.md' -not -path './.git/*')

if [[ "$fail" -ne 0 ]]; then
  printf '\nDocumentation links are broken.\n' >&2
  exit 1
fi

printf 'All relative documentation links resolve.\n'
