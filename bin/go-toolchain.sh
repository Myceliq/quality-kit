#!/usr/bin/env bash
# What: check a go-profile repo's go.mod pins the kit's Go: the exact line `toolchain go<GO_VERSION>`
#       (go/PINS), under a `go` line of the same major.minor and below it (pin 1.27.5: go 1.27, or
#       1.27.0 through 1.27.4), and no godebug or ignore directive.
# Where: quality-kit/bin; run by stamp.sh (refuses) and check-drift.sh (DRIFT), so the writer and
#        the gate cannot disagree about what a pinned module is.
# Why:  the profile's tools are pinned against that Go. The go line sets the language semantics
#       (an older one brings back pre-1.22 loop variables and pre-1.23 timers), so it must be the
#       pin's major.minor. It must be lower than the pin because the go command treats a
#       toolchain equal to it as redundant: it refuses to build until `go mod tidy` deletes the
#       line (measured, go1.27.5).
#       go.mod is read by the go command itself (`go mod edit -json`, through go-config.py --fields),
#       never by a hand-written parser; with no go on PATH this refuses, it does not guess.
# Usage: go-toolchain.sh <repo>   Exit: 0 pinned; 1 not, with the reason and remedy on stderr.
set -euo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=go/PINS
. "$KIT/go/PINS"
MOD="${1:?usage: go-toolchain.sh <repo>}/go.mod"
MM="${GO_VERSION%.*}" # 1.27.5 -> 1.27, which Go orders below every 1.27.x toolchain
if [ ! -f "$MOD" ]; then
  echo "the go profile needs go.mod at the repo root — run \`go mod init <module>\` and \`go mod edit -go=$MM -toolchain=go$GO_VERSION\`" >&2
  exit 1
fi
# five lines: the module path, the go line, the toolchain line, the numbers of godebug and ignore entries
if ! FIELDS="$(python3 -I "$KIT/bin/go-config.py" --fields "$MOD" 2>&1)"; then
  echo "$FIELDS" >&2
  exit 1
fi
{ read -r MODPATH; read -r GOLINE; read -r TOOLCHAIN; read -r NGODEBUG; read -r NIGNORE; } <<<"$FIELDS"
if [ -z "$MODPATH" ]; then
  echo "go.mod declares no module — run \`go mod edit -module=<path>\`" >&2
  exit 1
fi
if [ "$TOOLCHAIN" != "go$GO_VERSION" ]; then
  echo "go.mod must declare the kit's pinned toolchain as the exact line \`toolchain go$GO_VERSION\` (found: ${TOOLCHAIN:-none}) — run \`go mod edit -toolchain=go$GO_VERSION\`" >&2
  exit 1
fi
# Same major.minor (MM itself, or MM.<patch>), and below the pin: sort -V orders
# 1.27 < 1.27.0 < 1.27.5, as Go does for release versions.
case "$GOLINE" in "$MM" | "$MM".[0-9] | "$MM".[0-9][0-9]) same=1 ;; *) same=0 ;; esac
if [ "$same" = 0 ] || [ "$GOLINE" = "$GO_VERSION" ] \
   || [ "$(printf '%s\n%s\n' "$GOLINE" "$GO_VERSION" | sort -V | head -n 1)" != "$GOLINE" ]; then
  echo "go.mod's go line (found: ${GOLINE:-none}) must be go $MM, or $MM.<patch> below the pinned toolchain go$GO_VERSION: an older language version brings back the loop-variable and timer behaviour the profile relies on, and a go line equal to the toolchain makes the go command drop \`toolchain go$GO_VERSION\` as redundant — run \`go mod edit -go=$MM\`" >&2
  exit 1
fi
# A godebug directive (single line or block) sets the runtime's compatibility behaviour per
# module, which can bring back the very semantics the go line above rules out.
if [ "$NGODEBUG" != 0 ]; then
  echo "go.mod has a godebug directive, which can bring back old runtime behaviour the pinned Go removed — delete it, and fix the code that needs it" >&2
  exit 1
fi
# An ignore directive (Go 1.25+) drops directories from ./..., so make lint, test-unit and vuln would
# silently skip them.
if [ "$NIGNORE" != 0 ]; then
  echo "go.mod has an ignore directive, which drops directories from ./... and so from make lint, test-unit and vuln — delete it" >&2
  exit 1
fi
