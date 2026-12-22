#!/usr/bin/env bash
# What: install go/PINS' Go, golangci-lint, gofumpt, goimports and govulncheck into the user's cache,
#       each download checked against its pinned hash, and print the install's bin/ for PATH.
# Where: quality-kit/ci; run by the kit's root Makefile (`make validate`) and by tests.yml, so the
#        kit's own gate and its CI run the go suites on the same pinned tools.
# Why:  the go suites need the real tools, and a missing one must fail the kit's gate, not skip it
#       (go/toolchain-test.sh). As with the oxlint toolchain, the gate installs what it needs instead
#       of trusting whatever is on PATH. The Go and golangci-lint tarballs are checked by sha256; each
#       go-installed tool's module by its go.sum hash, before it is built.
# How:  the cache is SINGLE-USER BY DESIGN, and checked, not assumed: its root,
#       ${XDG_CACHE_HOME:-$HOME/.cache}/quality-kit-go-tools (its own top-level dir: other tooling
#       creates a quality-kit cache dir with modes of its own), and the cache home above it are
#       created 0700 and refused unless owned by the current user and writable by no group or other
#       account (and not a symlink). That check is what keeps another account out of every path below.
#       An entry is named by the sha256 of go/PINS plus this script, so other pins or another version
#       of the installer get another entry. It is filled once: installed into a mktemp dir under the
#       root, every checksum verified, the marker (.complete, the sha256 of each tool binary) written
#       last, then renamed into place only if no entry is there yet. A published entry is never
#       written into, replaced or deleted; one without its marker is never used. On use, the marker
#       must be there and each tool binary must still match its recorded sha256, else a hard error
#       naming the entry, never a silent reinstall.
# Usage: ci/install-go-tools.sh   (no arguments)
# Exit:  0 and the bin dir on stdout; 1 with the reason on stderr.
# ponytail: linux-amd64 only, the one platform the pins carry hashes for; add per-platform hashes when
#           another one runs the kit's gate. Old entries are never pruned; delete the cache dir by hand.
set -euo pipefail
[ $# = 0 ] || { echo "usage: ci/install-go-tools.sh (no arguments)" >&2; exit 1; }
KIT="$(CDPATH= cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=go/PINS
. "$KIT/go/PINS"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) ;;
  *) echo "install-go-tools: go/PINS carries hashes for linux-amd64 only, not $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
umask 077
TOOLS=(bin/go bin/gofmt bin/gofumpt bin/goimports bin/govulncheck bin/golangci-lint)
key="$(cat "$KIT/go/PINS" "$KIT/ci/install-go-tools.sh" | sha256sum | cut -c1-16)"
cache="${XDG_CACHE_HOME:-$HOME/.cache}"
root="$cache/quality-kit-go-tools"
# private_dir <dir> — create it 0700 if missing, then check_private it.
private_dir() {
  [ -e "$1" ] || [ -L "$1" ] || mkdir -p -m 700 "$1" # parents too, 0700 under the umask above
  check_private "$1"
}
# check_private <dir> — refuse it unless it is a real directory of this user's that no group or
# other account can write. Creates nothing.
check_private() {
  local why=""
  if [ -L "$1" ] || [ ! -d "$1" ]; then why="is a symlink or not a directory"
  elif [ "$(stat -c %u "$1")" != "$(id -u)" ]; then why="is not owned by $(id -un)"
  elif (( 8#$(stat -c %a "$1") & 8#022 )); then why="is writable by its group or by others (mode $(stat -c %a "$1"))"
  fi
  [ -z "$why" ] || {
    echo "install-go-tools: $1 $why — the Go tools cache is single-user by design; fix or remove it" >&2
    exit 1
  }
}
for d in "$cache" "$root"; do private_dir "$d"; done
entry="$root/$key"
# use_entry — print the entry's bin dir if it is complete and intact; a hard error otherwise
use_entry() {
  check_private "$entry"
  [ -f "$entry/.complete" ] || {
    echo "install-go-tools: $entry has no .complete marker, so it is not a finished install — remove it" >&2
    exit 1
  }
  (cd "$entry" && sha256sum --check --quiet --strict .complete >/dev/null 2>&1) || {
    echo "install-go-tools: a tool in $entry no longer matches the sha256 recorded when it was installed — remove the entry" >&2
    exit 1
  }
  echo "$entry/bin"
  exit 0
}
if [ -e "$entry" ] || [ -L "$entry" ]; then use_entry; fi

echo "install-go-tools: installing go/PINS' Go tools into $entry" >&2
stage="$(mktemp -d "$root/.stage.XXXXXX")"
trap 'rm -r "$stage"' EXIT # every exit path; cleared once the stage is published
mkdir "$stage/bin"
dl() { # <url> <sha256> <file>
  # python3, which the kit needs anyway, rather than curl, which a gate runner may not have
  python3 -I -c 'import shutil, sys, urllib.request
with urllib.request.urlopen(sys.argv[1], timeout=300) as r, open(sys.argv[2], "wb") as f:
    shutil.copyfileobj(r, f)' "$1" "$3" 2>/dev/null || { echo "install-go-tools: cannot download $1" >&2; exit 1; }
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
# the marker last: the sha256 of each tool binary, checked on every later use
(cd "$stage" && sha256sum "${TOOLS[@]}" >.complete.part && mv .complete.part .complete)
cd /
# Publish without replacing: rename(2) would replace an existing EMPTY directory, so an entry that
# appeared meanwhile (another run of this script, the only other writer in a private root) is used
# instead, and mv -T fails rather than replace a non-empty one.
if [ -e "$entry" ] || [ -L "$entry" ]; then
  use_entry # theirs; the trap discards ours
elif ! mv -T "$stage" "$entry" 2>/dev/null; then
  # a racing run's entry landed first: use it. Anything else is a failed publish: nothing is left
  # behind (the trap removes the stage, and no entry is ever created outside one).
  if [ -e "$entry" ] || [ -L "$entry" ]; then use_entry; fi
  echo "install-go-tools: cannot publish $stage as $entry" >&2
  exit 1
fi
trap - EXIT
echo "$entry/bin"
