# shellcheck shell=bash
# What: the stamped fixture repos and the ok/bad/run helpers check-drift.sh's suites share. Sourced,
#       never run, never stamped.
# Where: quality-kit/bin; used by check-drift.test.sh and check-drift-test-files.test.sh.
# Why:  the two suites are one body of cases, split so that neither is most of a self-test run.
# Cleared for the WHOLE of each suite, not per-test — the same reasoning loc-budget.test.sh records
# for its own copy of this line (#15). `check-drift.sh` now skips the suppression budget
# under `FACTORY_GATE=1` (#35), and the kit self-test (#22) can run this suite inside the
# gate container, which injects exactly that. Inherited, it would turn "new suppression over
# budget caught" into a silent pass — a bypass test that stops testing the bypass. The two
# tests that WANT gate mode set the flag on their own command line, so clearing it here
# cannot mask what they measure.
unset FACTORY_GATE
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
KITROOT="$(cd "$DIR/.." && pwd)"
CD="$DIR/check-drift.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

make_fresh() { # stamped nextjs fixture repo (carries a "next" dependency so the
          # I2 profile/dependency guard has something real to cross-check, and a
          # package-lock.json because the nextjs floor check reads the version
          # `npm ci` would actually install, not the range package.json declares).
          # $1 overrides the locked next version; the default clears the floor.
          # smoke.test.ts satisfies the "a stamped repo has tests" gate — vitest
          # exits 1 on an empty collection, so without it every case below would
          # carry a second, unrelated DRIFT. Negative cases delete it explicitly.
          # vitest.config.ts bounds the workers (#105) for the same reason.
  local r nv="${1:-16.3.1}"; r="$(mktemp -d)" || return
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf '{"name":"fix","dependencies":{"next":"^%s"},"scripts":{"build":"true"}}' "$nv" > package.json \
    && printf '{"lockfileVersion":3,"packages":{"node_modules/next":{"version":"%s"}}}' "$nv" > package-lock.json \
    && printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > smoke.test.ts \
    && printf 'export default { test: { maxWorkers: 2 } };\n' > vitest.config.ts \
    && printf '{}' > tsconfig.json && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init) || return
  stamp_quiet "$r" || return
  echo "$r"
}
# stamp surfaces baseline-rules.sh's stderr (the dirty-tree warning fires on
# every fixture here), so fixture setup keeps stamp's output and shows it only
# when the stamp itself fails. $2 picks the profile (default nextjs).
stamp_quiet() { local log rc=0; log="$(mktemp)"
  bash "$DIR/stamp.sh" "$1" --profile "${2:-nextjs}" >"$log" 2>&1 || rc=$?
  [ "$rc" = 0 ] || cat "$log" >&2
  rm -f "$log"; return "$rc"; }
make_fresh_node() { # stamped node-profile fixture, otherwise shaped like fresh()
  local r; r="$(mktemp -d)" || return
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf '{"name":"n"}' > package.json && printf '{}' > tsconfig.json \
    && printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > smoke.test.ts \
    && printf 'export default { test: { maxWorkers: 2 } };\n' > vitest.config.ts \
    && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init) || return
  if [ "$#" -gt 0 ]; then printf '%s\n' "$1" > "$r/legacy.go" || return; fi
  stamp_quiet "$r" node || return
  echo "$r"
}
make_fresh_py() { # stamped python-profile fixture with one collected test
  local r; r="$(mktemp -d)" || return
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf 'def test_smoke():\n    assert True\n' > test_smoke.py \
    && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init) || return
  stamp_quiet "$r" python || return
  echo "$r"
}
# Building and stamping a fixture costs about as much as the gate run a case is about (0.35 s each),
# so each distinct fixture (builder and arguments) is built once, and every case gets a copy of its
# own to break. No fixture names its own path, except in ruff's cache, which ruff keys by path and so
# ignores in a copy; cp -a keeps the modes and the .git. A case about what stamp.sh writes calls the
# make_ builder itself.
# Every step here and in the builders is checked: errexit does not reach into $(...), so without that
# a half-made fixture's path would come back as if it were whole. The callers assign the path on a
# line of its own (R="$(fresh)"), where a failure ends the suite.
TEMPLATES="$(mktemp -d)"
copy_of() { # copy_of <builder> [args] — prints the path of a private copy of that fixture
  local key r; key="$(printf '%s|' "$@")"; key="$TEMPLATES/${key//\//%}"
  if [ ! -d "$key" ]; then
    r="$("$@")" || { echo "FAIL fixture: $* could not be built" >&2; return 1; }
    mv "$r" "$key" || { echo "FAIL fixture: $* could not be kept" >&2; return 1; }
  fi
  { r="$(mktemp -d)" && cp -a "$key/." "$r/"; } || { echo "FAIL fixture: $* could not be copied" >&2; return 1; }
  echo "$r"
}
fresh()      { copy_of make_fresh "$@"; }
fresh_node() { copy_of make_fresh_node "$@"; }
fresh_py()   { copy_of make_fresh_py "$@"; }
run() { KIT_DIR="$KITROOT" bash "$CD" "$1" 2>&1; }
