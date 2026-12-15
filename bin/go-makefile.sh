#!/usr/bin/env bash
# What: check a go-profile repo's root makefile is the entry `Makefile`, spelled exactly, a regular
#       file (no symlink), and that no GNUmakefile or makefile (any case) sits beside it.
# Where: quality-kit/bin; run by stamp.sh (refuses) and check-drift.sh (DRIFT), so the writer and the
#        gate cannot disagree.
# Why:  make runs GNUmakefile, else makefile, else Makefile, so the kit's `include Makefile.quality`
#       only governs `make validate` when the root file is Makefile. On a case-insensitive volume a
#       lowercase `makefile` is also what `Makefile` resolves to, so a write through one lands in the
#       other and a Linux checkout then has no `Makefile` at all. Rather than emulate make's search, the
#       profile asks for the one spelling. The root's children are listed with os.listdir (a symlinked
#       root is followed; a checkout directory named makefile is not an entry; a name holding a newline
#       or a quote is one name, which parsing `ls` output would get wrong), and a listing error is a
#       refusal.
# Usage: go-makefile.sh <repo>   Exit: 0 fine; 1 not, with the entry and the remedy on stderr.
set -euo pipefail
exec python3 -I -c '
import os
import sys

repo = sys.argv[1]
try:
    names = os.listdir(repo)
except OSError as e:
    sys.exit(f"cannot list {repo} to check its makefile spelling: {e}")
for name in sorted(names):
    if name.lower() in ("makefile", "gnumakefile") and name != "Makefile":
        sys.exit(f"the go profile needs the root makefile spelled exactly Makefile; rename or remove {name}")
mk = os.path.join(repo, "Makefile")
if os.path.islink(mk) or (os.path.lexists(mk) and not os.path.isfile(mk)):
    sys.exit("the go profile needs the root Makefile to be a regular file, not a symlink or a directory "
             "(a write through a symlink lands outside the checkout); delete it, then re-stamp")
' "${1:?usage: go-makefile.sh <repo>}"
