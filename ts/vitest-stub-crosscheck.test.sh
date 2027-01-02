#!/usr/bin/env bash
# What: every row of #45's vitest stand-in, run twice on the same fixture repo state — once
#       through the stand-in, once through the real vitest at $VITEST_BIN, both as `run --changed`
#       from the fixture root — requiring the same exit code and output class from each.
#       Where: quality-kit/ts.
# Why:  ts/validate-fast.test.sh certifies the validate:fast script against a stand-in "modelled
#       on vitest 4.1.11", and nothing checked the model (#72): a stand-in that drifts from the
#       real binary keeps that suite green while the script it certifies is wrong. Expectations
#       come from RUNNING the stand-in, extracted from that suite's heredoc, never from a copied
#       table — editing a stand-in row changes what the real binary must match here.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

# Required, never an absence-is-skip (the #40 hole): unset or empty fails, except under the named
# opt-out bin/selftest.sh and the stamped consumer `Kit self-test` step already use. A path that
# is set but not an executable file is a broken toolchain, not an absent one — it fails even then.
if [ -z "${VITEST_BIN:-}" ]; then
  if [ -n "${KIT_SELFTEST_NO_TOOLCHAIN:-}" ]; then
    echo "SKIP vitest stub cross-check: VITEST_BIN is unset and KIT_SELFTEST_NO_TOOLCHAIN opts out"
    exit 0
  fi
  echo "FAIL VITEST_BIN is unset or empty: set it to ci/oxlint-toolchain/node_modules/.bin/vitest (or set KIT_SELFTEST_NO_TOOLCHAIN to opt out)"
  exit 1
fi
if [ ! -f "$VITEST_BIN" ] || [ ! -x "$VITEST_BIN" ]; then
  echo "FAIL VITEST_BIN=$VITEST_BIN is not an executable file"
  exit 1
fi
# Absolute before the cd into each fixture: a relative VITEST_BIN would resolve inside the fixture.
REAL="$(cd "$(dirname "$VITEST_BIN")" && pwd)/$(basename "$VITEST_BIN")"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
# The suite writes only inside $T. The real run gets TMPDIR="$T/tmp" for node's own temp writes,
# and vite puts vitest's cache in node_modules/.vite beside the NEAREST package.json above the
# root: the fixture has none, so without this one the lookup walks up out of $T — a stray
# package.json anywhere above the temp dir would take the write outside it.
mkdir -p "$T/tmp"
printf '{"private": true}\n' > "$T/package.json"

# The stand-in, byte for byte from the quoted heredoc in validate-fast.test.sh.
STUB_START="cat >\"\$T/bin/vitest\" <<'EOF'"
if ! awk -v start="$STUB_START" '$0 == start { on = 1; next } on && $0 == "EOF" { found = 1; exit } on { print }
    END { exit !found }' "$DIR/validate-fast.test.sh" > "$T/stub" 2>/dev/null || [ ! -s "$T/stub" ]; then
  echo "FAIL vitest stub: no \`$STUB_START\` … EOF heredoc in $DIR/validate-fast.test.sh"
  exit 1
fi
chmod +x "$T/stub"

mk_fixture() { # → the #45 fixture repo (src/sum.ts, src/sum.test.ts, .gitignore, README.md), clean; any failed step → rc 1, no path
  local r s; r="$(mktemp -d "$T/fx.XXXXXX")" || return 1
  (cd "$r" && git init -q && git config core.hooksPath /dev/null && mkdir src \
    && printf 'export const sum = (a: number, b: number) => a + b;\n' > src/sum.ts \
    && printf 'import { expect, it } from "vitest";\nimport { sum } from "./sum";\nit("sums", () => expect(sum(1, 2)).toBe(3));\n' > src/sum.test.ts \
    && printf 'node_modules/\n' > .gitignore && printf '# fixture\n' > README.md \
    && git add -A && git -c user.name=t -c user.email=t@t commit -q -m fixture) || return 1
  s="$(git -C "$r" status --porcelain --untracked-files=all)" || return 1
  [ -z "$s" ] || return 1
  echo "$r"
}
fixture() { # $1=var → $1 := mk_fixture; a build failure stops the suite here
  local r
  r=$(mk_fixture) || { echo "FAIL fixture repo was not built"; exit 1; }
  printf -v "$1" '%s' "$r"
}
edit_sum() { printf 'export const two = 2;\n' >> "$1/src/sum.ts"; }
classify() { # $1=combined output → zero-collection | tests-ran | nothing (unclassifiable never matches)
  if grep -qF 'No test files found, exiting with code 0' <<<"$1"; then echo zero-collection
  elif grep -qF '.test.ts' <<<"$1"; then echo tests-ran
  # Real vitest 4.1.11's passing summary names no file (`Test Files  1 passed (1)`), while the
  # stub's canned output always does — so this arm only ever fires on the real side.
  elif grep -qE 'Test Files +[0-9]+ passed' <<<"$1"; then echo tests-ran
  fi
}
indent() { printf '%s\n' "$1" | sed 's/^/    | /'; }
row() { # $1=name $2=repo [VAR=value...]=stand-in knobs → one PASS/FAIL line for the row
  local s_out s_rc r_out r_rc s_cls r_cls
  set +e
  s_out=$(cd "$2" && env -u FAKE_VITEST_ZERO -u FAKE_VITEST_OUT -u FAKE_VITEST_RC -u FAKE_VITEST_BASE VITEST_LOG="$T/stub.log" "${@:3}" "$T/stub" run --changed 2>&1); s_rc=$?
  r_out=$(cd "$2" && env -u FAKE_VITEST_ZERO -u FAKE_VITEST_OUT -u FAKE_VITEST_RC TMPDIR="$T/tmp" "$REAL" run --changed 2>&1); r_rc=$?
  set -e
  s_cls="$(classify "$s_out")"; r_cls="$(classify "$r_out")"
  if [ -n "$s_cls" ] && [ "$s_rc" = "$r_rc" ] && [ "$s_cls" = "$r_cls" ]; then
    ok "$1: real vitest matches the stub (exit $s_rc, $s_cls)"
  else
    bad "$1: real vitest differs from the stub" "stub exit $s_rc ${s_cls:-unclassified}, real exit $r_rc ${r_cls:-unclassified}
  stub output:
$(indent "$s_out")
  real output:
$(indent "$r_out")"
  fi
}

fixture R; row "clean tree" "$R"

fixture R; mkdir -p "$R/node_modules/.cache" && echo x > "$R/node_modules/.cache/x"
if [ -n "$(git -C "$R" status --porcelain --untracked-files=all)" ]; then
  bad "ignored files" "fixture: node_modules/ is not ignored"
else
  row "ignored files" "$R"
fi

fixture R; edit_sum "$R"; row "unstaged edit" "$R"

fixture R; edit_sum "$R"; git -C "$R" add src/sum.ts; row "staged-only edit" "$R"

fixture R; printf 'export const sum = (a: number, b: number) => a - b;\n' > "$R/src/sum.ts"
row "failing test" "$R" FAKE_VITEST_OUT='FAIL src/sum.test.ts' FAKE_VITEST_RC=1

fixture R; echo more >> "$R/README.md"; row "docs-only edit" "$R"

fixture R; printf 'export const unused = 1;\n' > "$R/src/unused.ts"
row "uncovered source edit" "$R" FAKE_VITEST_ZERO=1

fixture R
printf 'import { expect, it } from "vitest";\nimport { sum } from "./sum";\nit("sums again", () => expect(sum(1, 2)).toBe(3));\n' > "$R/src/sum2.test.ts"
row "untracked test file" "$R"

# #80: the stand-in's FAKE_VITEST_BASE knob against the thing it models — a real config whose
# experimental.vcsProvider adds the files committed since a base ref. Committed change, clean tree.
fixture R
cat > "$R/vitest.config.mjs" <<'EOF'
import { execFileSync } from "node:child_process";
const git = (root, args) => execFileSync("git", args, { cwd: root, encoding: "utf8" }).split("\n").filter(Boolean);
export default {
  test: {
    experimental: {
      vcsProvider: {
        findChangedFiles: ({ root }) =>
          Promise.resolve([
            ...git(root, ["diff", "--name-only", "base...HEAD"]),
            ...git(root, ["diff", "--cached", "--name-only"]),
            ...git(root, ["ls-files", "--other", "--modified", "--exclude-standard"]),
          ]),
      },
    },
  },
};
EOF
if (cd "$R" && git add vitest.config.mjs && git -c user.name=t -c user.email=t@t commit -q -m config && git tag base \
    && edit_sum "$R" && git -c user.name=t -c user.email=t@t commit -q -am edit) \
    && [ -z "$(git -C "$R" status --porcelain --untracked-files=all)" ]; then
  row "committed change, clean tree, base-ref config" "$R" FAKE_VITEST_BASE=base
  # The armed control: the same repo state WITHOUT the knob is the stock provider, which the
  # config above must NOT behave like — so the row above is the config's doing, not the fixture's.
  set +e; s_out=$(cd "$R" && env -u FAKE_VITEST_BASE VITEST_LOG="$T/stub.log" "$T/stub" run --changed 2>&1); set -e
  [ "$(classify "$s_out")" = zero-collection ] \
    && ok "committed change, clean tree: the stub without the base-ref knob collects nothing" \
    || bad "committed change, clean tree: the stub without the base-ref knob collects nothing" "$s_out"
else
  bad "committed change, clean tree, base-ref config" "fixture: the committed edit was not built"
fi

# validate:fast's maxWorkers ceiling against the real thing. Vitest merges a --maxWorkers flag over
# the project's config (4.1.12: node/plugins/index.ts, deepMerge(configDefaults, viteConfigTest, options)),
# so passing 2 would lift a configured 1. Two claims, each with its armed control:
#   1. the real merge: `run --inspect` refuses to start unless the resolved maxWorkers is 1, so
#      config 1 + --maxWorkers=2 is refused (the flag wins) while config 1 + no flag starts.
#   2. the probe validate:fast runs, extracted from the canonical JSON and run by real vitest,
#      prints the config's value: 1, 1 from a config that also prints (the script takes the last
#      line; the armed control is the same config read without it), 8, and not 1 when nothing is set.
# VITEST_MAX_WORKERS is the box's own override of every config and flag, so each run unsets it.
PROBE="$(python3 -c "
import json, re, sys
m = re.search(r\"node -e '[^']*' 2>/dev/null\", json.load(open(sys.argv[1]))['validate:fast'])
print(m.group(0) + ' | tail -n 1' if m else '')" "$DIR/package-scripts.node.json")"
[ -n "$PROBE" ] || { echo "FAIL the maxWorkers probe was not found in package-scripts.node.json"; exit 1; }
mk_cfg() { # $1=test-block JS, $2=optional JS run first (config-time output) → a dir with that vitest config, one test and the toolchain's node_modules (no git: a node_modules symlink is not ignored by `node_modules/`)
  local r; r="$(mktemp -d "$T/cfg.XXXXXX")" || return 1
  printf '{"private": true, "type": "module"}\n' > "$r/package.json"
  printf '%s\nexport default { test: { %s } };\n' "${2:-}" "$1" > "$r/vitest.config.mjs"
  mkdir "$r/src" && printf 'import { expect, it } from "vitest";\nit("ok", () => expect(1).toBe(1));\n' > "$r/src/a.test.ts"
  ln -s "$(dirname "$REAL")/.." "$r/node_modules" && echo "$r"
}
in_cfg() { # $1=dir, rest=command → its last 20 output lines, whatever its status
  local d="$1"; shift
  (cd "$d" && unset VITEST_MAX_WORKERS && export TMPDIR="$T/tmp" && "$@" 2>&1 </dev/null | tail -n 20) || true
}
CL="$(mk_cfg 'maxWorkers: 1' 'console.log("loading config");')" && C1="$(mk_cfg 'maxWorkers: 1')" && C8="$(mk_cfg 'maxWorkers: 8')" && C0="$(mk_cfg '')" \
  || { echo "FAIL maxWorkers fixtures were not built"; exit 1; }
refused='cannot use --inspect without'
case "$(in_cfg "$C1" "$REAL" run --inspect --maxWorkers=2)" in
  *"$refused"*) ok "real vitest: --maxWorkers=2 lifts a configured maxWorkers 1 (the flag wins the merge)" ;;
  *) bad "real vitest: --maxWorkers=2 lifts a configured maxWorkers 1 (the flag wins the merge)" "not refused" ;;
esac
case "$(in_cfg "$C1" "$REAL" run --inspect)" in
  *"$refused"*) bad "real vitest: a configured maxWorkers 1 with no flag stays 1" "refused" ;;
  *) ok "real vitest: a configured maxWorkers 1 with no flag stays 1" ;;
esac
for c in "$C1:1:quiet" "$CL:1:logging" "$C8:8:quiet"; do
  IFS=: read -r dir want kind <<<"$c"
  got="$(in_cfg "$dir" sh -c "$PROBE")"
  [ "$got" = "$want" ] && ok "probe: real vitest resolves a $kind config's maxWorkers $want to $want" \
    || bad "probe: real vitest resolves a $kind config's maxWorkers $want to $want" "got '$got'"
done
# The armed control for the logging config: the same probe WITHOUT the script's `tail -n 1` shows the
# config's line on stdout ahead of the value, so the case above passes only because of the tail.
got="$(in_cfg "$CL" sh -c "${PROBE% | tail -n 1}")"
case "$got" in
  *'loading config'*1) ok "probe: a logging config's output reaches stdout ahead of the value without the tail" ;;
  *) bad "probe: a logging config's output reaches stdout ahead of the value without the tail" "got '$got'" ;;
esac
# Forced colours must not reach the value, and a handle the config leaves open must not keep the probe
# alive: `timeout` is shorter than the 30 s deadline, so only the exit after printing passes here.
got="$(in_cfg "$C1" env FORCE_COLOR=1 sh -c "$PROBE")"
[ "$got" = 1 ] && ok "probe: FORCE_COLOR leaves a configured 1 readable" || bad "probe: FORCE_COLOR leaves a configured 1 readable" "got '$got'"
CH="$(mk_cfg 'maxWorkers: 1' 'setInterval(() => {}, 1000);')" || { echo "FAIL the open-handle fixture was not built"; exit 1; }
got="$(in_cfg "$CH" timeout 20 sh -c "$PROBE; echo ended")"
[ "$got" = "1"$'\n'"ended" ] && ok "probe: a config that leaves a timer running does not hang it" \
  || bad "probe: a config that leaves a timer running does not hang it" "got '$got'"
# A config that never finishes loading is ended by the probe's deadline, shortened here from 30 s.
CS="$(mk_cfg '' 'await new Promise(() => setInterval(() => {}, 1000));')" || { echo "FAIL the stalled-config fixture was not built"; exit 1; }
got="$(in_cfg "$CS" timeout 20 sh -c "${PROBE/30000/3000}; echo ended")"
[ "$got" = ended ] && ok "probe: a config that never loads is ended by the deadline, with no value" \
  || bad "probe: a config that never loads is ended by the deadline, with no value" "got '$got'"
# The script's own step, probe to `esac`, with real vitest: what it says on stderr and the flag it picks.
STEP="$(python3 -c "
import json, re, sys
m = re.search(r'w=.*?esac;', json.load(open(sys.argv[1]))['validate:fast'])
print(m.group(0) if m else '')" "$DIR/package-scripts.node.json")"
[ -n "$STEP" ] || { echo "FAIL the worker step was not found in package-scripts.node.json"; exit 1; }
note='validate:fast: could not read maxWorkers from vitest within 30 s, using 2'
CN="$(mk_cfg '' 'console.log(1); await new Promise(() => setInterval(() => {}, 1000));')" || { echo "FAIL the logging stalled-config fixture was not built"; exit 1; }
for c in "$CS:never loads" "$CN:logs 1 and never loads"; do
  IFS=: read -r dir kind <<<"$c"
  got="$(in_cfg "$dir" timeout 20 sh -c "{ ${STEP/30000/3000} } 2>err.txt; echo \"\$@\"")"
  err="$(cat "$dir/err.txt")"
  [ "$got" = --maxWorkers=2 ] && [ "$err" = "$note" ] && ok "worker step: a config that $kind gets one line on stderr and 2 workers" \
    || bad "worker step: a config that $kind gets one line on stderr and 2 workers" "got '$got' stderr '$err'"
done
for c in "$C0:--maxWorkers=2:none" "$C8:--maxWorkers=2:8" "$C1::1"; do
  IFS=: read -r dir want kind <<<"$c"
  got="$(in_cfg "$dir" sh -c "$STEP echo \"\$@\"")"
  [ "$got" = "$want" ] && ok "worker step: configured maxWorkers $kind is silent and passes '$want'" \
    || bad "worker step: configured maxWorkers $kind is silent and passes '$want'" "got '$got'"
done
# Projects: the flag reaches only those that do not extend the root, and real vitest then refuses the
# group (the armed control), so the probe answers 1 and validate:fast passes no flag.
CP="$(mk_cfg 'maxWorkers: 4, projects: [{ extends: true, test: { name: "a" } }, { test: { name: "b" } }]')" \
  || { echo "FAIL the projects fixture was not built"; exit 1; }
case "$(in_cfg "$CP" sh -c '"$1" run --maxWorkers=2 2>&1 | grep "different .maxWorkers."' sh "$REAL")" in
  *"have different 'maxWorkers'"*) ok "real vitest: --maxWorkers=2 breaks projects of mixed inheritance" ;;
  *) bad "real vitest: --maxWorkers=2 breaks projects of mixed inheritance" "not refused" ;;
esac
got="$(in_cfg "$CP" sh -c "$PROBE")"
[ "$got" = 1 ] && ok "probe: a config with projects gets no flag" || bad "probe: a config with projects gets no flag" "got '$got'"
got="$(in_cfg "$C0" sh -c "$PROBE")"
[ "$got" != 1 ] && ok "probe: a config with no maxWorkers is not 1" || bad "probe: a config with no maxWorkers is not 1" "got '$got'"

# The stamped workflow's step for selected unit tests (#186), run as it is with real npm and vitest:
# a Next.js [param] path runs that file, not the one its pattern would match (that one throws).
# The config throws unless npm's script environment is there.
CB="$(mk_cfg '' 'if (process.env.npm_lifecycle_event !== "test:unit" || process.env.npm_package_name !== "sel") throw new Error("not run by npm");')" && mkdir "$CB/src/[id]" "$CB/src/i" && cp "$CB/src/a.test.ts" "$CB/src/[id]/b.test.ts" \
  && printf 'throw new Error("not selected");\n' | tee "$CB/src/i/b.test.ts" > "$CB/src/a.test.ts" \
  && mkdir "$CB/.quality-kit-src" && ln -s "$DIR/../bin" "$CB/.quality-kit-src/bin" \
  && printf '{"name": "sel", "private": true, "type": "module", "scripts": {"test:unit": "vitest run", "validate": "npm run test:unit"}}\n' > "$CB/package.json" \
  && : > "$CB/src/emptied.test.ts" && : > "$CB/src/helper.ts" || { echo "FAIL the bracket fixture was not built"; exit 1; }
for v in npm pnpm; do
  awk '/^      - name: /{on=/Validate with the selected unit tests$/; run=0} run && NF && !/^          /{exit} run{print substr($0, 11)} on && /^        run: \|$/{run=1}' "$DIR/quality.$v.yml" > "$CB/step.sh"
  sel() { printf '%s\0' "$1" > "$CB/list"; in_cfg "$CB" sh -c 'RUNNER_SHA256="$(sha256sum .quality-kit-src/bin/run-validate-parallel.sh | awk "{print \$1}")" NO_COLOR=1 UNIT_MODE=selected UNIT_LIST="$PWD/list" GITHUB_STEP_SUMMARY=/dev/null bash -e step.sh; echo "exit=$?"'; }
  got="$(sel 'src/[id]/b.test.ts')"
  [[ "$got" == *'Test Files  1 passed (1)'*exit=0 ]] && ok "quality.$v.yml with real npm and vitest: a selected [id] path runs that one file" \
    || bad "quality.$v.yml with real npm and vitest: a selected [id] path runs that one file" "got '$got'"
  # Neither has a test: one is collected, so the run fails as it is; the other is not, so all run (3 throw or are empty).
  got="$(sel src/emptied.test.ts)"
  [[ "$got" == *'No test suite found'*'Test Files  1 failed (1)'*exit=1 ]] && ok "quality.$v.yml with real npm and vitest: a selected file emptied of its tests fails" \
    || bad "quality.$v.yml with real npm and vitest: a selected file emptied of its tests fails" "got '$got'"
  # A config that logs, whichever way it has an empty run end: the log line is not a collected file.
  cp "$CB/vitest.config.mjs" "$CB/plain"
  for pass in true false; do
    printf 'console.log("loading config");\nexport default { test: { passWithNoTests: %s } };\n' "$pass" > "$CB/vitest.config.mjs"
    got="$(sel src/helper.ts)"
    [[ "$got" == *' failed | '*' passed (4)'*exit=1 ]] && ok "quality.$v.yml with real npm and vitest: nothing collected runs the full suite with a logging config, passWithNoTests $pass" \
      || bad "quality.$v.yml with real npm and vitest: nothing collected runs the full suite with a logging config, passWithNoTests $pass" "got '$got'"
  done
  mv "$CB/plain" "$CB/vitest.config.mjs"
  got="$(sel src/helper.ts)"
  [[ "$got" == *'Test Files  3 failed | 1 passed (4)'*exit=1 ]] && ok "quality.$v.yml with real npm and vitest: a selected file Vitest does not collect runs the full suite" \
    || bad "quality.$v.yml with real npm and vitest: a selected file Vitest does not collect runs the full suite" "got '$got'"
done

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
