#!/usr/bin/env bash
# What: the kit's PINNED oxfmt and oxlint, run on a changed-file list whose only TS file both
#       tools ignore: without --no-error-on-unmatched-pattern each refuses the call, with it
#       each exits 0. Where: quality-kit/ts (#164).
# Why:  validate:fast passes that flag on its selected-file format-check and lint so a commit
#       touching only ignored files (a re-stamp's own configs) is not refused.
#       validate-fast.test.sh proves the script passes the flag with stand-ins; only the real
#       tools prove the flag is accepted and does what it says, at the versions pins.json ships.
set -euo pipefail
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

# CI installs the pinned toolchain and sets both (see oxfmt-clean.test.sh). Unset skips cleanly.
OXFMT="${OXFMT_BIN:-}"
OXLINT="${OXLINT_BIN:-}"
if [ -z "$OXFMT" ] || [ -z "$OXLINT" ] || ! command -v node >/dev/null 2>&1; then
  echo "SKIP unmatched-pattern check (set OXFMT_BIN and OXLINT_BIN to the pinned toolchain)"
  exit 0
fi

W="$(mktemp -d)"; trap 'rm -rf "$W"' EXIT
printf '{"ignorePatterns":["ignored.ts"]}\n' > "$W/.oxlintrc.json"
printf '{"ignorePatterns":["ignored.ts"]}\n' > "$W/.oxfmtrc.json"
printf 'export const a = 1;\n' > "$W/ignored.ts"

rc() { # rc <cmd...> → its exit status, run in the fixture
  local r=0; (cd "$W" && "$@") >/dev/null 2>&1 || r=$?; echo "$r"
}

# The refusal the flag exists for: if a future pin stops refusing, this says so.
r="$(rc "$OXFMT" --check ignored.ts)"
[ "$r" != 0 ] && ok "pinned oxfmt refuses an all-ignored list without the flag (exit $r)" \
  || bad "pinned oxfmt refuses an all-ignored list without the flag" "exit $r"
r="$(rc "$OXLINT" --quiet ignored.ts)"
[ "$r" != 0 ] && ok "pinned oxlint refuses an all-ignored list without the flag (exit $r)" \
  || bad "pinned oxlint refuses an all-ignored list without the flag" "exit $r"

r="$(rc "$OXFMT" --check --no-error-on-unmatched-pattern ignored.ts)"
[ "$r" = 0 ] && ok "pinned oxfmt accepts an all-ignored list with --no-error-on-unmatched-pattern" \
  || bad "pinned oxfmt accepts an all-ignored list with --no-error-on-unmatched-pattern" "exit $r"
r="$(rc "$OXLINT" --quiet --no-error-on-unmatched-pattern ignored.ts)"
[ "$r" = 0 ] && ok "pinned oxlint accepts an all-ignored list with --no-error-on-unmatched-pattern" \
  || bad "pinned oxlint accepts an all-ignored list with --no-error-on-unmatched-pattern" "exit $r"

[ "$fail" = 0 ] || { echo FAILURES; exit 1; }
