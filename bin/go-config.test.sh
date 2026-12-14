#!/usr/bin/env bash
# What: tests for go-config.py: the generated .golangci.yml is deterministic, built from the
#       contract, strict about it, and (armed control, needs golangci-lint) depguard really
#       reports a sibling-system import until the contract's may_import lists it.
# Where: quality-kit/bin.
# Why:  the stamped config is the only thing the linter reads; a contract key that silently did
#       nothing, or a rule that never fires, would leave the import boundary open.
# Usage: bash bin/go-config.test.sh     (GOLANGCI_BIN overrides the binary for the armed control)
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
KIT="$(dirname "$DIR")"
GEN="$DIR/go-config.py"
# shellcheck source=go/PINS
. "$KIT/go/PINS"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
gen() { python3 -I "$GEN" "$KIT" "$T" "$@"; } # gen <contract>

# --- the skeleton: one main rule, standard library only ---
gen "$KIT/go/go-contract.json" >"$T/skel.yml"
rules="$(grep -c '^          list-mode: strict$' "$T/skel.yml" || true)"
[ "$rules" = 1 ] && grep -qx '        "main":' "$T/skel.yml" \
  && grep -qx '          allow: \["\$gostd"\]' "$T/skel.yml" \
  && [ "$(grep -c '^          allow:' "$T/skel.yml")" = 1 ] \
  && ok "the skeleton contract yields one main rule allowing only \$gostd" \
  || bad "the skeleton contract yields one main rule allowing only \$gostd" "$(grep -A4 depguard "$T/skel.yml" | tr '\n' ' ')"

# --- two systems: A's rule omits B unless A lists it ---
cat >"$T/two.json" <<'JSON'
{"module": "example.com/x",
 "systems": {"internal/a": {"may_import": ["internal/leaf"]}, "internal/b": {}},
 "modules": {"golang.org/x/sys": "SO_PEERCRED on non-linux"}}
JSON
gen "$T/two.json" >"$T/two.yml"
a="$(grep -A3 '^        "internal/a":' "$T/two.yml" | grep allow:)"
b="$(grep -A3 '^        "internal/b":' "$T/two.yml" | grep allow:)"
[ "$(grep -c '^          list-mode: strict$' "$T/two.yml")" = 3 ] \
  && [[ "$a" == *'"example.com/x/internal/leaf$"'* && "$a" != *internal/b* && "$a" == *'"golang.org/x/sys$"'* ]] \
  && [[ "$b" != *internal/a* && "$b" != *leaf* && "$b" == *'"golang.org/x/sys/"'* ]] \
  && grep -qx '          allow: \["\$gostd", "example.com/x\$", "example.com/x/", "golang.org/x/sys\$", "golang.org/x/sys/"\]' "$T/two.yml" \
  && ok "two systems yield two rules plus main; A omits B" \
  || bad "two systems yield two rules plus main; A omits B" "a=[$a] b=[$b]"

# --- a nested system is carved out of its parent's files ---
printf '{"module": "m.io/x", "systems": {"p": {}, "p/q": {}}}\n' >"$T/nest.json"
gen "$T/nest.json" | grep -qx '          files: \["\*\*/p/\*\*", "!\*\*/p/q/\*\*"\]' \
  && ok "a nested system is excluded from its parent's files" \
  || bad "a nested system is excluded from its parent's files" "no negated child glob"

# --- determinism ---
gen "$T/two.json" >"$T/two2.yml"
cmp -s "$T/two.yml" "$T/two2.yml" && ok "two runs give identical bytes" || bad "two runs give identical bytes" "outputs differ"
# key order in the file must not matter either
printf '{"modules": {"golang.org/x/sys": "SO_PEERCRED on non-linux"}, "systems": {"internal/b": {}, "internal/a": {"may_import": ["internal/leaf"]}}, "module": "example.com/x"}\n' >"$T/two-shuffled.json"
gen "$T/two-shuffled.json" | cmp -s - "$T/two.yml" && ok "contract key order does not change the output" || bad "contract key order does not change the output" "outputs differ"

# --- refusals exit 2 and name the culprit ---
refuses() { # refuses <name> <contract-text> <must-appear>
  local rc=0 out
  printf '%s\n' "$2" >"$T/bad.json"
  out="$(gen "$T/bad.json" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" = 2 ] && [[ "$out" == *"$3"* ]] && ok "$1" || bad "$1" "exit $rc: $out"
}
refuses "an unknown top-level key exits 2 and names it" '{"module": "", "systems": {}, "modules": {}, "bogus": 1}' "'bogus'"
refuses "an unknown system key exits 2 and names it" '{"module": "m", "systems": {"a": {"mayimport": []}}}' "'mayimport'"
refuses "systems without a module exit 2" '{"systems": {"a": {}}}' "need a module"
refuses "an external module without a reason exits 2" '{"modules": {"golang.org/x/sys": ""}}' "needs a reason"
refuses "a glob in a system path exits 2" '{"module": "m", "systems": {"a/**": {}}}' "'a/**'"
refuses "a parent-directory path exits 2" '{"module": "m", "systems": {"a": {"may_import": ["../b"]}}}' "'../b'"
refuses "an empty contract file exits 2" '' "cannot read the contract"
refuses "a contract that is not an object exits 2" '[]' "not a JSON object"
refuses "invalid JSON exits 2" '{' "cannot read the contract"
printf '{}\n' >"$T/partial.json"
gen "$T/partial.json" | cmp -s - "$T/skel.yml" \
  && ok "an empty object is the skeleton: every key defaults" \
  || bad "an empty object is the skeleton: every key defaults" "output differs from the skeleton's"
rc=0; python3 -I "$GEN" "$KIT" "$T/none" >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && ok "a repo without .quality/go-contract.json exits 2" || bad "a repo without .quality/go-contract.json exits 2" "exit $rc"
mkdir -p "$T/repo/.quality"
cp "$T/two.json" "$T/repo/.quality/go-contract.json"
python3 -I "$GEN" "$KIT" "$T/repo" | cmp -s - "$T/two.yml" \
  && ok "the contract is read from <repo>/.quality/go-contract.json by default" \
  || bad "the contract is read from <repo>/.quality/go-contract.json by default" "output differs from the explicit path"

# --- the real linter ---
if [ -n "${GOLANGCI_BIN:-}" ]; then GL="$GOLANGCI_BIN"
elif command -v golangci-lint >/dev/null 2>&1; then GL=golangci-lint
else
  echo "SKIP golangci-lint checks (set GOLANGCI_BIN to golangci-lint $GOLANGCI_VERSION)"
  [ "$fail" = 0 ] && { echo "ALL PASS"; exit 0; } || { echo FAILURES; exit 1; }
fi
GL="$(command -v "$GL")"
case "$GL" in /*) ;; *) GL="$PWD/$GL" ;; esac
v="$("$GL" --version 2>&1 || true)"
case "$v" in
  "golangci-lint has version $GOLANGCI_VERSION "*) ;;
  *) echo "FAIL golangci-lint is the pinned $GOLANGCI_VERSION: $GL reports '$v'"; exit 2 ;;
esac
export GOTOOLCHAIN=local

gen "$T/two.json" >"$T/verify.yml"
"$GL" config verify --config "$T/verify.yml" >"$T/verify.out" 2>&1 \
  && ok "golangci-lint config verify accepts the generated config" \
  || bad "golangci-lint config verify accepts the generated config" "$(tr '\n' ' ' <"$T/verify.out")"

# Armed control: the fixture's incorrect.go (a store importing the sibling system cache) is
# reported by depguard under the generated config; adding cache to store's may_import silences it.
FXD="$KIT/go/rule-fixtures"
M="$T/mod"
mkdir -p "$M/$(head -n 1 "$FXD/depguard/place")"
cp -R "$FXD/depguard/internal" "$M/"
cp "$FXD/depguard/incorrect.go" "$M/$(head -n 1 "$FXD/depguard/place")/"
module="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["module"])' "$FXD/contract.json")"
printf 'module %s\n\ngo %s\n' "$module" "$GO_VERSION" >"$M/go.mod"
# depguard_count <contract> — depguard issues golangci-lint reports on $M; fails on a tool error.
depguard_count() {
  local rc=0
  gen "$1" >"$T/armed.yml"
  (cd "$M" && "$GL" run --config "$T/armed.yml" --enable-only depguard --issues-exit-code 0 \
    --show-stats=false --output.text.path "$T/armed.out" ./... >"$T/armed.err" 2>&1) || rc=$?
  [ "$rc" = 0 ] || { echo "golangci-lint exited $rc: $(tr '\n' ' ' <"$T/armed.err")" >&2; return 1; }
  grep -c '(depguard)' "$T/armed.out" || true
}
n0="$(depguard_count "$FXD/contract.json")" || n0=error
grep -q "internal/cache' is not allowed from list 'internal/store'" "$T/armed.out" && named=1 || named=0
python3 -I - "$FXD/contract.json" "$T/allowed.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["systems"]["internal/store"]["may_import"].append("internal/cache")
json.dump(c, open(sys.argv[2], "w"))
PY
n1="$(depguard_count "$T/allowed.json")" || n1=error
[ "$n0" = 1 ] && [ "$named" = 1 ] && [ "$n1" = 0 ] \
  && ok "armed control: depguard reports the sibling-system import, may_import silences it" \
  || bad "armed control: depguard reports the sibling-system import, may_import silences it" "reported $n0 before, $n1 after listing it"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
