#!/usr/bin/env bash
# What: check a go-profile repo's root makefile is the entry `Makefile`, spelled exactly, and that no
#       GNUmakefile or makefile (any case) sits beside it.
# Where: quality-kit/bin; run by stamp.sh (refuses) and check-drift.sh (DRIFT), so the writer and the
#        gate cannot disagree.
# Why:  make runs GNUmakefile, else makefile, else Makefile, so the kit's `include Makefile.quality`
#       only governs `make validate` when the root file is Makefile. On a case-insensitive volume a
#       lowercase `makefile` is also what `Makefile` resolves to, so a write through one lands in the
#       other and a Linux checkout then has no `Makefile` at all. Rather than emulate make's search, the
#       profile asks for the one spelling. Only the root's children are listed (ls -A, with a trailing
#       slash so a symlinked root is followed), so a checkout directory named makefile is not an entry,
#       and a listing error is a refusal.
# Usage: go-makefile.sh <repo>   Exit: 0 fine; 1 not, with the entry and the remedy on stderr.
set -euo pipefail
REPO="${1:?usage: go-makefile.sh <repo>}"
if ! ENTRIES="$(ls -A -- "$REPO/")"; then
  echo "cannot list $REPO to check its makefile spelling" >&2
  exit 1
fi
while IFS= read -r entry; do
  [ -n "$entry" ] || continue
  lower="$(printf '%s' "$entry" | tr '[:upper:]' '[:lower:]')"
  if { [ "$lower" = makefile ] || [ "$lower" = gnumakefile ]; } && [ "$entry" != Makefile ]; then
    echo "the go profile needs the root makefile spelled exactly Makefile; rename or remove $entry" >&2
    exit 1
  fi
done <<<"$ENTRIES"
