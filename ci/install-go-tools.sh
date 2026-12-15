#!/usr/bin/env bash
# What: install go/PINS' Go, golangci-lint, gofumpt, goimports and govulncheck into one directory,
#       each download checked against its pinned hash, and print that directory's bin/ for PATH.
# Where: quality-kit/ci; run by the kit's root Makefile (`make validate`) and by tests.yml, so the
#        kit's own gate and its CI run the go suites on the same pinned tools.
# Why:  the go suites need the real tools, and a missing one must fail the kit's gate, not skip it
#       (go/toolchain-test.sh). As with the oxlint toolchain, the gate installs what it needs
#       instead of trusting whatever is on PATH. The Go and golangci-lint tarballs are checked by
#       sha256; each go-installed tool's module by its go.sum hash, before it is built.
# Usage: ci/install-go-tools.sh [dir]   (default: ${XDG_CACHE_HOME:-$HOME/.cache}/quality-kit/go-<GO_VERSION>-<pins hash>)
#        A dir already holding a complete install for these exact pins is reused without a download.
# Exit:  0 and the bin dir on stdout; 1 with the reason on stderr.
# ponytail: linux-amd64 only, the one platform the pins carry hashes for; add per-platform hashes when
#           another one runs the kit's gate.
set -euo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=go/PINS
. "$KIT/go/PINS"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) ;;
  *) echo "install-go-tools: go/PINS carries hashes for linux-amd64 only, not $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
pins="$(sha256sum "$KIT/go/PINS" | cut -c1-12)"
dir="${1:-${XDG_CACHE_HOME:-$HOME/.cache}/quality-kit/go-$GO_VERSION-$pins}"
# absolute: the install cds into it, and go wants an absolute GOBIN
mkdir -p "$dir" && dir="$(cd "$dir" && pwd)"
# the marker holds the pins file's hash, written only after every tool is in place
if [ -f "$dir/.complete" ] && [ "$(cat "$dir/.complete")" = "$pins" ]; then
  echo "$dir/bin"
  exit 0
fi
echo "install-go-tools: installing go/PINS' Go tools into $dir" >&2
[ ! -e "$dir" ] || rm -r "$dir"
mkdir -p "$dir/bin"
dl() { # <url> <sha256> <file>
  curl -sSfL -o "$3" "$1" || { echo "install-go-tools: cannot download $1" >&2; exit 1; }
  echo "$2  $3" | sha256sum -c --quiet - >&2 || { echo "install-go-tools: $1 does not match its pinned sha256" >&2; exit 1; }
}
f="go$GO_VERSION.linux-amd64.tar.gz"
dl "https://go.dev/dl/$f" "$GO_SHA256" "$dir/$f"
tar -xzf "$dir/$f" -C "$dir" && rm "$dir/$f"
ln -s ../go/bin/go "$dir/bin/go"
ln -s ../go/bin/gofmt "$dir/bin/gofmt"
cd "$dir" # outside any module, so go reads no go.mod of the caller's
export GOTOOLCHAIN=local GOFLAGS= GOBIN="$dir/bin"
go="$dir/bin/go"
inst() { # <module> <version> <go.sum hash> <package>
  local got
  got="$("$go" mod download -json "$1@$2" | python3 -c 'import json, sys; print(json.load(sys.stdin)["Sum"])')" \
    || { echo "install-go-tools: cannot download $1@$2" >&2; exit 1; }
  [ "$got" = "$3" ] || { echo "install-go-tools: $1@$2 has hash $got, go/PINS pins $3" >&2; exit 1; }
  "$go" install "$4@$2" >&2
}
inst mvdan.cc/gofumpt "$GOFUMPT_VERSION" "$GOFUMPT_SUM" mvdan.cc/gofumpt
inst golang.org/x/tools "$GOIMPORTS_VERSION" "$GOIMPORTS_SUM" golang.org/x/tools/cmd/goimports
inst golang.org/x/vuln "$GOVULNCHECK_VERSION" "$GOVULNCHECK_SUM" golang.org/x/vuln/cmd/govulncheck
f="golangci-lint-$GOLANGCI_VERSION-linux-amd64.tar.gz"
dl "https://github.com/golangci/golangci-lint/releases/download/v$GOLANGCI_VERSION/$f" "$GOLANGCI_SHA256" "$dir/$f"
tar -xzf "$dir/$f" -C "$dir" && rm "$dir/$f"
mv "$dir/golangci-lint-$GOLANGCI_VERSION-linux-amd64/golangci-lint" "$dir/bin/golangci-lint"
rm -r "$dir/golangci-lint-$GOLANGCI_VERSION-linux-amd64"
echo "$pins" >"$dir/.complete"
echo "$dir/bin"
