#!/usr/bin/env python3
"""What: print a repo's .golangci.yml: go/golangci.base.yml plus depguard rules built from its contract.
Where: quality-kit/bin; the stamper writes the output, the drift check diffs against a fresh run.
Why:  golangci-lint v2 has no config includes, so the repo-owned part (which package may import
      which) has to be baked into the one file the linter reads. Same inputs, same bytes.

Usage: go-config.py <kit-dir> <repo-dir> [contract.json]
       go-config.py --module <go.mod>   print the module path the go.mod declares
       go-config.py --fields <go.mod>   print its module, go line, toolchain line, godebug count and ignore count
       both read go.mod with `go mod edit -json`: go must be on PATH (exit 2 when it is not)
       the contract defaults to <repo-dir>/.quality/go-contract.json.
Exit:  0 printed, 2 bad usage, a missing or invalid contract, or a base without its marker line.

Contract (see go/go-contract.json): {"module": "example.com/x",
  "systems": {"internal/store": {"may_import": ["internal/clock"]}},
  "modules": {"golang.org/x/sys": "<reason this external module is allowed>"}}
One depguard rule per system (its directory under the go.mod directory, recursively, minus any system
nested in it) allows $gostd, its own packages, its may_import and the modules; a system nested under
the system itself or under a may_import entry is denied unless listed in may_import. "<main>" covers
every other file and allows $gostd, the whole module and the modules. Every rule denies a module that
go.mod requires inside an allowed module's path but that the contract does not list: it is a module of
its own (github.com/aws/aws-sdk-go-v2/service/s3 beside github.com/aws/aws-sdk-go-v2), which the path
prefix would otherwise let in without its own entry and reason. A go.mod that requires a module inside
the contract's own module path is refused: depguard cannot tell its packages from this module's.
At most MAX_ENTRIES systems, modules and may_import entries per system, paths of at most MAX_PATH
bytes, and at most MAX_BYTES of generated rules (the rules repeat the module list and the denied
modules per system): over any, exit 2.
"""
import itertools
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from typing import NoReturn

MARKER = "# @depguard@"  # a line in the base config, alone, indented like the settings it joins
TOP = {"module", "systems", "modules"}
SYSTEM = {"may_import"}
MAX_ENTRIES = 256  # ponytail: a fixed bound on systems and on modules, raise it when a real repo needs more
MAX_PATH = 512  # bytes in one contract path
MAX_BYTES = 16 << 20  # the generated depguard block; 256 systems x 256 modules is about 7 MiB
CATCH_ALL = "<main>"  # the depguard rule for every file outside a system; not a valid PATH
PATH = re.compile(r"^[A-Za-z0-9_.~-]+(/[A-Za-z0-9_.~-]+)*$")  # no glob, `$` or YAML-significant byte


def die(msg) -> NoReturn:
    print(f"go-config.py: {msg}", file=sys.stderr)
    sys.exit(2)


def check_path(what, p):
    # type and length first: the syntax checks below run on a string already known to be short
    if not isinstance(p, str):
        die(f"{what} {p!r} is not a plain relative path")
    if len(p) > MAX_PATH:
        die(f"{what} {p[:40]!r}... is longer than {MAX_PATH} bytes")
    if not PATH.fullmatch(p) or {".", ".."} & set(p.split("/")):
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
    # The rendered rules hold every module once per system, so the output grows with their product:
    # bound both before anything is expanded.
    if len(systems) > MAX_ENTRIES or len(modules) > MAX_ENTRIES:
        die(f"the contract lists {len(systems)} systems and {len(modules)} modules; the limit is {MAX_ENTRIES} each")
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
        if len(mi) > MAX_ENTRIES:
            die(f"may_import of {name!r} lists {len(mi)} entries; the limit is {MAX_ENTRIES}")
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


def gomod(path):
    """What: go.mod's fields, as the go command itself parses them (`go mod edit -json`).
    Why: a hand-rolled go.mod parser kept disagreeing with Go's own on `(`, `)`, `//` and line
    separators, and a disagreement is a way to name a module the build never sees. Run from an
    empty directory with the toolchain pinned local, so nothing is downloaded and no workspace or
    module in the caller's tree is read. A missing go or an unparseable go.mod is a refusal."""
    # Only a regular file: go quotes a line it cannot parse, so a go.mod symlinked at a file outside the
    # checkout (a token) would have that file's text printed into a CI log.
    if os.path.islink(path) or not os.path.isfile(path):
        die(f"{path} is a symlink or not a regular file — the go profile reads only a regular go.mod")
    # resolved here, in the caller's directory: a relative PATH entry means something else from the empty one
    exe = shutil.which("go")
    if exe is None:
        die("go is not on PATH — the go profile reads go.mod with go itself (go mod edit -json), never by hand; "
            "install the Go in go/PINS, or put it on PATH")
    exe = os.path.abspath(exe)
    with tempfile.TemporaryDirectory() as cwd:
        try:
            p = subprocess.run([exe, "mod", "edit", "-json", os.path.abspath(path)], cwd=cwd, capture_output=True,
                               text=True, check=False, env={**os.environ, "GOTOOLCHAIN": "local", "GOFLAGS": "", "GOWORK": "off"})
        except OSError as e:  # on PATH but not launchable: a shim whose interpreter is gone, a bad binary
            die(f"cannot run {exe}: {e}")
    if p.returncode != 0:
        die(f"go cannot parse {path}: {p.stderr.strip()}")
    try:
        d = json.loads(p.stdout)
    except ValueError as e:
        die(f"go mod edit -json printed no JSON for {path}: {e}")
    return d


def gomod_module(gomod_path):
    """The module path go.mod declares, '' for none."""
    return (gomod(gomod_path).get("Module") or {}).get("Path", "")


def gomod_fields(gomod_path):
    """Five lines for go-toolchain.sh: the module, the go line, the toolchain line, the godebug count, the ignore count."""
    d = gomod(gomod_path)
    vals = [(d.get("Module") or {}).get("Path", ""), d.get("Go", ""), d.get("Toolchain", "")]
    if any(c < " " for v in vals for c in v):
        die(f"a control character in a go.mod field of {gomod_path}")
    # go1.27.5's `go mod edit -json` prints the key as "GoDebug" (measured; the Go struct field is
    # Godebug). Any go may be on PATH, so both spellings count: a miss would pass a godebug directive.
    # `ignore` (Go 1.25+) drops directories from `./...`, and so from make lint, test-unit and vuln
    return [*vals, str(len(d.get("GoDebug") or []) + len(d.get("Godebug") or [])), str(len(d.get("Ignore") or []))]


def pkgs(prefix):
    # depguard matches allow entries by string prefix, so `x/c` would also let `x/cx` in: pin the
    # package itself (`$`) and its children (`/`) apart.
    return [prefix + "$", prefix + "/"]


def render(module, systems, modules, requires=()):
    """The depguard block, one line at a time (main() bounds the total)."""
    q = json.dumps
    # required modules inside an allowed module's path that the contract does not list: denied everywhere
    split = sorted(r for r in set(requires) - set(modules) if any(r.startswith(m + "/") for m in modules))

    def split_deny():  # generated per rule, never held expanded: main() bounds what is written
        for r in split:
            for pk in pkgs(r):
                yield pk, (f"module {r} is not in the contract's modules: it is a module of its own, "
                           "not a package of the module whose path it extends")
    ext = [m for name in sorted(modules) for m in pkgs(name)]
    own = lambda p: pkgs(f"{module}/{p}")  # noqa: E731
    names = sorted(systems)
    # ${base-path} is the go.mod directory (the base config sets relative-path-mode: gomod), so a
    # glob names a directory of THIS module, never a lookalike deeper in the tree or the checkout.
    where = lambda n: f"${{base-path}}/{n}/**"  # noqa: E731
    def rules():
        for n in names:
            nested = [f"!{where(m)}" for m in names if m.startswith(n + "/")]
            mi = sorted(set(systems[n].get("may_import", [])))
            allow = ["$gostd", *own(n), *[x for p in mi for x in own(p)], *ext]
            # An allowed prefix covers its whole subtree, nested systems included. A system under one
            # that is not itself listed in may_import is denied; deny beats the shorter allow entry.
            covered = [n, *mi]
            deny = [m for m in names if m != n and m not in mi and any(m.startswith(c + "/") for c in covered)]
            deny = [(pk, f"system {m} is not in may_import of {n}") for m in deny for pk in own(m)]
            yield n, [where(n), *nested], allow, deny
        # a key no system can have: a system directory named main must not collide with the catch-all
        yield (CATCH_ALL, ["$all", *[f"!{where(n)}" for n in names]],
               ["$gostd", *(pkgs(module) if module else []), *ext], [])

    yield "    depguard:"
    yield "      rules:"
    for n, files, allow, deny in rules():
        yield f"        {q(n)}:"
        yield f"          files: [{', '.join(map(q, files))}]"
        yield "          list-mode: strict"
        yield f"          allow: [{', '.join(map(q, allow))}]"
        if deny or split:
            yield "          deny:"
            for pk, desc in itertools.chain(deny, split_deny()):
                yield f"            - pkg: {q(pk)}"
                yield f"              desc: {q(desc)}"


def main(argv):
    if len(argv) == 3 and argv[1] == "--module":
        m = gomod_module(argv[2])
        if not m:
            die(f"{argv[2]} declares no module")
        print(m)
        return
    if len(argv) == 3 and argv[1] == "--fields":
        print("\n".join(gomod_fields(argv[2])))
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
    mod_path = os.path.join(repo, "go.mod")
    d = None
    if os.path.lexists(mod_path):  # lexists: a dangling go.mod symlink is refused by gomod(), not skipped
        d = gomod(mod_path)
    # every module go.mod requires, direct or indirect: render() denies the unlisted ones nested in a listed one
    requires = frozenset(r.get("Path", "") for r in (d or {}).get("Require") or [])
    loaded = load(contract)
    if d is not None:
        declared = (d.get("Module") or {}).get("Path", "")
        if not declared:
            die(f"{mod_path} declares no module")
        if declared != loaded[0]:
            die(f"the contract's module {loaded[0]!r} is not the go.mod's module {declared!r} — set \"module\" in {contract} "
                "to the go.mod's path, then re-stamp")
        # Such a module shares this module's import path prefix, so neither <main>'s allow of the whole
        # module nor a system's may_import can be told apart from it: refused rather than half-governed.
        for r in sorted(requires):
            if r.startswith(declared + "/"):
                die(f"{mod_path} requires {r}, a module inside this module's own path: the contract's rules "
                    "cannot tell its packages from this module's — move it to a path outside this module")
    block, size = [], 0
    for line in render(*loaded, requires):
        size += len(line) + 1
        if size > MAX_BYTES:
            die(f"the generated depguard rules exceed {MAX_BYTES} bytes — the contract's systems times its modules, "
                "may_import lists and the modules go.mod requires under an allowed one; list fewer")
        block.append(line)
    lines = ["# Generated by quality-kit bin/go-config.py from the go base config and the repo's", "# .quality/go-contract.json. Do not edit: change the contract and regenerate."]
    lines += base[: hits[0]] + block + base[hits[0] + 1 :]
    sys.stdout.write("\n".join(lines))


if __name__ == "__main__":
    main(sys.argv)
