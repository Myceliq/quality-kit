#!/usr/bin/env bash
# What: tests for go-config.py: the generated .golangci.yml is deterministic, built from the
#       contract, strict about it, and (armed control, needs golangci-lint) depguard really
#       reports a sibling-system import until the contract's may_import lists it.
# Where: quality-kit/bin.
# Why:  the stamped config is the only thing the linter reads; a contract key that silently did
#       nothing, or a rule that never fires, would leave the import boundary open.
# Usage: bash bin/go-config.test.sh     (GOLANGCI_BIN overrides the binary for the armed control)
# selftest-lane: golangci-lint
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
KIT="$(dirname "$DIR")"
GEN="$DIR/go-config.py"
# shellcheck source=go/PINS
. "$KIT/go/PINS"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
# shellcheck source=go/toolchain-test.sh
. "$KIT/go/toolchain-test.sh"

T="$(mktemp -d)"
holder=""
release_lock() {
  local was_alive=0 spid=""
  if [ -n "${holder:-}" ]; then
    if kill -0 "$holder" 2>/dev/null; then was_alive=1; fi
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    holder=""
  fi
  if [ -f "${T:-}/holder-sleep.pid" ]; then
    if [ "$was_alive" = 1 ]; then
      spid="$(cat "$T/holder-sleep.pid" 2>/dev/null || true)"
      [ -z "$spid" ] || kill "$spid" 2>/dev/null || true
    fi
    rm -f "$T/holder-sleep.pid"
  fi
}
linter=""
cleanup() {
  [ -z "$linter" ] || kill "$linter" 2>/dev/null || true
  release_lock
  rm -rf "$T"
}
trap cleanup EXIT
gen() { python3 -I "$GEN" "$KIT" "$T" "$@"; } # gen <contract>

# --- the skeleton: one main rule, standard library only ---
gen "$KIT/go/go-contract.json" >"$T/skel.yml"
rules="$(grep -c '^          list-mode: strict$' "$T/skel.yml" || true)"
[ "$rules" = 1 ] && grep -qxF '          files: ["$all"]' "$T/skel.yml" \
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
gen "$T/nest.json" >"$T/nest.yml"
grep -qxF '          files: ["${base-path}/p/**", "!${base-path}/p/q/**"]' "$T/nest.yml" \
  && ok "a nested system is excluded from its parent's files, anchored at the module dir" \
  || bad "a nested system is excluded from its parent's files, anchored at the module dir" "no anchored negated child glob"
grep -q '\*\*/' "$T/nest.yml" && bad "no system glob is unanchored" "$(grep -n '\*\*/' "$T/nest.yml" | head -3)" || ok "no system glob is unanchored"
grep -qx 'run:' "$T/nest.yml" && grep -qx '  relative-path-mode: gomod' "$T/nest.yml" \
  && ok "the config makes \${base-path} the go.mod directory" || bad "the config makes \${base-path} the go.mod directory" "run.relative-path-mode: gomod is missing"
grep -qx '  allow-serial-runners: true' "$T/nest.yml" \
  && ok "the config sets run.allow-serial-runners: true" || bad "the config sets run.allow-serial-runners: true" "run.allow-serial-runners: true is missing"
# a parent is denied its nested system unless it lists it
[ "$(grep -c 'pkg: "m.io/x/p/q' "$T/nest.yml")" = 2 ] && grep -q 'system p/q is not in may_import of p' "$T/nest.yml" \
  && ok "a parent system denies its nested system" || bad "a parent system denies its nested system" "no deny entries"
printf '{"module": "m.io/x", "systems": {"p": {"may_import": ["p/q"]}, "p/q": {}}}\n' >"$T/nest-ok.json"
gen "$T/nest-ok.json" >"$T/nest-ok.yml"
grep -q 'deny:' "$T/nest-ok.yml" && bad "a listed nested system is not denied" "deny entries present" || ok "a listed nested system is not denied"
grep -qxF '        "p":' "$T/nest-ok.yml" && grep -qxF '        "p/q":' "$T/nest-ok.yml" \
  && ok "a nested system listed in may_import still gets its own rule" || bad "a nested system listed in may_import still gets its own rule" "$(grep '^        "' "$T/nest-ok.yml" | tr '\n' ' ')"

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
refuses "a dot path segment exits 2" '{"module": "m", "systems": {"a/./b": {}}}' "'a/./b'"
refuses "an external module key is called an external module" '{"modules": {"a b": "why"}}' "external module 'a b'"
refuses "a parent-directory path exits 2" '{"module": "m", "systems": {"a": {"may_import": ["../b"]}}}' "'../b'"
refuses "an empty contract file exits 2" '' "cannot read the contract"
refuses "a contract that is not an object exits 2" '[]' "not a JSON object"
refuses "invalid JSON exits 2" '{' "cannot read the contract"
printf '{}\n' >"$T/partial.json"
gen "$T/partial.json" | cmp -s - "$T/skel.yml" \
  && ok "an empty object is the skeleton: every key defaults" \
  || bad "an empty object is the skeleton: every key defaults" "output differs from the skeleton's"
rc=0; out="$(python3 -I "$GEN" "$T/no-such-kit" "$T" "$T/two.json" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"cannot read the base config"* && "$out" != *Traceback* ]] \
  && ok "a wrong kit dir exits 2 with a message, not a traceback" || bad "a wrong kit dir exits 2 with a message, not a traceback" "exit $rc: $out"
# `$` matches before a trailing newline: a path that ends in one is not a plain path
for c in '{"module": "example.com/x", "systems": {"internal/store\n": {}}}' \
         '{"module": "example.com/app\n", "modules": {"example.com/app": "why"}}' \
         '{"module": "example.com/x", "systems": {"a": {"may_import": ["..\n"]}}}'; do
  printf '%s\n' "$c" >"$T/nl.json"
  rc=0; out="$(python3 -I "$GEN" "$KIT" "$T" "$T/nl.json" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" = 2 ] && [[ "$out" == *"not a plain relative path"* && "$out" != *Traceback* ]] \
    && ok "a path with a trailing newline is refused: ${c:0:60}" || bad "a path with a trailing newline is refused: ${c:0:60}" "exit $rc: $out"
done
# a system named main gets its own rule beside the catch-all, not a duplicate key
printf '{"module": "example.com/x", "systems": {"main": {}}}\n' >"$T/main.json"
gen "$T/main.json" >"$T/main.yml"
# outcome, not key names: two rules, the system's selecting its directory under the restricted allow
# list, the catch-all selecting everything else (and excluding that directory)
mainrule="$(grep -A3 '^        "main":$' "$T/main.yml")"
[ "$(grep -c '^          list-mode: strict$' "$T/main.yml")" = 2 ] \
  && [ "$(grep -c '^        "' "$T/main.yml")" = 2 ] \
  && [ "$(grep -c '^        "main":$' "$T/main.yml")" = 1 ] \
  && grep -qxF '          files: ["${base-path}/main/**"]' <<<"$mainrule" \
  && grep -qxF '          allow: ["$gostd", "example.com/x/main$", "example.com/x/main/"]' <<<"$mainrule" \
  && grep -qxF '          files: ["$all", "!${base-path}/main/**"]' "$T/main.yml" \
  && ok "a system named main is one rule, and the catch-all excludes its directory" \
  || bad "a system named main is one rule, and the catch-all excludes its directory" "$(grep -A3 '^        "' "$T/main.yml" | tr '\n' ' ')"
# go.mod is read by the go command itself (go mod edit -json), so nothing here can disagree with Go's
# own parser. Without go the contract cannot be checked and the script refuses.
mkdir -p "$T/gm" "$T/empty"
printf 'module example.com/real\n' >"$T/gm/go.mod"
rc=0; out="$(PATH="$T/empty" "$(command -v python3)" -I "$GEN" --module "$T/gm/go.mod" 2>&1)" || rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"go is not on PATH"* && "$out" != *Traceback* ]] \
  && ok "go.mod: with no go on PATH the module read refuses" || bad "go.mod: with no go on PATH the module read refuses" "exit $rc: $out"
# on PATH but not launchable (a shim whose interpreter is gone): a refusal naming the file, no traceback.
# Needs no real go, so it runs on every host.
mkdir -p "$T/badgo"; printf '#!/nonexistent/interpreter\n' >"$T/badgo/go"; chmod +x "$T/badgo/go"
printf 'module example.com/real\n' >"$T/badgo/go.mod"
rc=0; out="$(PATH="$T/badgo" "$(command -v python3)" -I "$GEN" --module "$T/badgo/go.mod" 2>&1)" || rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"cannot run $T/badgo/go"* && "$out" != *Traceback* ]] \
  && ok "go.mod: an unlaunchable go is a refusal naming it" || bad "go.mod: an unlaunchable go is a refusal naming it" "exit $rc: $out"
GOMISS="$(go_missing go)"
if [ -z "$GOMISS" ]; then
  # gm <go.mod text>: sets GM_RC, GM_OUT (stdout) and GM_ERR (stderr), so the exit status is asserted
  gm() { printf '%b' "$1" >"$T/gm/go.mod"; GM_RC=0; GM_OUT="$(python3 -I "$GEN" --module "$T/gm/go.mod" 2>"$T/gm.err")" || GM_RC=$?; GM_ERR="$(cat "$T/gm.err")"; }
  gm_is() { # <name> <go.mod text> <module>: exit 0 and the path alone on stdout
    gm "$2"
    [ "$GM_RC" = 0 ] && [ "$GM_OUT" = "$3" ] && [ -z "$GM_ERR" ] && ok "go.mod: $1" || bad "go.mod: $1" "rc=$GM_RC out=[$GM_OUT] err=[$GM_ERR]"
  }
  gm_refused() { # <name> <go.mod text> <stderr needle>: exit 2, nothing on stdout
    gm "$2"
    [ "$GM_RC" = 2 ] && [ -z "$GM_OUT" ] && [[ "$GM_ERR" == *"$3"* && "$GM_ERR" != *Traceback* ]] && ok "go.mod: $1" || bad "go.mod: $1" "rc=$GM_RC out=[$GM_OUT] err=[$GM_ERR]"
  }
  gm_is "a module-looking line in an exclude block before the module line is ignored" 'exclude (\n\tmodule v1.0.0\n)\nmodule example.com/real\n' example.com/real
  gm_is "unspaced exclude( ... ) and module( ... ) are read as go reads them" 'exclude(\n\tmodule v1.0.0\n)\nmodule(\n\texample.com/real\n)\n' example.com/real
  gm_is "a block closed by )//comment does not desync" 'exclude (\n\tmodule v1.0.0\n)//c\nmodule example.com/real\n' example.com/real
  gm_is "an indented module, a trailing comment and CRLF" 'require (\n  module v1.2.3\n)\n\n  module\texample.com/real // c\r\n' example.com/real
  gm_is "a quoted module path" 'module "example.com/real"\n' example.com/real
  gm_is "a Unicode line separator inside a // comment hides nothing" 'module example.com/real\n// a\xe2\x80\xa8module v1.0.0\n' example.com/real
  gm_is "a Unicode line separator cannot smuggle a module out of a comment" '// x\xe2\x80\xa8module v1.0.0\nmodule example.com/real\n' example.com/real
  gm_refused "two module directives are refused" 'module a.io/x\nmodule a.io/y\n' "go cannot parse"
  gm_refused "a go.mod with only a look-alike in a block declares no module" 'exclude (\n\tmodule v1.0.0\n)\n' "declares no module"
  gm_refused "a malformed module line is refused" 'module a b c\n' "go cannot parse"
  # the look-alike cannot stand in for the contract's module either
  mkdir -p "$T/gm2"; printf 'exclude (\n\tmodule v1.0.0\n)\nmodule example.com/real\n' >"$T/gm2/go.mod"
  printf '{"module": "v1.0.0", "modules": {"example.com/real": "why"}}\n' >"$T/gm2.json"
  rc=0; out="$(python3 -I "$GEN" "$KIT" "$T/gm2" "$T/gm2.json" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" = 2 ] && [[ "$out" == *"is not the go.mod's module"* ]] \
    && ok "a contract module taken from a block's look-alike line is refused" || bad "a contract module taken from a block's look-alike line is refused" "exit $rc: $out"
  # the contract's module is the go.mod's
  mkdir -p "$T/mm"; printf 'module example.com/real\n\ngo 1.27\n' >"$T/mm/go.mod"
  printf '{"module": "example.com/other"}\n' >"$T/mm.json"
  rc=0; out="$(python3 -I "$GEN" "$KIT" "$T/mm" "$T/mm.json" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" = 2 ] && [[ "$out" == *"is not the go.mod's module"* ]] \
    && ok "a contract module that is not go.mod's is refused" || bad "a contract module that is not go.mod's is refused" "exit $rc: $out"
  printf '{"module": "example.com/real"}\n' >"$T/mm.json"
  python3 -I "$GEN" "$KIT" "$T/mm" "$T/mm.json" >/dev/null 2>&1 \
    && ok "a contract module equal to go.mod's is accepted" || bad "a contract module equal to go.mod's is accepted" "refused"
  # a relative PATH entry means the caller's directory, not the empty one go runs in
  mkdir -p "$T/relpath/rel/bin"
  printf '#!/bin/sh\nexec %s "$@"\n' "$(command -v go)" >"$T/relpath/rel/bin/go"; chmod +x "$T/relpath/rel/bin/go"
  printf 'module example.com/real\n' >"$T/relpath/go.mod"
  rc=0; out="$(cd "$T/relpath" && PATH=rel/bin "$(command -v python3)" -I "$GEN" --module go.mod 2>&1)" || rc=$?
  [ "$rc" = 0 ] && [ "$out" = example.com/real ] \
    && ok "go.mod: a go found through a relative PATH entry is run" || bad "go.mod: a go found through a relative PATH entry is run" "exit $rc: $out"
  # go quotes a line it cannot parse, so a go.mod symlinked at another file would print that file
  mkdir -p "$T/ln"; printf 'TOKEN-abc123\n' >"$T/ln-secret"; ln -s "$T/ln-secret" "$T/ln/go.mod"
  for mode in --module --fields; do
    rc=0; out="$(python3 -I "$GEN" "$mode" "$T/ln/go.mod" 2>&1)" || rc=$?
    [ "$rc" = 2 ] && [[ "$out" == *"symlink or not a regular file"* && "$out" != *TOKEN* ]] \
      && ok "go.mod: a symlinked go.mod is refused unread ($mode)" || bad "go.mod: a symlinked go.mod is refused unread ($mode)" "exit $rc: $out"
  done
  printf '{"module": "example.com/real"}\n' >"$T/ln.json"
  rc=0; out="$(python3 -I "$GEN" "$KIT" "$T/ln" "$T/ln.json" 2>&1)" || rc=$?
  [ "$rc" = 2 ] && [[ "$out" == *"symlink or not a regular file"* && "$out" != *TOKEN* ]] \
    && ok "go.mod: a symlinked go.mod is refused unread when rendering" || bad "go.mod: a symlinked go.mod is refused unread when rendering" "exit $rc: $out"
  rm "$T/ln/go.mod"; ln -s "$T/nowhere" "$T/ln/go.mod"
  rc=0; out="$(python3 -I "$GEN" "$KIT" "$T/ln" "$T/ln.json" 2>&1)" || rc=$?
  [ "$rc" = 2 ] && [[ "$out" == *"symlink or not a regular file"* ]] \
    && ok "go.mod: a dangling go.mod symlink is refused, not skipped" || bad "go.mod: a dangling go.mod symlink is refused, not skipped" "exit $rc: $out"
  # A module go.mod requires inside an allowed module's path is a module of its own: denied until listed.
  mkdir -p "$T/split"
  printf 'module example.com/m\n\ngo 1.27\n\nrequire (\n\texample.org/big v1.0.0\n\texample.org/big/sub v1.0.0 // indirect\n\texample.org/bigger v1.0.0\n)\n' >"$T/split/go.mod"
  printf '{"module": "example.com/m", "systems": {"a": {}}, "modules": {"example.org/big": "why"}}\n' >"$T/split.json"
  python3 -I "$GEN" "$KIT" "$T/split" "$T/split.json" >"$T/split.yml"
  [ "$(grep -c '^            - pkg: "example.org/big/sub[$/]"$' "$T/split.yml")" = 4 ] && ! grep -q 'pkg: "example.org/bigger' "$T/split.yml" \
    && ok "a required module nested in an allowed one is denied in every rule; a lookalike is not" \
    || bad "a required module nested in an allowed one is denied in every rule; a lookalike is not" "$(sed -n '/depguard/,/govet/p' "$T/split.yml" | tr '\n' ' ')"
  printf '{"module": "example.com/m", "systems": {"a": {}}, "modules": {"example.org/big": "why", "example.org/big/sub": "why too"}}\n' >"$T/split2.json"
  python3 -I "$GEN" "$KIT" "$T/split" "$T/split2.json" >"$T/split2.yml"
  ! grep -q '    deny:' "$T/split2.yml" && grep -q '"example.org/big/sub\$"' "$T/split2.yml" \
    && ok "listing the nested module in modules allows it" || bad "listing the nested module in modules allows it" "$(sed -n '/depguard/,/govet/p' "$T/split2.yml" | tr '\n' ' ')"
  # a module of its own under this module's path: <main> allows the whole module path and a may_import
  # entry could name its packages, so the rules cannot govern it; refused, whatever the contract lists
  mkdir -p "$T/ownsplit"
  printf 'module example.com/m\n\ngo 1.27\n\nrequire example.com/m/sdk v1.0.0\n' >"$T/ownsplit/go.mod"
  for c in '{"module": "example.com/m", "systems": {"a": {}}, "modules": {}}' \
           '{"module": "example.com/m", "systems": {"a": {"may_import": ["sdk/client"]}}, "modules": {}}' \
           '{"module": "example.com/m", "systems": {"a": {}}, "modules": {"example.com/m/sdk": "versioned on its own"}}'; do
    printf '%s\n' "$c" >"$T/ownsplit.json"
    rc=0; out="$(python3 -I "$GEN" "$KIT" "$T/ownsplit" "$T/ownsplit.json" 2>&1 >/dev/null)" || rc=$?
    [ "$rc" = 2 ] && [[ "$out" == *"requires example.com/m/sdk, a module inside this module's own path"* || "$out" == *"sits inside the contract's own module"* ]] \
      && ok "a required module under the own module path is refused (${c:46:40})" \
      || bad "a required module under the own module path is refused (${c:46:40})" "exit $rc: $out"
  done
else
  go_unavailable "go.mod parsing cases" "$GOMISS"
fi
# the rules repeat the module list per system, so both counts are bounded before anything is expanded
python3 - "$T/big.json" <<'PY'
import json, sys
json.dump({"module": "example.com/x", "systems": {f"s{i}": {} for i in range(257)}, "modules": {}}, open(sys.argv[1], "w"))
PY
rc=0; out="$(python3 -I "$GEN" "$KIT" "$T" "$T/big.json" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"257 systems"*"limit is 256"* ]] \
  && ok "a contract over the system limit is refused" || bad "a contract over the system limit is refused" "exit $rc: $out"
python3 - "$T/big.json" <<'PY'
import json, sys
json.dump({"module": "example.com/x", "modules": {f"example.org/m{i}": "why" for i in range(257)}}, open(sys.argv[1], "w"))
PY
rc=0; out="$(python3 -I "$GEN" "$KIT" "$T" "$T/big.json" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"257 modules"*"limit is 256"* ]] \
  && ok "a contract over the module limit is refused" || bad "a contract over the module limit is refused" "exit $rc: $out"
python3 - "$T/big.json" <<'PY'
import json, sys
json.dump({"module": "example.com/x", "systems": {"a": {"may_import": [f"p{i}" for i in range(257)]}}}, open(sys.argv[1], "w"))
PY
rc=0; out="$(python3 -I "$GEN" "$KIT" "$T" "$T/big.json" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"lists 257 entries; the limit is 256"* ]] \
  && ok "a may_import over the entry limit is refused" || bad "a may_import over the entry limit is refused" "exit $rc: $out"
python3 - "$T/big.json" <<'PY'
import json, sys
json.dump({"module": "example.com/" + "x" * 600}, open(sys.argv[1], "w"))
PY
rc=0; out="$(python3 -I "$GEN" "$KIT" "$T" "$T/big.json" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"longer than 512 bytes"* ]] \
  && ok "a contract path over the length limit is refused" || bad "a contract path over the length limit is refused" "exit $rc: $out"
# within every count and length, the product still multiplies: the generated rules are bounded in bytes too
python3 - "$T/big.json" <<'PY'
import json, sys
json.dump({"module": "example.com/x", "systems": {f"s{i}": {} for i in range(256)},
           "modules": {f"example.org/{'m' * 200}{i}": "why" for i in range(256)}}, open(sys.argv[1], "w"))
PY
rc=0; out="$(python3 -I "$GEN" "$KIT" "$T" "$T/big.json" 2>&1 >/dev/null)" || rc=$?
[ "$rc" = 2 ] && [[ "$out" == *"exceed"*"bytes"* ]] \
  && ok "generated rules over the byte bound are refused" || bad "generated rules over the byte bound are refused" "exit $rc: ${out:0:300}"
# a modules entry that is, contains or sits inside the module switches every system boundary off
for k in example.com/x example.com example.com/x/internal/a; do
  printf '{"module": "example.com/x", "systems": {"internal/a": {}}, "modules": {"%s": "shared helpers"}}\n' "$k" >"$T/selfmod.json"
  rc=0; out="$(python3 -I "$GEN" "$KIT" "$T" "$T/selfmod.json" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" = 2 ] && [[ "$out" == *"external module '$k'"*"own module"* && "$out" != *Traceback* ]] \
    && ok "a modules entry $k is refused" || bad "a modules entry $k is refused" "exit $rc: $out"
done
printf '{"module": "example.com/x", "modules": {"example.com/xy": "a sibling module"}}\n' >"$T/sibling.json"
python3 -I "$GEN" "$KIT" "$T" "$T/sibling.json" >/dev/null 2>&1 \
  && ok "a lookalike module (example.com/xy) is accepted" || bad "a lookalike module (example.com/xy) is accepted" "refused"
rc=0; python3 -I "$GEN" "$KIT" "$T/none" >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && ok "a repo without .quality/go-contract.json exits 2" || bad "a repo without .quality/go-contract.json exits 2" "exit $rc"
mkdir -p "$T/repo/.quality"
cp "$T/two.json" "$T/repo/.quality/go-contract.json"
python3 -I "$GEN" "$KIT" "$T/repo" | cmp -s - "$T/two.yml" \
  && ok "the contract is read from <repo>/.quality/go-contract.json by default" \
  || bad "the contract is read from <repo>/.quality/go-contract.json by default" "output differs from the explicit path"

# --- the real linter ---
# A golangci-lint that is named or on PATH but is not the pin (or cannot run) is refused, exit 2, as
# go/golangci-rules.test.sh refuses it; one that is not there at all, or a go that is not the pin, is
# go/toolchain-test.sh's call.
GLMISS="$(go_missing go)"
if [ -n "${GOLANGCI_BIN:-}" ] || command -v golangci-lint >/dev/null 2>&1; then
  GL="$(command -v "${GOLANGCI_BIN:-golangci-lint}")" || { echo "FAIL golangci-lint is runnable: $GOLANGCI_BIN not found"; exit 2; }
  case "$GL" in /*) ;; *) GL="$PWD/$GL" ;; esac
  v="$("$GL" --version 2>&1 || true)"
  case "$v" in
    "golangci-lint has version $GOLANGCI_VERSION "*) ;;
    *) echo "FAIL golangci-lint is the pinned $GOLANGCI_VERSION: $GL reports '$v'"; exit 2 ;;
  esac
else
  GLMISS="golangci-lint${GLMISS:+ $GLMISS}"
fi
if [ -n "$GLMISS" ]; then
  go_unavailable "golangci-lint checks" "$GLMISS"
  [ "$fail" = 0 ] && { echo "ALL PASS"; exit 0; } || { echo FAILURES; exit 1; }
fi
export GOTOOLCHAIN=local

gen "$T/two.json" >"$T/verify.yml"
"$GL" config verify --config "$T/verify.yml" >"$T/verify.out" 2>&1 \
  && ok "golangci-lint config verify accepts the generated config" \
  || bad "golangci-lint config verify accepts the generated config" "$(tr '\n' ' ' <"$T/verify.out")"

# gofile <dir> <package> <file> [import] — a Go file, blank-importing <import> when given.
gofile() {
  mkdir -p "$1"
  { printf '// Package %s is a depguard test file.\npackage %s\n' "$2" "$2"
    [ -z "${4:-}" ] || printf '\nimport _ "%s"\n' "$4"; } >"$1/$3"
}
# reported <module-dir> <contract> — the sorted files depguard reports there under the config
# generated from <contract> and that dir's go.mod; a golangci-lint failure prints its stderr and fails.
reported() {
  local rc=0
  # rendered for the module dir itself, so its go.mod's requires shape the rules as a stamp's would
  python3 -I "$GEN" "$KIT" "$1" "$2" >"$T/armed.yml"
  (cd "$1" && "$GL" run --config "$T/armed.yml" --enable-only depguard --issues-exit-code 0 \
    --show-stats=false --output.text.path "$T/armed.out" ./... >"$T/armed.err" 2>&1) || rc=$?
  [ "$rc" = 0 ] || { echo "golangci-lint exited $rc: $(tr '\n' ' ' <"$T/armed.err")" >&2; return 1; }
  cut -d: -f1 "$T/armed.out" | { grep '\.go$' || true; } | sort -u | paste -sd' ' -
}
armed() { # armed <name> <got> <want>
  [ "$2" = "$3" ] && ok "armed control: $1" || bad "armed control: $1" "reported [$2], want [$3]"
}

# Armed control: the fixture's incorrect.go (a store importing the sibling system cache) is
# reported by depguard under the generated config; adding cache to store's may_import silences it.
# The module sits under a path that itself contains internal/store, and holds a NON-system
# x/internal/store: neither may fall under the system internal/store's rule (the globs are
# anchored at the go.mod directory, not matched anywhere in the path).
FXD="$KIT/go/rule-fixtures"
M="$T/internal/store/mod"
place="$(head -n 1 "$FXD/depguard/place")"
mkdir -p "$M/$place"
cp -R "$FXD/depguard/internal" "$M/"
cp "$FXD/depguard/incorrect.go" "$M/$place/"
gofile "$M/x/internal/store" store s.go example.com/fixture/internal/cache
module="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["module"])' "$FXD/contract.json")"
printf 'module %s\n\ngo %s\n' "$module" "$GO_VERSION" >"$M/go.mod"
got="$(reported "$M" "$FXD/contract.json")" || got="error: $got"
grep -q "internal/cache' is not allowed from list 'internal/store'" "$T/armed.out" && named=1 || named=0
armed "depguard reports the sibling-system import, and only in the system's own directory" "$got" "$place/incorrect.go"
[ "$named" = 1 ] && ok "armed control: the report names the rule that fired" || bad "armed control: the report names the rule that fired" "$(tr '\n' ' ' <"$T/armed.out")"
python3 -I - "$FXD/contract.json" "$T/allowed.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1]))
c["systems"]["internal/store"]["may_import"].append("internal/cache")
json.dump(c, open(sys.argv[2], "w"))
PY
got="$(reported "$M" "$T/allowed.json")" || got="error: $got"
armed "listing the sibling in may_import silences it" "$got" ""

# A system named main is its own rule, not shadowed by the catch-all: its sibling import is reported,
# while the same import from a file under no system is allowed.
MS="$T/mainsys"
mkdir -p "$MS"; printf 'module example.com/m\n\ngo %s\n' "$GO_VERSION" >"$MS/go.mod"
gofile "$MS/other" other o.go
gofile "$MS/main" mainsys f.go example.com/m/other
gofile "$MS/app" app a.go example.com/m/other
printf '{"module": "example.com/m", "systems": {"main": {}, "other": {}}}\n' >"$T/mainsys.json"
got="$(reported "$MS" "$T/mainsys.json")" || got="error: $got"
armed "a system named main is enforced, and files under no system are not" "$got" "main/f.go"

# Nested systems: p, p/q (may import c) and c. p/z/p/q is NOT the system p/q: it is part of p.
N="$T/nest"
printf 'module example.com/n\n\ngo %s\n' "$GO_VERSION" >"$N.mod" && mkdir -p "$N" && mv "$N.mod" "$N/go.mod"
gofile "$N/c" c c.go
gofile "$N/p/q" q f.go example.com/n/c
gofile "$N/p/z/p/q" q f.go example.com/n/c
gofile "$N/p" p f.go example.com/n/p/q
printf '{"module": "example.com/n", "systems": {"p": {}, "p/q": {"may_import": ["c"]}, "c": {}}}\n' >"$T/nest.json"
got="$(reported "$N" "$T/nest.json")" || got="error: $got"
armed "a deep p/z/p/q file is governed by p, and a parent may not import its nested system unless listed" "$got" "p/f.go p/z/p/q/f.go"
printf '{"module": "example.com/n", "systems": {"p": {"may_import": ["p/q"]}, "p/q": {"may_import": ["c"]}, "c": {}}}\n' >"$T/nest2.json"
got="$(reported "$N" "$T/nest2.json")" || got="error: $got"
armed "listing the nested system in the parent's may_import silences the parent's import" "$got" "p/z/p/q/f.go"

# A module nested in an allowed module's path is a module of its own: two local replacement modules,
# example.org/big and example.org/big/sub, required by go.mod; only big is in the contract.
SP="$T/splitmod"
mkdir -p "$SP/_big" "$SP/_sub" "$SP/app"
printf 'module example.com/s\n\ngo %s\n\nrequire (\n\texample.org/big v0.0.0\n\texample.org/big/sub v0.0.0\n)\n\nreplace example.org/big => ./_big\n\nreplace example.org/big/sub => ./_sub\n' "$GO_VERSION" >"$SP/go.mod"
printf 'module example.org/big\n\ngo %s\n' "$GO_VERSION" >"$SP/_big/go.mod"
printf 'module example.org/big/sub\n\ngo %s\n' "$GO_VERSION" >"$SP/_sub/go.mod"
gofile "$SP/_big" big b.go
gofile "$SP/_sub" sub s.go
gofile "$SP/app" app a.go example.org/big
gofile "$SP/app" app b.go example.org/big/sub
printf '{"module": "example.com/s", "modules": {"example.org/big": "the allowed one"}}\n' >"$T/splitmod.json"
got="$(reported "$SP" "$T/splitmod.json")" || got="error: $got"
armed "an import of a module nested in an allowed module's path is reported until it is listed" "$got" "app/b.go"
printf '{"module": "example.com/s", "modules": {"example.org/big": "the allowed one", "example.org/big/sub": "its own reason"}}\n' >"$T/splitmod2.json"
got="$(reported "$SP" "$T/splitmod2.json")" || got="error: $got"
armed "listing the nested module silences it" "$got" ""

# allow-serial-runners (#211): when another process holds $TMPDIR/golangci-lint.lock, a config
# without it exits 3 ("parallel golangci-lint is running"), while the generated config waits and
# exits 0. Private TMPDIR under $T so this neither disturbs nor depends on other runs.
if ! command -v flock >/dev/null 2>&1; then
  echo "SKIP allow-serial-runners lock wait (flock not on PATH)"
else
  LTMP="$T/lock-tmp"
  mkdir -p "$LTMP"
  python3 -I "$GEN" "$KIT" "$M" "$T/allowed.json" >"$T/serial.yml"
  grep -v '^  allow-serial-runners:' "$T/serial.yml" >"$T/noserial.yml"
  if cmp -s "$T/serial.yml" "$T/noserial.yml"; then
    bad "control: removing allow-serial-runners changes the generated config" "allow-serial-runners line not found"
  else
    # hold_lock <seconds> <label> — hold $LTMP/golangci-lint.lock in the background via flock
    # and wait (bounded) until flock -n observes it held.
    hold_lock() {
      local secs="$1" label="$2" prc
      rm -f "$T/holder-sleep.pid"
      flock -o -- "$LTMP/golangci-lint.lock" sh -c 'echo "$$" >"$1"; exec sleep "$2"' _ "$T/holder-sleep.pid" "$secs" </dev/null >/dev/null 2>&1 &
      holder=$!
      for _ in $(seq 50); do
        prc=0
        flock -n -E 75 -- "$LTMP/golangci-lint.lock" true 2>"$T/flock.err" || prc=$?
        if [ "$prc" = 75 ] && [ -s "$T/holder-sleep.pid" ]; then
          return 0
        elif [ "$prc" != 0 ] && [ "$prc" != 75 ]; then
          bad "$label: flock -n probe on golangci-lint.lock works" "exit $prc: $(tr '\n' ' ' <"$T/flock.err")"
          release_lock
          return 1
        fi
        sleep 0.05
      done
      bad "$label: flock held golangci-lint.lock before starting the linter" "lock not observed held"
      release_lock
      return 1
    }

    # Control first, while the lock is held. Use a generous hold duration (killed right after
    # the run) so slow startup or a short lock retry cannot outlast the holder.
    if hold_lock 20 "control"; then
      t0=$SECONDS
      rc=0
      (cd "$M" && TMPDIR="$LTMP" "$GL" run --config "$T/noserial.yml" --enable-only depguard \
        --issues-exit-code 0 --show-stats=false ./... >"$T/noserial.out" 2>&1) || rc=$?
      elapsed=$((SECONDS - t0))
      if [ "$rc" = 3 ] && grep -qF "parallel golangci-lint is running" "$T/noserial.out"; then
        ok "control: without allow-serial-runners, golangci-lint exits 3 while the lock is held"
      else
        still=no; prc=0
        flock -n -E 75 "$LTMP/golangci-lint.lock" true 2>/dev/null || prc=$?
        if [ "$prc" = 75 ]; then still=yes; fi
        alive=no
        if kill -0 "$holder" 2>/dev/null; then alive=yes; fi
        bad "control: without allow-serial-runners, golangci-lint exits 3 while the lock is held" \
          "exit $rc (elapsed=${elapsed}s, lock_held=$still, holder_alive=$alive): $(tr '\n' ' ' <"$T/noserial.out")"
      fi
      release_lock
    fi

    # Generated config: with allow-serial-runners: true it waits for the lock and then exits 0. A run that
    # ignored the lock would end while it is still held, so the lock is kept for more than twice as long as the
    # same run takes without a holder, and given up only after the linter was seen still waiting.
    lint_serial() {
      cd "$M" && TMPDIR="$LTMP" exec "$GL" run --config "$T/serial.yml" --enable-only depguard \
        --issues-exit-code 0 --show-stats=false ./...
    }
    t0=$SECONDS
    rc=0
    (lint_serial) >"$T/serial-free.out" 2>&1 || rc=$?
    free_run=$((SECONDS - t0))
    if [ "$rc" != 0 ]; then
      bad "control: the generated config exits 0 while nobody holds the lock" \
        "exit $rc: $(tr '\n' ' ' <"$T/serial-free.out")"
    elif hold_lock 300 "allow-serial-runners"; then
      (lint_serial) >"$T/serial.out" 2>&1 &
      linter=$!
      sleep "$((2 * free_run + 4))"
      waited=no
      if kill -0 "$linter" 2>/dev/null && kill -0 "$holder" 2>/dev/null; then waited=yes; fi
      release_lock
      rc=0
      wait "$linter" || rc=$?
      linter=""
      if [ "$rc" = 0 ] && [ "$waited" = yes ]; then
        ok "the generated config waits for a held lock (allow-serial-runners) and exits 0"
      else
        bad "the generated config waits for a held lock (allow-serial-runners) and exits 0" \
          "exit $rc, still waiting while the lock was held: $waited: $(tr '\n' ' ' <"$T/serial.out")"
      fi
    fi
  fi
fi

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
