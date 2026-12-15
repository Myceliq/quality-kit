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
#        A dir already holding a complete install for these exact pins is reused without a download; one
#        this script did not make is refused, never replaced. Installs are serialized (flock) and staged
#        beside the dir, renamed into place only when complete.
# Exit:  0 and the bin dir on stdout; 1 with the reason on stderr.
# ponytail: linux-amd64 only, the one platform the pins carry hashes for; add per-platform hashes when
#           another one runs the kit's gate.
set -euo pipefail
KIT="$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=go/PINS
. "$KIT/go/PINS"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) ;;
  *) echo "install-go-tools: go/PINS carries hashes for linux-amd64 only, not $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
pins="$(sha256sum "$KIT/go/PINS" | cut -c1-12)"
dir="${1:-${XDG_CACHE_HOME:-$HOME/.cache}/quality-kit/go-$GO_VERSION-$pins}"
# absolute (go wants an absolute GOBIN), through its parent: the dir itself need not exist yet
mkdir -p "$(dirname "$dir")"
dir="$(CDPATH= cd "$(dirname "$dir")" && pwd)/$(basename "$dir")"
# .complete holds the pins file's hash, written only after every tool is in place
done_already() { [ -f "$dir/.install-go-tools" ] && [ -f "$dir/.complete" ] && [ "$(cat "$dir/.complete")" = "$pins" ]; }
if done_already; then
  echo "$dir/bin"
  exit 0
fi
# One install at a time per dir (parallel worktrees and hooks share the cache), and the dir is only
# ever swapped in whole: the tools go into a private staging dir, renamed into place once complete.
exec 9>"$dir.lock"
flock 9
if done_already; then # another run finished it while this one waited
  echo "$dir/bin"
  exit 0
fi
# Only a dir this script made (its .install-go-tools marker) is ever replaced: never a caller's own files.
if [ -e "$dir" ] && [ ! -f "$dir/.install-go-tools" ] && [ -n "$(ls -A "$dir" 2>/dev/null || echo x)" ]; then
  echo "install-go-tools: $dir exists and was not made by this script; refusing to replace it — name an empty or new dir" >&2
  exit 1
fi
echo "install-go-tools: installing go/PINS' Go tools into $dir" >&2
stage="$(mktemp -d "$dir.staging.XXXXXX")"
trap 'rm -r "$stage"' EXIT
touch "$stage/.install-go-tools"
mkdir "$stage/bin"
dl() { # <url> <sha256> <file>
  curl -sSfL -o "$3" "$1" || { echo "install-go-tools: cannot download $1" >&2; exit 1; }
  echo "$2  $3" | sha256sum -c --quiet - >&2 || { echo "install-go-tools: $1 does not match its pinned sha256" >&2; exit 1; }
}
f="go$GO_VERSION.linux-amd64.tar.gz"
dl "https://go.dev/dl/$f" "$GO_SHA256" "$stage/$f"
tar -xzf "$stage/$f" -C "$stage" && rm "$stage/$f"
# relative links, so they survive the rename into place
ln -s ../go/bin/go "$stage/bin/go"
ln -s ../go/bin/gofmt "$stage/bin/gofmt"
cd "$stage" # outside any module, so go reads no go.mod of the caller's
export GOTOOLCHAIN=local GOFLAGS= GOBIN="$stage/bin"
go="$stage/bin/go"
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
dl "https://github.com/golangci/golangci-lint/releases/download/v$GOLANGCI_VERSION/$f" "$GOLANGCI_SHA256" "$stage/$f"
tar -xzf "$stage/$f" -C "$stage" && rm "$stage/$f"
mv "$stage/golangci-lint-$GOLANGCI_VERSION-linux-amd64/golangci-lint" "$stage/bin/golangci-lint"
rm -r "$stage/golangci-lint-$GOLANGCI_VERSION-linux-amd64"
echo "$pins" >"$stage/.complete"
cd /
[ ! -e "$dir" ] || rm -r "$dir" # an earlier install of this script's, for other pins (checked above)
mv "$stage" "$dir"
trap - EXIT
echo "$dir/bin"
