#!/usr/bin/env python3
"""Lints random programs with a released React plugin and with the one in this checkout.

The invariant: nothing the released plugin reports is lost, and no program fails to lint that did
not before. Run it after changing how oxlint-react-rules.mjs resolves names; exit 1 prints the
shortest programs that break it.

    OXLINT_BIN=... python3 ts/react-rules-fuzz.py [seed] [programs] [release tag]

A script and not a *.test.sh: it reads the released plugin from its git tag, and CI checks out
one commit without tags. A shape it misses belongs in decl() or use() before the plugin is fixed.
"""

import json
import os
import random
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
# Absolute, because it runs from another directory. Not resolved: the .bin link must stay.
OXLINT = os.path.abspath(os.environ["OXLINT_BIN"])
PLUGIN = "oxlint-react-rules.mjs"
RULES = ["no-use-effect", "react19-no-forwardref", "rerender-lazy-state-init"]
HOOKS = ["useEffect", "useLayoutEffect", "forwardRef", "useContext", "useState"]
NAMES = ["React", "R", "H", "e", "useEffect", "useEffect", "useState", "forwardRef"]

pick = random.choice


def value():
    n, hook = pick(NAMES), pick(HOOKS)
    return pick(
        [n, n, f"{n}.{hook}", f'{n}["{hook}"]', f"{n}.React", f"{n}.default", f"{n}.useMemo"]
        + ["{}", "() => {}", "null", "make()", "window.React"]
        + ['require("react")', 'require("preact")', f"c ? {n} : {pick(NAMES)}", f"{n} ?? {{}}"]
        + [f"{n} as any"]
    )


def decl():
    n = pick(NAMES)
    return pick(
        [f"var {n} = {value()};"] * 2
        + [f"{n} = {value()};", f"{n}.{pick(HOOKS)} = {value()};", f"var {{ {pick(HOOKS)}: {n} }} = {value()};"]
        + [f"var {{ {n} }} = {value()};", f"var {{ ...{n} }} = {value()};"]
        + [f"function {n}() {{}}", f"var {n};", f"var {{ x: {n} = {value()} }} = {value()};"]
    )


def use():
    n, hook = pick(NAMES), pick(HOOKS)
    return pick([n, f"{n}.{hook}", f'{n}["{hook}"]', f"{n}.default.{hook}"]) + "(g());"


def block(size):
    return " ".join(pick([decl, decl, use])() for _ in range(size))


def program():
    n = pick(NAMES)
    hook = pick(HOOKS)
    lines = [
        pick(
            ["", "", f'import * as {n} from "react";', f'import {n} from "react";']
            + [f'import {{ {hook} as {n} }} from "react";', f'import {{ {hook} }} from "react";']
            + [f'import {{ useMemo as {n} }} from "react";', f'import {n} from "preact";']
        )
    ]
    for i in range(random.randint(1, 4)):
        param = pick(["", pick(NAMES), f"{pick(NAMES)} = {value()}", f"{{ {pick(NAMES)} }}"])
        lines.append(
            pick([block(2), f"function g{i}({param}) {{ {block(3)} }}", f"{{ {block(2)} }}"])
        )
    lines.append(use())
    lines.append(
        pick([""] * 6 + [f"export default {pick(NAMES)};", f"export {{ {pick(NAMES)} as x }};"])
    )
    return "\n".join(lines) + "\n"


def lint(root, plugin):
    """The (file, offset, rule) of each report, and the files with any other error: they do
    not parse, or the plugin threw."""
    (root / "plugin.mjs").write_text(plugin)
    run = subprocess.run(
        [OXLINT, "-c", "c.json", "--disable-nested-config", "-f", "json", "."],
        cwd=root,
        capture_output=True,
        text=True,
        check=False,
    )
    reports, failed = set(), set()
    for d in json.loads(run.stdout)["diagnostics"]:
        if (d.get("code") or "").startswith("quality-kit("):
            reports.add((d["filename"], d["labels"][0]["span"]["offset"], d["code"]))
        else:
            failed.add(d["filename"])
    return reports, failed


def main():
    seed, count = (int(a) for a in (sys.argv[1:3] + ["1", "8000"][len(sys.argv) - 1 :]))
    tag = sys.argv[3] if len(sys.argv) > 3 else "quality-kit-v0.8.2"
    random.seed(seed)
    released = subprocess.run(
        ["git", "-C", HERE, "show", f"{tag}:ts/{PLUGIN}"],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        programs = {f"f{i}.tsx": program() for i in range(count)}
        for name, code in programs.items():
            (root / name).write_text(code)
        config = {
            "jsPlugins": ["./plugin.mjs"],
            "plugins": [],
            "ignorePatterns": ["plugin.mjs"],
            "categories": {"correctness": "off"},
            "rules": {f"quality-kit/{rule}": "error" for rule in RULES},
        }
        (root / "c.json").write_text(json.dumps(config))
        old, unparsed = lint(root, released)
        new, failed = lint(root, (HERE / PLUGIN).read_text())
    crashed = sorted(failed - unparsed, key=lambda f: len(programs[f]))
    lost = sorted(old - new, key=lambda r: len(programs[r[0]]))
    print(
        f"seed {seed}: {count} programs, {len(unparsed)} do not parse; "
        f"{tag} reports {len(old)}, this checkout {len(new)}, lost {len(lost)}, "
        f"newly failing {len(crashed)}"
    )
    for name, offset, rule in lost[:5]:
        print(f"  {rule} at byte {offset} of {programs[name]!r}")
    for name in crashed[:5]:
        print(f"  no longer lints: {programs[name]!r}")
    # No reports at all means nothing was compared.
    return 1 if lost or crashed or not old else 0


if __name__ == "__main__":
    sys.exit(main())
