# What: the kit's go suites' one rule for a toolchain that is not go/PINS'. Sourced (never run, never
#       stamped) after the suite defines bad() and sources go/PINS.
# Where: quality-kit/go; used by bin/stamp.test.sh, bin/check-drift.test.sh, bin/go-config.test.sh and
#        go/golangci-rules.test.sh.
# Why:  a Go other than the pin reads and builds the fixtures differently: an older one refuses their
#       `go 1.27` line under GOTOOLCHAIN=local and rejects an `ignore` directive, so a case that needs
#       a real tool runs only on the pinned one. The kit's CI installs the pins and sets
#       KIT_SELFTEST_REQUIRE_GO=1, and there a missing or different tool FAILS. Anywhere else (a
#       stamped repo's Kit self-test, the factory gate's container, which has no Go and no network, a
#       laptop) it is a SKIP line naming what is missing.

# go_missing <tool>... — print each named tool that is not its pin on PATH (golangci-lint:
# $GOLANGCI_BIN when set), space-separated; nothing when all are.
go_missing() {
  local t v out=""
  for t in "$@"; do
    case "$t" in
      go) v="$(GOTOOLCHAIN=local go env GOVERSION 2>/dev/null || true)"; [ "$v" = "go$GO_VERSION" ] ;;
      golangci-lint) v="$("${GOLANGCI_BIN:-golangci-lint}" --version 2>/dev/null || true)"
        [[ "$v" == "golangci-lint has version $GOLANGCI_VERSION "* ]] ;;
      gofumpt) v="$(gofumpt --version 2>/dev/null || true)"; [[ "$v" == "$GOFUMPT_VERSION "* ]] ;;
      goimports) command -v goimports >/dev/null 2>&1 ;; # it prints no version
      govulncheck) v="$(govulncheck -version 2>/dev/null || true)"; [[ "$v" == *"govulncheck@$GOVULNCHECK_VERSION"* ]] ;;
      *) command -v "$t" >/dev/null 2>&1 ;;
    esac || out="$out $t"
  done
  echo "${out# }"
}

# go_unavailable <what> <missing> — the cases <what> cannot run: FAIL under KIT_SELFTEST_REQUIRE_GO, else SKIP.
go_unavailable() {
  if [ -n "${KIT_SELFTEST_REQUIRE_GO:-}" ]; then
    bad "$1" "not on PATH as go/PINS pins them: $2 (KIT_SELFTEST_REQUIRE_GO is set, so they must be)"
  else
    echo "SKIP $1 — not on PATH as go/PINS pins them: $2"
  fi
}
