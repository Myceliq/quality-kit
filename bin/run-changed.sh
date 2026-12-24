#!/usr/bin/env bash
# What: run `npm run <npm-script> -- [arg...] <file...>` once on the changed TS/JS files only;
#       no changed file, no npm call. Usage: run-changed.sh <npm-script> [arg...]
# Where: quality-kit/bin; stamped as .quality/run-changed.sh; validate:fast runs format:check and
#        lint through it.
# Why:  a whole-repo format and type-aware lint on every turn and commit is most of validate:fast's
#       cost (#154). Full `validate` and CI's `check-drift.sh --ratchet` stay the gate of record for
#       anything this selection misses. A list that cannot be computed is never "nothing changed":
#       it falls back to the whole repo.
set -uo pipefail
[ $# -ge 1 ] || { echo "usage: run-changed.sh <npm-script> [arg...]" >&2; exit 64; }
script="$1"; shift

full() { # $1=reason, then the args → whole-repo run, npm's exit status
  echo "run-changed: cannot list changed files ($1) — running $script on the whole repo" >&2
  shift
  npm run "$script" -- "$@"
  exit $?
}

# The pre-commit hook's staged list (hooks/git-pre-commit) when set; otherwise staged, unstaged
# and untracked changes against HEAD. --relative keeps diff paths relative to the current
# directory, as ls-files' already are.
list="$(mktemp)" || full "mktemp failed" "$@"
trap 'rm -f "$list"' EXIT
if [ -n "${QK_STAGED_FILES:-}" ]; then
  { [ -f "$QK_STAGED_FILES" ] && [ -r "$QK_STAGED_FILES" ] && cat "$QK_STAGED_FILES" >"$list"; } \
    || full "the staged list '$QK_STAGED_FILES' is missing or unreadable" "$@"
else
  { git diff --name-only --relative -z --diff-filter=ACMRT HEAD && git ls-files --others --exclude-standard -z; } >"$list" \
    || full "git failed" "$@"
fi
# Each file once, whatever its source listed. LC_ALL=C: a locale collation can rank two distinct
# paths equal, and -u would then drop one.
LC_ALL=C sort -zu -o "$list" "$list" || full "sort failed" "$@"

files=()
while IFS= read -r -d '' p || [ -n "$p" ]; do
  case "$p" in *.ts|*.tsx|*.js|*.jsx|*.mjs|*.cjs|*.mts|*.cts) ;; *) continue ;; esac
  [ -f "$p" ] && files+=("$p")
done <"$list"

if [ "${#files[@]}" -eq 0 ]; then
  echo "$script: no changed TS/JS files — skipping"
  exit 0
fi
npm run "$script" -- "$@" "${files[@]}"; rc=$?
[ "$rc" = 0 ] || exit "$rc"
# validate:fast tells both tools to accept a list with no file of theirs in it: one their own
# config excludes (#164, #167). They would accept a file that went away meanwhile just the same.
for p in "${files[@]}"; do
  [ -f "$p" ] || { echo "run-changed: $p went away while $script ran, so it may not have been checked — run it again" >&2; exit 1; }
done
