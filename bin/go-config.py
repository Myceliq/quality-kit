#!/usr/bin/env python3
"""What: print a repo's .golangci.yml: go/golangci.base.yml plus depguard rules built from its contract.
Where: quality-kit/bin; the stamper writes the output, the drift check diffs against a fresh run.
Why:  golangci-lint v2 has no config includes, so the repo-owned part (which package may import
      which) has to be baked into the one file the linter reads. Same inputs, same bytes.

Usage: go-config.py <kit-dir> <repo-dir> [contract.json]
       go-config.py --module <go.mod>   print the module path the go.mod declares
       the contract defaults to <repo-dir>/.quality/go-contract.json.
Exit:  0 printed, 2 bad usage, a missing or invalid contract, or a base without its marker line.

Contract (see go/go-contract.json): {"module": "example.com/x",
  "systems": {"internal/store": {"may_import": ["internal/clock"]}},
  "modules": {"golang.org/x/sys": "<reason this external module is allowed>"}}
One depguard rule per system (its directory under the go.mod directory, recursively, minus any system
nested in it) allows $gostd, its own packages, its may_import and the modules; a system nested under
the system itself or under a may_import entry is denied unless listed in may_import. "<main>" covers
every other file and allows $gostd, the whole module and the modules.
"""
import json
import os
import re
import sys
from typing import NoReturn

MARKER = "# @depguard@"  # a line in the base config, alone, indented like the settings it joins
TOP = {"module", "systems", "modules"}
SYSTEM = {"may_import"}
CATCH_ALL = "<main>"  # the depguard rule for every file outside a system; not a valid PATH
PATH = re.compile(r"^[A-Za-z0-9_.~-]+(/[A-Za-z0-9_.~-]+)*$")  # no glob, `$` or YAML-significant byte


def die(msg) -> NoReturn:
    print(f"go-config.py: {msg}", file=sys.stderr)
    sys.exit(2)


def check_path(what, p):
    if not isinstance(p, str) or not PATH.fullmatch(p) or {".", ".."} & set(p.split("/")):
        die(f"{what} {p!r} is not a plain relative path")
    return p


def load(path):
    try:
        with open(path, encoding="utf-8") as f:
            c = json.load(f)
    except (OSError, ValueError) as e:
        die(f"cannot read the contract {path}: {e}")
    if not isinstance(c, dict):
        die("the contract is not a JSON object")
    for k in c:
        if k not in TOP:
            die(f"unknown contract key {k!r} (known: {', '.join(sorted(TOP))})")
    module = c.get("module", "")
    systems = c.get("systems", {})
    modules = c.get("modules", {})
    if module != "":
        check_path("module", module)
    if not isinstance(systems, dict) or not isinstance(modules, dict):
        die("systems and modules must be objects")
    if systems and not module:
        die("systems need a module")
    for name, s in systems.items():
        check_path("system", name)
        if not isinstance(s, dict):
            die(f"system {name!r} is not an object")
        for k in s:
            if k not in SYSTEM:
                die(f"unknown key {k!r} in system {name!r} (known: {', '.join(sorted(SYSTEM))})")
        mi = s.get("may_import", [])
        if not isinstance(mi, list):
            die(f"may_import of {name!r} is not a list")
        for p in mi:
            check_path(f"may_import of {name!r}:", p)
    for name, reason in modules.items():
        check_path("external module", name)
        # An allowed module covers its whole subtree, and the main rule allows the whole module:
        # a modules entry that is, contains or sits inside the module would let every system
        # import every other and switch the system boundaries off.
        if module and (name == module or module.startswith(name + "/") or name.startswith(module + "/")):
            die(f"external module {name!r} is, contains or sits inside the contract's own module {module!r}: "
                "an allowed module is a dependency outside this module, and allowing one of these would switch "
                "off every system boundary — list the packages a system may import in its may_import instead")
        if not isinstance(reason, str) or not reason.strip():
            die(f"external module {name!r} needs a reason")
    return module, systems, modules


TOKEN = re.compile(r'"(?:[^"\\]|\\.)*"|`[^`]*`|//.*|\S+')


def gomod_module(gomod):
    """The module path a go.mod declares, or None when it declares none or more than one.
    Only a top-level `module <path>` (or `module ( <path> )`) counts: a line that merely looks like
    one inside a `require (...)`, `exclude (...)` or other block is a different directive's entry.
    Comments and CRLF are ignored; blank space around a directive is insignificant."""
    try:
        with open(gomod, encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return None
    found, block = [], None
    for line in text.splitlines():
        toks = [t for t in TOKEN.findall(line) if not t.startswith("//")]
        if not toks:
            continue
        if block is None:
            if toks[-1] == "(" and len(toks) == 2:
                block = toks[0]
            elif toks[0] == "module" and len(toks) == 2:
                found.append(toks[1])
        elif toks == [")"]:
            block = None
        elif block == "module" and len(toks) == 1:
            found.append(toks[0])
    if len(found) != 1:
        return None
    return found[0][1:-1] if found[0][:1] in ('"', "`") and found[0][-1:] == found[0][:1] else found[0]


def pkgs(prefix):
    # depguard matches allow entries by string prefix, so `x/c` would also let `x/cx` in: pin the
    # package itself (`$`) and its children (`/`) apart.
    return [prefix + "$", prefix + "/"]


def render(module, systems, modules):
    q = json.dumps
    ext = [m for name in sorted(modules) for m in pkgs(name)]
    own = lambda p: pkgs(f"{module}/{p}")  # noqa: E731
    names = sorted(systems)
    # ${base-path} is the go.mod directory (the base config sets relative-path-mode: gomod), so a
    # glob names a directory of THIS module, never a lookalike deeper in the tree or the checkout.
    where = lambda n: f"${{base-path}}/{n}/**"  # noqa: E731
    rules = []
    for n in names:
        nested = [f"!{where(m)}" for m in names if m.startswith(n + "/")]
        mi = sorted(set(systems[n].get("may_import", [])))
        allow = ["$gostd", *own(n), *[x for p in mi for x in own(p)], *ext]
        # An allowed prefix covers its whole subtree, nested systems included. A system under one
        # that is not itself listed in may_import is denied; deny beats the shorter allow entry.
        covered = [n, *mi]
        deny = [m for m in names if m != n and m not in mi and any(m.startswith(c + "/") for c in covered)]
        rules.append((n, [where(n), *nested], allow, deny))
    # a key no system can have: a system directory named main must not collide with the catch-all
    rules.append((CATCH_ALL, ["$all", *[f"!{where(n)}" for n in names]],
                  ["$gostd", *(pkgs(module) if module else []), *ext], []))
    out = ["    depguard:", "      rules:"]
    for n, files, allow, deny in rules:
        out += [
            f"        {q(n)}:",
            f"          files: [{', '.join(map(q, files))}]",
            "          list-mode: strict",
            f"          allow: [{', '.join(map(q, allow))}]",
        ]
        if deny:
            out.append("          deny:")
            for m in deny:
                for pk in own(m):
                    out += [f"            - pkg: {q(pk)}", f"              desc: {q(f'system {m} is not in may_import of {n}')}"]
    return out


def main(argv):
    if len(argv) == 3 and argv[1] == "--module":
        m = gomod_module(argv[2])
        if m is None:
            die(f"no single top-level `module <path>` directive in {argv[2]}")
        print(m)
        return
    if len(argv) not in (3, 4):
        die("usage: go-config.py <kit-dir> <repo-dir> [contract.json]")
    kit, repo = argv[1], argv[2]
    contract = argv[3] if len(argv) == 4 else os.path.join(repo, ".quality", "go-contract.json")
    base_path = os.path.join(kit, "go", "golangci.base.yml")
    try:
        with open(base_path, encoding="utf-8") as f:
            base = f.read().split("\n")
    except OSError as e:
        die(f"cannot read the base config (is {kit!r} the kit?): {e}")
    hits = [i for i, line in enumerate(base) if line.strip() == MARKER]
    if len(hits) != 1:
        die(f"the base config needs exactly one {MARKER} line, found {len(hits)}")
    loaded = load(contract)
    gomod = os.path.join(repo, "go.mod")
    if os.path.exists(gomod):
        declared = gomod_module(gomod)
        if declared is None:
            die(f"no single top-level `module <path>` directive in {gomod} — a go.mod declares its module once, as `module <path>`")
        if declared != loaded[0]:
            die(f"the contract's module {loaded[0]!r} is not the go.mod's module {declared!r} — set \"module\" in {contract} "
                "to the go.mod's path, then re-stamp")
    block = render(*loaded)
    lines = ["# Generated by quality-kit bin/go-config.py from the go base config and the repo's", "# .quality/go-contract.json. Do not edit: change the contract and regenerate."]
    lines += base[: hits[0]] + block + base[hits[0] + 1 :]
    sys.stdout.write("\n".join(lines))


if __name__ == "__main__":
    main(sys.argv)
