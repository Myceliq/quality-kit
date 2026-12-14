#!/usr/bin/env bash
# What: render a go-profile repo's .golangci.yml — the kit's go/golangci.base.yml plus one
#       depguard rule per system its .quality/go-contract.json declares.
# Where: quality-kit/bin; shared by stamp.sh (writes it) and check-drift.sh (diffs the on-disk
#        file against a fresh render), like render-ruff.sh.
# Why:  the contract is repo-owned and the lint config kit-owned; one renderer on both sides is
#       what keeps a hand edit to the config, or a contract edit nobody re-stamped, visible. A
#       malformed contract is refused, naming the entry, never rendered around: an allow entry
#       of "" would match every import path, and a module with no reason is an unexplained
#       dependency.
set -euo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO="$(cd "${1:?usage: render-golangci.sh <repo>}" && pwd)"
python3 - "$KIT" "$REPO" <<'PY'
import json, os, sys
kit, repo = sys.argv[1:3]
NAME = ".quality/go-contract.json"
path = os.path.join(repo, NAME)
if not os.path.isfile(path):
    sys.exit(f"{NAME} is missing — restore the repo's contract (a re-stamp writes the stdlib-only skeleton where none exists)")
try:
    c = json.load(open(path, encoding="utf-8"))
except ValueError as e:
    sys.exit(f"{NAME} is not valid JSON ({e}) — fix it, then re-stamp")

# Every problem, each naming its entry; json.dumps keeps a hostile name on one line.
q = json.dumps
errs = []
nonblank_strs = lambda v: isinstance(v, list) and v and all(isinstance(x, str) and x.strip() for x in v)
systems = c.get("systems") if isinstance(c, dict) else None
modules = c.get("modules") if isinstance(c, dict) else None
if not isinstance(c, dict):
    errs.append("must be a JSON object with systems and modules")
elif not isinstance(systems, dict) or not systems:
    errs.append("systems must be a non-empty object mapping a system name to {files, allow}")
else:
    for name, s in systems.items():
        if not name.strip():
            errs.append(f"systems[{q(name)}] needs a non-blank name")
        if not isinstance(s, dict):
            errs.append(f"systems[{q(name)}] must be an object with files and allow")
            continue
        for k in ("files", "allow"):
            if not nonblank_strs(s.get(k)):
                errs.append(f"systems[{q(name)}].{k} must be a non-empty list of non-blank strings (got {q(s.get(k))})")
if isinstance(c, dict) and not isinstance(modules, dict):
    errs.append("modules must be an object mapping each allowed module path to the reason it is allowed")
elif isinstance(modules, dict):
    for mod, why in modules.items():
        if not mod.strip():
            errs.append(f"modules[{q(mod)}] needs a non-blank module path")
        elif not isinstance(why, str) or not why.strip():
            errs.append(f"modules[{q(mod)}] needs a non-blank reason string — say why this dependency is allowed (got {q(why)})")
if errs:
    for e in errs:
        print(f"{NAME}: {e}", file=sys.stderr)
    sys.exit(1)

# The depguard block goes first under linters.settings. Systems sort by name and modules by
# path, so the same contract always renders the same bytes.
base = open(os.path.join(kit, "go/golangci.base.yml"), encoding="utf-8").read().rstrip("\n").split("\n")
top = base.index("linters:")
at = next(i for i in range(top + 1, len(base)) if base[i] == "  settings:")
block = ["    depguard:", "      rules:"]
for name in sorted(systems):
    s = systems[name]
    allow = list(dict.fromkeys(s["allow"] + [entry for mod in sorted(modules) for entry in (mod + "$", mod + "/")]))
    block += [f"        {q(name)}:", "          list-mode: strict", "          files:"]
    block += [f"            - {q(f)}" for f in s["files"]]
    block += ["          allow:"] + [f"            - {q(a)}" for a in allow]
head = ["# quality-kit generated file — do not edit. Rendered by quality-kit bin/render-golangci.sh",
        "# from the kit's go/golangci.base.yml and this repo's .quality/go-contract.json: change the",
        "# contract (or the kit) and re-stamp.", ""]
print("\n".join(head + base[:at + 1] + block + base[at + 1:]))
PY
