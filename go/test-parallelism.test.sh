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
# spliced into `go test`, `4 -run=^_` would run no test. The accepted values above and below are the
# armed control, so the refusal is not of every override.
refused() {
  local where="$1" value="$2" rc=0 out
  if [ "$where" = env ]; then
    out="$(GO_TEST_P="$value" make -s -n -f "$ROOT/go/Makefile.quality" test-unit 2>&1)" || rc=$?
  else
    out="$(unset GO_TEST_P; make -s -n -f "$ROOT/go/Makefile.quality" test-unit "GO_TEST_P=$value" 2>&1)" || rc=$?
  fi
  [ "$rc" != 0 ] \
    && grep -qF "GO_TEST_P must be one positive integer with no leading zero, the go test -p count; got '$value'" <<<"$out" \
    && ! grep -q 'go test -race' <<<"$out" \
    || { echo "GO_TEST_P='$value' ($where) was not refused: exit $rc: $out" >&2; exit 1; }
}
for value in '4 -run=^_' '' ' ' 0 04 -1 4x '4;true'; do refused env "$value"; done
refused cmdline '4 -run=^_'
refused cmdline ''

# The raw value is checked, so a $(shell ...) in it is reported and never run.
TMP="$(mktemp -d)"
trap 'rm -r "$TMP"' EXIT
refused env "\$(shell touch $TMP/ran)"
[ ! -e "$TMP/ran" ] || { echo "a \$(shell ...) in GO_TEST_P ran" >&2; exit 1; }

output="$(GO_TEST_P=4 make -s -n -f "$ROOT/go/Makefile.quality" test-unit)"
[ "$output" = 'go test -race -shuffle=on -p 4 ./...' ] || { echo "GO_TEST_P=4 was not accepted: $output" >&2; exit 1; }
output="$(unset GO_TEST_P; make -s -n -f "$ROOT/go/Makefile.quality" test-unit GO_TEST_P=8)"
[ "$output" = 'go test -race -shuffle=on -p 8 ./...' ] || { echo "GO_TEST_P=8 on the command line was not accepted: $output" >&2; exit 1; }
