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

# Under FACTORY_GATE=1 with cgo confirmed absent (cgo_ok returns 1), drop -race from `go test`
# alone via a case-local go (norace_go) so the real runs still exercise test-unit without cgo.
# shellcheck source=go/PINS
. "$ROOT/go/PINS"
bad() { echo "FAIL $1: $2" >&2; exit 1; }
# shellcheck source=go/toolchain-test.sh
. "$ROOT/go/toolchain-test.sh"

# maybe_norace_go <mod-dir> <wrap-dir> — sets RACE_WRAP to <wrap-dir> (with a case-local go
# written by norace_go) and prints the SKIP line iff FACTORY_GATE=1 and cgo_ok <mod-dir> returns 1;
# otherwise leaves RACE_WRAP empty. Refuses a non-absolute real go path, as run_validate_case does.
maybe_norace_go() {
  local cgo=0 real_go
  RACE_WRAP=""
  [ "${FACTORY_GATE:-}" = 1 ] || return 0
  cgo_ok "$1" || cgo=$?
  [ "$cgo" = 1 ] || return 0
  real_go="$(command -v go)" || { echo "go: cannot resolve real go on PATH" >&2; return 1; }
  case "$real_go" in
    /*) ;;
    *) echo "go: the real go for the case-local one is not an absolute path: '$real_go'" >&2; return 1 ;;
  esac
  mkdir -p "$2"
  norace_go "$2" "$real_go"
  RACE_WRAP="$2"
  echo "SKIP go: -race — cgo is absent under FACTORY_GATE=1; the tests still run without -race, and CI runs them with it"
}

# Prove maybe_norace_go with a stub go, so these cases run with no toolchain.
ST="$TMP/stub"
mkdir -p "$ST/bin" "$ST/mod"
printf '#!/bin/sh\nexit 0\n' >"$ST/bin/cc"
chmod +x "$ST/bin/cc"
cat >"$ST/bin/go" <<GO
#!/bin/sh
case "\$1 \$2" in
  "env CGO_ENABLED") [ -z "\${FAKE_ENV_FAIL:-}" ] || exit 1; echo "\${FAKE_CGO:-1}"; exit 0 ;;
  "env CC") echo "\${FAKE_CC:-cc}"; exit 0 ;;
esac
echo "go \$*" >> "$ST/calls"
GO
chmod +x "$ST/bin/go"

# decision_case <label> <FACTORY_GATE> <FAKE_CGO> <FAKE_CC> <FAKE_ENV_FAIL> <drop: yes|no>
decision_case() {
  local label="$1" gate="$2" fcgo="$3" fcc="$4" ffail="$5" want="$6"
  local w="$ST/wrap" out rc=0 calls skips
  rm -rf "$w"
  : >"$ST/calls"
  out="$(
    export FACTORY_GATE="$gate" FAKE_CGO="$fcgo" FAKE_CC="$fcc" FAKE_ENV_FAIL="$ffail"
    export PATH="$ST/bin:$PATH"
    maybe_norace_go "$ST/mod" "$w" \
      && PATH="${RACE_WRAP:+$RACE_WRAP:}$PATH" go test -race -shuffle=on -p 4 ./...
  )" || rc=$?
  calls="$(cat "$ST/calls")"
  if [ "$want" = yes ]; then
    skips="$(grep -c '^SKIP go: -race' <<<"$out" || true)"
    [ "$rc" = 0 ] && [ "$skips" = 1 ] && [ -e "$w/dropped" ] \
      && [ "$calls" = "go test -shuffle=on -p 4 ./..." ] \
      || { echo "$label: expected -race dropped and one SKIP line: rc=$rc out=[$out] calls=[$calls]" >&2; exit 1; }
  else
    skips="$(grep -c '^SKIP' <<<"$out" || true)"
    [ "$rc" = 0 ] && [ "$skips" = 0 ] && [ ! -e "$w/dropped" ] \
      && [ "$calls" = "go test -race -shuffle=on -p 4 ./..." ] \
      || { echo "$label: expected -race kept and no SKIP line: rc=$rc out=[$out] calls=[$calls]" >&2; exit 1; }
  fi
}
decision_case "flag and no cgo (CGO_ENABLED=0)" 1 0 cc "" yes
decision_case "flag and no cgo (missing CC)" 1 1 no-such-cc "" yes
decision_case "flag and cgo" 1 1 cc "" no
decision_case "flag and failed probe" 1 0 cc 1 no
decision_case "no flag and no cgo" "" 0 cc "" no

# A real go resolved through a relative PATH entry is refused, never exec'd from another cwd.
rc=0; out="$(cd "$ST" && export FACTORY_GATE=1 FAKE_CGO=0 FAKE_CC=cc FAKE_ENV_FAIL="" \
  && PATH="bin:$PATH" maybe_norace_go . "$ST/wrap-rel" 2>&1)" || rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"not an absolute path: 'bin/go'"* ]] && [ ! -e "$ST/wrap-rel/go" ] \
  || { echo "relative go path was not refused: rc=$rc out=[$out]" >&2; exit 1; }

# One real run, in a module whose one test fails: with GO_TEST_P=4, test-unit runs that test and
# fails. The armed control is the command `4 -run=^_` would have spliced together, run directly: Go
# selects no test and passes, which is what the refusal stops.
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

maybe_norace_go "$M" "$TMP/norace"
REAL_PATH="${RACE_WRAP:+$RACE_WRAP:}$PATH"

rc=0; out="$(cd "$M" && PATH="$REAL_PATH" GO_TEST_P=4 make -s test-unit 2>&1)" || rc=$?
[ "$rc" != 0 ] && [[ "$out" == *'the failing test ran'* ]] \
  || { echo "GO_TEST_P=4: test-unit did not fail on the failing test: exit $rc: $out" >&2; exit 1; }
if [ -n "$RACE_WRAP" ] && [ ! -e "$RACE_WRAP/dropped" ]; then
  echo "go: the SKIP line says -race was dropped, but no go test received -race" >&2
  exit 1
fi

rc=0; out="$(cd "$M" && PATH="$REAL_PATH" go test -race -shuffle=on -p 4 -run=^_ ./... 2>&1)" || rc=$?
[ "$rc" = 0 ] && [[ "$out" == *'[no tests to run]'* ]] && [[ "$out" != *'the failing test ran'* ]] \
  || { echo "control: go test -race -shuffle=on -p 4 -run=^_ ./... did not pass with no tests run: exit $rc: $out" >&2; exit 1; }

rc=0; out="$(cd "$M" && PATH="$REAL_PATH" GO_TEST_P='4 -run=^_' make -s test-unit 2>&1)" || rc=$?
[ "$rc" != 0 ] && [[ "$out" == *'GO_TEST_P must be one positive integer'* ]] \
  || { echo "GO_TEST_P='4 -run=^_': the real run was not refused: exit $rc: $out" >&2; exit 1; }
