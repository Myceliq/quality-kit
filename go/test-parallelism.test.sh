#!/usr/bin/env bash
set -euo pipefail

ROOT="$(CDPATH= cd "$(dirname "$0")/.." && pwd)"

# test-unit uses the default package parallelism cap.
output="$(env -u GO_TEST_P make -s -n -f "$ROOT/go/Makefile.quality" test-unit)"
[ "$output" = 'go test -race -shuffle=on -p 4 ./...' ] || { echo "unexpected default test-unit command: $output" >&2; exit 1; }

# test-unit accepts an environment override.
output="$(GO_TEST_P=8 make -s -n -f "$ROOT/go/Makefile.quality" test-unit)"
[ "$output" = 'go test -race -shuffle=on -p 8 ./...' ] || { echo "unexpected overridden test-unit command: $output" >&2; exit 1; }

# test-unit refuses a GO_TEST_P that is not one positive integer, before any recipe runs (#224):
# spliced into `go test`, `4 -run=^_` would run no test, and a trailing newline would split the
# recipe and leave ./... out. The accepted values above and below are the armed control, so the
# refusal is not of every override.
refused() {
  local where="$1" value="$2" rc=0 out
  if [ "$where" = env ]; then
    out="$(GO_TEST_P="$value" make -s -n -f "$ROOT/go/Makefile.quality" test-unit 2>&1)" || rc=$?
  else
    out="$(unset GO_TEST_P; make -s -n -f "$ROOT/go/Makefile.quality" test-unit "GO_TEST_P=$value" 2>&1)" || rc=$?
  fi
  # A pattern match, not grep: a value with a newline would be several grep patterns, any one enough.
  [ "$rc" != 0 ] \
    && [[ "$out" == *"GO_TEST_P must be one positive integer with no leading zero, the go test -p count; got '$value'"* ]] \
    && [[ "$out" != *'go test -race'* ]] \
    || { printf 'GO_TEST_P=%q (%s) was not refused: exit %s: %s\n' "$value" "$where" "$rc" "$out" >&2; exit 1; }
}
for value in '4 -run=^_' '' ' ' 0 04 -1 4x '4;true' $'4\n' $'\n4' '4 ' ' 4' $'4\t'; do refused env "$value"; done
for value in '4 -run=^_' '' '4 '; do refused cmdline "$value"; done
# The check keeps no helper variable a command-line assignment could empty.
rc=0; out="$(unset GO_TEST_P; make -s -n -f "$ROOT/go/Makefile.quality" test-unit go_test_p_rest= 'GO_TEST_P=4;true' 2>&1)" || rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"got '4;true'"* ]] \
  || { echo "GO_TEST_P='4;true' with go_test_p_rest= on the command line was not refused: exit $rc: $out" >&2; exit 1; }

# The raw value is checked, so a $(shell ...) in it is reported and never run.
TMP="$(mktemp -d)"
trap 'rm -r "$TMP"' EXIT
refused env "\$(shell touch $TMP/ran)"
[ ! -e "$TMP/ran" ] || { echo "a \$(shell ...) in GO_TEST_P ran" >&2; exit 1; }

output="$(GO_TEST_P=4 make -s -n -f "$ROOT/go/Makefile.quality" test-unit)"
[ "$output" = 'go test -race -shuffle=on -p 4 ./...' ] || { echo "GO_TEST_P=4 was not accepted: $output" >&2; exit 1; }
output="$(unset GO_TEST_P; make -s -n -f "$ROOT/go/Makefile.quality" test-unit GO_TEST_P=8)"
[ "$output" = 'go test -race -shuffle=on -p 8 ./...' ] || { echo "GO_TEST_P=8 on the command line was not accepted: $output" >&2; exit 1; }

# One real run, in a module whose one test fails: with GO_TEST_P=4, test-unit runs that test and
# fails. The armed control is the command `4 -run=^_` would have spliced together, run directly: Go
# selects no test and passes, which is what the refusal stops.
# shellcheck source=go/PINS
. "$ROOT/go/PINS"
bad() { echo "FAIL $1: $2" >&2; exit 1; }
# shellcheck source=go/toolchain-test.sh
. "$ROOT/go/toolchain-test.sh"
missing="$(go_missing go)"
if [ -n "$missing" ]; then
  go_unavailable "test-unit runs a failing test" "$missing"
  exit 0
fi
export GOTOOLCHAIN=local
M="$TMP/mod"
mkdir -p "$M"
printf 'module example.com/fx\n\ngo %s\n' "$GO_VERSION" >"$M/go.mod"
printf 'package fx\n\nimport "testing"\n\nfunc TestFails(t *testing.T) { t.Fatal("the failing test ran") }\n' >"$M/fx_test.go"
cp "$ROOT/go/Makefile.quality" "$M/Makefile"

rc=0; out="$(cd "$M" && GO_TEST_P=4 make -s test-unit 2>&1)" || rc=$?
[ "$rc" != 0 ] && [[ "$out" == *'the failing test ran'* ]] \
  || { echo "GO_TEST_P=4: test-unit did not fail on the failing test: exit $rc: $out" >&2; exit 1; }

# -race needs a C compiler. The factory's sealed gate and its commit check both give this repository one
# (software-factory#6202, software-factory#6225), so there is no fallback for FACTORY_GATE=1 here.
rc=0; out="$(cd "$M" && go test -race -shuffle=on -p 4 -run=^_ ./... 2>&1)" || rc=$?
[ "$rc" = 0 ] && [[ "$out" == *'[no tests to run]'* ]] && [[ "$out" != *'the failing test ran'* ]] \
  || { echo "control: go test -race -shuffle=on -p 4 -run=^_ ./... did not pass with no tests run: exit $rc: $out" >&2; exit 1; }

rc=0; out="$(cd "$M" && GO_TEST_P='4 -run=^_' make -s test-unit 2>&1)" || rc=$?
[ "$rc" != 0 ] && [[ "$out" == *'GO_TEST_P must be one positive integer'* ]] \
  || { echo "GO_TEST_P='4 -run=^_': the real run was not refused: exit $rc: $out" >&2; exit 1; }
