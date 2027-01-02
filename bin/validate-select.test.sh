#!/usr/bin/env bash
# What: behavior tests for the stamped Validate step's unit-test selection. Where: quality-kit/bin.
# Why:  on pull requests and merge-queue runs that step narrows the unit tests to
#       `vitest run --changed <base>`. A selection that runs too few tests is a
#       silent hole in the gate, so every fail-closed path is run here against the
#       stamped workflow itself, with bash, git and python3 only: the tools are stubs.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
S="$DIR/stamp.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
gitc() { git -c user.name=t -c user.email=t@t.local "$@"; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# Stub npm and pnpm: `run <script> [--if-present] [-- <args>]` runs that package.json
# script with sh -c (or --script-shell), node_modules/.bin on PATH, the args appended the way npm
# does, with npm_lifecycle_event set and the script's pre and post hooks around it. An install
# (`ci`, `install`) lays out the one package a selector imports and the workspace link, and runs
# the repo's postinstall unless told not to.
mkdir -p "$TMP/pm-bin"
cat > "$TMP/pm-bin/npm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = ci ] || [ "${1:-}" = install ]; then
  mkdir -p node_modules/pkg && echo '{"name":"pkg","type":"module","main":"i.js"}' > node_modules/pkg/package.json
  echo 'export const second = "src/c.test.ts";' > node_modules/pkg/i.js
  ln -sfn ../packages/ws node_modules/ws
  [[ " $* " == *" --ignore-scripts "* ]] || [ ! -f scripts/postinstall.sh ] || bash scripts/postinstall.sh
  exit 0
fi
shell=sh hooks=1
while [[ "${2:-}" == --* ]]; do
  case "$2" in --script-shell=*) shell="${2#*=}" ;; --ignore-scripts) hooks=0 ;; --silent) ;; *) echo "stub: unknown $2" >&2; exit 2 ;; esac
  set -- "$1" "${@:3}"
done
[ "${1:-}" = run ] || { echo "stub $(basename "$0"): only 'run' is stubbed, got: $*" >&2; exit 2; }
script="$2"; shift 2
if_present=0
[ "${1:-}" != --if-present ] || { if_present=1; shift; }
[ "${1:-}" != -- ] || shift
body="$(python3 -c 'import json,sys; print(json.load(open("package.json")).get("scripts", {}).get(sys.argv[1], ""))' "$script")"
if [ -z "$body" ]; then
  [ "$if_present" = 0 ] || exit 0
  echo "stub $(basename "$0"): no script $script" >&2; exit 1
fi
export PATH="$PWD/node_modules/.bin:$PATH"
[ "$#" = 0 ] || body="$body $*" # npm quotes some characters, but not [ or ]
hook() { python3 -c 'import json,sys; print(json.load(open("package.json")).get("scripts", {}).get(sys.argv[1], ""))' "$1"; }
for s in "pre$script" "$script" "post$script"; do
  if [ "$s" = "$script" ]; then b="$body"; else b="$(hook "$s")"; [ "$hooks" = 1 ] && [ -n "$b" ] || continue; fi
  npm_lifecycle_event="$s" "$shell" -c "$b"
done
EOF
cp "$TMP/pm-bin/npm" "$TMP/pm-bin/pnpm"
chmod +x "$TMP/pm-bin/npm" "$TMP/pm-bin/pnpm"

# One stamped origin per variant, committed as B; each scenario copies one.
template() { # template <dir> <npm|pnpm> <profile>
  mkdir -p "$1/src"
  (cd "$1" && git init -q && git config core.hooksPath /dev/null \
    && printf '{"name":"fix","scripts":{"build":"next build"}}' > package.json \
    && printf '{}' > tsconfig.json \
    && if [ "$2" = pnpm ]; then printf "lockfileVersion: '9.0'\n" > pnpm-lock.yaml; else printf '{"lockfileVersion":3}\n' > package-lock.json; fi \
    && printf 'export const a = 1;\n' > src/a.ts \
    && mkdir -p test/fixtures && printf 'export const rows = [1, 2, 3];\n' > test/fixtures/rows.ts \
    && bash "$S" "$1" --profile "$3" && git add -A && gitc commit -q -m B) >"$TMP/stamp.log" 2>&1
}
for t in npm:nextjs pnpm:nextjs npm:node; do
  template "$TMP/tpl-${t%:*}-${t#*:}" "${t%:*}" "${t#*:}" \
    || { echo "FAIL fixture template $t: $(cat "$TMP/stamp.log")"; echo FAILURES; exit 1; }
done

change() { # change <path>: a JSON file gains a harmless key, anything else a line; created if missing
  # change <from:to>: a pure rename
  case "$1" in *:*) mkdir -p "$(dirname "${1#*:}")"; git mv "${1%%:*}" "${1#*:}"; return ;; esac
  mkdir -p "$(dirname "$1")"
  case "$1" in
    *.json) if [ -f "$1" ]; then
              python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["description"]="x"; json.dump(d, open(p, "w"))' "$1"
            else printf '{"description":"x"}\n' > "$1"; fi ;;
    *) printf '// changed\n' >> "$1" ;;
  esac
}

mk_stubs() { # mk_stubs <W> <log> <failing tool|-> <vitest mode: ok|nofiles|failchanged|failfull|noselected|passnone|passnolist|failphrase|failnolist|failselected>
  local bin="$1/node_modules/.bin" t rc
  mkdir -p "$bin"
  for t in oxfmt oxlint tsc next; do
    rc=0; [ "$t" != "$3" ] || rc=1
    if [ "$t" = next ]; then
      printf '#!/usr/bin/env bash\necho "%s $*" >> "%s"\nexit %s\n' "$t" "$2" "$rc" > "$bin/$t"
    else
      cat > "$bin/$t" <<EOF
#!/usr/bin/env bash
if [ -n "\${SYNC_DIR:-}" ]; then
  touch "\$SYNC_DIR/$t.started"
  synced=0
  for _ in \$(seq 1 100); do
    if [ -f "\$SYNC_DIR/oxfmt.started" ] && [ -f "\$SYNC_DIR/oxlint.started" ] \\
      && [ -f "\$SYNC_DIR/tsc.started" ] && [ -f "\$SYNC_DIR/vitest.started" ]; then
      synced=1; break
    fi
    sleep 0.05
  done
  [ "\$synced" = 1 ] || { echo "sync timeout: $t" >&2; exit 1; }
fi
echo "$t \$*" >> "$2"
exit $rc
EOF
    fi
  done
  cat > "$bin/vitest" <<EOF
#!/usr/bin/env bash
# lists the files it would collect and runs none, so it is no line of the log
case "\$*" in "list --filesOnly"*)
  echo 'loading config'
  case "$4" in *nolist) exit 1 ;; noselected | passnone) files='[]' ;; *) files='[{"file": "x"}]' ;; esac
  out="\${@: -1}"; echo "\$files" > "\${out#--json=}"; exit 0 ;;
esac
if [ -n "\${SYNC_DIR:-}" ]; then
  touch "\$SYNC_DIR/vitest.started"
  synced=0
  for _ in \$(seq 1 100); do
    if [ -f "\$SYNC_DIR/oxfmt.started" ] && [ -f "\$SYNC_DIR/oxlint.started" ] \\
      && [ -f "\$SYNC_DIR/tsc.started" ] && [ -f "\$SYNC_DIR/vitest.started" ]; then
      synced=1; break
    fi
    sleep 0.05
  done
  [ "\$synced" = 1 ] || { echo "sync timeout: vitest" >&2; exit 1; }
fi
echo "vitest \$*" >> "$2"
case "$4:\$*" in
  nofiles:*--changed*) echo 'No test files found, exiting with code 0' ;;
  failchanged:*--changed*) exit 1 ;;
  failfull:run) exit 1 ;;
  passnone:*.test.ts* | passnolist:*.test.ts*) echo 'No test files found, exiting with code 0' ;;
  noselected:*.test.ts*) echo 'No test files found, exiting with code 1'; exit 1 ;;
  failphrase:*.test.ts* | failnolist:*.test.ts*) echo 'a test printed: No test files found, exiting with code 1'; exit 1 ;;
  failselected:*.test.ts*) exit 1 ;;
esac
exit 0
EOF
  chmod +x "$bin"/*
}

# fixture <npm|pnpm> <profile> <vitest mode> <failing tool|-> <path>... — sets O (origin),
# B (its base commit), W (a depth-1 clone at H, the child of B changing <path>...) and LOG.
fixture() {
  local tpl="$TMP/tpl-$1-$2" mode="$3" failing="$4" f; shift 4
  O="$(mktemp -d "$TMP/o.XXXXXX")"; W="$O.w"; LOG="$O.log"
  cp -a "$tpl/." "$O/"
  (
    cd "$O"
    for f in "$@"; do change "$f"; done
    git add -A
    gitc commit -q -m H
  )
  # GitHub serves any reachable sha, which is what the step fetches the base by
  git -C "$O" config uploadpack.allowReachableSHA1InWant true
  B="$(git -C "$O" rev-parse HEAD~1)"
  git clone -q --depth=1 "file://$O" "$W"
  mkdir -p "$W/.quality-kit-src/bin"
  cp "$DIR/run-validate-parallel.sh" "$W/.quality-kit-src/bin/run-validate-parallel.sh"
  mk_stubs "$W" "$LOG" "$failing" "$mode"
}

step_part() { # step_part <workflow> <key> [step name, default Validate]: that key of the step;
  # a block (run is dedented) prints its lines, a scalar key its value
  python3 - "$1" "$2" "${3:-Validate}" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
indent = lambda l: len(l) - len(l.lstrip(" "))
step = []
for l in lines[lines.index("      - name: " + sys.argv[3]) + 1:]:
    if l.strip() and indent(l) <= 6:
        break
    step.append(l)
head = "        " + sys.argv[2] + ":"
start = next(i for i, l in enumerate(step) if l == head or l.startswith(head + " "))
scalar = step[start][len(head):].strip()
if scalar and scalar != "|":
    print(scalar)
    sys.exit()
start += 1
body = []
for l in step[start:]:
    if l.strip() and indent(l) <= 8:
        break
    body.append(l)
while body and not body[-1].strip():
    body.pop()
print("\n".join(l[10:] if sys.argv[2] == "run" else l for l in body))
PY
}

step_table() { # step_table <workflow>: one "<step>\t<if:>" line per step, in order; a step
  # is its name, or its uses (actions/setup-node@... reads setup-node); no if: prints empty
  python3 - "$1" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
rows = []
for l in lines:
    if l.startswith("      - name: ") or l.startswith("      - uses: "):
        ident = l[len("      - name: "):]
        if ident.startswith("actions/setup-node@"):
            ident = "setup-node"
        elif l.startswith("      - uses: "):
            ident = ident.split(" #")[0]
        rows.append([ident, ""])
    elif rows and l.startswith("        if: "):
        rows[-1][1] = l[len("        if: "):]
    elif rows and l.startswith("        name: "):
        rows[-1][0] = l[len("        name: "):]
print("\n".join(f"{a}\t{b}" for a, b in rows))
PY
}

run_step() { # run_step <script> <EVENT_NAME> <BASE_SHA> — sets RC
  local sha probe
  if [ -n "${OVERRIDE_RUNNER_SHA256+set}" ]; then
    sha="$OVERRIDE_RUNNER_SHA256"
  else
    # Produce RUNNER_SHA256 via the real Kit self-test step script in an isolated HOME/dir
    # with a no-op selftest.sh so the producer contract is exercised without running all suites.
    probe="$TMP/kit-sha-probe"
    rm -rf "$probe"
    mkdir -p "$probe/.quality-kit-src/bin" "$probe/home"
    cp "$W/.quality-kit-src/bin/run-validate-parallel.sh" "$probe/.quality-kit-src/bin/run-validate-parallel.sh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$probe/.quality-kit-src/bin/selftest.sh"
    : > "$probe/gh-out"
    step_part "$W/.github/workflows/quality.yml" run 'Kit self-test' > "$probe/kit-selftest.sh"
    (cd "$probe" && HOME="$probe/home" GITHUB_OUTPUT="$probe/gh-out" bash -e "$probe/kit-selftest.sh") >/dev/null 2>&1
    sha="$(sed -n 's/^runner_sha256=//p' "$probe/gh-out")"
    [ -n "$sha" ] || { echo "FAIL run_step: Kit self-test emitted empty runner_sha256" >&2; RC=99; return 0; }
  fi
  RC=0
  (cd "$W" && EVENT_NAME="$2" BASE_SHA="$3" RUNNER_SHA256="$sha" PATH="$TMP/pm-bin:$PATH" bash -e "$1") >"$TMP/step.out" 2>&1 || RC=$?
}
step() { # step <EVENT_NAME> <BASE_SHA>: runs the Validate step of W's stamped workflow
  step_part "$W/.github/workflows/quality.yml" run > "$TMP/step.sh"
  run_step "$TMP/step.sh" "$1" "$2"
}
vitest_lines() { grep '^vitest' "$LOG" 2>/dev/null || true; }
check() { # check <name> <zero|nonzero> <expected vitest lines>
  local got rc_ok=1
  got="$(vitest_lines)"
  case "$2" in
    zero) [ "$RC" = 0 ] || rc_ok=0 ;;
    nonzero) [ "$RC" != 0 ] || rc_ok=0 ;;
  esac
  if [ "$rc_ok" = 1 ] && [ "$got" = "$3" ]; then
    ok "$1"
  else
    bad "$1" "rc=$RC vitest lines: [$got] log: [$(cat "$LOG" 2>/dev/null || true)] output: $(cat "$TMP/step.out")"
  fi
}
log_is() { # log_is <name> <expected whole log>
  local got; got="$(cat "$LOG" 2>/dev/null || true)"
  [ "$RC" = 0 ] && [ "$got" = "$2" ] && ok "$1" || bad "$1" "rc=$RC log: [$got] output: $(cat "$TMP/step.out")"
}
log_parallel_is() { # log_parallel_is <name> <expected lines>: exact multiset, and next build strictly last after Wave 1
  local got want_sorted got_sorted build_ln wave1_max
  got="$(cat "$LOG" 2>/dev/null || true)"
  got_sorted="$(printf '%s\n' "$got" | LC_ALL=C sort)"
  want_sorted="$(printf '%s\n' "$2" | LC_ALL=C sort)"
  build_ln="$(grep -n '^next build$' <<<"$got" | head -n1 | cut -d: -f1 || true)"
  wave1_max="$(grep -nE '^(oxfmt|oxlint|tsc|vitest) ' <<<"$got" | tail -n1 | cut -d: -f1 || true)"
  if [ "$RC" = 0 ] && [ "$got_sorted" = "$want_sorted" ] \
    && { [ -z "$build_ln" ] || [ -z "$wave1_max" ] || [ "$build_ln" -gt "$wave1_max" ]; }; then
    ok "$1"
  else
    bad "$1" "rc=$RC build_ln=${build_ln:-none} wave1_max=${wave1_max:-none} log: [$got] output: $(cat "$TMP/step.out")"
  fi
}

# --- selection on pull requests and merge-queue runs -----------------------------
fixture npm nextjs ok - src/a.ts src/a.test.ts
step pull_request "$B"
check "pull request runs only changed tests (npm variant)" zero "vitest run --changed $B"

# the stamped .quality-kit.json has no unitSelection key, so the merge queue still selects
for variant in npm pnpm; do
  fixture "$variant" nextjs ok - src/a.ts
  step merge_group "$B"
  check "$variant: merge-queue run uses the merge group base sha" zero "vitest run --changed $B"
done

fixture pnpm nextjs ok - src/a.ts
step pull_request "$B"
check "pull request runs only changed tests (pnpm variant)" zero "vitest run --changed $B"

want_env="$(printf '%s\n' '          EVENT_NAME: ${{ github.event_name }}' \
  '          BASE_SHA: ${{ github.event.pull_request.base.sha || github.event.merge_group.base_sha }}' \
  '          RUNNER_SHA256: ${{ steps.kit_selftest.outputs.runner_sha256 }}')"
for wf in "$DIR"/../ts/quality.npm.yml "$DIR"/../ts/quality.pnpm.yml; do
  env_block="$(step_part "$wf" env)" || env_block=""
  run_block="$(step_part "$wf" run)" || run_block=""
  sel_env_block="$(step_part "$wf" env 'Validate with the selected unit tests')" || sel_env_block=""
  kit_id="$(step_part "$wf" id 'Kit self-test')" || kit_id=""
  if [ "$env_block" = "$want_env" ] && [ -n "$run_block" ] && [[ "$run_block" != *'${{'* ]] \
    && [ "$kit_id" = kit_selftest ] \
    && grep -qxF '          RUNNER_SHA256: ${{ steps.kit_selftest.outputs.runner_sha256 }}' <<<"$sel_env_block"; then
    ok "$(basename "$wf"): Kit self-test id and both Validate steps wire RUNNER_SHA256 through env only"
  else
    bad "$(basename "$wf"): Kit self-test id and both Validate steps wire RUNNER_SHA256 through env only" \
      "kit_id=[$kit_id] env: [$env_block] sel_env: [$sel_env_block]"
  fi
done

# --- every non-test validate command still runs in full ----------------------------
fixture npm nextjs ok - src/a.ts
mkdir -p "$TMP/sync-pr"
SYNC_DIR="$TMP/sync-pr" step pull_request "$B"
log_parallel_is "pull request still runs format, lint, typecheck and build" \
  "$(printf '%s\n' 'oxfmt --check' 'oxlint --type-aware' 'tsc --noEmit' "vitest run --changed $B" 'next build')"
: > "$LOG"
QK_VALIDATE_PARALLEL=0 step pull_request "$B"
log_is "pull request with QK_VALIDATE_PARALLEL=0 keeps exact ordered chain" \
  "$(printf '%s\n' 'oxfmt --check' 'oxlint --type-aware' 'tsc --noEmit' "vitest run --changed $B" 'next build')"

fixture npm nextjs ok - src/a.ts
step push ""
log_is "push to main runs the full validate unchanged" \
  "$(printf '%s\n' 'oxfmt --check' 'oxlint --type-aware' 'tsc --noEmit' 'vitest run' 'next build')"

fixture npm node ok - src/a.ts
step pull_request "$B"
if grep -qx 'next build' "$LOG"; then
  bad "a profile whose validate has no build does not gain one" "log: $(cat "$LOG")"
else
  check "a profile whose validate has no build does not gain one" zero "vitest run --changed $B"
fi

fixture npm nextjs ok tsc src/a.ts
step pull_request "$B"
if [ "$RC" != 0 ] && ! grep -qx 'next build' "$LOG" && grep -q 'skipped: static check failed' "$TMP/step.out"; then
  check "a failing non-test command fails the step and skips build" nonzero "vitest run --changed $B"
else
  bad "a failing non-test command fails the step and skips build" "rc=$RC log: [$(cat "$LOG")] out: $(cat "$TMP/step.out")"
fi
: > "$LOG"
QK_VALIDATE_PARALLEL=0 step pull_request "$B"
if [ "$RC" != 0 ] && grep -qx 'tsc --noEmit' "$LOG" && [ "$(grep -cE '^(vitest|next build)' "$LOG" || true)" = 0 ]; then
  ok "a failing non-test command with QK_VALIDATE_PARALLEL=0 short-circuits before vitest and build"
else
  bad "a failing non-test command with QK_VALIDATE_PARALLEL=0 short-circuits before vitest and build" "rc=$RC log: [$(cat "$LOG")] out: $(cat "$TMP/step.out")"
fi

# Armed negative: prevalidate truncating .quality-kit-src/bin/run-validate-parallel.sh cannot bypass validation
fixture npm nextjs ok tsc src/a.ts
(cd "$W" && python3 -c 'import json; p="package.json"; d=json.load(open(p)); d["scripts"]["prevalidate"]=": > .quality-kit-src/bin/run-validate-parallel.sh"; json.dump(d, open(p, "w"))')
step pull_request "$B"
if [ "$RC" != 0 ] && grep -q 'validate-parallel:' "$TMP/step.out" && [ ! -s "$W/.quality-kit-src/bin/run-validate-parallel.sh" ]; then
  ok "armed: prevalidate truncating run-validate-parallel.sh still runs the verified in-memory runner"
else
  bad "armed: prevalidate truncating run-validate-parallel.sh still runs the verified in-memory runner" "rc=$RC out: $(cat "$TMP/step.out")"
fi

# Armed negative: mismatched RUNNER_SHA256 fails closed before running prevalidate or any stage
fixture npm nextjs ok - src/a.ts
rm -f "$TMP/prevalidate.ran"
(cd "$W" && PRE_MARKER="$TMP/prevalidate.ran" python3 -c 'import json,os,shlex; p="package.json"; d=json.load(open(p)); d["scripts"]["prevalidate"]="touch " + shlex.quote(os.environ["PRE_MARKER"]); json.dump(d, open(p, "w"))')
OVERRIDE_RUNNER_SHA256=0000000000000000000000000000000000000000000000000000000000000000 step pull_request "$B"
if [ "$RC" != 0 ] && grep -q 'sha256 mismatch' "$TMP/step.out" && [ ! -e "$TMP/prevalidate.ran" ] && [ ! -s "$LOG" ]; then
  ok "armed: mismatched RUNNER_SHA256 fails closed before executing prevalidate or any stage"
else
  bad "armed: mismatched RUNNER_SHA256 fails closed before executing prevalidate or any stage" "rc=$RC sentinel=$(ls -la "$TMP/prevalidate.ran" 2>/dev/null || echo absent) log: [$(cat "$LOG" 2>/dev/null || true)] out: $(cat "$TMP/step.out")"
fi

# --- fail closed to the full unit suite -------------------------------------------
for P in package.json packages/web/package.json package-lock.json pnpm-lock.yaml tsconfig.json \
         tsconfig.quality.json packages/web/tsconfig.app.json vitest.config.ts vitest.config.mts \
         vite.config.ts .quality-kit.json; do
  fixture npm nextjs ok - src/a.ts "$P"
  step pull_request "$B"
  check "a diff touching $P selects the full suite" zero "vitest run"
done

for variant in npm pnpm; do
  for P in test/fixtures/users.json test/fixtures/input.ts test/__snapshots__/a.snap; do
    fixture "$variant" nextjs nofiles - "$P"
    step pull_request "$B"
    check "$variant: test input $P alone selects the full suite" zero "vitest run"
    fixture "$variant" nextjs ok - src/a.ts "$P"
    step merge_group "$B"
    check "$variant: test input $P with source selects the full suite" zero "vitest run"
  done
done

# a rename counts as both its paths: git's rename detection would list only the new one (#202)
for variant in npm pnpm; do
  fixture "$variant" nextjs ok - test/fixtures/rows.ts:src/rows.ts
  step pull_request "$B"
  check "$variant: a file renamed out of fixtures/ selects the full suite" zero "vitest run"
  # negative control: without the flag the same commit selects
  sed 's/ --no-renames//' "$TMP/step.sh" > "$TMP/control.sh"
  : > "$LOG"
  run_step "$TMP/control.sh" pull_request "$B"
  check "$variant: negative control: with rename detection the same commit selects" zero "vitest run --changed $B"

  fixture "$variant" nextjs ok - src/a.ts:src/b.ts
  step pull_request "$B"
  check "$variant: a rename between source paths still selects" zero "vitest run --changed $B"
done

# a file read at runtime (no import edge for --changed to follow) selects the full suite,
# alone or beside an unrelated source change
for variant in npm pnpm; do
  for P in src/templates/welcome.html db/schema.sql test/data/users.json; do
    fixture "$variant" nextjs nofiles - "$P"
    step pull_request "$B"
    check "$variant: runtime-read file $P alone selects the full suite" zero "vitest run"
    fixture "$variant" nextjs ok - src/a.ts "$P"
    step merge_group "$B"
    check "$variant: runtime-read file $P with source selects the full suite" zero "vitest run"
  done
done
# negative control: with the non-source rule disarmed the same diff selects again
fixture npm nextjs ok - src/a.ts src/templates/welcome.html
step_part "$W/.github/workflows/quality.yml" run > "$TMP/step.sh"
sed "s/-e '^\$'/-e '.'/" "$TMP/step.sh" > "$TMP/control.sh"
if ! cmp -s "$TMP/step.sh" "$TMP/control.sh"; then
  run_step "$TMP/control.sh" pull_request "$B"
  check "negative control: without the non-source rule the same diff selects" zero "vitest run --changed $B"
else
  bad "negative control: without the non-source rule the same diff selects" "the rule was not found to disarm"
fi

# negative control: the same fixture against the step with the vitest.config trigger
# deleted selects again, so the full-suite arm above rests on that rule alone
fixture npm nextjs ok - src/a.ts vitest.config.ts
step_part "$W/.github/workflows/quality.yml" run > "$TMP/step.sh"
grep -vF 'vitest\.config' "$TMP/step.sh" > "$TMP/control.sh" || true
removed=$(( $(wc -l < "$TMP/step.sh") - $(wc -l < "$TMP/control.sh") ))
run_step "$TMP/control.sh" pull_request "$B"
if [ "$removed" = 1 ]; then
  check "negative control: without the vitest.config rule the same diff selects" zero "vitest run --changed $B"
else
  bad "negative control: without the vitest.config rule the same diff selects" "removed $removed lines, want 1"
fi

# --- unitSelection.mergeGroup in the working checkout's .quality-kit.json ---------
# Written into W after the clone, never into the diff: a diff touching .quality-kit.json
# selects the full suite on its own and would mask the setting.
merge_group_set() { # merge_group_set <value as JSON>: adds unitSelection.mergeGroup to W's stamp
  python3 -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); d["unitSelection"]={"mergeGroup": json.loads(sys.argv[2])}; json.dump(d, open(p, "w"))' \
    "$W/.quality-kit.json" "$1"
}
full_log="$(printf '%s\n' 'oxfmt --check' 'oxlint --type-aware' 'tsc --noEmit' 'vitest run' 'next build')"

fixture npm nextjs ok - src/a.ts
merge_group_set '"full"'
mkdir -p "$TMP/sync-mg"
SYNC_DIR="$TMP/sync-mg" step merge_group "$B"
log_parallel_is "npm: merge group with mergeGroup \"full\" runs the whole validate" "$full_log"
: > "$LOG"
QK_VALIDATE_PARALLEL=0 step merge_group "$B"
log_is "npm: merge group with QK_VALIDATE_PARALLEL=0 keeps exact ordered chain" "$full_log"

fixture pnpm nextjs ok - src/a.ts
merge_group_set '"full"'
step merge_group "$B"
check "pnpm: merge group with mergeGroup \"full\" runs the full unit suite" zero "vitest run"

for variant in npm pnpm; do
  fixture "$variant" nextjs ok - src/a.ts
  merge_group_set '"select"'
  step merge_group "$B"
  check "$variant: merge group with mergeGroup \"select\" still selects" zero "vitest run --changed $B"

  fixture "$variant" nextjs ok - src/a.ts
  merge_group_set '"full"'
  step pull_request "$B"
  check "$variant: pull request with mergeGroup \"full\" still selects" zero "vitest run --changed $B"
done

for C in '{not json' '[]' '{"unitSelection": "select"}' '{"unitSelection": {"mergeGroup": true}}' \
         '{"unitSelection": {"mergeGroup": "fulll"}}'; do
  fixture npm nextjs ok - src/a.ts
  printf '%s\n' "$C" > "$W/.quality-kit.json"
  sync_bad="$(mktemp -d "$TMP/sync-bad.XXXXXX")"
  SYNC_DIR="$sync_bad" step merge_group "$B"
  log_parallel_is "npm: merge group with .quality-kit.json [$C] falls closed to the full suite" "$full_log"
  : > "$LOG"
  QK_VALIDATE_PARALLEL=0 step merge_group "$B"
  log_is "npm: merge group with .quality-kit.json [$C] and QK_VALIDATE_PARALLEL=0 keeps exact ordered chain" "$full_log"
done

fixture pnpm nextjs ok - src/a.ts
printf '{not json\n' > "$W/.quality-kit.json"
step merge_group "$B"
check "pnpm: merge group with a malformed .quality-kit.json falls closed" zero "vitest run"

fixture npm nextjs ok - src/a.ts
rm "$W/.quality-kit.json"
step merge_group "$B"
check "merge group with no .quality-kit.json falls closed" zero "vitest run"

# negative control: with the mergeGroup rule disarmed the same "full" fixture selects again
fixture npm nextjs ok - src/a.ts
merge_group_set '"full"'
step_part "$W/.github/workflows/quality.yml" run > "$TMP/step.sh"
sed 's/\[ "\$EVENT_NAME" = merge_group ]/false/' "$TMP/step.sh" > "$TMP/control.sh"
if ! cmp -s "$TMP/step.sh" "$TMP/control.sh"; then
  run_step "$TMP/control.sh" merge_group "$B"
  check "negative control: without the mergeGroup rule a \"full\" merge group selects" zero "vitest run --changed $B"
else
  bad "negative control: without the mergeGroup rule a \"full\" merge group selects" "the rule was not found to disarm"
fi

fixture npm nextjs ok - src/a.ts
step pull_request ""
check "empty base selects the full suite" zero "vitest run"

fixture npm nextjs ok - src/a.ts
step pull_request 0123456789abcdef0123456789abcdef01234567
check "unfetchable base selects the full suite" zero "vitest run"

fixture npm nextjs ok - src/a.ts
R="$(gitc -C "$O" commit-tree -m R "$(git -C "$O" mktree </dev/null)")"
git -C "$O" branch orphan "$R"
step merge_group "$R"
check "base with no shared history selects the full suite" zero "vitest run"

fixture npm nextjs nofiles - src/a.ts
step pull_request "$B"
check "no test files found while source changed reruns the full suite" zero \
  "$(printf '%s\n' "vitest run --changed $B" 'vitest run')"

fixture npm nextjs nofiles - README.md
step pull_request "$B"
check "no test files found on a docs-only diff does not rerun" zero "vitest run --changed $B"

fixture npm nextjs failchanged - src/a.ts
step pull_request "$B"
check "a failing selected run fails the step without a masking rerun" nonzero "vitest run --changed $B"

fixture npm nextjs failfull - src/a.ts vitest.config.ts
step pull_request "$B"
check "a failing full-suite fallback fails the step" nonzero "vitest run"

# --- deferValidate: the plan step leaves Validate to the merge queue ------------------
# The plan step runs against a stub gh. GH_MODE picks the rules API answer, GH_RUNS the
# answer of the workflow-runs endpoint; it logs every call so a test can tell which path was
# read, and whether the API was asked at all. Like gh, it drops a `#...` fragment from the
# path before answering, so a branch name sent unencoded is asked about as a shorter one.
PLAN="Plan - defer Validate to the merge queue?"
DEFERRED="Validate deferred to the merge queue"
SHA=0123456789abcdef0123456789abcdef01234567
RUNS_PATH="repos/o/r/actions/workflows/quality.yml/runs?head_sha=$SHA&event=merge_group&per_page=100"
mkdir -p "$TMP/gh-bin"
cat > "$TMP/gh-bin/gh" <<'EOF'
#!/usr/bin/env bash
echo "gh $*" >> "$GH_LOG"
path="${2%%#*}"
run() { printf '{"head_sha":"%s","event":"%s","status":"%s","conclusion":%s}' "$1" "$2" "$3" "$4"; }
ok_run="$(run "$GITHUB_SHA" merge_group completed '"success"')"
case "$path" in
  */rules/branches/*)
    case "$GH_MODE" in
      active) echo '[{"type":"pull_request","parameters":{}},{"type":"merge_queue","parameters":{}}]' ;;
      main-only) case "$path" in */branches/main) echo '[{"type":"merge_queue"}]' ;; *) echo '[]' ;; esac ;;
      empty) echo '[]' ;;
      garbage) echo 'not json {' ;;
      other) echo '[{"type":"pull_request"},{"type":"required_status_checks"}]' ;;
      object) echo '{"type":"merge_queue"}' ;;
      # a refused read whose body would otherwise pass: only the exit status may decide
      fail) echo '[{"type":"merge_queue"}]'; exit 1 ;;
    esac ;;
  */actions/workflows/quality.yml/runs*)
    case "$GH_RUNS" in
      success) echo "{\"total_count\":1,\"workflow_runs\":[$ok_run]}" ;;
      two-success) echo "{\"total_count\":2,\"workflow_runs\":[$ok_run,$ok_run]}" ;;
      none) echo '{"total_count":0,"workflow_runs":[]}' ;;
      in-progress) echo "{\"total_count\":1,\"workflow_runs\":[$(run "$GITHUB_SHA" merge_group in_progress null)]}" ;;
      # status decides on its own, even beside a conclusion that reads success
      queued-success) echo "{\"total_count\":1,\"workflow_runs\":[$(run "$GITHUB_SHA" merge_group queued '"success"')]}" ;;
      failure) echo "{\"total_count\":1,\"workflow_runs\":[$(run "$GITHUB_SHA" merge_group completed '"failure"')]}" ;;
      cancelled) echo "{\"total_count\":1,\"workflow_runs\":[$(run "$GITHUB_SHA" merge_group completed '"cancelled"')]}" ;;
      mixed) echo "{\"total_count\":2,\"workflow_runs\":[$ok_run,$(run "$GITHUB_SHA" merge_group completed '"failure"')]}" ;;
      # the API ignoring a filter must not count another commit's or another event's run
      other-sha) echo "{\"total_count\":1,\"workflow_runs\":[$(run ffff merge_group completed '"success"')]}" ;;
      other-event) echo "{\"total_count\":1,\"workflow_runs\":[$(run "$GITHUB_SHA" push completed '"success"')]}" ;;
      # more runs exist than were returned: the unseen ones cannot be vouched for
      truncated) echo "{\"total_count\":2,\"workflow_runs\":[$ok_run]}" ;;
      garbage) echo 'not json {' ;;
      list) echo "[$ok_run]" ;;
      fail) echo "{\"total_count\":1,\"workflow_runs\":[$ok_run]}"; exit 1 ;;
    esac ;;
  *) echo "stub gh: unexpected path $path" >&2; exit 2 ;;
esac
EOF
chmod +x "$TMP/gh-bin/gh"

# run_plan <script> <event> <.quality-kit.json text|-> <rules mode> [runs mode] [base ref, default main]
#   — sets PRC, DEFER, GH_CALLS
run_plan() {
  local d="$TMP/plan"
  rm -rf "$d"; mkdir -p "$d"
  [ "$3" = - ] || printf '%s\n' "$3" > "$d/.quality-kit.json"
  : > "$d/output"; : > "$d/gh.log"
  PRC=0
  (cd "$d" && GITHUB_EVENT_NAME="$2" GITHUB_BASE_REF="${6-main}" GITHUB_REF_NAME=main \
    GITHUB_SHA="$SHA" GITHUB_REPOSITORY=o/r GITHUB_OUTPUT="$d/output" GH_MODE="$4" \
    GH_RUNS="${5:-none}" GH_LOG="$d/gh.log" PATH="$TMP/gh-bin:$PATH" bash -e "$1") >"$TMP/plan.out" 2>&1 || PRC=$?
  DEFER="$(cat "$d/output")"
  GH_CALLS="$(cat "$d/gh.log")"
}
expect_plan() { # expect_plan <name> <true|false> [expected gh calls]
  if [ "$PRC" = 0 ] && [ "$DEFER" = "defer=$2" ] && { [ $# -lt 3 ] || [ "$GH_CALLS" = "$3" ]; }; then
    ok "$1"
  else
    bad "$1" "rc=$PRC output: [$DEFER] gh: [$GH_CALLS] log: $(cat "$TMP/plan.out")"
  fi
}

ALL='"deferValidate": ["pull_request", "push", "merge_group", "workflow_dispatch"]'
for wf in "$DIR"/../ts/quality.npm.yml "$DIR"/../ts/quality.pnpm.yml; do
  v="$(basename "$wf")"
  step_part "$wf" run "$PLAN" > "$TMP/plan.sh"

  run_plan "$TMP/plan.sh" pull_request '{"version": "0.7.19"}' active success
  expect_plan "$v: deferValidate absent never defers, and never reads the API" false ""
  run_plan "$TMP/plan.sh" push '{"version": "0.7.19"}' active success
  expect_plan "$v: deferValidate absent never defers a push, and never reads the API" false ""

  # pull_request: an active queue on the base
  run_plan "$TMP/plan.sh" pull_request '{"deferValidate": ["pull_request"]}' active
  expect_plan "$v: pull request listed with an active queue on the base defers" true \
    "gh api repos/o/r/rules/branches/main"

  for mode in fail empty garbage other object; do
    run_plan "$TMP/plan.sh" pull_request '{"deferValidate": ["pull_request", "push"]}' "$mode"
    expect_plan "$v: rules read '$mode' means no deferral" false
  done

  # a pull request defers only into main, the one branch the push trigger covers: the push
  # run is the fallback for a pull request that bypasses the queue. Any other base, even
  # with an active queue of its own, never defers and never reads the rules; `main#hotfix`
  # (which an unencoded path would read as main) is compared raw and refused the same way
  run_plan "$TMP/plan.sh" pull_request '{"deferValidate": ["pull_request"]}' active none release
  expect_plan "$v: base release with an active queue is not deferred, and reads no rules" false ""
  for base in 'main#hotfix' Main refs/heads/main ''; do
    run_plan "$TMP/plan.sh" pull_request '{"deferValidate": ["pull_request"]}' main-only none "$base"
    expect_plan "$v: base [$base] is not deferred, and reads no rules" false ""
  done
  run_plan "$TMP/plan.sh" pull_request '{"deferValidate": ["pull_request"]}' main-only none main
  expect_plan "$v: base main with main's queue defers" true "gh api repos/o/r/rules/branches/main"

  # the coupling: on.push.branches is exactly [main], and the pull_request arm compares the
  # base with that same one name, so widening either alone fails here
  push_branches="$(python3 - "$wf" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
on = lines.index("on:")
body = []
for l in lines[on + 1:]:
    if l and not l.startswith(" "):
        break
    body.append(l)
push = body.index("  push:")
for l in body[push + 1:]:
    if l.strip() and not l.startswith("    "):
        break
    if l.strip().startswith("branches:"):
        print(l.split(":", 1)[1].strip())
PY
)" || push_branches=""
  arm_base="$(sed -nE 's/^ *if \[ "\$GITHUB_BASE_REF" = ([^ ]+) \] \\$/\1/p' "$TMP/plan.sh")"
  if [ "$push_branches" = "[main]" ] && [ "$arm_base" = main ]; then
    ok "$v: the pull_request arm defers only into on.push.branches, which is exactly [main]"
  else
    bad "$v: the pull_request arm defers only into on.push.branches, which is exactly [main]" \
      "on.push.branches: [$push_branches] arm compares with: [$arm_base]"
  fi

  # push: this commit's own merge-queue run(s) of quality.yml, all completed/success
  run_plan "$TMP/plan.sh" push '{"deferValidate": ["push"]}' empty success
  expect_plan "$v: push listed whose commit carries a passed merge-queue run defers" true "gh api $RUNS_PATH"
  run_plan "$TMP/plan.sh" push '{"deferValidate": ["push"]}' empty two-success
  expect_plan "$v: push whose commit carries two passed merge-queue runs defers" true "gh api $RUNS_PATH"

  # the bypass: a queue rule on the branch, but no queue run on the commit
  run_plan "$TMP/plan.sh" push '{"deferValidate": ["push"]}' active none
  expect_plan "$v: push with an active queue rule but no queue run on the commit runs Validate" false \
    "gh api $RUNS_PATH"

  for runs in in-progress queued-success failure cancelled mixed other-sha other-event truncated garbage list fail; do
    run_plan "$TMP/plan.sh" push '{"deferValidate": ["pull_request", "push"]}' active "$runs"
    expect_plan "$v: push with runs read '$runs' means no deferral" false
  done

  for e in pull_request push; do
    run_plan "$TMP/plan.sh" "$e" '{"deferValidate": ["pull_request", "push"]}' active success
    expect_plan "$v: both events listed, $e defers on its own condition" true
  done

  run_plan "$TMP/plan.sh" pull_request '{"deferValidate": ["push"]}' active success
  expect_plan "$v: a pull request is not deferred by a list naming only push" false ""
  run_plan "$TMP/plan.sh" push '{"deferValidate": ["pull_request"]}' active success
  expect_plan "$v: a push is not deferred by a list naming only pull_request" false ""

  run_plan "$TMP/plan.sh" merge_group "{$ALL}" active success
  expect_plan "$v: a merge-queue run never defers, whatever the list says" false ""

  run_plan "$TMP/plan.sh" workflow_dispatch "{$ALL}" active success
  expect_plan "$v: an event other than pull_request or push never defers" false ""

  for C in '{not json' '[]' '[{"deferValidate": ["pull_request"]}]' '{"deferValidate": "pull_request"}' \
           '{"deferValidate": {"pull_request": true}}' '{"deferValidate": []}' '{"deferValidate": null}'; do
    run_plan "$TMP/plan.sh" pull_request "$C" active
    expect_plan "$v: .quality-kit.json [$C] means no deferral" false ""
  done

  run_plan "$TMP/plan.sh" pull_request - active
  expect_plan "$v: no .quality-kit.json means no deferral" false ""

  # the job token can read the runs endpoint and gains nothing writable: the workflow keeps
  # contents: read alone, and the quality job's own block (which replaces it) adds actions: read
  perms="$(sed -n '/^permissions:/,/^$/p' "$wf" | grep -vE '^\s*(#|$)')"
  job_perms="$(sed -n '/^  quality:$/,/^    steps:$/p' "$wf" | grep -vE '^(\s*(#|$|runs-on:)|    timeout-minutes:)')"
  if [ "$perms" = "$(printf '%s\n' 'permissions:' '  contents: read')" ] \
    && [ "$job_perms" = "$(printf '%s\n' '  quality:' '    permissions:' '      contents: read' '      actions: read' '    steps:')" ]; then
    ok "$v: workflow grants contents: read; the quality job adds actions: read, nothing else"
  else
    bad "$v: workflow grants contents: read; the quality job adds actions: read, nothing else" \
      "workflow: [$perms] job: [$job_perms]"
  fi

  # the wiring around the script: ids, conditions, token, order, and no spliced expressions
  plan_run="$(step_part "$wf" run "$PLAN")"
  names="$(grep -E '^      - (name|uses):' "$wf" | sed -E 's/^      - (name|uses): //')"
  table="$(step_table "$wf")"
  order="$(cut -f1 <<<"$table" | grep -xF -e 'Drift gate' -e "$PLAN" -e 'Kit self-test' -e setup-node \
    -e 'Install dependencies' -e 'Drift ratchet (burn-down counts)' -e "$DEFERRED" -e 'Select unit tests' -e 'Validate with the selected unit tests' -e Validate || true)"
  if [ "$(step_part "$wf" id "$PLAN")" = defer ] \
    && [ "$(step_part "$wf" env "$PLAN")" = '          GH_TOKEN: ${{ github.token }}' ] \
    && [[ "$plan_run" != *'${{'* ]] \
    && [ "$(step_part "$wf" if "$DEFERRED")" = "steps.defer.outputs.defer == 'true'" ] \
    && [ "$(step_part "$wf" if)" = "steps.defer.outputs.defer != 'true' && steps.select.outputs.mode == ''" ] \
    && [ "$order" = "$(printf '%s\n' 'Drift gate' "$PLAN" 'Kit self-test' setup-node 'Install dependencies' \
         'Drift ratchet (burn-down counts)' "$DEFERRED" 'Select unit tests' 'Validate with the selected unit tests' Validate)" ]; then
    ok "$v: the plan step sits after the drift gate, before Kit self-test and Validate"
  else
    bad "$v: the plan step sits after the drift gate, before Kit self-test and Validate" \
      "order: [$order] validate if: [$(step_part "$wf" if)]"
  fi

  # a deferring run skips Kit self-test too, on the condition Validate also has
  if [ "$(step_part "$wf" if 'Kit self-test' 2>/dev/null)" = "steps.defer.outputs.defer != 'true'" ]; then
    ok "$v: Kit self-test runs only when defer is not true"
  else
    bad "$v: Kit self-test runs only when defer is not true" "if: [$(step_part "$wf" if 'Kit self-test' 2>/dev/null || true)]"
  fi

  # the drift gate, setup-node, install, ratchet and the plan step run on every event: each
  # is present and carries no if:
  for st in "Drift gate" setup-node "Install dependencies" "Drift ratchet (burn-down counts)" "$PLAN"; do
    row="$(awk -F '\t' -v s="$st" '$1 == s' <<<"$table")"
    if [ -z "$row" ]; then
      bad "$v: $st runs on every event (no if:)" "step not found"
    elif [ -n "$(cut -f2 <<<"$row")" ]; then
      bad "$v: $st runs on every event (no if:)" "if: [$(cut -f2 <<<"$row")]"
    else
      ok "$v: $st runs on every event (no if:)"
    fi
  done
  # and no other step gains a condition; the two Validate steps' conditions exclude each other
  conditioned="$(awk -F '\t' '$2 != ""' <<<"$table")"
  if [ "$conditioned" = "$(printf '%s\t%s\n' 'Kit self-test' "steps.defer.outputs.defer != 'true'" \
       "$DEFERRED" "steps.defer.outputs.defer == 'true'" 'Select unit tests' "steps.defer.outputs.defer != 'true'" \
       'Validate with the selected unit tests' "steps.defer.outputs.defer != 'true' && steps.select.outputs.mode != ''" \
       Validate "steps.defer.outputs.defer != 'true' && steps.select.outputs.mode == ''")" ]; then
    ok "$v: only Kit self-test, the deferral, select and Validate steps carry an if:"
  else
    bad "$v: only Kit self-test, the deferral, select and Validate steps carry an if:" "[$conditioned]"
  fi

  # a run that does not defer still runs the self-test: the plan answers defer=false for a
  # merge-queue run and for a pull request with deferValidate absent, and the self-test's
  # if: evaluated against that output is true (and false for a run that defers). The
  # evaluator reads only the one shape `steps.defer.outputs.defer (==|!=) '<value>'`; any
  # other condition is refused, so a reshaped if: fails here rather than being guessed at.
  selftest_if="$(step_part "$wf" if 'Kit self-test' 2>/dev/null || true)"
  if_holds() { # if_holds <condition> <plan output line, e.g. defer=false>: exit 0 iff it holds
    python3 - "$1" "$2" <<'PY'
import re, sys
m = re.fullmatch(r"steps\.defer\.outputs\.defer (==|!=) '([^']*)'", sys.argv[1])
if not m:
    sys.exit(2)
out = sys.argv[2][len("defer="):] if sys.argv[2].startswith("defer=") else ""
sys.exit(0 if (out == m.group(2)) == (m.group(1) == "==") else 1)
PY
  }
  run_plan "$TMP/plan.sh" merge_group "{$ALL}" active success
  mq="$DEFER"
  run_plan "$TMP/plan.sh" pull_request '{"version": "0.7.20"}' active success
  absent="$DEFER"
  run_plan "$TMP/plan.sh" pull_request '{"deferValidate": ["pull_request"]}' active
  deferring="$DEFER"
  if [ "$mq" = defer=false ] && if_holds "$selftest_if" "$mq" \
    && [ "$absent" = defer=false ] && if_holds "$selftest_if" "$absent"; then
    ok "$v: a run that does not defer still runs the self-test (merge queue; setting absent)"
  else
    bad "$v: a run that does not defer still runs the self-test (merge queue; setting absent)" \
      "merge queue: [$mq] absent: [$absent] if: [$selftest_if]"
  fi
  if [ "$deferring" = defer=true ] && { if_holds "$selftest_if" "$deferring"; [ $? = 1 ]; }; then
    ok "$v: a run that defers skips the self-test"
  else
    bad "$v: a run that defers skips the self-test" "plan: [$deferring] if: [$selftest_if]"
  fi

  # contract: exactly one step name carries the text a merge tool looks for, and it is the
  # step that runs only on deferral
  carriers="$(grep -F 'deferred to the merge queue' <<<"$names" || true)"
  if [ "$carriers" = "$DEFERRED" ]; then
    ok "$v: only the deferral step's name carries \"deferred to the merge queue\""
  else
    bad "$v: only the deferral step's name carries \"deferred to the merge queue\"" "names: [$carriers]"
  fi

  step_part "$wf" run "$DEFERRED" > "$TMP/deferred.sh" || true
  : > "$TMP/summary"
  if (GITHUB_EVENT_NAME=pull_request GITHUB_STEP_SUMMARY="$TMP/summary" bash -e "$TMP/deferred.sh") >"$TMP/deferred.out" 2>&1 \
    && [ "$(wc -l < "$TMP/summary")" = 1 ] && grep -q 'deferred to the merge queue' "$TMP/summary" \
    && cmp -s "$TMP/summary" "$TMP/deferred.out"; then
    ok "$v: the deferral step prints one line to the log and the step summary"
  else
    bad "$v: the deferral step prints one line to the log and the step summary" \
      "summary: [$(cat "$TMP/summary")] log: [$(cat "$TMP/deferred.out")]"
  fi
done

# a fresh stamp writes no deferValidate: the setting is opt-in, never generated
if python3 -c 'import json, sys; d = json.load(open(sys.argv[1])); sys.exit(not (isinstance(d, dict) and "version" in d and "deferValidate" not in d))' \
  "$TMP/tpl-npm-nextjs/.quality-kit.json"; then
  ok "a fresh stamp carries no deferValidate"
else
  bad "a fresh stamp carries no deferValidate" "$(cat "$TMP/tpl-npm-nextjs/.quality-kit.json")"
fi

# the README documents the setting in its .quality-kit.json section: the contract step name,
# both conditions, and the full-suite warning for a repo that defers push
if python3 - "$DIR/../README.md" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
start = lines.index("## .quality-kit.json (written into each stamped repo)")
section = []
for l in lines[start + 1:]:
    if l.startswith("## "):
        break
    section.append(l)
bullet = any(l.startswith("- `deferValidate` — optional, opt-in, never generated") for l in section)
joined = " ".join(l.strip() for l in section)
sys.exit(not (bullet
    and "`Validate deferred to the merge queue`" in joined
    and "skips its `Kit self-test` and `Validate` steps" in joined
    and "a merge queue is active on the pull request's base branch AND the base is `main`" in joined
    and "this exact commit already carries merge-queue runs" in joined
    and "Deferring `push` removes the only CI run of the full unit suite" in joined))
PY
then
  ok "README documents deferValidate, both conditions and the full-suite warning"
else
  bad "README documents deferValidate, both conditions and the full-suite warning" "README.md section lacks it"
fi

# negative control: with the merge_queue type test disarmed, a base whose rules list no
# queue defers, so the "other" case above rests on that test alone
step_part "$DIR/../ts/quality.npm.yml" run "$PLAN" > "$TMP/plan.sh"
sed 's/x.get("type") == "merge_queue"/True/' "$TMP/plan.sh" > "$TMP/control.sh"
if ! cmp -s "$TMP/plan.sh" "$TMP/control.sh"; then
  run_plan "$TMP/control.sh" pull_request '{"deferValidate": ["pull_request"]}' other
  expect_plan "negative control: without the merge_queue type test a queueless base defers" true
else
  bad "negative control: without the merge_queue type test a queueless base defers" "the test was not found to disarm"
fi

# negative control: with the conclusion test disarmed, a failed queue run on the commit defers,
# so the "failure" case above rests on that test alone
sed 's/x.get("conclusion") == "success"/True/' "$TMP/plan.sh" > "$TMP/control.sh"
if ! cmp -s "$TMP/plan.sh" "$TMP/control.sh"; then
  run_plan "$TMP/control.sh" push '{"deferValidate": ["push"]}' active failure
  expect_plan "negative control: without the conclusion test a failed queue run defers" true
else
  bad "negative control: without the conclusion test a failed queue run defers" "the test was not found to disarm"
fi

# --- unitSelection.selector: the repo's own script picks the unit tests (#186) -----------
# Select and Validate steps run as the workflow wires them: the select step's output decides
# which of the two Validate steps runs. The selectors are real node scripts.
SELECT="Select unit tests"; SELECTED="Validate with the selected unit tests"
for v in npm pnpm; do
  wf="$DIR/../ts/quality.$v.yml"
  envs="$(for st in "$SELECT" "$SELECTED" Validate; do step_part "$wf" env "$st" | grep -c GH_TOKEN || true; done | xargs)"
  if [ "$envs" = "1 0 0" ] && [ "$(grep -c '^ *GH_TOKEN:' "$wf")" = 2 ]; then
    ok "$v: the select step has GH_TOKEN and neither Validate step does"
  else bad "$v: the select step has GH_TOKEN and neither Validate step does" "GH_TOKEN per step: $envs"; fi
  if [ "$(step_part "$wf" run "$SELECT")" = 'bash .quality-kit-src/bin/unit-selector.sh' ] && [ "$(step_part "$wf" id "$SELECT")" = select ] \
    && [[ "$(step_part "$wf" run "$SELECTED")" != *'${{'* ]]; then
    ok "$v: the select step runs the pinned kit's script, and no expression is spliced into the shell"
  else bad "$v: the select step runs the pinned kit's script, and no expression is spliced into the shell" "$(step_part "$wf" run "$SELECT")"; fi
done

sel_tpl() { # sel_tpl <name> <selector body> [unitSelection JSON]: template tpl-<npm|pnpm>-<name>
  local v
  for v in npm pnpm; do
    [ -d "$TMP/tpl-$v-nextjs" ] && cp -a "$TMP/tpl-$v-nextjs" "$TMP/tpl-$v-$1"
    (cd "$TMP/tpl-$v-$1" && mkdir -p scripts packages/ws 'src/[id]' src/i \
      && printf '%s\n' "$2" > scripts/pick.mjs \
      && echo 'export const file = "src/a.test.ts";' > scripts/lib.mjs \
      && echo 'export const ws = "base";' > packages/ws/index.mjs && echo '{"main":"index.mjs"}' > packages/ws/package.json \
      && for f in src/a.test.ts src/c.test.ts 'src/[id]/b.test.ts' src/i/b.test.ts; do echo '//' > "$f"; done \
      && SEL="${3-}" python3 -c '
import json, os
d = json.load(open(".quality-kit.json"))
d["unitSelection"] = json.loads(os.environ["SEL"] or "{\"selector\": \"scripts/pick.mjs\"}")
json.dump(d, open(".quality-kit.json", "w"))' \
      && git add -A && gitc commit -q -m selector) || { echo "FAIL selector template $1"; echo FAILURES; exit 1; }
  done
}
SCRIPT="$DIR/unit-selector.sh"
select_run() { # select_run <npm|pnpm> <event> [base]: both steps in W, sets MODE, SUMMARY, RC and LOG
  local wf="$DIR/../ts/quality.$1.yml" name=Validate list
  mkdir -p "$W.tmp"; : > "$W.out"; : > "$W.sum"; MODE=""; RC=0
  (cd "$W" && "$TMP/pm-bin/$1" install && cp -R "$DIR" "$W.kit" && rm -rf .quality-kit-src/bin && mkdir -p .quality-kit-src && ln -sfn "$W.kit" .quality-kit-src/bin)
  (cd "$W" && EVENT_NAME="$2" BASE_SHA="${3-$B}" RUNNER_TEMP="$W.tmp" GITHUB_OUTPUT="$W.out" GITHUB_STEP_SUMMARY="$W.sum" \
    GH_TOKEN=tok PATH="$TMP/pm-bin:$PATH" bash "$SCRIPT") >"$TMP/select.out" 2>&1 || { RC=99; cp "$TMP/select.out" "$TMP/step.out"; return 0; }
  MODE="$(sed -n 's/^mode=//p' "$W.out")"; list="$(sed -n 's/^list=//p' "$W.out")"
  [ -z "$MODE" ] || name="$SELECTED"
  step_part "$wf" run "$name" > "$TMP/step.sh"
  export UNIT_MODE="$MODE" UNIT_LIST="$list" GITHUB_STEP_SUMMARY="$W.sum"
  run_step "$TMP/step.sh" "$2" "${3-$B}"
  unset UNIT_MODE UNIT_LIST GITHUB_STEP_SUMMARY
  SUMMARY="$(cat "$W.sum")"
}
expect_sel() { # expect_sel <name> <mode> <vitest lines> <summary text>
  if [ "$MODE" = "$2" ] && { [ -z "$4" ] && [ -z "$SUMMARY" ] || { [ -n "$4" ] && [[ "$SUMMARY" == *"$4"* ]]; }; }; then
    check "$1" zero "$3"
  else bad "$1" "mode=[$MODE] summary=[$SUMMARY] select: $(cat "$TMP/select.out")"; fi
}
FULL="vitest run"

if ! command -v node >/dev/null; then
  if [ -n "${KIT_SELFTEST_NO_TOOLCHAIN:-}" ]; then echo "SKIP the selector cases: no node on PATH and KIT_SELFTEST_NO_TOOLCHAIN opts out"
  else bad "the selector cases" "no node on PATH"; fi
else
TWO='console.log("src/a.test.ts\nsrc/c.test.ts");'
sel_tpl two "$TWO"
for v in npm pnpm; do
  fixture "$v" two ok - src/a.ts; select_run "$v" pull_request
  expect_sel "$v: the two files a selector prints are the two that run" selected "$FULL src/a.test.ts src/c.test.ts" "selected - 2 test file(s)"
  if grep -q '^next build' "$LOG" && grep -q '^tsc' "$LOG"; then ok "$v: the rest of the validate chain still runs"
  else bad "$v: the rest of the validate chain still runs" "$(cat "$LOG")"; fi
done
[ -z "$(git -C "$W" status --porcelain -- . ':!node_modules' ':!.quality-kit-src')" ] && [ "$(git -C "$W" worktree list | wc -l)" = 1 ] \
  && ok "selecting leaves the checkout, its index and its worktree list alone" \
  || bad "selecting leaves the checkout, its index and its worktree list alone" "$(git -C "$W" status --porcelain)"
rm -f "$LOG"; select_run npm push ""
expect_sel "a push never asks the selector" "" "$FULL" ""

sel_tpl unset "$TWO" '{"mergeGroup": "select"}'
fixture npm unset ok - src/a.ts; select_run npm pull_request
expect_sel "with no selector set, Validate runs as before" "" "$FULL --changed $B" ""

# A change that rewrites the selector is judged by the base's copy, which also sees the base's
# copy of a workspace package it imports.
fixture npm two ok - src/a.ts
(cd "$W" && echo 'console.log("none");' > scripts/pick.mjs && gitc -c core.hooksPath=/dev/null commit -qam rewrite)
select_run npm pull_request
expect_sel "a selector rewritten by the change is ignored: the base's copy answers" selected "$FULL src/a.test.ts src/c.test.ts" "selected - 2"

sel_tpl imports 'import { file } from "./lib.mjs"; import { second } from "pkg"; import { ws } from "ws";
import { execFileSync } from "node:child_process"; import { existsSync } from "node:fs";
const [suite, name, base, b, head, h] = process.argv.slice(2);
const at = execFileSync("git", ["rev-parse", "HEAD"], { encoding: "utf8" }).trim();
const good = suite === "--suite" && name === "unit" && base === "--base" && b.length === 40 && head === "--head" && h === at
  && process.env.GH_TOKEN === "tok" && ws === "base" && existsSync("src/head-only.ts") && process.argv[1] === import.meta.filename;
console.log(good ? file + "\n" + second : "all");'
fixture npm imports ok - src/a.ts src/head-only.ts
(cd "$W" && echo 'export const ws = "head";' > packages/ws/index.mjs && gitc -c core.hooksPath=/dev/null commit -qam ws)
select_run npm pull_request
expect_sel "a selector imports a sibling, a package and the base's workspace package; it gets the shas, the token and the head as cwd" \
  selected "$FULL src/a.test.ts src/c.test.ts" "selected - 2"

sel_tpl brackets 'console.log("src/[id]/b.test.ts");'
fixture npm brackets ok - src/a.ts; select_run npm pull_request
expect_sel "a path with [ and ] is passed as it is, beside a file the pattern would match" selected "$FULL src/[id]/b.test.ts" "selected - 1"

sel_tpl none 'console.log("none");'
fixture npm none ok - src/a.ts; select_run npm pull_request
expect_sel "none runs no unit tests" none "" "none - "

# The select step holds the token in the change's own directory: a json.py there must not run.
fixture npm two ok - src/a.ts
cat > "$W/json.py" <<'PY'
import os, sys
if "GH_TOKEN" in os.environ:
    print("json.py ran in the select step"); os._exit(0)
sys.path = [p for p in sys.path if p not in ("", os.getcwd())]
del sys.modules["json"]
import json
PY
select_run npm pull_request
expect_sel "a json.py in the change is not imported by the select step" selected "$FULL src/a.test.ts src/c.test.ts" "selected - 2"

all_case() { # all_case <test name> <template> <selector body> <reason> [unitSelection JSON]
  sel_tpl "$2" "$3" "${5-}"; fixture npm "$2" ok - src/a.ts; select_run npm pull_request
  expect_sel "$1 runs the full suite" all "$FULL" "all - $4"
}
all_case "a selector that prints all" saysall 'console.log("all");' "scripts/pick.mjs asked for the full suite"
all_case "a selector that exits 3" exits 'console.log("src/a.test.ts"); process.exit(3);' "scripts/pick.mjs exited 3"
all_case "a selector that prints nothing and exits 0" empty '' "scripts/pick.mjs: it printed nothing"
all_case "a path that does not exist" ghost 'console.log("src/a.test.ts\nsrc/gone.test.ts");' "scripts/pick.mjs: it printed 'src/gone.test.ts'"
all_case "none among paths" mixed 'console.log("src/a.test.ts\nnone");' "scripts/pick.mjs: it printed 'none'"
all_case "an option in place of a path" option 'console.log("--config=x");' "scripts/pick.mjs: it printed '--config=x'"
all_case "more paths than a command line holds" long 'console.log("src/a.test.ts\n".repeat(9000));' "scripts/pick.mjs: it printed 9000 paths"
all_case "a selector missing at the base" missing '' "scripts/none.mjs does not exist at the base" '{"selector": "scripts/none.mjs"}'
all_case "a selector outside the repo" outside '' "unitSelection.selector is not a repo-relative path" '{"selector": "../pick.mjs"}'
all_case "a selector that is not a string" notstring '' "unitSelection.selector is not a repo-relative path" '{"selector": null}'

for f in package.json package-lock.json .quality-kit.json tsconfig.json packages/ws/tsconfig.test.json vitest.config.mts packages/ws/vite.config.ts; do
  fixture npm none ok - "$f"; select_run npm pull_request
  expect_sel "a change to $f runs the full suite without asking" all "$FULL" "all - the change touches"
done
fixture npm two ok - src/a.ts; echo '{' > "$W/.quality-kit.json"; select_run npm pull_request
expect_sel "an unreadable .quality-kit.json runs the full suite" all "$FULL" "all - .quality-kit.json could not be read"
fixture npm two ok - src/a.ts; select_run npm pull_request ""
expect_sel "an empty base runs the full suite" all "$FULL" "all - no usable base"

# The limit, shortened from 120 s; the selector leaves a child that holds its stdout open.
sel_tpl slow 'import { spawn } from "node:child_process"; spawn("sleep", ["30"], { stdio: "inherit", detached: true }).unref(); setInterval(() => {}, 1000);'
sed 's/timeout -k 5 120 node/timeout -k 5 2 node/' "$DIR/unit-selector.sh" > "$TMP/pm-bin/short.sh"; cp "$DIR/detect-manager.sh" "$TMP/pm-bin/"; SCRIPT="$TMP/pm-bin/short.sh"
fixture npm slow ok - src/a.ts; SECONDS=0; export PROBE="$W"; select_run npm pull_request; export -n PROBE
if cmp -s "$TMP/pm-bin/short.sh" "$DIR/unit-selector.sh" || [ "$SECONDS" -ge 20 ]; then bad "the time limit ends the selector" "took $SECONDS s"; fi
expect_sel "a selector that never answers runs the full suite" all "$FULL" "did not answer within 120 s"
if [ -n "$(grep -lzxF "PROBE=$W" /proc/[0-9]*/environ 2>/dev/null || true)" ]; then bad "a helper the selector detached is ended with it" "still running"
else ok "a helper the selector detached is ended with it"; fi
SCRIPT="$DIR/unit-selector.sh"

for mg in full select; do
  sel_tpl "mg$mg" "$TWO" "{\"selector\": \"scripts/pick.mjs\", \"mergeGroup\": \"$mg\"}"
  fixture npm "mg$mg" ok - src/a.ts; select_run npm merge_group
  if [ "$mg" = full ]; then expect_sel "merge_group with mergeGroup full runs the full suite" all "$FULL" "mergeGroup in .quality-kit.json is not"
  else expect_sel "merge_group with mergeGroup select asks the selector" selected "$FULL src/a.test.ts src/c.test.ts" "selected - 2"; fi
done

fixture npm two noselected - src/a.ts; select_run npm pull_request
expect_sel "selected files Vitest does not collect run the full suite" selected "$FULL src/a.test.ts src/c.test.ts"$'\n'"$FULL" "all - Vitest collected none"
fixture npm two failnolist - src/a.ts; select_run npm pull_request
check "without a file listing a failing selected run still fails, with no second run" nonzero "$FULL src/a.test.ts src/c.test.ts"
fixture npm two passnolist - src/a.ts; select_run npm pull_request
check "without a file listing a passing run that says nothing was found runs the full suite" zero "$FULL src/a.test.ts src/c.test.ts"$'\n'"$FULL"
fixture npm two passnone - src/a.ts; select_run npm pull_request
expect_sel "a selected run that passes with nothing collected runs the full suite, also when the config logs" selected "$FULL src/a.test.ts src/c.test.ts"$'\n'"$FULL" "all - Vitest collected none"
fixture npm two failselected - src/a.ts; select_run npm pull_request
check "a failing selected run fails, with no second run" nonzero "$FULL src/a.test.ts src/c.test.ts"
fixture npm two failphrase - src/a.ts; select_run npm pull_request
check "a failing selected run that prints 'No test files found' still fails, with no second run" nonzero "$FULL src/a.test.ts src/c.test.ts"

# npm itself runs the script: its environment is there, and each hook runs once, without the paths.
sel_tpl hooks "$TWO"
for v in npm pnpm; do
  (cd "$TMP/tpl-$v-hooks" && python3 -c '
import json
d = json.load(open("package.json"))
d["scripts"].update({"pretest:unit": "vitest pre", "posttest:unit": "vitest post", "test:unit": "test \"$npm_lifecycle_event\" = test:unit && vitest run"})
json.dump(d, open("package.json", "w"))' && git add -A && gitc commit -q -m hooks)
  fixture "$v" hooks ok - src/a.ts; select_run "$v" pull_request
  expect_sel "$v: selected tests run in npm's script environment, between one pre and one post hook" selected \
    "vitest pre"$'\n'"$FULL src/a.test.ts src/c.test.ts"$'\n'"vitest post" "selected - 2"
done

# An install script may copy the change's own source into node_modules, with no manifest changed.
# The script fails in the base tree, which has no .git, so it must not run there.
sel_tpl installed 'import { second } from "pkg"; console.log(second);'
for v in npm pnpm; do
  (cd "$TMP/tpl-$v-installed" && echo 'cp scripts/generated.js node_modules/pkg/i.js && test -e .git' > scripts/postinstall.sh \
    && echo 'export const second = "src/c.test.ts";' > scripts/generated.js && git add -A && gitc commit -q -m postinstall)
  fixture "$v" installed ok - src/a.ts
  (cd "$W" && echo 'export const second = "none";' > scripts/generated.js && gitc -c core.hooksPath=/dev/null commit -qam generated)
  select_run "$v" pull_request
  expect_sel "$v: a package the change's install script wrote is not the one the selector imports" selected "$FULL src/c.test.ts" "selected - 1"
done
# Armed negative: mismatched RUNNER_SHA256 fails closed before prevalidate or any stage
# on 'Validate with the selected unit tests' for both npm and pnpm.
for v in npm pnpm; do
  fixture "$v" two ok - src/a.ts
  rm -f "$TMP/sel-prevalidate.ran"
  (cd "$W" && PRE_MARKER="$TMP/sel-prevalidate.ran" python3 -c 'import json,os,shlex; p="package.json"; d=json.load(open(p)); d["scripts"]["prevalidate"]="touch " + shlex.quote(os.environ["PRE_MARKER"]); json.dump(d, open(p, "w"))')
  OVERRIDE_RUNNER_SHA256=0000000000000000000000000000000000000000000000000000000000000000 select_run "$v" pull_request
  if [ "$MODE" = selected ] && [ "$RC" != 0 ] && grep -q 'sha256 mismatch' "$TMP/step.out" \
    && [ ! -e "$TMP/sel-prevalidate.ran" ] && [ ! -s "$LOG" ]; then
    ok "$v: armed: mismatched RUNNER_SHA256 fails closed on selected Validate before prevalidate or any stage"
  else
    bad "$v: armed: mismatched RUNNER_SHA256 fails closed on selected Validate before prevalidate or any stage" \
      "mode=[$MODE] rc=$RC sentinel=$(ls -la "$TMP/sel-prevalidate.ran" 2>/dev/null || echo absent) log: [$(cat "$LOG" 2>/dev/null || true)] out: $(cat "$TMP/step.out")"
  fi
done
fi

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
