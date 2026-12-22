#!/usr/bin/env bash
# What: the kit's PINNED oxfmt and oxlint on a changed-file list they ignore entirely: refused
#       without --no-error-on-unmatched-pattern, accepted with it; then validate:fast's own
#       format-check call on a generated file. Where: quality-kit/ts (#164, #167).
# Why:  validate-fast.test.sh shows with stand-ins that the script passes the flag; only the real
#       tools show that they take it and what it does, at the versions pins.json ships.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
KITROOT="$(cd "$DIR/.." && pwd)"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

# CI installs the pinned toolchain and sets both (see oxfmt-clean.test.sh). Unset skips cleanly.
OXFMT="${OXFMT_BIN:-}"
OXLINT="${OXLINT_BIN:-}"
if [ -z "$OXFMT" ] || [ -z "$OXLINT" ] || ! command -v npm >/dev/null 2>&1; then
  echo "SKIP unmatched-pattern check (set OXFMT_BIN and OXLINT_BIN to the pinned toolchain)"
  exit 0
fi

# Absolute before the cd below: both are documented as a relative node_modules/.bin/<tool>.
OXFMT="$(cd "$(dirname "$OXFMT")" && pwd)/$(basename "$OXFMT")"
OXLINT="$(cd "$(dirname "$OXLINT")" && pwd)/$(basename "$OXLINT")"
W="$(mktemp -d)"; trap 'rm -r "$W"' EXIT
cd "$W"
ln -s "$(cd "$(dirname "$OXFMT")/.." && pwd)" node_modules
cp "$DIR/oxfmt.config.ts" .
printf '{"ignorePatterns":["*.gen.ts"]}\n' > .oxlintrc.json
printf 'export const a = {b:1}\n' > help.gen.ts
printf 'export const a = {b:1}\n' > code.ts

expect() { # expect <name> <pass|refuse> <text the output must hold, or ""> <cmd...>
  local name="$1" want="$2" text="$3" r=0 out got=pass; shift 3
  out="$("$@" 2>&1)" || { r=$?; got=refuse; }
  [ "$got" = "$want" ] && grep -qF -- "$text" <<<"$out" && ok "$name" \
    || bad "$name" "exit $r: $(head -c 300 <<<"$out")"
}
# The refusals are what the flag exists for: if a future pin stops refusing, this says so.
F=--no-error-on-unmatched-pattern
expect "pinned oxfmt refuses an all-ignored list without the flag" refuse "at least one target file" "$OXFMT" --check help.gen.ts
expect "pinned oxfmt accepts an all-ignored list with the flag" pass "" "$OXFMT" --check $F help.gen.ts
expect "pinned oxlint refuses an all-ignored list without the flag" refuse "No files found to lint" "$OXLINT" --quiet help.gen.ts
expect "pinned oxlint accepts an all-ignored list with the flag" pass "" "$OXLINT" --quiet $F help.gen.ts

# #167 as it happened (Myceliq/agents): a page is edited and its generated corpus is the only
# changed TS file. The call is the script's own, up to its first `&&`. npm is silent, so that only
# oxfmt can name a file: npm's banner repeats the whole command line.
export npm_config_loglevel=silent
mkdir .quality
cp "$KITROOT/bin/run-changed.sh" .quality/
for p in node nextjs vite; do
  node -e 'const s = require(process.argv[1]), fs = require("fs");
    fs.writeFileSync("package.json", JSON.stringify({ private: true, scripts: s }));
    fs.writeFileSync("call.sh", s["validate:fast"].split(" && ")[0]);' "$DIR/package-scripts.$p.json"
  printf 'help.gen.ts\0' > staged
  expect "$p: a change whose only TS file is generated passes the format check" pass "" env QK_STAGED_FILES="$W/staged" bash call.sh
  printf 'help.gen.ts\0code.ts\0' > staged
  expect "$p: an unformatted file beside it is still refused" refuse "code.ts" env QK_STAGED_FILES="$W/staged" bash call.sh
done

[ "$fail" = 0 ] || { echo FAILURES; exit 1; }
