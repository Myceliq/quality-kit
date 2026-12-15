#!/usr/bin/env bash
# What: check a go-profile repo's go.mod pins the kit's Go: the exact line `toolchain go<GO_VERSION>`
#       (go/PINS), under a `go` line below it.
# Where: quality-kit/bin; run by stamp.sh (refuses) and check-drift.sh (DRIFT), so the writer and
#        the gate cannot disagree about what a pinned module is.
# Why:  the profile's tools are pinned against that Go. The `go` line must be lower because the
#       go command treats a toolchain equal to it as redundant: it refuses to build until
#       `go mod tidy` deletes the line (measured, go1.27.5).
# Usage: go-toolchain.sh <repo>   Exit: 0 pinned; 1 not, with the reason and remedy on stderr.
set -euo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=go/PINS
. "$KIT/go/PINS"
MOD="${1:?usage: go-toolchain.sh <repo>}/go.mod"
LANG_HINT="${GO_VERSION%.*}" # 1.27.5 -> 1.27, which Go orders below every 1.27.x toolchain
if [ ! -f "$MOD" ]; then
  echo "the go profile needs go.mod at the repo root — run \`go mod init <module>\` and \`go mod edit -go=$LANG_HINT -toolchain=go$GO_VERSION\`" >&2
  exit 1
fi
if ! grep -qx "toolchain go$GO_VERSION" "$MOD"; then
  echo "go.mod must declare the kit's pinned toolchain as the exact line \`toolchain go$GO_VERSION\` (found: $(grep -m1 '^toolchain' "$MOD" || echo none)) — run \`go mod edit -toolchain=go$GO_VERSION\`" >&2
  exit 1
fi
GOLINE="$(sed -n 's/^go[[:space:]]\{1,\}\([0-9][0-9.]*\)[[:space:]]*$/\1/p' "$MOD" | head -n 1)"
# sort -V orders 1.27 < 1.27.0 < 1.27.5, as Go does for release versions.
if [ -z "$GOLINE" ] || [ "$GOLINE" = "$GO_VERSION" ] \
   || [ "$(printf '%s\n%s\n' "$GOLINE" "$GO_VERSION" | sort -V | head -n 1)" != "$GOLINE" ]; then
  echo "go.mod's go line (found: ${GOLINE:-none}) must be below the pinned toolchain go$GO_VERSION, or the go command drops \`toolchain go$GO_VERSION\` as redundant and refuses to build until it does — run \`go mod edit -go=$LANG_HINT\`" >&2
  exit 1
fi
