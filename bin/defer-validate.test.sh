#!/usr/bin/env bash
# What: behavior tests for the stamped workflow's Merge queue deferral step. Where: quality-kit/bin.
# Why:  a pull request or push may skip Validate when .quality-kit.json's deferValidate lists
#       the event and the branch has a merge queue. A deferral that fires too often is a
#       silent hole in the gate, so every fail-closed path is run here against the
#       quality.npm.yml and quality.pnpm.yml templates themselves, with a stub gh.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

step_part() { # step_part <workflow> <step name> <key|->: that key of the named step (run is dedented), - for the whole step
  python3 - "$1" "$2" "$3" <<'PY'
import sys
wf, name, key = sys.argv[1:]
lines = open(wf).read().split("\n")
indent = lambda l: len(l) - len(l.lstrip(" "))
step = []
for l in lines[lines.index("      - name: " + name) + 1:]:
    if l.strip() and indent(l) <= 6:
        break
    step.append(l)
if key == "-":
    print("\n".join(step))
    sys.exit()
head = "        " + key + ":"
start = next(i for i, l in enumerate(step) if l == head or l.startswith(head + " ")) + 1
body = []
for l in step[start:]:
    if l.strip() and indent(l) <= 8:
        break
    body.append(l)
while body and not body[-1].strip():
    body.pop()
print("\n".join(l[10:] if key == "run" else l for l in body))
PY
}

# Stub gh: logs its arguments as one line, prints gh.body, exits with gh.rc.
mkdir -p "$TMP/gh-bin"
cat > "$TMP/gh-bin/gh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$TMP/gh.log"
cat "$TMP/gh.body"
exit "\$(cat "$TMP/gh.rc")"
EOF
chmod +x "$TMP/gh-bin/gh"

run_defer() { # run_defer <EVENT_NAME> <.quality-kit.json content|-none-> <gh body> [gh exit] — sets RC, OUT, GHLOG
  local w; w="$(mktemp -d "$TMP/w.XXXXXX")"
  [ "$2" = -none- ] || printf '%s' "$2" > "$w/.quality-kit.json"
  printf '%s' "$3" > "$TMP/gh.body"
  printf '%s' "${4:-0}" > "$TMP/gh.rc"
  rm -f "$TMP/gh.log"
  : > "$TMP/github_output"
  RC=0
  (cd "$w" && EVENT_NAME="$1" BRANCH=main REPOSITORY=acme/widgets GH_TOKEN=x \
    GITHUB_OUTPUT="$TMP/github_output" PATH="$TMP/gh-bin:$PATH" bash "$TMP/defer.sh") >"$TMP/step.out" 2>&1 || RC=$?
  OUT="$(cat "$TMP/github_output")"
  GHLOG="$(cat "$TMP/gh.log" 2>/dev/null || true)"
}
expect() { # expect <name> <defer value> [no-gh]
  if [ "$RC" = 0 ] && [ "$OUT" = "defer=$2" ] && { [ "${3:-}" != no-gh ] || [ -z "$GHLOG" ]; }; then
    ok "$1"
  else
    bad "$1" "rc=$RC output file: [$OUT] gh log: [$GHLOG] step output: $(cat "$TMP/step.out")"
  fi
}

want_env="$(printf '%s\n' '          EVENT_NAME: ${{ github.event_name }}' \
  '          BRANCH: ${{ github.event.pull_request.base.ref || github.ref_name }}' \
  '          REPOSITORY: ${{ github.repository }}' \
  '          GH_TOKEN: ${{ github.token }}')"

for wf in "$DIR"/../ts/quality.npm.yml "$DIR"/../ts/quality.pnpm.yml; do
  v="$(basename "$wf")"

  # --- step identity, env-only event data, permissions -------------------------------
  step_block="$(step_part "$wf" "Merge queue deferral" -)" || step_block=""
  env_block="$(step_part "$wf" "Merge queue deferral" env)" || env_block=""
  run_block="$(step_part "$wf" "Merge queue deferral" run)" || run_block=""
  defer_line="$(grep -nxF '      - name: Merge queue deferral' "$wf" | cut -d: -f1)" || defer_line=""
  validate_line="$(grep -nxF '      - name: Validate' "$wf" | cut -d: -f1)" || validate_line=""
  if grep -qxF '        id: defer' <<<"$step_block" && [ "$env_block" = "$want_env" ] \
    && [ -n "$run_block" ] && [[ "$run_block" != *'${{'* ]] \
    && [ -n "$defer_line" ] && [ -n "$validate_line" ] && [ "$defer_line" -lt "$validate_line" ]; then
    ok "$v: step identity and env-only event data"
  else
    bad "$v: step identity and env-only event data" "lines $defer_line/$validate_line step: [$step_block]"
  fi

  perms="$(python3 - "$wf" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
out = []
for l in lines[lines.index("permissions:") + 1:]:
    if l and not l.startswith(" "):
        break
    if l.strip() and not l.strip().startswith("#"):
        out.append(l.strip())
print("\n".join(out))
PY
)" || perms=""
  [ "$perms" = "contents: read" ] && ok "$v: permissions are not widened" \
    || bad "$v: permissions are not widened" "[$perms]"

  # --- deferral decision ---------------------------------------------------------------
  printf '%s\n' "$run_block" > "$TMP/defer.sh"

  run_defer pull_request '{"version":"0.7.18","deferValidate":["pull_request"]}' \
    '[{"type":"pull_request"},{"type":"merge_queue","parameters":{}}]'
  if [ "$(grep -c '' <<<"$GHLOG")" = 1 ] && [[ "$GHLOG" == *repos/acme/widgets/rules/branches/main* ]]; then
    expect "$v: pull request on a merge-queue branch defers" true
  else
    bad "$v: pull request on a merge-queue branch defers" "gh log: [$GHLOG]"
  fi

  run_defer push '{"version":"0.7.18","deferValidate":["push"]}' '[{"type":"merge_queue"}]'
  expect "$v: push on a merge-queue branch defers" true

  for e in pull_request push; do
    run_defer "$e" '{"version":"0.7.18","deferValidate":["pull_request","push"]}' '[{"type":"merge_queue"}]'
    expect "$v: both events listed, $e defers" true
  done

  run_defer merge_group '{"version":"0.7.18","deferValidate":["pull_request","push","merge_group"]}' \
    '[{"type":"merge_queue"}]'
  expect "$v: a merge-queue run never defers" false no-gh

  for C in '{"version":"0.7.18"}' '{"version":"0.7.18","deferValidate":[]}' \
           '{"version":"0.7.18","deferValidate":"pull_request"}' \
           '{"version":"0.7.18","deferValidate":{"pull_request":true}}' '{not json' '[]' -none-; do
    run_defer pull_request "$C" '[{"type":"merge_queue"}]'
    expect "$v: setting [$C] does not defer and makes no API call" false no-gh
  done

  run_defer pull_request '{"version":"0.7.18","deferValidate":["push"]}' '[{"type":"merge_queue"}]'
  expect "$v: unlisted event does not defer" false no-gh

  run_defer pull_request '{"version":"0.7.18","deferValidate":["pull_request"]}' \
    '{"message":"Resource not accessible by integration"}' 1
  expect "$v: refused or failed rules read does not defer" false

  for R in 'not json' '[]' '[{"type":"pull_request"},{"type":"required_status_checks"}]' '{"type":"merge_queue"}'; do
    run_defer pull_request '{"version":"0.7.18","deferValidate":["pull_request"]}' "$R"
    expect "$v: rules [$R] do not defer" false
  done

  # --- Validate and its replacement step ------------------------------------------------
  validate_block="$(step_part "$wf" Validate -)" || validate_block=""
  deferred_block="$(step_part "$wf" "Validate deferred to the merge queue" -)" || deferred_block=""
  deferred_run="$(step_part "$wf" "Validate deferred to the merge queue" run)" || deferred_run=""
  printf '%s\n' "$deferred_run" > "$TMP/deferred.sh"
  rc=0; out="$(bash "$TMP/deferred.sh" 2>/dev/null)" || rc=$?
  if grep -qxF "        if: steps.defer.outputs.defer != 'true'" <<<"$validate_block" \
    && [ "$(grep -cxF '      - name: Validate deferred to the merge queue' "$wf")" = 1 ] \
    && grep -qxF "        if: steps.defer.outputs.defer == 'true'" <<<"$deferred_block" \
    && [ -n "$deferred_run" ] && [ "$rc" = 0 ] && [[ "$out" == *"deferred to the merge queue"* ]]; then
    ok "$v: conditions on Validate and the deferral step"
  else
    bad "$v: conditions on Validate and the deferral step" "rc=$rc out=[$out] validate: [$validate_block] deferred: [$deferred_block]"
  fi

  for s in "Drift gate" "Kit self-test" "Install dependencies" "Drift ratchet (burn-down counts)" "Merge queue deferral"; do
    block="$(step_part "$wf" "$s" -)" || { bad "$v: $s has no if: key" "step not found"; continue; }
    if grep -qE '^        if:' <<<"$block"; then
      bad "$v: $s has no if: key" "[$block]"
    else
      ok "$v: $s has no if: key"
    fi
  done
done

# --- stamping writes no deferValidate --------------------------------------------------
R="$TMP/fresh"
mkdir -p "$R/src"
(cd "$R" && git init -q && git config core.hooksPath /dev/null \
  && printf '{"name":"fix","scripts":{"build":"next build"}}' > package.json \
  && printf '{}' > tsconfig.json \
  && printf '{"lockfileVersion":3}' > package-lock.json \
  && printf 'export const a = 1;\n' > src/a.ts) >/dev/null 2>&1
rc=0; bash "$DIR/stamp.sh" "$R" --profile nextjs >"$TMP/stamp.log" 2>&1 || rc=$?
if [ "$rc" = 0 ] && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(not (isinstance(d, dict) and "deferValidate" not in d))' \
  "$R/.quality-kit.json" 2>/dev/null; then
  ok "a fresh stamp carries no deferValidate"
else
  bad "a fresh stamp carries no deferValidate" "rc=$rc $(cat "$R/.quality-kit.json" 2>/dev/null || true) $(cat "$TMP/stamp.log")"
fi

# --- README.md documents deferValidate --------------------------------------------------
readme="$(python3 - "$DIR/../README.md" <<'PY'
import sys
lines = open(sys.argv[1]).read().split("\n")
start = lines.index("## .quality-kit.json (written into each stamped repo)")
section = []
for l in lines[start + 1:]:
    if l.startswith("## "):
        break
    section.append(l)
bullet = any(l.startswith("- `deferValidate`") for l in section)
joined = " ".join(l.strip() for l in lines)
sys.exit(not (bullet
    and "Validate deferred to the merge queue" in joined
    and 'A repo that lists `push` loses its only full-suite run unless `unitSelection.mergeGroup` is `"full"`.' in joined))
PY
)" && ok "README bullet and full-suite warning" || bad "README bullet and full-suite warning" "README.md lacks the deferValidate docs$readme"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
