# What: the kit's go suites' shared toolchain helpers: the one rule for a toolchain that is not
#       go/PINS' (go_missing, go_unavailable), plus the cgo probe (cgo_ok) and case-local
#       `-race`-dropping wrapper (norace_go) used under FACTORY_GATE=1 when cgo is absent. Sourced
#       (never run, never stamped) after the suite defines bad() and sources go/PINS.
# Where: quality-kit/go; used by bin/stamp.test.sh, bin/check-drift.test.sh, bin/go-config.test.sh,
#        bin/loc-budget.test.sh, go/golangci-rules.test.sh and go/test-parallelism.test.sh.
# Why:  a Go other than the pin reads and builds the fixtures differently: an older one refuses their
#       `go 1.27` line under GOTOOLCHAIN=local and rejects an `ignore` directive, so a case that needs
#       a real tool runs only on the pinned one. A missing or different tool FAILS, the same rule
#       bin/selftest.sh holds the oxlint toolchain to (a skip would read as a green gate):
#       `make validate` installs the pins (ci/install-go-tools.sh), and so does the kit's CI. The one
#       explicit opt-out is selftest's own, KIT_SELFTEST_NO_TOOLCHAIN=1, which a stamped repo's Kit
#       self-test sets because it runs before any install; there the cases are a SKIP line.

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
      goimports) command -v goimports >/dev/null 2>&1 ;; # it prints no version; the installer checks its module hash
      govulncheck) v="$(govulncheck -version 2>/dev/null || true)"; [[ "$v" == *"govulncheck@$GOVULNCHECK_VERSION"* ]] ;;
      *) command -v "$t" >/dev/null 2>&1 ;;
    esac || out="$out $t"
  done
  echo "${out# }"
}

# go_unavailable <what> <missing> — the cases <what> cannot run: a SKIP under KIT_SELFTEST_NO_TOOLCHAIN,
# else a FAIL.
go_unavailable() {
  if [ -n "${KIT_SELFTEST_NO_TOOLCHAIN:-}" ]; then
    echo "SKIP $1 — not on PATH as go/PINS pins them: $2 (KIT_SELFTEST_NO_TOOLCHAIN is set)"
  else
    bad "$1" "not on PATH as go/PINS pins them: $2 — run make validate, which installs them (ci/install-go-tools.sh), put that script's output on PATH, or set KIT_SELFTEST_NO_TOOLCHAIN=1 to skip"
  fi
}

# cgo_ok [dir]: 0 when cgo is available in dir's go environment (CGO_ENABLED=1 and `go env CC`
# resolves there), 1 when it is confirmed absent, 2 when `go env` itself failed. Only 1 drops -race:
# a failed probe keeps it, so the real run decides and fails loudly.
cgo_ok() {
  local enabled cc
  enabled="$(cd "${1:-.}" && GOTOOLCHAIN=local go env CGO_ENABLED 2>/dev/null)" || return 2
  [ "$enabled" = 1 ] || return 1
  cc="$(cd "${1:-.}" && GOTOOLCHAIN=local go env CC 2>/dev/null)" || return 2
  cc="${cc%% *}"
  [ -n "$cc" ] && (cd "${1:-.}" && command -v "$cc" >/dev/null 2>&1) || return 1
}

# norace_go <dir> <real go>: writes <dir>/go. For `go test` it drops each argument that is exactly
# `-race` and then touches <dir>/dropped; every other argument and every other go command pass
# through unchanged. It execs <real go>, an absolute path, never a PATH lookup that could find itself.
norace_go() {
  printf '#!/bin/sh\nif [ "${1:-}" = test ]; then\n  for a; do shift; if [ "$a" = -race ]; then : > "%s/dropped"; else set -- "$@" "$a"; fi; done\nfi\nexec "%s" "$@"\n' \
    "$1" "$2" > "$1/go"
  chmod +x "$1/go"
}
