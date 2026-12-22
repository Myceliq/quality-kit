#!/usr/bin/env bash
# What: CI drift gate — verify a stamped repo still matches the kit at its pin.
# Where: quality-kit/bin; invoked by each repo's quality.yml with KIT_DIR set.
# Why:  local edits stay free; merge is where weakening gets caught. Every
#       failure names its remedy so a repair-loop agent can self-correct.
set -euo pipefail
RATCHET=0 QUARANTINE=0 TARGET="."
while [ $# -gt 0 ]; do case "$1" in
  --ratchet)    RATCHET=1; shift ;;
  --quarantine) QUARANTINE=1; shift ;;
  -*)           echo "unknown flag $1 (usage: check-drift.sh <repo> [--ratchet] [--quarantine])" >&2; exit 64 ;;
  *)         TARGET="$1"; shift ;;
esac; done
REPO="$(cd "$TARGET" && pwd)"
KIT="${KIT_DIR:?set KIT_DIR to the kit checkout}"
fail=0
err() { echo "DRIFT: $*" >&2; fail=1; }

QK="$REPO/.quality-kit.json"
[ -f "$QK" ] || { echo "DRIFT: missing .quality-kit.json — run quality-kit/bin/stamp.sh" >&2; exit 66; }
# Validate the marker once, before anything reads it (#89): an unparseable file or one missing a
# stamper-owned key is one named DRIFT line, not a KeyError/JSONDecodeError traceback from the
# reads below and in the python pass. Only the first missing key, in this fixed order, is named.
python3 - "$QK" <<'PY' || exit 66
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except ValueError:
    sys.exit("DRIFT: .quality-kit.json is not valid JSON — run quality-kit/bin/stamp.sh")
for k in ("version", "profile", "runner"):
    if not isinstance(d, dict) or k not in d:
        sys.exit(f"DRIFT: .quality-kit.json missing key '{k}' — run quality-kit/bin/stamp.sh")
PY
PROFILE="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['profile'])" "$QK")"
PIN="$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['version'])" "$QK")"
KITV="$(cat "$KIT/VERSION")"
[ "$PIN" = "$KITV" ] || err "kit pin $PIN != checked-out kit $KITV — CI must check out tag quality-kit-v$PIN"

# Which package manager this repo is on, from the same detector stamp.sh writes
# against (#7). It decides two things below: which quality.yml variant the
# stamped workflow must match byte-for-byte, and which lockfile the next floor is
# read from. Resolving it here rather than in each place is what keeps the gate
# from checking a repo against CI it was never given.
# An unsupported or ambiguous answer exits IMMEDIATELY rather than accumulating
# into `fail`: every remaining manager-dependent check would be reading the wrong
# file, and a pile of consequential DRIFT lines buries the one real remedy.
MANAGER=npm
if [ "$PROFILE" != python ] && [ "$PROFILE" != go ]; then
  DETECTED="$(bash "$KIT/bin/detect-manager.sh" "$REPO")"
  case "$DETECTED" in
    ""|"npm") MANAGER=npm ;;
    "pnpm")   MANAGER=pnpm ;;
    *)
      echo "DRIFT: unsupported package manager: detected [$DETECTED] — this kit supports npm and pnpm, one per repo. Two detected means the lockfiles (or a packageManager field) disagree: delete the one for the manager this repo does not install, then re-stamp. An 'unsupported:<name>' entry is a packageManager naming a manager the kit does not serve (or an unusable value, reported as unsupported:unnamed): fix or remove the field — it is refused under that name, never read as npm. yarn and bun are out of scope (Myceliq/quality-kit#7)" >&2
      exit 1
      ;;
  esac
fi

same() { cmp -s "$KIT/$1" "$REPO/$2" || err "$2 diverges from kit — restore it or change the kit and re-stamp; local edits to stamped files are not allowed"; }
same hooks/format-changed.sh         .quality/format-changed.sh
same hooks/format-changed-adapter.sh .quality/format-changed-adapter.sh
same hooks/stop-validate.sh          .quality/stop-validate.sh
same bin/ratchet.sh                 .quality/ratchet.sh
same bin/baseline-rules.sh          .quality/baseline-rules.sh
# The kit stamps no Codex project hooks any more (stamp.sh says why). A .codex/hooks.json that
# still runs one of the two scripts earlier kits wired there is that stamp's file, which a
# re-stamp would have removed. Only those two names: any other hook is the repo's own.
if [ -f "$REPO/.codex/hooks.json" ] && grep -qE '\.quality/(stop-validate|format-changed-adapter)\.sh' "$REPO/.codex/hooks.json"; then
  err ".codex/hooks.json runs a stamped .quality/ hook script — the kit no longer stamps Codex project hooks (the Codex turn-end gate is the user-level hook hooks/codex-stop.sh); re-stamp to remove it, or delete those entries"
fi
# The stamped quality.yml checks the kit out at .quality-kit-src/ inside the repo, so the stamped
# formatter and linter ignore that directory. A file committed there would be checked by neither:
# only the CI checkout, which is untracked, belongs in it. Matched on what git tracks, never on the
# directory existing. Skipped only on the flag the factory gate injects, whose tree has no .git
# (#35, as for the suppression budget below): any other git failure is a finding.
if [ "${FACTORY_GATE:-}" = 1 ]; then
  echo "committed files under .quality-kit-src/ unmeasurable in gate — enforced in CI" >&2
else
  if ! KIT_SRC="$(git -C "$REPO" ls-files -- .quality-kit-src)"; then
    err "git ls-files failed, so committed files under .quality-kit-src/ could not be ruled out"
  elif [ -n "$KIT_SRC" ]; then
    err ".quality-kit-src/ has committed files ($(head -n 3 <<<"$KIT_SRC" | paste -sd ' ' -)) — that directory is for CI's own kit checkout and the stamped lint and format configs ignore it; move them, or git rm --cached them"
  fi
fi
# profile is repo-controlled (.quality-kit.json) — flipping it would let the
# checks below skip a whole category unless we confirm the *other* profile's
# byte-owned marker isn't still sitting there from the real stamp.
if [ "$PROFILE" = python ]; then
  [ -f "$REPO/.github/workflows/quality.yml" ] && err "profile=python but .github/workflows/quality.yml (ts-profile artifact) is present — profile field does not match the repo's actual stamped file set"
  # ruff.toml is rendered, not copied — compare against a fresh render of this
  # repo's own declared overrides, so a hand-edited rule list is still caught.
  RENDERED="$(mktemp)"
  bash "$KIT/bin/render-ruff.sh" "$REPO" > "$RENDERED"
  cmp -s "$RENDERED" "$REPO/ruff.toml" \
    || err "ruff.toml does not match a fresh render of .quality-kit.json — re-stamp, or revert the hand edit; rule overrides belong in .quality-kit.json"
  rm -f "$RENDERED"
  same py/pyrightconfig.json pyrightconfig.json
  same py/Makefile.quality Makefile.quality
  grep -q '^include Makefile.quality$' "$REPO/Makefile" 2>/dev/null \
    || err "root Makefile no longer includes Makefile.quality — restore the include line"
elif [ "$PROFILE" = go ]; then
  # The go profile stamps no workflow, so a repo's own quality.yml is fine; the kit's TS one is not.
  # It is recognised by the marker its first comment carries, not by its path.
  grep -qs '^# quality-kit stamped workflow' "$REPO/.github/workflows/quality.yml" \
    && err "profile=go but .github/workflows/quality.yml is the kit's stamped TS workflow — profile field does not match the repo's actual stamped file set"
  # the same check stamp.sh refuses on, so the writer and the gate agree on a pinned module
  GOMOD_WHY="$(bash "$KIT/bin/go-toolchain.sh" "$REPO" 2>&1)" || err "$GOMOD_WHY"
  # .golangci.yml is generated, not copied — compare against a fresh render of this repo's own
  # contract, so a hand-edited linter list or setting is still caught.
  if [ ! -f "$REPO/.quality/go-contract.json" ]; then
    err "profile=go but .quality/go-contract.json is missing — restore it (re-stamping writes the kit's skeleton), then re-stamp"
  else
    RENDERED="$(mktemp)"
    if python3 -I "$KIT/bin/go-config.py" "$KIT" "$REPO" > "$RENDERED"; then
      cmp -s "$RENDERED" "$REPO/.golangci.yml" \
        || err ".golangci.yml does not match a fresh render of .quality/go-contract.json — re-stamp, or revert the hand edit; import rules belong in .quality/go-contract.json and an exception in //nolint:<linter> // <reason>"
    else
      err ".quality/go-contract.json is refused by go-config.py (its reason is above) — fix it, then re-stamp"
    fi
    rm -f "$RENDERED"
  fi
  # golangci-lint 2.16.0 searches .golangci.json, .toml, .yaml, then .yml, so a sibling at the root
  # replaces the generated file for any bare `golangci-lint run` (an editor, a hook, a CI step).
  for f in .golangci.yaml .golangci.toml .golangci.json; do
    if [ -e "$REPO/$f" ] || [ -L "$REPO/$f" ]; then
      err "$f is present beside the generated .golangci.yml — golangci-lint reads it first, so it replaces the kit's config; delete it (import rules belong in .quality/go-contract.json, exceptions in //nolint:<linter> // <reason>)"
    fi
  done
  # A nested go.mod makes its subtree a different module, which `./...` from the root, golangci-lint
  # and govulncheck all skip; a go.work does the same across modules. Only the root go.mod may exist.
  # The files come from the working tree make validate runs on, never from git: an untracked, ignored
  # go.mod is invisible to git and still honoured by go. The walk skips exactly what go's ./... skips:
  # a directory named testdata, or starting with . or _ (node_modules is not among them).
  GOMODS="$(cd "$REPO" && find . -mindepth 1 \( -type d \( -name '.*' -o -name '_*' -o -name testdata \) \) -prune \
    -o \( -name go.mod -o -name go.work \) \( -type f -o -type l \) -print | sed 's|^\./||' | sort)" || err "cannot list go.mod files in $REPO"
  while IFS= read -r f; do
    [ -n "$f" ] && [ "$f" != go.mod ] && err "$f is a second Go module root — a nested go.mod or a go.work takes its tree outside make lint, test and vuln; delete it and keep one go.mod at the repo root"
  done <<<"$GOMODS"
  # A system that names no directory guards nothing: a misspelled one leaves the real directory under main.
  if [ -f "$REPO/.quality/go-contract.json" ]; then
    while IFS= read -r sys; do
      [ -n "$sys" ] && [ ! -d "$REPO/$sys" ] && err "go-contract.json system $sys has no directory $sys — a misspelt system guards nothing; fix the name or remove the entry"
    done < <(python3 -I -c 'import json,sys
for s in json.load(open(sys.argv[1])).get("systems", {}): print(s)' "$REPO/.quality/go-contract.json" 2>/dev/null || true)
  fi
  # the root makefile is exactly Makefile (bin/go-makefile.sh says why), and it is the kit's
  # (go/Makefile.root says why): a repo rule or conditional there could skip the kit's recipes
  GOMK_WHY="$(bash "$KIT/bin/go-makefile.sh" "$REPO" 2>&1)" || err "$GOMK_WHY"
  same go/Makefile.quality Makefile.quality
  same go/Makefile.root Makefile
else
  [ -f "$REPO/Makefile.quality" ] && err "profile=$PROFILE but Makefile.quality (python-profile artifact) is present — profile field does not match the repo's actual stamped file set"
  same "ts/oxlint.config.$PROFILE.ts" oxlint.config.ts
  same bin/run-changed.sh .quality/run-changed.sh
  if [ "$PROFILE" = nextjs ]; then same ts/oxlint-react-rules.mjs oxlint-react-rules.mjs; fi
  same ts/oxfmt.config.ts oxfmt.config.ts
  same ts/tsconfig.strict.json tsconfig.quality.json
  # by MANAGER, not a fixed name: a pnpm repo carrying the npm workflow (or the
  # reverse) is CI that cannot install, and it is exactly what a re-stamp after a
  # manager migration would leave behind if nobody re-ran the stamper.
  same "ts/quality.$MANAGER.yml" .github/workflows/quality.yml
fi

python3 - "$KIT" "$REPO" "$PROFILE" "$MANAGER" <<'PY' || fail=1
import ast, json, os, re, stat, sys
kit, repo, profile, manager = sys.argv[1:5]
rc = 0
def err(m):
    global rc; rc = 1; print(f"DRIFT: {m}", file=sys.stderr)

def _scan_outside_strings(s, on_char, quotes='"', keep_strings=True):
    # Char-by-char pass tracking string state (JSON's double quotes by default,
    # backslash escapes); everything inside a string literal is copied verbatim
    # unless keep_strings is off, and never interpreted. This
    # is what stops a decoy payload like {"_a":"/*", ...,"_b":"*/"} — a real
    # comment marker split across two separate string VALUES — from being
    # misread as an actual comment span: a blind whole-file regex would
    # delete everything between the two string literals (hiding whatever
    # sits between them from this gate) while tsc's own string-aware parser
    # still honors it. on_char(out, s, i, n) handles one char outside a
    # string and returns the next index; it must append to out itself.
    # in_str holds the OPEN quote character (or "" outside a string), so the same
    # scanner serves JS, where ' " and ` each close only themselves.
    out, i, n, in_str, esc = [], 0, len(s), "", False
    while i < n:
        c = s[i]
        if in_str:
            if keep_strings: out.append(c)
            if esc: esc = False
            elif c == "\\": esc = True
            elif c == in_str: in_str = ""
            i += 1
        elif c in quotes:
            in_str = c
            if keep_strings: out.append(c)
            i += 1
        else:
            i = on_char(out, s, i, n)
    return "".join(out)

def _drop_comment(out, s, i, n):
    if s[i:i+2] == "//":
        j = s.find("\n", i); return n if j == -1 else j
    if s[i:i+2] == "/*":
        j = s.find("*/", i + 2); return n if j == -1 else j + 2
    out.append(s[i]); return i + 1

def _drop_trailing_comma(out, s, i, n):
    if s[i] == ",":
        j = i + 1
        while j < n and s[j] in " \t\r\n": j += 1
        if j < n and s[j] in "}]":
            return i + 1  # drop the comma itself
    out.append(s[i]); return i + 1

def jsonc(p):  # tolerate // and /* */ comments + trailing commas (tsconfig style)
    s = open(p).read()
    s = _scan_outside_strings(s, _drop_comment)
    s = _scan_outside_strings(s, _drop_trailing_comma)
    return json.loads(s)

def check_overrides():
    # Repo-owned rule overrides are sanctioned divergence, so their SHAPE is the
    # only thing standing between "declared, diff-visible, ratcheted" and "free
    # weakening". This runs on every profile and needs no toolchain — the count
    # ratchet (which does) is a separate --ratchet pass.
    qk = json.load(open(os.path.join(repo, ".quality-kit.json")))
    ov = qk.get("ruleOverrides", {"burnDown": {}, "permanent": {}})
    if not isinstance(ov, dict):
        err("ruleOverrides must be an object with burnDown/permanent — re-stamp to restore the default shape")
        return
    burn, perm = ov.get("burnDown", {}), ov.get("permanent", {})
    if not isinstance(burn, dict) or not isinstance(perm, dict):
        err("ruleOverrides.burnDown and ruleOverrides.permanent must both be objects — re-stamp to restore the default shape")
        return
    for rule, count in burn.items():
        # bool is an int subclass in python — exclude it explicitly, or
        # {"rule": true} would sail through as count 1
        if isinstance(count, bool) or not isinstance(count, int) or count < 1:
            err(f"ruleOverrides.burnDown[{rule}] must be a positive integer violation count (got {count!r}) — fix the count, or remove the entry if the burn-down is complete")
    for rule, spec in perm.items():
        if not isinstance(spec, dict):
            err(f"ruleOverrides.permanent[{rule}] must be an object with level and why — see quality-kit/README.md")
            continue
        allowed = ("off",) if profile == "python" else ("off", "warn")
        if spec.get("level") not in allowed:
            err(f"ruleOverrides.permanent[{rule}].level must be one of {list(allowed)} (got {spec.get('level')!r}) — ruff has no warn severity, so the python profile accepts off only")
        if not str(spec.get("why", "")).strip():
            err(f"ruleOverrides.permanent[{rule}] needs a non-empty why — a permanent divergence is a judgment call and must state its reason")
    for rule in set(burn) & set(perm):
        err(f"rule {rule} is in both burnDown and permanent — pick one: burn it down, or justify it permanently")
    # Nothing on the go profile reads these: .golangci.yml is rendered from the kit's base and
    # .quality/go-contract.json alone, so an entry would look like an exception and change nothing.
    if profile == "go":
        for key, val in (("ruleOverrides.burnDown", burn), ("ruleOverrides.permanent", perm),
                         ("ignoreOverrides", qk.get("ignoreOverrides", []))):
            if val:
                err(f"{key} is not empty, but the go profile reads no rule overrides — golangci-lint's config is generated from the kit and .quality/go-contract.json only; remove the entries and put each exception on its line as //nolint:<linter> // <reason>")
    ign = qk.get("ignoreOverrides", [])
    if not isinstance(ign, list) or any(not isinstance(g, str) for g in ign):
        err("ignoreOverrides must be a list of glob strings — fix .quality-kit.json")
        return
    # An ignore glob is the broadest lever here: it silences EVERY rule on the
    # path and drops the path from the burn-down count. So it owes a reason at
    # least as much as a single permanent rule-off does. The reasons live in a
    # parallel glob -> why map, keeping ignoreOverrides a plain string list for
    # render-ruff.sh and the three oxlint configs that consume it.
    why = qk.get("ignoreOverridesWhy", {})
    if not isinstance(why, dict):
        err("ignoreOverridesWhy must be an object mapping each ignoreOverrides glob to its reason — fix .quality-kit.json")
        return
    for g in ign:
        if not isinstance(why.get(g), str) or not why[g].strip():
            err(f"ignoreOverrides[{g}] needs a non-empty why in ignoreOverridesWhy — an ignore silences every rule on the path and hides it from the burn-down count, so it must state its reason")
    for g in sorted(set(why) - set(ign)):
        err(f"ignoreOverridesWhy[{g}] justifies a glob that is not in ignoreOverrides — remove the stale entry")

NEXT_FLOOR = (16, 3, 1)

def _semver(v):
    # "16.3.1" -> ((16,3,1), 1); "16.3.1-canary.0" -> ((16,3,1), 0). A prerelease
    # sorts BELOW its release per semver, which is also the conservative reading
    # for a gate whose miss is a silent segfault.
    base, _, pre = str(v).partition("-")
    nums = tuple(int(x) for x in base.split(".")[:3])
    return nums + (0,) * (3 - len(nums)), 0 if pre else 1

# Per-manager facts the floor messages need, so each remedy names a command the
# repo can actually run. A pnpm repo told to "run npm install" is a remedy that
# corrupts the repo it was meant to fix.
MANAGERS = {
    "npm":  {"lock": "package-lock.json", "install": "npm ci",
             "refresh": "npm install", "bump": "npm install next@latest"},
    "pnpm": {"lock": "pnpm-lock.yaml", "install": "pnpm install --frozen-lockfile",
             "refresh": "pnpm install --lockfile-only", "bump": "pnpm add next@latest"},
}

_YAML_KEY_RE = re.compile(r"^(\s*)(?:'([^']*)'|\"([^\"]*)\"|([^\s#][^:]*?))\s*:(?:\s(.*))?$")

def _yaml_scalar(text, path):
    # The value at one block-mapping path, in the SUBSET of YAML pnpm writes:
    # space-indented mappings, keys optionally single/double quoted, scalars on
    # the key's own line. There is no YAML parser in the stdlib and the kit takes
    # no dependencies, so this reads the shape rather than the format.
    # The lookup is EXACT-PATH — full key sequence, exact depth — which is what
    # makes a non-parser safe here: anything this scanner misreads elsewhere in
    # the file simply never matches the path being asked for, so a mistake can
    # only lose an answer (which fails closed at the caller), never invent one.
    # ponytail: no anchors, no flow mappings, no multi-line or folded scalars, no
    # sequences. Ceiling: a lockfile using any of those ON THESE PATHS reads as
    # absent. Upgrade path: a real YAML parser, which would be the kit's first
    # runtime dependency — do that only when a real repo needs it.
    stack = []
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        m = _YAML_KEY_RE.match(line)
        if not m:
            continue
        indent = len(m.group(1))
        key = m.group(2) or m.group(3) or (m.group(4) or "").strip()
        while stack and stack[-1][0] >= indent:
            stack.pop()
        stack.append((indent, key))
        if tuple(k for _, k in stack) == tuple(path):
            return (m.group(5) or "").strip()
    return None

# Where a pnpm lockfile records the resolved version of a direct dependency, per
# lockfile generation. Both verified against real files, not documentation:
#   6 (pnpm 8.15.9):     a TOP-LEVEL `dependencies:` map
#   9 (pnpm 9 - 11.9.0): the same map nested under `importers:` / `.:`
# The two generations are not interchangeable in either direction — pnpm >= 9
# refuses a 6 lockfile outright (ERR_PNPM_LOCKFILE_BREAKING_CHANGE) — which is
# why this is a table of known schemas and not a search for whichever key
# happens to be present.
PNPM_ROOTS = {"6": (), "9": ("importers", ".")}

def _pnpm_locked_next(text, lockname, mgr):
    # ponytail: the ROOT importer only. Ceiling: a pnpm workspace that declares
    # `next` in a package rather than at the root reads as "pins no next
    # version", i.e. fails closed rather than passing unverified. Workspaces are
    # quality-kit#7 part 5 and change where package.json and the test glob live
    # too, so they are one change, not a special case bolted on here.
    # pnpm quotes the value (`lockfileVersion: '9.0'`); strip the quotes before
    # reporting it, or the message reads `lockfileVersion "'9.0'"`.
    ver = str(_yaml_scalar(text, ("lockfileVersion",)) or "").strip().strip("'\"")
    major = ver.split(".")[0]
    if major not in PNPM_ROOTS:
        err(f"profile=nextjs cannot verify the next >= {'.'.join(map(str, NEXT_FLOOR))} floor: {lockname} declares lockfileVersion {ver!r}, a schema this gate does not know how to read (it reads 6 and 9). It refuses to guess — a version read out of a shape it does not understand is worse than no check. Regenerate the lockfile with a pnpm whose format the kit supports (pnpm 8 writes 6; pnpm 9-11 write 9), or raise Myceliq/quality-kit#7 to teach the gate the new schema")
        return None
    for section in ("dependencies", "devDependencies", "optionalDependencies"):
        got = _yaml_scalar(text, PNPM_ROOTS[major] + (section, "next", "version"))
        if got:
            # pnpm suffixes a resolution with the peers it was made against —
            # `16.3.1(react@19.2.0)`. The suffix is provenance, not version.
            return got.strip("'\"").split("(")[0].strip()
    err(f"profile=nextjs but {lockname} pins no next version for the root package — run {mgr['refresh']} to refresh the lockfile, then commit it")
    return None

def _npm_locked_next(text, lockname, mgr):
    lk = json.loads(text)
    # lockfileVersion 2/3 key packages by install path; v1 used a flat map.
    entry = lk.get("packages", {}).get("node_modules/next") or lk.get("dependencies", {}).get("next")
    got = entry.get("version") if isinstance(entry, dict) else None
    if not got:
        err(f"profile=nextjs but {lockname} pins no next version — run {mgr['refresh']} to refresh the lockfile, then commit it")
        return None
    return got

def check_next_floor():
    # next < 16.3.1 SEGFAULTS during `next build` under CI=1 against the kit's
    # pinned typescript@7. Measured on booking-platform, same commit, only the
    # Next version varying: 16.2.4 -> exit 139 then 134, deterministic; 16.3.1 ->
    # exit 0, and it type-checks with TS7. This is gated rather than documented
    # because both halves of the failure are invisible (cockpit#87):
    #   - Invisible locally. A non-CI `next build` sees typescript@7 as missing,
    #     shells out to `npm install typescript` and goes green, so developers
    #     see a passing build while CI and production crash.
    #   - No diagnostic where it lands. Vercel's log ends at "Command
    #     npm run build exited with 1" — nothing names TypeScript, Next, or a
    #     signal. So this message carries the explanation the crash lacks.
    # The LOCKFILE is the ground truth, not package.json: the stamped workflow
    # installs exactly the lockfile, and a range like ^16.2.4 says nothing about
    # which version CI actually resolves. That is also why pnpm gets a real
    # pnpm-lock.yaml reader below rather than a fallback to the package.json
    # range — the fallback would be precisely the defect this check exists to
    # avoid, just spelled differently (#7).
    mgr = MANAGERS[manager]
    lockname = mgr["lock"]
    lock = os.path.join(repo, lockname)
    if not os.path.exists(lock):
        err(f"profile=nextjs cannot verify the next >= {'.'.join(map(str, NEXT_FLOOR))} floor without {lockname} — commit the lockfile (quality.yml runs `{mgr['install']}`, which requires one regardless)")
        return
    text = open(lock, encoding="utf-8", errors="ignore").read()
    read = _pnpm_locked_next if manager == "pnpm" else _npm_locked_next
    got = read(text, lockname, mgr)
    if not got:
        return          # the reader named its own remedy
    try:
        below = _semver(got) < _semver(".".join(map(str, NEXT_FLOOR)))
    except ValueError:
        err(f"cannot parse the locked next version {got!r} — refresh {lockname} with {mgr['refresh']}")
        return
    if below:
        err(f"next {got} is below the required {'.'.join(map(str, NEXT_FLOOR))} — it SEGFAULTS in `next build` under CI=1 against the kit's pinned typescript@7 (exit 139/134, no diagnostic in the build log), while a local build silently installs its own TypeScript and passes. Run: {mgr['bump']}, then commit {lockname}. See README 'Stamping a repo — known gotchas'")

def _clause_floor(c):
    # Lowest version one npm comparator admits: a 3-tuple, or None when the
    # comparator sets no lower bound at all (`<23`). ValueError = "this parser
    # does not know that form", which the caller turns into a fail-closed DRIFT.
    #
    # ponytail: deliberately NOT a semver-range engine. It accepts a closed list
    # of forms — >=, ^, ~, =, bare exact, and x-ranges — and refuses everything
    # else, because a gate that guesses at an exotic range is worse than one
    # that says "write >=22.12.0". Ceiling: hyphen ranges ("20 - 22"),
    # prereleases and build metadata are rejected rather than misread. Upgrade
    # path if a real repo ever needs one: extend the list, one form + one test
    # at a time, or take a dependency on a real semver implementation.
    #
    # A STRICT `>` is refused rather than approximated. Reading it as `>=` would
    # under-state the floor, and the honest floor of `>22.11.999` is 22.11.1000
    # — a real distinction no one wants a gate improvising. `>=` says the same
    # thing unambiguously, and the message names it.
    c = c.strip()
    if not c or c in ("*", "x", "X"):
        return (0, 0, 0)
    if c.startswith("<"):
        if not c.lstrip("<=").strip():
            raise ValueError(c)   # a bare comparator; see _tokens() for why
        return None
    for p in (">=", "^", "~", "="):
        if c.startswith(p):
            c = c[len(p):].strip()
            break
    parts = c.split(".")
    if len(parts) > 3:
        raise ValueError(c)
    nums = []
    for p in parts:
        if p in ("x", "X", "*"):
            nums.append(0)          # an x-range's floor is that segment at 0
        elif p.isdigit() and (p == "0" or not p.startswith("0")):
            nums.append(int(p))   # semver forbids a leading zero: >=024.0.0 is
                                  # not a valid range, so it is refused, not read
        else:
            raise ValueError(c)     # prerelease, build metadata, hyphen range, junk
    return tuple(nums + [0] * (3 - len(nums)))

def _clause_ceiling(c):
    # (version, inclusive) for a `<` / `<=` comparator, else None. The version
    # itself goes through _clause_floor's number parser, so junk still raises.
    c = c.strip()
    if not c.startswith("<"):
        return None
    inclusive = c.startswith("<=")
    rest = c[2 if inclusive else 1:].strip()
    v = _clause_floor("=" + rest)
    # npm EXPANDS a partial inclusive bound: `<=22` admits every 22.x, i.e.
    # `<23.0.0`, and `<=22.12` admits every 22.12.x. Comparing against the
    # zero-padded (22, 0, 0) instead would call ">=22.12.0 <=22" — a perfectly
    # ordinary range — unsatisfiable and block a conforming repo.
    n = 0
    for p in rest.split("."):
        if not p.isdigit():
            break
        n += 1
    if n == 0:
        return None   # `<=x` / `<*` — a wildcard bound constrains nothing, and
                      # expanding it to <1.0.0 would call a fine range empty
    if inclusive and n < 3:
        v = (v[0] + 1, 0, 0) if n <= 1 else (v[0], v[1] + 1, 0)
        inclusive = False
    return v, inclusive

def _branch_floor(branch):
    # AND within a branch: floor = the highest lower bound. None when the branch
    # admits NOTHING — ">=22.12.0 <22.12.0" clears the floor arithmetically while
    # matching no Node at all, so npm can satisfy it with nothing and an
    # engine-strict install fails everywhere. That must not read as conforming.
    toks = _tokens(branch)
    # At most ONE lower-bound clause per AND branch. Two of them can intersect
    # to nothing — "22.12.0 23" and "^22.12.0 ^23" match no Node at all while
    # arithmetically flooring at 23 — and deciding that needs an upper bound for
    # every form (^, ~, exact, x-range), i.e. the semver engine this parser
    # deliberately is not. Refusing the shape instead is two lines, fails
    # CLOSED, and costs nothing real: a second lower bound in one branch is
    # redundant at best. The message already names what to write.
    if len([c for c in toks if not c.strip().startswith("<")]) > 1:
        raise ValueError(branch)
    lows = [f for f in (_clause_floor(c) for c in toks) if f is not None]
    low = max(lows) if lows else (0, 0, 0)
    for c in toks:
        hi = _clause_ceiling(c)
        if hi and (low > hi[0] or (low == hi[0] and not hi[1])):
            return None
    return low

def _range_floor(rng):
    # `||` between branches is OR (floor = the LOWEST satisfiable branch floor).
    # That OR rule is the whole reason this is parsed rather than
    # string-compared: "^20.19.0 || >=22.12.0" — the range copied off oxlint, and
    # the first attempt at this constraint on booking-platform — reads as
    # satisfying 22.12.0 but actually admits Node 20.19.
    # Returns None when EVERY branch is empty, i.e. the range is unsatisfiable.
    floors = [f for f in (_branch_floor(b) for b in rng.split("||")) if f is not None]
    return min(floors) if floors else None

_OPS = (">=", ">", "<=", "<", "^", "~", "=")

def _tokens(branch):
    # npm allows whitespace between a comparator and its version, so a naive
    # split() turns ">=20 < 23" into [">=20", "<", "23"] — and that lone "23"
    # then reads as a LOWER BOUND of 23, so the range would be accepted while
    # actually admitting Node 20. Rejoin a bare comparator with the token after
    # it; a trailing one with nothing to join is caught in _clause_floor.
    out = []
    for t in branch.split():
        if out and out[-1] in _OPS:
            out[-1] += t
        else:
            out.append(t)
    return out

def check_engines_node(pkg):
    # The kit's pinned toolchain floors Node at 22.12.0: oxlint/oxfmt/vite (and
    # every one of their platform bindings) declare "^20.19.0 || >=22.12.0",
    # and ultracite pulls commander@15 at a flat ">=22.12.0" with NO Node 20
    # branch — so the intersection is 22.12.0, roughly two majors above what
    # Next alone asks for. Until this gate nothing in a stamped repo said so.
    # Why gate rather than document (cockpit#87): on Node 20.9–20.18 the failure
    # never names Node. `npm run validate` dies on the runtime before it looks
    # at the code, and with engine-strict the install fails outright. The
    # stamped quality.yml runs Node 24, so CI never sees it — only a developer
    # or a delegate on an older Node does, and by then the log is unreadable.
    # The canonical range lives in ts/engines.json, the same file stamp.sh
    # merges into package.json, so the stamper and the gate cannot drift apart.
    # PROFILE SCOPE: ts profiles only (nextjs/vite/node — all three install
    # ts/pins.json, so all three inherit the floor). The python profile has no
    # package.json and installs none of this toolchain (runner=make, with
    # ruff/pyright/pytest), so a Node floor there would be meaningless — this
    # is called from the non-python branch of main() only.
    want = json.load(open(os.path.join(kit, "ts/engines.json")))["node"]
    floor = _range_floor(want)
    eng = pkg.get("engines")
    got = eng.get("node") if isinstance(eng, dict) else None
    if not isinstance(got, str) or not got.strip():
        err(f'package.json declares no engines.node — the kit toolchain requires Node >= {".".join(map(str, floor))} (ultracite pulls commander@15 at a flat >=22.12.0, with no Node 20 branch). Add to package.json: "engines": {{ "node": "{want}" }}, or re-run quality-kit/bin/stamp.sh, which writes it')
        return
    try:
        have = _range_floor(got)
        if have is None:
            err(f'engines.node {got!r} is unsatisfiable — its lower and upper bounds exclude every Node version, so npm can select none and an engine-strict install fails everywhere. Set "engines": {{ "node": "{want}" }} in package.json')
            return
    except ValueError:
        err(f'cannot parse engines.node {got!r} — this gate accepts >=, ^, ~, =, an exact version and x-ranges (a strict > is refused: write >= instead), combined with spaces (AND) and || (OR); anything else is refused rather than guessed at. Write it as "{want}"')
        return
    if have < floor:
        err(f'engines.node {got!r} admits Node {".".join(map(str, have))}, below the {".".join(map(str, floor))} the kit toolchain requires — on an older Node `npm run validate` fails on the runtime before it reads any code, and with engine-strict the install itself fails, in neither case naming Node. Set "engines": {{ "node": "{want}" }} in package.json. See README "Stamping a repo — known gotchas"')

# Vitest's default include, as a regex: **/*.{test,spec}.?(c|m)[jt]s?(x). The
# kit ships no vitest config, so the default IS the collection rule — if the kit
# ever ships one with its own `include`, that file becomes the ground truth and
# this pattern must be changed to follow it. pytest's equivalent is its default
# python_files: test_*.py or *_test.py.
TEST_FILE_RE = {
    "python": re.compile(r"^(test_.*|.*_test)\.py$"),
    "ts": re.compile(r"\.(test|spec)\.[cm]?[jt]sx?$"),
}
# Each runner's OWN default exclusions, kept separate rather than unioned: a
# union would import vitest's `cypress` into the python scan and reject a repo
# whose cypress/test_smoke.py pytest really does collect. Both lists drop their
# dotted entry (vitest's .idea/.git/.cache/.output/.temp, pytest's blanket ".*")
# because dotted directories are skipped wholesale below.
SKIP_DIRS = {
    "ts": {"node_modules", "dist", "cypress"},          # vitest defaults
    "python": {"node_modules", "dist", "build", "venv", "CVS", "_darcs", "{arch}"},  # pytest norecursedirs
}
# Skipping every dotted directory is stricter than vitest's own list, and
# deliberately so: it is what keeps the kit's OWN in-repo checkout out of the
# scan. quality.yml clones the kit to .quality-kit-src INSIDE the repo before
# this gate runs, and v0.4.1 exists because that directory kept getting scanned
# by repo tooling. It costs a conforming repo nothing — nobody keeps their test
# suite in a dotfile directory.

# On BOTH runners the FILENAME alone is not enough, for different reasons.
# pytest imports a matching module and reports "no tests ran" (exit 5) when it
# declares no item, so a helper named test_helpers.py hits the exact failure
# this gate exists to catch. Vitest does collect a matching file, but then fails
# it — "No test suite found in file …" when nothing is declared, or "it is not
# defined" when a bare global is called with `globals` at its default false.
# All three are the same red `validate` on day one, so each arm reads the file.
def _safe_read(path):
    # The repo is untrusted input to this gate. A committed symlink named
    # test_helpers.py pointing at /dev/zero would hang the gate or exhaust its
    # memory, so only a regular (non-symlink), sanely-sized file is ever read;
    # anything else simply does not count as a test file.
    try:
        st = os.lstat(path)
    except OSError:
        return None
    if not stat.S_ISREG(st.st_mode) or st.st_size > 4_000_000:
        return None
    return open(path, encoding="utf-8", errors="ignore").read()

# Vitest registers a suite through one of its declaration APIs. The leading
# (?:^|[^.\w]) keeps `foo.test(` (a method call on some object) from reading as
# a declaration, which is why the namespace form needs its own alternative.
# Comments and string literals are stripped first, in ONE string-aware pass: a
# wholly commented-out test file is an ordinary way to end up with a matching
# filename and no registered suite, and `const label = "it("` is text rather
# than a declaration. Treating either as evidence would wave a red repo through.
# ponytail: a regex over the file text. There is no TypeScript parser in the
# stdlib, so the ast trick used on the python side is not available here, and
# every remaining inaccuracy is one only a real parser could resolve:
#   - a local `function it(...)` SHADOWING the vitest global reads as a
#     declaration. Unfixable without semantic analysis; also not a thing that
#     happens by accident in a file named *.test.ts.
#   - stripping a template literal takes any `${ it(...) }` inside it with it.
#   - a regex literal containing a quote over-strips to the next quote.
# The last two can only hide a declaration, never invent one, so they cost a
# conforming repo at most an explicit second test file. Upgrade path if any of
# them ever bites a real repo: fall back to the filename check for ts.
VITEST_GLOBALS = ("it", "test", "describe", "suite", "bench")
# vitest's real declaration modifiers, split by what they RETURN. A terminal
# modifier registers the test itself (`test.skip("x", fn)`), so a call after it
# is a declaration. A factory returns a test FUNCTION and registers nothing until
# that result is called — `test.each([1])` alone leaves the file with no suite,
# and vitest fails it — so those need the second call to count. Anything else
# after the dot is not an API at all and throws at run time.
VITEST_TERMINAL = ("skip", "only", "todo", "fails", "concurrent", "sequential", "shuffle")
# `extend` is here too: invoked directly, `test.extend({…})("case", fn)` is a
# real declaration. Assigned to a name instead, the binding below tracks it.
VITEST_FACTORY = ("each", "for", "runIf", "skipIf", "extend")
# `extend` is a third shape: it returns a new test API normally BOUND to a name
# and called later, so the binding is tracked instead of the call site.
_VITEST_EXTEND_RE = r"(?:const|let|var)\s+(\w+)\s*=\s*(?:%s)\s*\.\s*extend\b"
# NOT `import type {…}`: TypeScript erases a type-only import entirely, so the
# call under it is unbound at run time and vitest throws "it is not defined".
# (The per-specifier `{ type it }` form falls out too — the specifier parser
# below matches a bare name or `name as alias`, and "type it" is neither.)
_VITEST_IMPORT_RE = re.compile(r"import\s*\{([^}]*)\}\s*from\s+vitest\b")
_VITEST_NS_RE = re.compile(r"import\s*\*\s*as\s+(\w+)\s*from\s+vitest\b")

def _strip_js_comments(src):
    # Comments gone, string literals KEPT — what the import scan needs, since a
    # vitest import is identified by its `from "vitest"` string. Scanning the
    # original source instead would bind a name off a COMMENTED-OUT import and
    # then accept the bare call below it, which vitest throws on.
    return _scan_outside_strings(src, _drop_comment, "\"'`")

def _strip_js_noncode(src):
    # ONE string-aware pass, in the only correct order: a `//` inside a string —
    # an ordinary "https://..." URL — must not open a comment, and a comment
    # marker must not open a string. Stripping either with a standalone regex
    # gets that wrong whichever way round they run, and the wrong answer here
    # blanks a real declaration and reports drift on a repo that is fine. This
    # is the same scanner the tsconfig reader uses, told about JS's three quote
    # characters and asked to drop the strings as well as the comments.
    return _scan_outside_strings(src, _drop_comment, "\"'`", keep_strings=False)

def _alt(names):
    return "|".join(re.escape(n) for n in sorted(names))

# A regex literal is code, not a call: `const marker = /it("smoke")/;` would
# otherwise read as a declaration once its inner string is masked. Only the
# positions where a regex may legally START are considered, so a division stays
# a division; blanking can hide a declaration but never invent one.
_JS_REGEX_LITERAL_RE = re.compile(
    r"(^|[=(,:\[!&|?{;]|\breturn|\btypeof|\bcase|\bdo|\bin|\bof)(\s*)"
    r"(/(?:\\.|\[(?:\\.|[^\]\\])*\]|[^/\\\n])+/[a-z]*)", re.M)

def _blank_js_regexes(src):
    # Blank each regex literal, keeping its length so nothing downstream shifts.
    # Only the positions where a regex may legally START are considered — after
    # an operator, a bracket, or a keyword like `return` — so a division stays a
    # division. Blanking can hide a declaration but never invent one.
    return _JS_REGEX_LITERAL_RE.sub(
        lambda m: m.group(1) + m.group(2) + " " * len(m.group(3)), src)

def _declares_vitest_suite(src, globals_ok):
    # A declaration has to be BOUND to be callable. Vitest's `globals` default is
    # FALSE, so a file whose only content is a bare `it("smoke", ...)` throws
    # "it is not defined" at run time — still a red validate, and exactly what
    # this gate must not wave through (it was also, before this, what the gate's
    # own suggested snippet told people to write). So a bare global counts only
    # when the repo's config turns `globals: true` on; otherwise the name must
    # come from a vitest import, named/aliased or namespace. Imports are read
    # with COMMENTS stripped but strings kept (a vitest import is identified by
    # its `from "vitest"` string, and a commented-out import binds nothing);
    # the call itself is matched with strings stripped too.
    # Imports are read from a MASKED copy that reveals only the `vitest`
    # specifier: comments are gone (a commented-out import binds nothing) and so
    # is every other string, so an import quoted inside a string cannot bind.
    imports = _mask_js_strings(_strip_js_comments(src), reveal={"vitest"})
    bound = set()
    for spec in _VITEST_IMPORT_RE.findall(imports):
        for part in spec.split(","):
            # `as` may be surrounded by any whitespace, newlines included — a
            # literal " as " split would miss `test as<tab>scenario` and report
            # drift on a suite that runs.
            m = re.match(r"\s*(\w+)(?:\s+as\s+(\w+))?\s*$", part, re.S)
            if m and m.group(1) in VITEST_GLOBALS:
                bound.add(m.group(2) or m.group(1))
    if globals_ok:
        bound |= set(VITEST_GLOBALS)
    ns = set(_VITEST_NS_RE.findall(imports))
    # Strings are MASKED here, not deleted: deleting a template literal turns
    # the documented tagged form `test.each`table`("case", fn)` into a bare
    # `test.each("case", fn)`, which the factory arm below rightly refuses —
    # blocking a suite vitest collects. Masking keeps the delimiters, so the
    # shape stays visible while the contents still cannot pose as code.
    # Regex literals are blanked FIRST: a `//` or `/*` inside one is not a
    # comment, and stripping comments first would eat the rest of the line —
    # taking a live declaration with it. Blanking keeps the length, so nothing
    # downstream shifts.
    code = _mask_js_strings(_strip_js_comments(_blank_js_regexes(src)))
    # A namespace-qualified head is `vitest.it`; the leading [^.\w] below
    # deliberately rejects a bare property access, so it needs its own head.
    heads = list(bound) + ["%s.%s" % (n, g) for n in ns for g in VITEST_GLOBALS]
    if not heads:
        return False
    # `const myTest = test.extend({...})` hands the API to a NEW name; track it,
    # or a file whose whole suite is written against myTest reads as empty.
    extra = set(re.findall(_VITEST_EXTEND_RE % _alt(heads), code))
    heads += sorted(extra - set(heads))
    # A declaration is a direct CALL, a terminal modifier called, or a factory
    # whose RESULT is called — the `)(`.
    # ponytail: the factory arm finds the FIRST `)(` after the modifier, which is
    # the right one for an ordinary (possibly multi-line) each-table. Ceiling: an
    # unrelated `)(` further down the file would satisfy it. Only a real parser
    # fixes that, and the upgrade path stays "fall back to the filename check".
    forms = (r"\s*\(",
             r"\s*\.\s*(?:%s)\s*\(" % _alt(VITEST_TERMINAL),
             r"\s*\.\s*(?:%s)\b[\s\S]*?\)\s*\(" % _alt(VITEST_FACTORY),
             r"\s*\.\s*(?:%s)\s*`[^`]*`\s*\(" % _alt(VITEST_FACTORY))
    pat = "|".join(r"(?:^|[^.\w])(?:%s)%s" % (_alt(heads), f) for f in forms)
    return bool(re.search(pat, code))

def _py_declares_test_item(src):
    # pytest's DEFAULT collection scopes, exactly: a TOP-LEVEL `test*` function,
    # or a `test*` method on a top-level `Test*` class. Nothing else is an item —
    # `class TestHelpers: pass` declares none, and a `def test_x` sitting on a
    # plain `class Helpers` is never collected either. A regex over the file text
    # gets that wrong in both directions (it either misses the method inside a
    # Test class or accepts one inside a non-Test class), so this walks the ast:
    # stdlib, and it is the same structural question pytest itself asks.
    # ponytail: default python_functions/python_classes only. Ceiling: items
    # produced by a collection plugin (pytest-bdd's scenarios(), pytest-describe),
    # a renamed python_functions, or a Test* class pytest skips for having an
    # __init__. Upgrade path if that ever bites a real repo: read the names out of
    # its pytest config, or drop back to the filename check.
    try:
        tree = ast.parse(src)
    except (SyntaxError, ValueError):
        return False    # pytest cannot import it either — it is not a working test
    fns = (ast.FunctionDef, ast.AsyncFunctionDef)
    classes = {n.name: n for n in tree.body if isinstance(n, ast.ClassDef)}
    refs = _unittest_refs(tree)
    cases = _testcase_names(tree)
    named = lambda ms, pred: any(isinstance(m, fns) and pred(m.name) for m in ms)
    # `__test__ = False` is pytest's own opt-out: it collects NOTHING from that
    # module (or class), however many test_* names it carries. Ignoring it would
    # let a deliberately-excluded file stand as proof of a suite.
    if _opted_out(tree.body):
        return False
    unknown = False
    # `test_x.__test__ = False` disables ONE item; pytest reads that attribute at
    # collection time, so the function is not evidence of a suite either.
    disabled = _attr_opted_out(tree.body)
    for node in tree.body:
        if isinstance(node, fns):
            # A fixture NAMED test_* is still a fixture: pytest excludes it from
            # collection, so it cannot stand as the repo's only test.
            if (node.name.startswith("test") and node.name not in disabled
                    and not _is_fixture(node)):
                return True
            continue
        if not isinstance(node, ast.ClassDef):
            continue
        if node.name in disabled:
            continue
        # inherited members count on BOTH sides: pytest collects a test_* method
        # a class inherits, and equally refuses a class whose __init__ is
        # inherited, so neither question may stop at node.body.
        members = _members(node, classes)
        if _opted_out(members):
            continue
        # A base this module cannot see — imported from elsewhere, and not one of
        # the unittest spellings — may or may not carry the test methods, and
        # NEITHER answer is knowable here. Declaring the class empty would BLOCK
        # a valid suite; counting it as one would PASS a repo pytest collects
        # nothing from. So it decides neither: it records "cannot tell", and the
        # caller hands the whole check off, loudly. Same rule as the
        # custom-collection hand-off — never decide what cannot be evaluated.
        opaque = any(_base_name(b) not in classes and _base_ref(b) not in refs
                     for b in node.bases)
        # a method can be switched off inside the class body too —
        # `class TestSmoke: ...; test_x.__test__ = False` leaves pytest nothing
        # to collect from it.
        off = _attr_opted_out(members)
        # a fixture METHOD named test_* is excluded from collection just as a
        # top-level fixture function is
        if not any(isinstance(m, fns) and m.name.startswith("test")
                   and m.name not in off and not _is_fixture(m) for m in members):
            if opaque and (node.name in cases or node.name.startswith("Test")):
                unknown = True
            continue
        # unittest FIRST: pytest's unittest integration collects ANY TestCase
        # subclass in a collected module, whatever the class is called
        # (python_classes does not govern it) and regardless of a constructor —
        # TestCase defines its own __init__.
        if node.name in cases:
            return True
        # python_classes default (Test*), minus pytest's constructor exclusion:
        # it refuses to collect a Test* class with a resolved __init__/__new__,
        # warns, and collects nothing — which is the empty-collection exit 5
        # this gate exists to catch, so that class is not evidence of a test.
        if node.name.startswith("Test") and not named(members, lambda n: n in ("__init__", "__new__")):
            # An unseen base may itself define __init__, which would make pytest
            # skip the class however many test_* methods it declares here. Not
            # knowable statically, so it records "cannot tell" like the case
            # above rather than certifying the repo. (A unittest.TestCase
            # subclass returned True already: pytest collects those regardless
            # of a constructor.)
            if opaque:
                unknown = True
                continue
            return True
    return None if unknown else False

def _is_fixture(node):
    # Any decorator whose dotted path ends in `fixture` — @pytest.fixture,
    # @fixture, @pytest_asyncio.fixture, with or without arguments.
    for d in node.decorator_list:
        ref = _base_ref(d.func if isinstance(d, ast.Call) else d)
        if ref and ref[-1] == "fixture":
            return True
    return False

def _attr_opted_out(body):
    # Names disabled by a module-level `name.__test__ = False`.
    out = set()
    for n in body:
        if not isinstance(n, ast.Assign) or not isinstance(n.value, ast.Constant):
            continue
        if n.value.value is not False:
            continue
        for t in n.targets:
            if isinstance(t, ast.Attribute) and t.attr == "__test__" and isinstance(t.value, ast.Name):
                out.add(t.value.id)
    return out

def _opted_out(body):
    # `__test__ = False` anywhere in a module or class body (inherited members
    # included — _members flattens same-module bases before this runs).
    for n in body:
        targets = n.targets if isinstance(n, ast.Assign) else \
                  [n.target] if isinstance(n, ast.AnnAssign) else []
        if (any(isinstance(t, ast.Name) and t.id == "__test__" for t in targets)
                and isinstance(n.value, ast.Constant) and n.value.value is False):
            return True
    return False

def _members(node, classes, seen=None):
    # A class's own body plus the bodies of its same-module bases, transitively.
    # `seen` also stops a pathological base cycle from recursing forever.
    # ponytail: same-module bases only, like _testcase_names. Ceiling: a base
    # imported from another module — its methods and its constructor are both
    # invisible here. Upgrade path if that bites: nothing static resolves an
    # import; fall back to the filename check.
    seen = seen if seen is not None else set()
    out = list(node.body)
    for b in node.bases:
        nm = _base_name(b)
        if nm in classes and nm not in seen:
            seen.add(nm)
            out += _members(classes[nm], classes, seen)
    return out

def _base_name(b):
    # The name of a base ONLY when it is a bare local reference. A dotted base
    # such as `helpers.Base` must not resolve to a same-module `class Base` by
    # its tail: that would borrow the wrong class's methods in one direction and
    # hide a real opaque base in the other. Dotted paths go through _base_ref.
    return b.id if isinstance(b, ast.Name) else ""

def _base_ref(b):
    # The full dotted path of a base expression: ("unittest", "case", "TestCase")
    # for unittest.case.TestCase, ("TestCase",) for a bare name. Anything that
    # is not a plain dotted name (a subscript, a call) yields ().
    parts = []
    while isinstance(b, ast.Attribute):
        parts.append(b.attr)
        b = b.value
    if not isinstance(b, ast.Name):
        return ()
    parts.append(b.id)
    return tuple(reversed(parts))

def _unittest_refs(tree):
    # Every dotted path in THIS module that really means unittest.TestCase,
    # resolved from its own imports — NOT guessed from a name suffix, which
    # would let a local `class FauxTestCase` masquerade as one and wave through
    # a file pytest collects nothing from. Covers `unittest.TestCase`,
    # `unittest.case.TestCase`, a bare `TestCase` from `from unittest import
    # TestCase`, and `case.TestCase` from `from unittest import case` — with
    # every alias each of those forms can carry.
    refs, pkg, mod = set(), set(), set()   # bare names, `unittest`, `unittest.case`
    for n in ast.walk(tree):
        if isinstance(n, ast.Import):
            for a in n.names:
                if a.name == "unittest":
                    pkg.add((a.asname,) if a.asname else ("unittest",))
                elif a.name == "unittest.case":
                    # `import unittest.case` binds the TOP package unless aliased
                    if a.asname:
                        mod.add((a.asname,))
                    else:
                        pkg.add(("unittest",))
                        mod.add(("unittest", "case"))
        elif isinstance(n, ast.ImportFrom) and n.module in ("unittest", "unittest.case"):
            for a in n.names:
                if a.name == "TestCase":
                    refs.add((a.asname or a.name,))
                elif a.name == "case" and n.module == "unittest":
                    mod.add((a.asname or a.name,))
    return (refs | {p + ("TestCase",) for p in pkg} | {m + ("TestCase",) for m in mod}
                 | {p + ("case", "TestCase") for p in pkg})

def _testcase_names(tree):
    # Every top-level class in THIS module that is a unittest.TestCase subclass,
    # following same-module inheritance to a fixpoint: `class Base(unittest.TestCase)`
    # then `class Smoke(Base)` is collected by pytest, so recognising only a direct
    # TestCase base would report drift on a valid unittest-style suite.
    # ponytail: same-module bases only. Ceiling: a base imported from another
    # module. Upgrade path if that bites: nothing static resolves it — fall back
    # to the filename check.
    refs = _unittest_refs(tree)
    names, changed = set(), True
    while changed:
        changed = False
        for n in tree.body:
            if isinstance(n, ast.ClassDef) and n.name not in names and any(
                    _base_ref(b) in refs or _base_name(b) in names for b in n.bases):
                names.add(n.name)
                changed = True
    return names

# Vitest's default exclude has one FILE-level arm alongside its directory ones:
# **/{karma,rollup,…}.config.* — so a candidate named webpack.config.test.ts is
# excluded by name however well it matches the include, and must not satisfy
# this gate either.
VITEST_EXCLUDED_FILE_RE = re.compile(
    r"^(karma|rollup|webpack|vite|vitest|jest|ava|babel|nyc|cypress|tsup|build|eslint|prettier)\.config\.")

def _collects(path, name, pat, globals_ok=False):
    if not pat.search(name):
        return False
    if profile != "python" and VITEST_EXCLUDED_FILE_RE.match(name):
        return False
    src = _safe_read(path)
    if src is None:
        return False
    if profile == "python":
        return _py_declares_test_item(src)
    return _declares_vitest_suite(src, globals_ok)

# A repo may configure its runner's collection away from the defaults. Nothing
# static can evaluate `include: ['**/*.check.ts']` inside a TypeScript config,
# and guessing is worse than an honest hand-off in BOTH directions: claiming "no
# test file found" would block a repo whose suite runs fine — causing the very
# day-one red this gate exists to prevent — while quietly accepting the repo
# would hide a real empty collection. So when a repo declares its own collection
# rules the check steps aside and SAYS SO on stderr. The kit's default-shape
# guarantee simply does not extend to that repo, and the case this gate exists
# for — a fresh stamp with no tests at all — never carries such a config.
# The filenames vitest ACTUALLY resolves, extension included. A prefix match
# would take `vite.config.backup` for a config: vitest ignores that file, still
# collects by its defaults, and the repo stays red — while the gate, seeing a
# `test: { include: … }` inside it, would have handed the check off.
TS_RUNNER_CONFIGS = re.compile(
    r"^(?:vite|vitest)\.config\.(?:[cm]?[jt]s)$|^vitest\.workspace\.(?:[cm]?[jt]s|json)$")
# Each config file's OWN pytest section: a key anywhere else in the file is not
# a pytest setting at all.
PY_PYTEST_SECTIONS = {
    "pyproject.toml": "tool.pytest.ini_options",
    "pytest.ini": "pytest",
    "tox.ini": "pytest",
    "setup.cfg": "tool:pytest",
}
# norecursedirs belongs here too: overriding it can hide the very directory the
# scan found a test in, so pytest collects nothing while this gate sees a file.
# addopts is here for the same reason and treated conservatively — ANY addopts
# hands off, without inspecting the flags. `--ignore`, `--deselect`, `-k` and
# `-m` can each reduce collection to nothing, and INI continuation lines mean
# the flags often are not on the key's own line, so sniffing the value would be
# unreliable in the direction that matters. Handing off costs a benign
# `addopts = -q` only a stderr notice.
PY_COLLECT_HOOK_RE = re.compile(
    r"^\s*collect_ignore(_glob)?\s*=|^\s*def\s+pytest_(ignore_collect|collect_file|collection_modifyitems)\b",
    re.M)
PY_COLLECT_KEYS = ("python_files", "python_classes", "python_functions",
                   "testpaths", "norecursedirs", "addopts")

def _py_collection_override(name, src):
    # Section-aware, comment-aware. A raw whole-file regex would take
    # `python_files` out of an unrelated [tool.*] table, or out of a commented
    # line, and wave the test-file check aside on a repo pytest collects
    # nothing from — turning the hand-off into a bypass.
    want, section = PY_PYTEST_SECTIONS[name], None
    for line in src.splitlines():
        line = line.strip()
        if not line or line[0] in "#;":
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip()
        # pytest's INI parser accepts `:` as a key/value delimiter as well as
        # `=`, and TOML permits a quoted key — miss either and a valid override
        # reads as absent, so the gate enforces its defaults on a repo that has
        # legitimately moved its collection elsewhere.
        elif section == want and re.split(r"[:=]", line, maxsplit=1)[0].strip().strip("\"'") in PY_COLLECT_KEYS:
            return True
    return False
# Quoted keys are normalized to bare ones before any of these run (see
# _unquote_js_keys), so the patterns stay simple. The residual: suite-like text
# inside a string VALUE inside the test block can still trigger a hand-off — and
# a hand-off never accepts a broken file, so that direction is safe.
TS_TEST_BLOCK_RE = re.compile(r"(?:^|[^.\w])test\s*:\s*\{")
# `test` named as a config property WITHOUT a literal block after it — a
# shorthand (`defineConfig({ test })`) or an identifier (`test: myConfig`). The
# settings then live somewhere this gate cannot follow, so such a config is
# unevaluable and hands off rather than having the defaults enforced on it.
TS_TEST_INDIRECT_RE = re.compile(r"(?:^|[^.\w])test\s*[:,}]")

_JS_QUOTED_KEY_RE = re.compile(r"""(["'])(\w+)\1(?=\s*:)""")

def _unquote_js_keys(code):
    # `"include":` -> ` include :` — the two quote characters become spaces, so
    # every offset still lines up with the original. A quoted string immediately
    # followed by `:` in an object literal IS a key; rewriting it bare lets the
    # plain patterns see it, and lets string masking hide everything that is
    # genuinely a value.
    return _JS_QUOTED_KEY_RE.sub(lambda m: " " + m.group(2) + " ", code)

def _mask_js_strings(code, reveal=()):
    # Replace every string literal's CONTENT with x, keeping the quotes and the
    # exact length. Two things need opposite treatment here: finding the `test:
    # {…}` block must ignore string contents (or `label: "test: { include: [] }"`
    # would pass for a real config, and a `{` inside a string would unbalance the
    # brace count), while reading the KEYS inside that block must see them (a
    # config may write `"include":`). Masking gives both: search the mask, slice
    # the original at the same offsets.
    #
    # `reveal` names string CONTENTS to leave readable, with the quotes turned
    # into spaces so the length still matches. That is how a `from "vitest"`
    # specifier survives masking while every other string does not — and a
    # `"vitest"` sitting INSIDE another string is never scanned as a literal of
    # its own, so it can never be revealed. That is what stops an import quoted
    # inside a string from binding names that do not exist at run time.
    out, quote, esc, buf = [], "", False, []
    for c in code:
        if quote:
            if esc:
                esc = False; buf.append(c)
            elif c == "\\":
                esc = True; buf.append(c)
            elif c == quote:
                text = "".join(buf)
                out.append(" " + text + " " if text in reveal
                           else quote + "x" * len(text) + quote)
                quote, buf = "", []
            else:
                buf.append(c)
        elif c in "\"'`":
            quote, buf = c, []
        else:
            out.append(c)
    if quote:                       # unterminated literal
        out.append(quote + "x" * len(buf))
    return "".join(out)

def _js_block_span(masked, start):
    # (start, end) of the brace-matched {...} beginning at masked[start]. Runs on
    # MASKED text, so plain brace counting is safe. Scoping matters: searching
    # everything AFTER a `test: {}` would find an unrelated optimizeDeps.include
    # further down the file and wave the whole check aside on it.
    depth = 0
    for i in range(start, len(masked)):
        if masked[i] == "{":
            depth += 1
        elif masked[i] == "}":
            depth -= 1
            if depth == 0:
                return start, i + 1
    return start, len(masked)

def _vitest_test_blocks():
    # [(config filename, its `test: { … }` block text, indirect?)] for EVERY
    # vite/vitest
    # config in the root — the places the repo can turn `globals` on or point
    # `include` somewhere else. All of them, not the first: `vite.config.ts`
    # sorts before `vitest.config.ts`, and stopping at a `vite.config.ts` that
    # merely sets `globals` would miss the `include` in the dedicated config
    # vitest actually uses, rejecting a repo that collects fine. Reading the
    # union errs toward handing off rather than blocking.
    out = []
    for name in sorted(os.listdir(repo)):
        if not TS_RUNNER_CONFIGS.match(name):
            continue
        src = _safe_read(os.path.join(repo, name))
        if not src:
            continue
        code = _unquote_js_keys(_strip_js_comments(src))
        masked = _mask_js_strings(code)  # ...but the block is FOUND on the mask
        region, opaque = _exported_region(masked)
        off = len(masked) - len(region)
        m = TS_TEST_BLOCK_RE.search(region)
        if m:
            a, b = _js_block_span(region, m.end() - 1)
            out.append((name, code[off + a:off + b], False))
        else:
            out.append((name, "", opaque or bool(TS_TEST_INDIRECT_RE.search(region))))
    return out

_EXPORT_DEFAULT_RE = re.compile(r"export\s+default\s+")
_WRAPPER_CALL_RE = re.compile(r"\s*[A-Za-z_$][\w$]*\s*\(")

def _exported_region(masked):
    # (text from `export default` onward, is-the-exported-thing-opaque).
    #
    # Only the EXPORTED object is vitest's config. A `test: { … }` sitting in an
    # unrelated object earlier in the file — `const metadata = { test: {…} }` —
    # configures nothing, and treating it as a config would hand the check off on
    # a repo vitest still collects by its defaults.
    #
    # If what is exported is not an object literal — `export default config`, or
    # a wrapper around an identifier — then the settings live somewhere this gate
    # cannot follow, which is the round-26 indirect case: unevaluable, so hand
    # off rather than enforce defaults on it. Wrapper CALLS are peeled first, so
    # the ordinary `export default defineConfig({ … })` still reads as a literal.
    m = _EXPORT_DEFAULT_RE.search(masked)
    if not m:
        return masked, False        # no ESM default export: read the whole file
    region = masked[m.end():]
    body = region
    while True:
        w = _WRAPPER_CALL_RE.match(body)
        if not w:
            break
        body = body[w.end():]
    return region, re.match(r"\s*\{", body) is None

def _effective_vitest_globals():
    # Vitest gives the DEDICATED vitest.config.*/vitest.workspace.* precedence
    # over vite.config.* rather than merging them, and `globals` decides whether
    # a bare `it(...)` is bound — the ACCEPT direction — so this must not union
    # the two. (The hand-off below does union them on purpose: skipping a check
    # can never accept a broken file, so erring toward hand-off is safe there.)
    blocks = _vitest_test_blocks()
    dedicated = [b for n, b, _ in blocks if n.startswith("vitest.")]
    chosen = dedicated[0] if dedicated else (blocks[0][1] if blocks else "")
    return bool(re.search(r"\bglobals\s*:\s*true\b", chosen))

_GLOBALS_VALUE_RE = re.compile(r"\bglobals\s*:\s*([A-Za-z_$][\w$]*|\S)")

def _dynamic_globals(block):
    # True when `globals` is set to anything other than the two literals. A
    # negative lookahead cannot express this: `\s*` backtracks to zero and the
    # lookahead then succeeds at the space, so `globals: false` would read as
    # dynamic. Capture the value and compare it instead.
    m = _GLOBALS_VALUE_RE.search(block)
    return bool(m) and m.group(1) not in ("true", "false")

def _custom_collection():
    # Root only: that is where both runners look for their config.
    if profile != "python":
        # include is not the only collection-affecting key: `exclude` can drop
        # the very files this scan found, `dir` moves the root the runner looks
        # under, and `includeSource` puts the suites INSIDE source files behind
        # `import.meta.vitest`, where no *.test.* filename exists at all. Each
        # means the same thing here — the kit's default shape no longer
        # describes what vitest will collect.
        for name, block, indirect in _vitest_test_blocks():
            # A `globals` whose value is computed (`process.env.CI === "true"`)
            # is as unevaluable as a custom include: assuming false would block
            # a bare-`it` suite that runs fine under validate's own environment.
            if (indirect or re.search(r"\b(includeSource|include|exclude|dir)\s*:", block)
                    or _dynamic_globals(block)):
                return name
        return None
    # A root conftest.py can exclude files from collection outright
    # (collect_ignore, pytest_ignore_collect, …). Nothing static evaluates those
    # hooks, so a repo that uses them gets the same hand-off as a custom
    # python_files rather than having the kit's defaults enforced on it.
    # pytest loads a directory-local conftest.py as well as the root one, and
    # any of them can exclude the very file this scan found.
    for root, dirs, files in os.walk(repo):
        dirs[:] = [d for d in dirs if not d.startswith(".") and d not in SKIP_DIRS["python"]]
        if "conftest.py" not in files:
            continue
        conf = _safe_read(os.path.join(root, "conftest.py"))
        if conf and PY_COLLECT_HOOK_RE.search(conf):
            return os.path.relpath(os.path.join(root, "conftest.py"), repo)
    for name in sorted(os.listdir(repo)):
        if name not in PY_PYTEST_SECTIONS:
            continue
        src = _safe_read(os.path.join(repo, name))
        if src and _py_collection_override(name, src):
            return name
    return None

def check_test_files():
    # `test:unit` is in the canonical validate chain, and BOTH runners treat
    # "collected nothing" as a failure: `vitest run` exits 1, `pytest` exits 5
    # and make propagates it. So a repo stamped with no test file is red on day
    # one — a stamp that looks green and isn't (cockpit#87), the same shape as
    # the next floor above. Static pass, before npm ci: the remedy is to write a
    # test, which no amount of installing or retrying produces.
    # REJECTED alternative: `vitest run --passWithNoTests` in the canonical
    # scripts. It turns the same repo green, but by deleting the requirement
    # instead of meeting it — a stamped repo having tests is the point — and it
    # would then permanently absorb a later misconfiguration that stops
    # collecting the tests a repo already has.
    cfg = _custom_collection()
    if cfg:
        print(f"note: {cfg} declares its own test collection rules, which this gate cannot evaluate before install — the test-file check is skipped for this repo; its `validate` run is what proves the suite is non-empty", file=sys.stderr)
        return
    key = "python" if profile == "python" else "ts"
    pat, skip = TEST_FILE_RE[key], SKIP_DIRS[key]
    globals_ok = key == "ts" and _effective_vitest_globals()
    unknown = None
    # `*.egg` is a GLOB in pytest's norecursedirs, not a literal, so it cannot
    # live in the set above — a repo whose only match is vendor.egg/test_smoke.py
    # really does collect nothing.
    egg = key == "python"
    for root, dirs, files in os.walk(repo):
        dirs[:] = [d for d in dirs
                   if not d.startswith(".") and d not in skip and not (egg and d.endswith(".egg"))]
        for f in files:
            v = _collects(os.path.join(root, f), f, pat, globals_ok)
            if v is True:
                return
            # None = "cannot tell" (a collectable class standing on a base
            # imported from another module). Keep looking for a definite answer;
            # if none turns up, hand off rather than deciding it either way.
            if v is None and unknown is None:
                unknown = os.path.relpath(os.path.join(root, f), repo)
    if unknown:
        print(f"note: {unknown} declares a test class over a base imported from another module, which this gate cannot follow — the test-file check is skipped for this repo; its `validate` run is what proves the suite is non-empty", file=sys.stderr)
        return
    if profile == "python":
        err("no test file found — `make validate` runs `pytest -q`, which exits 5 when it collects nothing, so this repo is red on day one. Add at least one file matching pytest's default python_files (test_*.py or *_test.py) that declares an item pytest actually collects — a top-level `def test_*`, or a `test_*` method on a `Test*` class (one with no __init__) or on a unittest.TestCase subclass. e.g. tests/test_smoke.py: `def test_smoke(): assert True`. A matching filename holding only helpers still collects zero")
    else:
        err("no test file found — the stamped validate chain runs `vitest run`, which exits 1 when it collects nothing, so this repo is red on day one. Add at least one file matching vitest's default include **/*.{test,spec}.?(c|m)[jt]s?(x) that declares a suite — e.g. src/smoke.test.ts: `import { it } from \"vitest\"; it(\"smoke\", () => {});`. The import matters: vitest's `globals` default is FALSE, so a bare `it(...)` throws \"it is not defined\" unless your vitest config sets globals: true. A matching file declaring no suite at all is collected and then fails with \"No test suite found in file\", which is the same red. (node_modules, dist, cypress and dotted directories are not searched, nor are vitest's excluded *.config.* filenames; a custom `include` in a repo-owned vitest config cannot be evaluated before install, so name at least one test file to match the default too.)")

# Bounded test parallelism and no secrets in argv (#105). An unbounded test run
# sizes its worker pool from the machine's CPU count, so `validate` on a
# developer box, or on a runner shared by parallel agents, takes every core.
# Each rule has a quality-kit/* id a repo can justify a divergence for under
# .quality-kit.json ruleOverrides.drift. They are drift-gate rules, not lint
# rules: the oxlint configs and the ruff render read only burnDown/permanent, so
# an id here never reaches a linter as an unknown rule.
DRIFT_RULES = ("quality-kit/vitest-max-workers", "quality-kit/vitest-script-workers",
               "quality-kit/pytest-xdist-workers", "quality-kit/no-secret-argv")
_DRIFT_OVERRIDE_HINT = "or justify it under .quality-kit.json ruleOverrides.drift (see quality-kit/README.md)"

def check_drift_overrides():
    # rule id -> "off" | "warn", for the well-formed entries only. A malformed
    # entry is named and suppresses nothing: its rule still fails the gate.
    ov = json.load(open(os.path.join(repo, ".quality-kit.json"))).get("ruleOverrides")
    if not isinstance(ov, dict) or "drift" not in ov:
        return {}      # a non-object ruleOverrides is check_overrides' DRIFT line
    drift = ov["drift"]
    if not isinstance(drift, dict):
        err(f"ruleOverrides.drift must be an object mapping a drift rule id to {{level, why}} (got {type(drift).__name__}) — fix .quality-kit.json; the rule ids are {list(DRIFT_RULES)}")
        return {}
    levels = {}
    for rule, spec in drift.items():
        where = f"ruleOverrides.drift[{rule}]"
        if rule not in DRIFT_RULES:
            err(f"{where} names no drift rule — use one of {list(DRIFT_RULES)}, or remove the entry")
            continue
        if not isinstance(spec, dict):
            err(f"{where} must be an object with level and why — see quality-kit/README.md")
            continue
        valid = True
        if spec.get("level") not in ("off", "warn"):
            err(f"{where}.level must be one of ['off', 'warn'] (got {spec.get('level')!r})")
            valid = False
        why = spec.get("why")
        if not isinstance(why, str) or not why.strip():
            err(f"{where} needs a non-empty why — a divergence from the kit's bound is a judgment call and must state its reason")
            valid = False
        if valid:
            levels[rule] = spec["level"]
    return levels

def _finding(levels, rule, msg):
    # One finding of a drift rule, at the level the repo's override sets.
    level = levels.get(rule)
    if level == "off":
        return
    if level == "warn":
        print(f"warn: {rule}: {msg}", file=sys.stderr)
    else:
        err(f"{rule}: {msg}")

# The config Vitest loads: the first vitest.config.* in this order, else the
# first vite.config.* — the same extensions TS_RUNNER_CONFIGS accepts.
VITEST_CONFIG_ORDER = [f"{n}.config.{e}" for n in ("vitest", "vite")
                       for e in ("ts", "mts", "cts", "js", "mjs", "cjs")]

def _top_level(block):
    # A `{ … }` block's own keys only: every nested object and array is blanked,
    # so the Vitest 3 `poolOptions.threads.maxThreads` (or a maxWorkers nested
    # anywhere) cannot pass for the block's own test.maxWorkers. Strings are
    # masked first, so a brace inside one cannot shift the depth.
    out, depth = [], 0
    for c in _mask_js_strings(block):
        if c in "}]":
            depth -= 1
        out.append(c if depth <= 1 else " ")
        if c in "{[":
            depth += 1
    return "".join(out)

def _vitest_bounded(block):
    # The block comes from _vitest_test_blocks: comments are already stripped
    # and quoted keys already bare.
    top = _top_level(block)
    def last(key):
        vals = re.findall(r"(?:^|[^\w$.])%s\s*:\s*([^,}\]]*)" % key, top)
        return vals[-1].strip() if vals else None
    return last("maxWorkers") in ("1", "2") or last("fileParallelism") == "false"

def check_vitest_workers(levels):
    # The bound has to live in the config: the canonical test scripts are
    # byte-owned (compared above), so a repo cannot add the flag to them.
    rule = "quality-kit/vitest-max-workers"
    name = next((n for n in VITEST_CONFIG_ORDER if os.path.lexists(os.path.join(repo, n))), None)
    if name is None:
        _finding(levels, rule, "no vitest.config.* or vite.config.* in the repo root, so `vitest run` sizes its worker pool from the CPU count — add vitest.config.ts: `export default { test: { maxWorkers: 2 } };`, " + _DRIFT_OVERRIDE_HINT)
        return
    # A config the scan could not read (a symlink, say) has no entry, and reads
    # as unbounded: an unread bound is not a bound.
    block, indirect = next(((b, i) for n, b, i in _vitest_test_blocks() if n == name), ("", False))
    if indirect:
        if levels.get(rule) != "off":
            print(f"note: {rule}: {name} sets its test options through something this gate cannot evaluate before install (a shorthand `test`, `test: someIdentifier`, or an exported identifier) — the worker bound is not checked for this repo; make sure those options set maxWorkers: 2", file=sys.stderr)
        return
    if not _vitest_bounded(block):
        _finding(levels, rule, f"{name} does not bound Vitest's workers, so `vitest run` sizes its pool from the CPU count — set `maxWorkers: 2` (1 also passes, as does `fileParallelism: false`) as a literal in its exported test: {{ … }} block, " + _DRIFT_OVERRIDE_HINT)

_SCRIPT_WORKERS_RE = re.compile(r"(?<![\w-])--(?:maxWorkers|max-workers)(?:=|\s+)([^\s;&|]+)")

def check_script_workers(levels, scripts):
    # A repo-added script can lift the config's bound from the command line.
    for k, v in scripts.items():
        if not isinstance(v, str):
            continue
        raised = [w.strip("\"'") for w in _SCRIPT_WORKERS_RE.findall(v)]
        raised = [w for w in raised if w not in ("1", "2")]
        if raised:
            _finding(levels, "quality-kit/vitest-script-workers", f"package.json scripts.{k} passes --maxWorkers={raised[0]}, lifting the 2-worker bound — use --maxWorkers=2 (or drop the flag and let the vitest config bound it), " + _DRIFT_OVERRIDE_HINT)

# -n <v>, -n<v>, --numprocesses <v>, --numprocesses=<v>
_XDIST_RE = re.compile(r"(?<![\w-])(?:-n\s*|--numprocesses(?:=|\s+))([^\s;&|]+)")

def _pytest_addopts(name, src):
    # The addopts of this file's OWN pytest section, flattened to one argument
    # string: TOML's string and (possibly multi-line) list forms, INI's indented
    # continuation lines. Same section rule as _py_collection_override.
    # ponytail: no TOML triple-quoted strings. Ceiling: a multi-line """…"""
    # addopts reads as empty. Upgrade path: tomllib, once the gate's python
    # floor is 3.11.
    want, section, lines, i, out = PY_PYTEST_SECTIONS[name], None, src.splitlines(), 0, []
    while i < len(lines):
        line = lines[i].strip(); i += 1
        if not line or line[0] in "#;":
            continue
        if line.startswith("[") and line.endswith("]"):
            section = line[1:-1].strip()
            continue
        m = re.match(r"""["']?addopts["']?\s*[:=]\s*(.*)$""", line)
        if section != want or not m:
            continue
        val = m.group(1)
        if name == "pyproject.toml":
            while val.startswith("[") and val.count("[") > val.count("]") and i < len(lines):
                val += " " + lines[i]; i += 1
            out.append(" ".join(s for _, s in re.findall(r"""(["'])(.*?)\1""", val)))
        else:
            while i < len(lines) and lines[i][:1] in (" ", "\t") and lines[i].strip():
                val += " " + lines[i].strip(); i += 1
            out.append(val)
    return " ".join(out)

def _makefile_lines():
    # The root Makefile as make reads it: a line ending in `\` continues on the
    # next, so `pytest \` + `-n 8` is one command. Yields (first line no, text),
    # comment lines left out: make never runs them.
    n, buf = 0, []
    for i, line in enumerate((_safe_read(os.path.join(repo, "Makefile")) or "").splitlines(), 1):
        n = n if buf else i
        if line.endswith("\\"):
            buf.append(line[:-1]); continue
        text, buf = " ".join(buf + [line]), []
        if not text.lstrip().startswith("#"):
            yield n, text
    if buf and not buf[0].lstrip().startswith("#"):
        yield n, " ".join(buf)

def check_xdist_workers(levels):
    hits = []
    for name in PY_PYTEST_SECTIONS:
        src = _safe_read(os.path.join(repo, name))
        if src:
            hits += [(name, v) for v in _XDIST_RE.findall(_pytest_addopts(name, src))]
    # Only the arguments of each pytest command: `head -n 5` before it or
    # `| tail -n 50` after it is not a worker count. A command ends at `|`, `;`,
    # `&&` or a lone `&`, never at the `&` of a `2>&1` redirect; every command on
    # the line is read, and a `pytest-fast:` target name is not a pytest command.
    # ponytail: no shell quoting; a `|` inside quoted pytest args ends it early.
    for n, line in _makefile_lines():
        for cmd in re.split(r"\|\|?|;|&&|(?<![<>])&(?!>)", line):
            m = re.search(r"(?<![\w.-])py\.?test(?![\w-])", cmd)
            if m:
                hits += [(f"Makefile:{n}", v) for v in _XDIST_RE.findall(cmd[m.end():])]
    for where, v in hits:
        v = v.strip("\"'")
        if v in ("auto", "logical") or (v.isdigit() and int(v) > 2):
            _finding(levels, "quality-kit/pytest-xdist-workers", f"{where} runs pytest-xdist with -n {v}, more workers than the bound of 2 — cap it at `-n 2` (or drop -n), " + _DRIFT_OVERRIDE_HINT)

_SECRET_FLAG_RE = re.compile(r"(?<![\w-])--(token|password|api-key)(?:=|\s+(?!-)\S)")

def _hook_commands(node):
    # Every `command` string anywhere under a hooks file's `hooks` key.
    if isinstance(node, dict):
        for k, v in node.items():
            if k == "command" and isinstance(v, str):
                yield v
            else:
                yield from _hook_commands(v)
    elif isinstance(node, list):
        for v in node:
            yield from _hook_commands(v)

def check_secret_argv(levels, scripts):
    # A secret in argv is readable by every process on the machine (ps, /proc)
    # and lands in shell history and CI logs. The message names the flag and
    # where it is, never the value.
    rule = "quality-kit/no-secret-argv"
    places = [(f"package.json scripts.{k}", v) for k, v in scripts.items() if isinstance(v, str)]
    places += [(f"Makefile:{n}", line) for n, line in _makefile_lines()]
    for name in (".claude/settings.json", ".codex/hooks.json"):
        src = _safe_read(os.path.join(repo, name))
        if src is None:
            continue
        try:
            d = json.loads(src)
        except ValueError:
            _finding(levels, rule, f"{name} is not valid JSON, so its hook commands cannot be checked for secrets passed on the command line — fix the file")
            continue
        places += [(name, c) for c in _hook_commands(d.get("hooks") if isinstance(d, dict) else None)]
    for where, text in places:
        for m in _SECRET_FLAG_RE.finditer(text):
            _finding(levels, rule, f"{where} passes --{m.group(1)} with a value on the command line, where every process on the machine can read it — read the secret from an environment variable instead (most CLIs take one, e.g. VERCEL_TOKEN), " + _DRIFT_OVERRIDE_HINT)

def main():
    check_overrides()
    levels = check_drift_overrides()
    # `go test ./...` passes on a module with no test file, so a fresh go stamp is not red on
    # day one and the go profile needs no test-file check.
    if profile != "go":
        check_test_files()
    scripts = {}
    if profile not in ("python", "go"):
        pkg = json.load(open(os.path.join(repo, "package.json")))
        check_engines_node(pkg)
        canon = json.load(open(os.path.join(kit, f"ts/package-scripts.{profile}.json")))
        scripts = pkg.get("scripts", {})
        for k, v in canon.items():
            if scripts.get(k) != v:
                err(f"package.json scripts.{k} != kit canonical — restore: {v!r}")
        # profile also picks the oxlint/script preset among nextjs/vite/node —
        # a relabel within that family (e.g. nextjs -> node) isn't caught by
        # the byte-owned same() checks since they'd just compare against the
        # new profile's own files. Cross-check against what's actually
        # installed: next/react in package.json imply which presets are safe.
        deps = {**pkg.get("dependencies", {}), **pkg.get("devDependencies", {})}
        if "next" in deps and profile != "nextjs":
            err(f"profile {profile} inconsistent with dependencies (next present) — restore correct profile and re-stamp")
        elif "react" in deps and profile not in ("nextjs", "vite"):
            err(f"profile {profile} inconsistent with dependencies (react present) — restore correct profile and re-stamp")
        if profile == "nextjs":
            check_next_floor()
        ts = jsonc(os.path.join(repo, "tsconfig.json"))
        ext = ts.get("extends", "")
        # exact match required, and it must be the LAST entry in an array —
        # TS applies extends left-to-right with later entries winning, so
        # quality-last is what makes its strict flags actually govern; a
        # substring match would let ./evil.json trail it, or a decoy path
        # like ./sub/tsconfig.quality.json stand in for the real fragment.
        last = ext if isinstance(ext, str) else (ext[-1] if ext else None)
        if last != "./tsconfig.quality.json":
            err("tsconfig extends must end with ./tsconfig.quality.json (exact entry, last position)")
        pending = json.load(open(os.path.join(repo, ".quality-kit.json"))).get("pendingFlags", [])
        protected = jsonc(os.path.join(kit, "ts/tsconfig.strict.json"))["compilerOptions"]
        for flag, want in protected.items():
            got = ts.get("compilerOptions", {}).get(flag, want)
            if got != want and flag not in pending:
                err(f"tsconfig relaxes protected flag {flag} — revert, or stage it via .quality-kit.json pendingFlags")
        check_vitest_workers(levels)
        check_script_workers(levels, scripts)
    elif profile == "python":
        check_xdist_workers(levels)
    check_secret_argv(levels, scripts)

    # the merged .claude/settings.json must still carry the kit's hook entries
    # under the same event with the same behavior-defining fields (matcher +
    # type/command). Extra metadata fields and repo-added entries are fine —
    # checking whole-object equality would false-positive on benign schema
    # evolution; checking command presence alone would miss matcher tampering.
    cs_path = os.path.join(repo, ".claude/settings.json")
    cs = json.load(open(cs_path)) if os.path.exists(cs_path) else {}
    frag = json.load(open(os.path.join(kit, "hooks/claude-settings.json")))
    for event, entries in frag["hooks"].items():
        for entry in entries:
            want = [(h.get("type"), h.get("command")) for h in entry["hooks"]]
            def covers(e):
                got = [(h.get("type"), h.get("command")) for h in e.get("hooks", [])]
                return e.get("matcher") == entry.get("matcher") and all(w in got for w in want)
            if not any(covers(e) for e in cs.get("hooks", {}).get(event, [])):
                err(f".claude/settings.json lost or altered the kit {event} hook — re-stamp to restore")

    # The suppression budget is UNMEASURABLE inside the factory gate, for the same reason
    # the SLOC budget is (#15): the gate mounts a snapshot of one commit with no `.git`, and
    # `count-suppressions.sh` enumerates through `git ls-files`. That script refuses rather
    # than counting zero tracked files, which is the correct posture in CI and is a
    # `CalledProcessError` here — caught by main()'s handler below and reported as
    # `internal gate error`, so the whole drift gate reds and `--ratchet` never runs at all.
    # Measured on Myceliq/booking-platform @ 3109e79 through the factory's own gate.
    #
    # Gate-ness is read from the flag the gate INJECTS, never inferred from git failing:
    # inferring it would let a broken git anywhere else silently disarm the budget, which is
    # the failure mode the check exists to prevent (#15's reasoning, unchanged).
    #
    # The skip is NAMED and loud rather than an empty count. Handing the loop `{}` would
    # iterate nothing and pass — an unmeasured budget reading as a clean one, which is the
    # same silent-skip hole #278 found in the "quality-kit not found locally" path.
    #
    # "enforced in CI" is a checkable claim, not a reassurance, and this is where it is
    # checked. `ts/quality.npm.yml:52` ("Drift gate") runs `check-drift.sh .` — the pass this
    # block lives in — with no `FACTORY_GATE` in its environment, and `:88` runs `--ratchet`
    # the same way. Setting the flag there means editing `.github/workflows/quality.yml`,
    # which line 75 above byte-compares against the kit's own copy: the tamper reds this very
    # script. So the flag can suppress this budget on a developer's box and inside the gate
    # container, and cannot suppress it on the path that decides a merge.
    if os.environ.get("FACTORY_GATE") == "1":
        print("suppression budget unmeasurable in gate — enforced in CI", file=sys.stderr)
    else:
        base = json.load(open(os.path.join(repo, ".quality/suppression-baseline.json")))
        import subprocess
        now = json.loads(subprocess.run(
            ["bash", os.path.join(kit, "bin/count-suppressions.sh"), repo],
            capture_output=True, text=True, check=True).stdout)
        for k, count in now.items():
            allowed = base.get(k, 0)
            if count > allowed:
                err(f"suppression budget exceeded: {k} {now[k]} > baseline {allowed} — remove them or bump .quality/suppression-baseline.json in this PR with justification")

try:
    main()
except Exception as e:
    # remedy-naming contract must hold even on crash paths — no bare
    # tracebacks out of a gate that's supposed to always say what to do.
    print(f"DRIFT: internal gate error ({type(e).__name__}) — fix the malformed file it names or re-stamp", file=sys.stderr)
    sys.exit(1)
sys.exit(rc)
PY

# testQuarantine: the static pass checks the block's shape; --quarantine runs the
# declared test command instead, which re-checks the shape first and refuses a
# malformed block without running it. One call either way, so a shape error is
# reported once. Lives in its own script, like the ratchet's baseline-rules.sh.
if [ "$QUARANTINE" = 1 ]; then
  bash "$KIT/bin/check-quarantine.sh" "$REPO" --run || fail=1
else
  bash "$KIT/bin/check-quarantine.sh" "$REPO" --static || fail=1
fi

if [ "$RATCHET" = 1 ]; then
  # The counting pass. Needs the repo's linter, so quality.yml runs it after
  # Install while the static gate above runs before it (cheap-first). The pass
  # itself is bin/ratchet.sh, stamped as .quality/ratchet.sh; the ts validate:fast no longer
  # runs it (#154), so this step is its only enforcement there. Its DRIFT lines go to stderr,
  # its success line is dropped.
  bash "$KIT/bin/ratchet.sh" "$REPO" >/dev/null || fail=1
fi

[ "$fail" = 0 ] && { echo "drift gate clean (kit $KITV, profile $PROFILE)"; exit 0; }
exit 1
