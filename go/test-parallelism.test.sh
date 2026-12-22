#!/usr/bin/env bash
set -euo pipefail

ROOT="$(CDPATH= cd "$(dirname "$0")/.." && pwd)"

# test-unit uses the default package parallelism cap.
output="$(env -u GO_TEST_P make -s -n -f "$ROOT/go/Makefile.quality" test-unit)"
[ "$output" = 'go test -race -shuffle=on -p 4 ./...' ] || { echo "unexpected default test-unit command: $output" >&2; exit 1; }

# test-unit accepts an environment override.
output="$(GO_TEST_P=8 make -s -n -f "$ROOT/go/Makefile.quality" test-unit)"
[ "$output" = 'go test -race -shuffle=on -p 8 ./...' ] || { echo "unexpected overridden test-unit command: $output" >&2; exit 1; }
