#!/usr/bin/env bash
# What: format the given files by extension (oxfmt for web, ruff for py, gofumpt + goimports for go).
# Where: stamped as .quality/format-changed.sh; called by agent PostToolUse hooks.
# Why:  best-effort convenience — never blocks an edit; validate enforces later.
set -uo pipefail
for f in "$@"; do
  [ -f "$f" ] || continue
  case "$f" in
    *.ts|*.tsx|*.js|*.jsx|*.mjs|*.cjs|*.mts|*.cts|*.json|*.jsonc|*.md|*.css|*.yml|*.yaml)
      npx --no-install oxfmt "$f" >/dev/null 2>&1 || true ;;
    *.py)
      ruff format "$f" >/dev/null 2>&1 || true ;;
    *.go)
      # both or neither: one alone would disagree with `make format`
      if command -v gofumpt >/dev/null 2>&1 && command -v goimports >/dev/null 2>&1; then
        gofumpt -w "$f" >/dev/null 2>&1 || true
        goimports -w "$f" >/dev/null 2>&1 || true
      fi ;;
  esac
done
exit 0
