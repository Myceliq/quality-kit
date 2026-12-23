#!/usr/bin/env bash
# What: tamper-case tests for check-drift.sh. Where: quality-kit/bin.
# Why:  this is the unforgeable gate — every bypass an agent could attempt
#       must be a covered case here.
set -euo pipefail
# Cleared for the WHOLE suite, not per-test — the same reasoning loc-budget.test.sh records
# for its own copy of this line (#15). `check-drift.sh` now skips the suppression budget
# under `FACTORY_GATE=1` (#35), and the kit self-test (#22) can run this suite inside the
# gate container, which injects exactly that. Inherited, it would turn "new suppression over
# budget caught" into a silent pass — a bypass test that stops testing the bypass. The two
# tests that WANT gate mode set the flag on their own command line, so clearing it here
# cannot mask what they measure.
unset FACTORY_GATE
DIR="$(cd "$(dirname "$0")" && pwd)"
KITROOT="$(cd "$DIR/.." && pwd)"
CD="$DIR/check-drift.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

fresh() { # stamped nextjs fixture repo (carries a "next" dependency so the
          # I2 profile/dependency guard has something real to cross-check, and a
          # package-lock.json because the nextjs floor check reads the version
          # `npm ci` would actually install, not the range package.json declares).
          # $1 overrides the locked next version; the default clears the floor.
          # smoke.test.ts satisfies the "a stamped repo has tests" gate — vitest
          # exits 1 on an empty collection, so without it every case below would
          # carry a second, unrelated DRIFT. Negative cases delete it explicitly.
          # vitest.config.ts bounds the workers (#105) for the same reason.
  local r nv="${1:-16.3.1}"; r="$(mktemp -d)"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf '{"name":"fix","dependencies":{"next":"^%s"},"scripts":{"build":"true"}}' "$nv" > package.json \
    && printf '{"lockfileVersion":3,"packages":{"node_modules/next":{"version":"%s"}}}' "$nv" > package-lock.json \
    && printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > smoke.test.ts \
    && printf 'export default { test: { maxWorkers: 2 } };\n' > vitest.config.ts \
    && printf '{}' > tsconfig.json && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init)
  stamp_quiet "$r"
  echo "$r"
}
# stamp surfaces baseline-rules.sh's stderr (the dirty-tree warning fires on
# every fixture here), so fixture setup keeps stamp's output and shows it only
# when the stamp itself fails. $2 picks the profile (default nextjs).
stamp_quiet() { local log rc=0; log="$(mktemp)"
  bash "$DIR/stamp.sh" "$1" --profile "${2:-nextjs}" >"$log" 2>&1 || rc=$?
  [ "$rc" = 0 ] || cat "$log" >&2
  rm -f "$log"; return "$rc"; }
fresh_node() { # stamped node-profile fixture, otherwise shaped like fresh()
  local r; r="$(mktemp -d)"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf '{"name":"n"}' > package.json && printf '{}' > tsconfig.json \
    && printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > smoke.test.ts \
    && printf 'export default { test: { maxWorkers: 2 } };\n' > vitest.config.ts \
    && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init)
  if [ "$#" -gt 0 ]; then printf '%s\n' "$1" > "$r/legacy.go"; fi
  stamp_quiet "$r" node
  echo "$r"
}
run() { KIT_DIR="$KITROOT" bash "$CD" "$1" 2>&1; }

R="$(fresh)"
run "$R" >/dev/null && ok "freshly stamped repo is clean" || bad "freshly stamped repo is clean" "$(run "$R")"

R="$(fresh)"; echo "// weakened" >> "$R/oxlint.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*oxlint.config.ts" && ok "edited stamped file caught" || bad "edited stamped file caught" "$out"

# The stamped lint and format configs ignore .quality-kit-src/, where CI checks the kit out, so a
# file the repo itself commits there would be checked by nothing. The same bytes untracked are that
# checkout, and are not a finding.
R="$(fresh)"; mkdir "$R/.quality-kit-src"; printf 'export const x = {a:1}\n' > "$R/.quality-kit-src/extra.ts"
run "$R" >/dev/null && ok "an untracked .quality-kit-src checkout is not drift" || bad "an untracked .quality-kit-src checkout is not drift" "$(run "$R" || true)"
git -C "$R" add -f .quality-kit-src/extra.ts
rc=0; out="$(run "$R")" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "DRIFT: .quality-kit-src/ has committed files (.quality-kit-src/extra.ts)" \
  && ok "a committed file under .quality-kit-src is drift" || bad "a committed file under .quality-kit-src is drift" "rc=$rc $out"

# the nextjs config loads the kit's custom React rules from this stamped file
R="$(fresh)"; printf 'x' >> "$R/oxlint-react-rules.mjs"
rc=0; out="$(run "$R")" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "DRIFT.*oxlint-react-rules.mjs" \
  && ok "edited stamped lint plugin caught" || bad "edited stamped lint plugin caught" "rc=$rc $out"

# #1005: the stamped ratchet is byte-owned; an edited copy is drift.
for f in .quality/ratchet.sh .quality/baseline-rules.sh; do
  R="$(fresh)"; echo "exit 0" >> "$R/$f"
  rc=0; out="$(run "$R")" || rc=$?
  [ "$rc" != 0 ] && echo "$out" | grep -qF "DRIFT: $f diverges from kit" \
    && ok "edited stamped $f caught" || bad "edited stamped $f caught" "rc=$rc $out"
done

# The kit stamps no Codex project hooks. A .codex/hooks.json left behind by an earlier stamp —
# one that runs a stamped .quality/ hook script — is drift; a hooks file of the repo's own is
# not, even when its hook is a script the repo keeps under .quality/.
R="$(fresh)"; mkdir "$R/.codex"
printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"bash \\"$(git rev-parse --show-toplevel)\\"/.quality/stop-validate.sh"}]}]}}' > "$R/.codex/hooks.json"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*\.codex/hooks.json runs a stamped .quality/ hook script" && ok "leftover stamped Codex hooks file caught" || bad "leftover stamped Codex hooks file caught" "$out"
printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"bash .quality/own-check.sh"}]}]}}' > "$R/.codex/hooks.json"
run "$R" >/dev/null && ok "a repo's own Codex hooks file is not drift" || bad "a repo's own Codex hooks file is not drift" "$(run "$R" || true)"

R="$(fresh)"
python3 -c "
import json; p='$R/tsconfig.json'; d=json.load(open(p))
d.setdefault('compilerOptions',{})['noUncheckedIndexedAccess']=False
json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*noUncheckedIndexedAccess" && ok "protected flag override caught" || bad "protected flag override caught" "$out"

R="$(fresh)"   # same override but sanctioned via pendingFlags → allowed
python3 -c "
import json
p='$R/tsconfig.json'; d=json.load(open(p)); d.setdefault('compilerOptions',{})['noUncheckedIndexedAccess']=False; json.dump(d,open(p,'w'))
q='$R/.quality-kit.json'; d=json.load(open(q)); d['pendingFlags']=['noUncheckedIndexedAccess']; json.dump(d,open(q,'w'))"
run "$R" >/dev/null && ok "pendingFlags sanctions staging" || bad "pendingFlags sanctions staging" "$(run "$R" || true)"

R="$(fresh)"
python3 -c "
import json; p='$R/package.json'; d=json.load(open(p)); d['scripts']['validate']='true'; json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*validate" && ok "rewired validate script caught" || bad "rewired validate script caught" "$out"

R="$(fresh)"; printf '// @ts-ignore\nconst q=1;\n' > "$R/new.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*suppression" && ok "new suppression over budget caught" || bad "new suppression over budget caught" "$out"

R="$(fresh_node '//nolint:errcheck // error checked upstream')"
python3 -c 'import json, sys; n = json.load(open(sys.argv[1])).get("nolint"); sys.exit(not (type(n) is int and n == 1))' "$R/.quality/suppression-baseline.json" \
  && ok "first stamp records one Go directive" || bad "first stamp records one Go directive" "$(cat "$R/.quality/suppression-baseline.json")"
out="$(run "$R")" && ok "recorded Go count is accepted" || bad "recorded Go count is accepted" "$out"
printf '//nolint:unused // reserved for compatibility\n' >> "$R/legacy.go"
rc=0; out="$(run "$R")" || rc=$?
[[ "$rc" = 1 && "$out" == *"suppression budget exceeded: nolint 2 > baseline 1"* ]] \
  && ok "one additional Go directive is rejected" || bad "one additional Go directive is rejected" "rc=$rc $out"

R="$(fresh_node)"
python3 -c 'import hashlib, json, os, sys
r = sys.argv[1]
p = os.path.join(r, ".quality/suppression-baseline.json")
d = json.load(open(p)); del d["nolint"]; json.dump(d, open(p, "w"))
mp = os.path.join(r, ".quality/manifest.sha256")
h = hashlib.sha256(open(p, "rb").read()).hexdigest()
lines = [f"{h}  .quality/suppression-baseline.json\n" if l.endswith("  .quality/suppression-baseline.json\n") else l for l in open(mp)]
open(mp, "w").writelines(lines)' "$R"
stamp_quiet "$R" node \
  && ok "restamp succeeds on legacy baseline without nolint" || bad "restamp succeeds on legacy baseline without nolint" "stamp.sh failed"
run "$R" >/dev/null && ok "legacy baseline without Go directives stays clean after restamp" || bad "legacy baseline without Go directives stays clean after restamp" "$(run "$R" || true)"
printf '//nolint:errcheck\n' > "$R/new.go"
rc=0; out="$(run "$R")" || rc=$?
[[ "$rc" = 1 && "$out" == *"suppression budget exceeded: nolint 1 > baseline 0"* ]] \
  && ok "legacy baseline rejects new Go directives" || bad "legacy baseline rejects new Go directives" "rc=$rc $out"

# Worker-bound parsing accepts quoted keys (a commented key is in the #105 loop).
R="$(fresh_node)"; printf 'export default { test: { "maxWorkers": 2, "fileParallelism": false } };\n' > "$R/vitest.config.ts"
run "$R" >/dev/null && ok "quoted worker keys are accepted" || bad "quoted worker keys are accepted" "$(run "$R" || true)"

# --- #35: the suppression budget is unmeasurable inside the factory gate ---
# The gate mounts a snapshot of one commit with NO `.git`, and `count-suppressions.sh`
# enumerates through `git ls-files`. Deleting `.git` from a stamped fixture is that shape.
# Both directions are armed: the flag must skip, and its ABSENCE must still red — otherwise
# the arm above could be passing for a reason that has nothing to do with the flag.
R="$(fresh)"; rm -r "$R/.git"
out="$(FACTORY_GATE=1 KIT_DIR="$KITROOT" bash "$CD" "$R" 2>&1 || true)"
echo "$out" | grep -q "suppression budget unmeasurable in gate" \
  && ok "#35 gate skip is named" || bad "#35 gate skip is named" "$out"
echo "$out" | grep -q "committed files under .quality-kit-src/ unmeasurable in gate" \
  && ok "#35 the .quality-kit-src skip is named" || bad "#35 the .quality-kit-src skip is named" "$out"
echo "$out" | grep -q "internal gate error" \
  && bad "#35 gate skip must clear the CalledProcessError" "$out" \
  || ok "#35 gate skip clears the CalledProcessError"

# The under-fire arm. Without the flag the same tree still reds — which is both the
# original defect reproduced and proof the skip cannot be reached by a git failure alone.
out="$(FACTORY_GATE= KIT_DIR="$KITROOT" bash "$CD" "$R" 2>&1 || true)"
echo "$out" | grep -q "internal gate error" \
  && ok "#35 no-flag: a git-less tree still reds" || bad "#35 no-flag: a git-less tree still reds" "$out"
echo "$out" | grep -q "DRIFT: git ls-files failed" \
  && ok "#35 no-flag: .quality-kit-src that git cannot list is drift" || bad "#35 no-flag: .quality-kit-src that git cannot list is drift" "$out"
echo "$out" | grep -q "suppression budget unmeasurable in gate" \
  && bad "#35 skip must not fire without the flag" "$out" \
  || ok "#35 skip does not fire without the flag"

# The half that makes "enforced in CI" a claim rather than a reassurance: the stamped
# workflows must never put FACTORY_GATE in the environment of the steps that run this
# script, or the skip above would silently disarm the budget on the path that decides a
# merge. Comment lines are stripped first — quality.npm.yml discusses the flag in prose
# (the #22 note above the self-test step), and matching that would pass on the word while
# missing a real assignment. The kit's own tests.yml is held to the same rule: its `test` job
# runs bin/selftest.sh, and under FACTORY_GATE=1 bin/stamp.test.sh holds back `make vuln`, so
# the flag there would silently drop the vulnerability check from the check that decides a merge.
for wf in "$KITROOT"/ts/quality.*.yml "$KITROOT"/.github/workflows/tests.yml; do
  # Same filter for the detection and for the message. A `grep -n` over the raw file would
  # report the prose hit on line 57 as the offender while the real assignment sits
  # elsewhere — a diagnostic that points the reader away from the defect it just caught.
  hits="$(grep -n "FACTORY_GATE" "$wf" | grep -v ':[[:space:]]*#' || true)"
  [ -n "$hits" ] \
    && bad "#35 $(basename "$wf") must not set FACTORY_GATE" "$hits" \
    || ok "#35 $(basename "$wf") leaves FACTORY_GATE unset"
done

R="$(fresh)"   # merged .claude/settings.json must keep the kit hooks
python3 -c "
import json; p='$R/.claude/settings.json'; d=json.load(open(p)); d['hooks'].pop('Stop'); json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*Stop hook" && ok "removed claude Stop hook caught" || bad "removed claude Stop hook caught" "$out"

R="$(fresh)"   # matcher tampering must also fail (full-entry equality)
python3 -c "
import json; p='$R/.claude/settings.json'; d=json.load(open(p)); d['hooks']['PostToolUse'][0]['matcher']='NeverMatches'; json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*PostToolUse" && ok "tampered matcher caught" || bad "tampered matcher caught" "$out"

PYR="$(mktemp -d)"; (cd "$PYR" && git init -q && git config core.hooksPath /dev/null \
  && printf 'def test_smoke():\n    assert True\n' > test_smoke.py \
  && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init)
bash "$DIR/stamp.sh" "$PYR" --profile python >/dev/null
run "$PYR" >/dev/null && ok "stamped python repo clean" || bad "stamped python repo clean" "$(run "$PYR" || true)"
sed -i '/include Makefile.quality/d' "$PYR/Makefile"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*Makefile" && ok "dropped Makefile include caught" || bad "dropped Makefile include caught" "$out"
# restore it: $PYR is reused by every python case below, and an unrestored
# mutation here would leak a second, unrelated DRIFT into all of them
printf 'include Makefile.quality\n' >> "$PYR/Makefile"

R="$(fresh)"
python3 -c "
import json; p='$R/.quality-kit.json'; d=json.load(open(p)); d['version']='0.0.9'; json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*0.0.9" && ok "pin/kit mismatch caught" || bad "pin/kit mismatch caught" "$out"

# sanctioned adjustment 2: brief-verbatim `cmd; rc=$?` would abort here under
# set -e on the expected nonzero (66) exit — bracket with `rc=0; cmd || rc=$?`
rc=0; KIT_DIR="$KITROOT" bash "$CD" "$(mktemp -d)" 2>/dev/null || rc=$?
[ "$rc" = 66 ] && ok "unstamped repo exit 66" || bad "unstamped repo exit 66" "rc=$rc"

# C1: a "/*"..."*/" pair split across two separate string VALUES must not be
# misread as an actual comment span — that would blank the real override
# from the gate's view while tsc's own string-aware parser still honors it.
R="$(fresh)"
printf '{"extends":"./tsconfig.quality.json","_a":"/*","compilerOptions":{"strict":true,"noUncheckedIndexedAccess":false},"_b":"*/"}' > "$R/tsconfig.json"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*noUncheckedIndexedAccess" && ok "comment-in-string decoy does not hide flag override" || bad "comment-in-string decoy does not hide flag override" "$out"

# M1 regression: a legit string value containing comment-like characters
# (e.g. a glob) must parse cleanly, not crash the comment stripper.
R="$(fresh)"
printf '{"extends":"./tsconfig.quality.json","compilerOptions":{"tsBuildInfoFile":"./x/*/y"}}' > "$R/tsconfig.json"
run "$R" >/dev/null && ok "comment-like string value does not crash the parser" || bad "comment-like string value does not crash the parser" "$(run "$R" || true)"

# I1(a): extends reordered so the quality fragment isn't last — later entries
# win in TS, so a trailing ./evil.json would actually govern.
R="$(fresh)"
python3 -c "
import json; p='$R/tsconfig.json'; d=json.load(open(p)); d['extends']=['./tsconfig.quality.json','./evil.json']; json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*extends" && ok "extends reordered (quality not last) caught" || bad "extends reordered (quality not last) caught" "$out"

# I1(b): a decoy path that merely contains the real filename as a substring.
R="$(fresh)"
python3 -c "
import json; p='$R/tsconfig.json'; d=json.load(open(p)); d['extends']='./sub/tsconfig.quality.json'; json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*extends" && ok "extends path decoy caught" || bad "extends path decoy caught" "$out"

# I1(c): legit pre-existing extends chain, quality fragment last — clean.
R="$(fresh)"
python3 -c "
import json; p='$R/tsconfig.json'; d=json.load(open(p)); d['extends']=['@base/x','./tsconfig.quality.json']; json.dump(d,open(p,'w'))"
run "$R" >/dev/null && ok "extends array with quality last stays clean" || bad "extends array with quality last stays clean" "$(run "$R" || true)"

# I2: relabeling within the ts profile family (nextjs -> node) isn't caught
# by the byte-owned same() checks since they just compare against the new
# profile's own files — the repo's actual dependencies (next present) must
# still catch the mismatch.
R="$(fresh)"
python3 -c "
import json; p='$R/.quality-kit.json'; d=json.load(open(p)); d['profile']='node'; json.dump(d,open(p,'w'))"
cp "$KITROOT/ts/oxlint.config.node.ts" "$R/oxlint.config.ts"
python3 -c "
import json
p='$R/package.json'; d=json.load(open(p))
d['scripts']=json.load(open('$KITROOT/ts/package-scripts.node.json'))
json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*inconsistent with dependencies" && ok "profile relabeled within ts family (next dependency) caught" || bad "profile relabeled within ts family (next dependency) caught" "$out"

# I3: the nextjs `next >= 16.3.1` floor (cockpit#87). Below it, `next build`
# segfaults under CI=1 against the kit's pinned typescript@7 while a local build
# passes — so the gate is the only place this is visible before production.
R="$(fresh 16.2.4)"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*next 16.2.4 is below" && ok "next below the floor caught" || bad "next below the floor caught" "$out"

R="$(fresh 17.0.0)"   # a future major is above the floor, not below it
run "$R" >/dev/null && ok "next above the floor stays clean" || bad "next above the floor stays clean" "$(run "$R" || true)"

# a prerelease of the floor sorts BELOW the floor — 16.3.1-canary.0 is not 16.3.1
R="$(fresh 16.3.1-canary.0)"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*is below" && ok "prerelease of the floor caught" || bad "prerelease of the floor caught" "$out"

# the RANGE in package.json must not be what's trusted: ^16.3.1 declared while
# the lockfile — the thing npm ci installs — still pins a segfaulting 16.2.4.
R="$(fresh 16.2.4)"
python3 -c "
import json; p='$R/package.json'; d=json.load(open(p)); d['dependencies']['next']='^16.3.1'; json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*is below" && ok "conforming range cannot mask a stale lockfile" || bad "conforming range cannot mask a stale lockfile" "$out"

# fail-closed: no lockfile means the floor is unverifiable, which must not read as a pass
R="$(fresh)"; rm -f "$R/package-lock.json"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*without package-lock.json" && ok "missing lockfile fails closed" || bad "missing lockfile fails closed" "$out"

# fail-closed: a lockfile present but pinning no next at all
R="$(fresh)"; printf '{"lockfileVersion":3,"packages":{}}' > "$R/package-lock.json"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*pins no next version" && ok "lockfile without next fails closed" || bad "lockfile without next fails closed" "$out"

# lockfileVersion 1 keyed its deps flat rather than by install path
R="$(fresh)"; printf '{"lockfileVersion":1,"dependencies":{"next":{"version":"16.2.4"}}}' > "$R/package-lock.json"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*is below" && ok "v1 lockfile shape still checked" || bad "v1 lockfile shape still checked" "$out"

# the floor is a nextjs-profile rule — a vite repo carrying an old next-like pin is not its business
R="$(fresh 16.2.4)"
python3 -c "
import json; p='$R/package.json'; d=json.load(open(p)); del d['dependencies']['next']; d['dependencies']['react']='^18'; json.dump(d,open(p,'w'))
q='$R/.quality-kit.json'; d=json.load(open(q)); d['profile']='vite'; json.dump(d,open(q,'w'))"
cp "$KITROOT/ts/oxlint.config.vite.ts" "$R/oxlint.config.ts"
python3 -c "
import json; p='$R/package.json'; d=json.load(open(p)); d['scripts']=json.load(open('$KITROOT/ts/package-scripts.vite.json')); json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "is below" && bad "the floor does not apply off the nextjs profile" "$out" || ok "the floor does not apply off the nextjs profile"

# --- I3b: the same floor, read out of a pnpm lockfile (#7) --------------------
# The floor check exists because the LOCKFILE is what CI installs, so under pnpm
# it has to read pnpm-lock.yaml — falling back to the package.json range would be
# the exact defect the npm reader was written to avoid. pnpm's two lockfile
# generations differ materially and both are in the fleet, so both are covered.
pnpm_lock() { # pnpm_lock <next-version> <lockfileVersion>
  # The shapes below are trimmed copies of REAL pnpm output (8.15.9 writes 6.0
  # with a top-level `dependencies:`; 9-11 write 9.0 nesting it under
  # `importers:`/`.:`), peer suffix on `version:` included — pnpm really does
  # write `16.3.1(react@19.2.0)`, and a reader that kept the suffix would fail to
  # parse every conforming repo.
  case "$2" in
    6.0) printf "lockfileVersion: '6.0'\n\nsettings:\n  autoInstallPeers: true\n\ndependencies:\n  next:\n    specifier: ^%s\n    version: %s(react@19.2.0)\n\npackages:\n\n  /next@%s:\n    resolution: {integrity: sha512-x}\n    dev: false\n" "$1" "$1" "$1" ;;
    *)   printf "lockfileVersion: '%s'\n\nsettings:\n  autoInstallPeers: true\n\nimporters:\n\n  .:\n    dependencies:\n      next:\n        specifier: ^%s\n        version: %s(react@19.2.0)\n\npackages:\n\n  next@%s:\n    resolution: {integrity: sha512-x}\n" "$2" "$1" "$1" "$1" ;;
  esac
}

fresh_pnpm() { # like fresh(), on pnpm. $1 = locked next version, $2 = lockfileVersion,
               # $3 = extra package.json keys (the no-lockfile case needs a
               # declared packageManager, the only thing that still identifies
               # the repo as pnpm once its lockfile is gone).
  local r nv="${1:-16.3.1}" lv="${2:-9.0}" extra="${3:-}"; r="$(mktemp -d)"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf '{"name":"fix",%s"dependencies":{"next":"^%s"},"scripts":{"build":"true"}}' "$extra" "$nv" > package.json \
    && pnpm_lock "$nv" "$lv" > pnpm-lock.yaml \
    && printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > smoke.test.ts \
    && printf 'export default { test: { maxWorkers: 2 } };\n' > vitest.config.ts \
    && printf '{}' > tsconfig.json && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init)
  stamp_quiet "$r"
  echo "$r"
}

R="$(fresh_pnpm)"
run "$R" >/dev/null && ok "freshly stamped pnpm repo is clean" || bad "freshly stamped pnpm repo is clean" "$(run "$R" || true)"
cmp -s "$KITROOT/ts/quality.pnpm.yml" "$R/.github/workflows/quality.yml" \
  && ok "a pnpm repo gets the pnpm workflow" || bad "a pnpm repo gets the pnpm workflow" "wrong variant stamped"

# swapping in the npm workflow is CI that cannot install — the byte-owned check
# has to pick its expected file by MANAGER, not by a fixed name
R="$(fresh_pnpm)"; cp "$KITROOT/ts/quality.npm.yml" "$R/.github/workflows/quality.yml"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*quality.yml diverges" && ok "pnpm repo carrying the npm workflow caught" || bad "pnpm repo carrying the npm workflow caught" "$out"

# A generation-6 repo has to declare an exact pnpm 8, or stamp.sh refuses it: the
# workflow's `corepack enable pnpm` would otherwise resolve a pnpm that cannot read
# this lockfile. Same fixture as a real repo on the old format, therefore.
R="$(fresh_pnpm 16.3.1 6.0 '"packageManager":"pnpm@8.15.9",')"
run "$R" >/dev/null && ok "lockfileVersion 6 resolves the floor" || bad "lockfileVersion 6 resolves the floor" "$(run "$R" || true)"

R="$(fresh_pnpm 16.2.4)"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*next 16.2.4 is below" && ok "pnpm-locked next below the floor caught (v9)" || bad "pnpm-locked next below the floor caught (v9)" "$out"

R="$(fresh_pnpm 16.2.4 6.0 '"packageManager":"pnpm@8.15.9",')"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*next 16.2.4 is below" && ok "pnpm-locked next below the floor caught (v6)" || bad "pnpm-locked next below the floor caught (v6)" "$out"

# the remedy has to name a command the repo can run — telling a pnpm repo to
# `npm install next@latest` is a fix that corrupts what it was meant to repair
echo "$out" | grep -q "pnpm add next@latest" && ok "the pnpm remedy names a pnpm command" || bad "the pnpm remedy names a pnpm command" "$out"

# fail-closed: a pnpm repo with no pnpm-lock.yaml. The declared packageManager is
# what still identifies it as pnpm, so the message must name pnpm-lock.yaml —
# reporting package-lock.json would send the repo to regenerate the wrong file.
R="$(fresh_pnpm 16.3.1 9.0 '"packageManager":"pnpm@9.1.0",')"
rm -f "$R/pnpm-lock.yaml"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*without pnpm-lock.yaml" && ok "pnpm repo with no pnpm-lock.yaml fails closed" || bad "pnpm repo with no pnpm-lock.yaml fails closed" "$out"

# fail-closed: an unrecognised schema. 5.4 (pnpm 7) really did key deps flat, and
# a future version may key them somewhere else again — reading a version out of a
# shape the gate does not understand is worse than saying it cannot.
R="$(fresh_pnpm)"
printf "lockfileVersion: '5.4'\n\ndependencies:\n  next: 16.2.4\n" > "$R/pnpm-lock.yaml"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*lockfileVersion" && ok "unrecognised pnpm lockfile schema fails closed" || bad "unrecognised pnpm lockfile schema fails closed" "$out"

# ...and it must not have quietly PASSED by finding nothing, which is the shape a
# guessing reader degrades into
echo "$out" | grep -q "does not know how to read" && ok "the unrecognised-schema message refuses to guess" || bad "the unrecognised-schema message refuses to guess" "$out"

# fail-closed: a pnpm lockfile that pins no next at all (a workspace declaring it
# in a package rather than at the root lands here too — #7 part 5)
R="$(fresh_pnpm)"
printf "lockfileVersion: '9.0'\n\nimporters:\n\n  .:\n    dependencies:\n      react:\n        specifier: ^19\n        version: 19.2.0\n" > "$R/pnpm-lock.yaml"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*pins no next version" && ok "pnpm lockfile without next fails closed" || bad "pnpm lockfile without next fails closed" "$out"

# BOTH lockfiles present is ambiguous: the gate must refuse rather than pick one,
# or a repo installing pnpm gets its floor verified against an npm lockfile that
# nothing keeps up to date.
R="$(fresh_pnpm)"; printf '{"lockfileVersion":3,"packages":{"node_modules/next":{"version":"16.3.1"}}}' > "$R/package-lock.json"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*unsupported package manager: detected \[npm pnpm\]" && ok "both lockfiles present fails closed" || bad "both lockfiles present fails closed" "$out"

# yarn must not reach a green gate by being read as npm. The npm lockfile is
# REPLACED, not merely joined: leaving it in place would only exercise the
# ambiguity branch above, and a gate that resolved a lone `yarn` to npm would
# stay green through that test.
R="$(fresh)"; mv "$R/package-lock.json" "$R/yarn.lock"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*unsupported package manager: detected \[yarn\]" && ok "yarn alone is refused by the gate, not treated as npm" || bad "yarn alone is refused by the gate, not treated as npm" "$out"

# ...and neither does a manager the kit has never heard of. The gate reads the same
# detector as the stamper, so a declaration it emitted nothing for used to leave the
# gate verifying a deno repo against npm's lockfile and workflow — silently.
R="$(fresh)"; rm "$R/package-lock.json"
python3 -c "
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d['packageManager']='deno@2.1.4'; json.dump(d,open(p,'w'))" "$R/package.json"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*unsupported package manager: detected \[unsupported:deno\]" \
  && ok "an unrecognised packageManager is refused by the gate, not read as npm" \
  || bad "an unrecognised packageManager is refused by the gate, not read as npm" "$out"

# --- I4: the Node floor (cockpit#87) ---
# The kit's pinned toolchain floors Node at 22.12.0 (ultracite pulls
# commander@15 at a flat >=22.12.0, with no Node 20 branch). Nothing stated it
# until v0.4.3, and the failure never names Node: the stamped quality.yml runs
# Node 24, so only a developer or a delegate on an older Node ever sees it.
set_engines() { python3 -c "
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d['engines']={'node':sys.argv[2]}; json.dump(d,open(p,'w'))" "$1/package.json" "$2"; }

R="$(fresh)"
python3 -c "
import json
d=json.load(open('$R/package.json'))
want=json.load(open('$KITROOT/ts/engines.json'))['node']
assert d.get('engines',{}).get('node')==want, d.get('engines')" \
  && ok "stamp writes engines.node, so a fresh stamp passes this gate" \
  || bad "stamp writes engines.node, so a fresh stamp passes this gate" "stamp.sh did not write the floor"

# Range classification table — the parser is deliberately narrow, so which forms
# it ACCEPTS and which it REFUSES TO GUESS AT are both part of the contract.
# `clean` = the declared floor is provably >= 22.12.0; `below` = the range
# admits an older Node; `unparseable` = fail closed rather than guess.
# The delimiter is ';' and NOT '|' — a '|' delimiter silently swallows the
# "^20.19.0 || >=22.12.0" row (its own '||' becomes two extra fields), leaving
# that row asserting nothing at all. Found by break-probe: inverting the OR rule
# in _range_floor left the suite green. Hence the catch-all case below.
while IFS=';' read -r rng want; do
  [ -n "$rng" ] || continue
  R="$(fresh)"; set_engines "$R" "$rng"
  out="$(run "$R" || true)"
  case "$want" in
    clean)
      echo "$out" | grep -q "engines.node" \
        && bad "engines.node '$rng' accepted" "$out" || ok "engines.node '$rng' accepted" ;;
    below)
      echo "$out" | grep -q "DRIFT.*engines.node.*below the 22.12.0" \
        && ok "engines.node '$rng' rejected as below the floor" || bad "engines.node '$rng' rejected as below the floor" "$out" ;;
    unparseable)
      echo "$out" | grep -q "DRIFT.*cannot parse engines.node" \
        && ok "engines.node '$rng' fails closed as unparseable" || bad "engines.node '$rng' fails closed as unparseable" "$out" ;;
    *)
      bad "engines.node row '$rng' asserts something" "unknown expectation '$want' — a row that matches no case tests nothing" ;;
  esac
done <<'ROWS'
>=22.12.0;clean
^22.12.0;clean
~22.12.0;clean
>=22.12.0 <23;clean
22.12.x;clean
>=24;clean
23;clean
22.x;below
22;below
>=20;below
>=22.11.0;below
*;below
<23;below
>=20 <23;below
>=20 < 23;below
>= 20;below
>= 22.12.0;clean
>=22.12.0 < 23;clean
^20.19.0 || >=22.12.0;below
>=22.12.0 || ^20.19.0;below
>=22.12.0 <;unparseable
<;unparseable
>=22.12.0 <=22.12.0;clean
>=22.12.0 <=22;clean
>=22.12.0 <=22.12;clean
>=22.12.0 <=22.x;clean
>=22.12.0 <=x;clean
>=22.12.0 <*;clean
20 - 22;unparseable
22.12.0 23;unparseable
^22.12.0 ^23;unparseable
>=22.12.0 >=23;unparseable
>=22.12.0-rc.1;unparseable
>=v22.12.0;unparseable
>=22.12.0+build.1;unparseable
>=twenty;unparseable
>=22.12.0 || 20 - 22;unparseable
>22.12.0;unparseable
>22.11.999;unparseable
> 22.12.0;unparseable
ROWS

# FIX (codex pre-commit, round 14): a contradictory range clears the floor
# arithmetically while matching no Node at all — npm can satisfy it with
# nothing, and an engine-strict install fails everywhere.
for rng in '>=22.12.0 <22.12.0' '>=23 <22' '>=22.12.0 <22.12.0 || >=24 <23' '>=23 <=22' '>=22.12.0 <22'; do
  R="$(fresh)"; set_engines "$R" "$rng"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "DRIFT.*engines.node.*unsatisfiable" && ok "engines.node '$rng' rejected as unsatisfiable" || bad "engines.node '$rng' rejected as unsatisfiable" "$out"
done
# ...but one satisfiable branch is enough, and it is the one that must be judged
R="$(fresh)"; set_engines "$R" '>=22.12.0 <22.12.0 || >=24'
run "$R" >/dev/null && ok "engines.node: an empty branch does not condemn a satisfiable one" || bad "engines.node: an empty branch does not condemn a satisfiable one" "$(run "$R" || true)"
R="$(fresh)"; set_engines "$R" '>=22.12.0 <22.12.0 || >=20'
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*engines.node.*below the 22.12.0" && ok "engines.node: the surviving branch is still floor-checked" || bad "engines.node: the surviving branch is still floor-checked" "$out"

# fail closed: no engines block at all is unverifiable, not a pass
R="$(fresh)"
python3 -c "
import json; p='$R/package.json'; d=json.load(open(p)); d.pop('engines',None); json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*declares no engines.node" && ok "missing engines.node fails closed" || bad "missing engines.node fails closed" "$out"

# a non-object engines (or a non-string node) must fail closed with a remedy,
# not crash the gate into its generic internal-error path
R="$(fresh)"
python3 -c "
import json; p='$R/package.json'; d=json.load(open(p)); d['engines']='node >=22.12.0'; json.dump(d,open(p,'w'))"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*declares no engines.node" && ok "non-object engines fails closed" || bad "non-object engines fails closed" "$out"
echo "$out" | grep -q "internal gate error" && bad "non-object engines must not crash the gate" "$out" || ok "non-object engines does not crash the gate"

# the floor is a TS-toolchain rule, not a nextjs one: every ts profile installs
# ts/pins.json, so the node profile inherits it too
NODEREPO="$(fresh_node)"
run "$NODEREPO" >/dev/null && ok "stamped node-profile repo clean" || bad "stamped node-profile repo clean" "$(run "$NODEREPO" || true)"
set_engines "$NODEREPO" ">=20"
out="$(run "$NODEREPO" || true)"
echo "$out" | grep -q "DRIFT.*engines.node.*below" && ok "the Node floor applies on the node profile too" || bad "the Node floor applies on the node profile too" "$out"

# ...but NOT on python: that profile has no npm toolchain at all (runner=make),
# so a Node floor there would be meaningless noise.
printf '{"name":"p","engines":{"node":">=20"}}' > "$PYR/package.json"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "engines.node" && bad "the Node floor does not apply on the python profile" "$out" || ok "the Node floor does not apply on the python profile"
rm -f "$PYR/package.json"

# --- I5: a stamped repo must have a test file (cockpit#87) ---
# `test:unit` is in the canonical validate chain and `vitest run` exits 1 on an
# empty collection, so a repo stamped with no tests is red on day one.
R="$(fresh)"; rm "$R/smoke.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "ts repo with no test file caught" || bad "ts repo with no test file caught" "$out"

# every filename vitest's default include collects must count, including the
# .cjs/.mjs and .tsx/.jsx arms and files nested arbitrarily deep
for f in a.test.ts a.spec.ts a.test.tsx a.spec.jsx a.test.mts a.spec.cjs src/deep/nested/a.test.js; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  mkdir -p "$(dirname "$R/$f")"; printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/$f"
  run "$R" >/dev/null && ok "vitest collects $f — counts as a test file" || bad "vitest collects $f — counts as a test file" "$(run "$R" || true)"
done

# ...and a filename it does NOT collect must not satisfy the gate — matching the
# runner's real rules is the point; a looser "does the word test appear" check
# would pass a repo whose CI still collects nothing
for f in tests/helper.ts testing.ts a.test.txt a.tests.ts test.ts; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  mkdir -p "$(dirname "$R/$f")"; printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/$f"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest does not collect $f — not a test file" || bad "vitest does not collect $f — not a test file" "$out"
done

# FIX (codex pre-commit, round 6): a matching FILENAME that declares no suite is
# collected by vitest and then fails — "No test suite found in file" — which is
# the same red validate on day one. So the ts arm checks content too, and every
# ts fixture above carries a real `it(...)` rather than a bare export.
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'export const a = 1;\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a matching file declaring no suite does not satisfy the gate" || bad "vitest: a matching file declaring no suite does not satisfy the gate" "$out"

for decl in 'describe("s", () => {});' 'test("s", () => {});' 'it.each([1])("s", () => {});' 'test.skip("s", () => {});' 'bench("s", () => {});'; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf 'import { describe, it, test, suite, bench } from "vitest";\n%s\n' "$decl" > "$R/a.test.ts"
  run "$R" >/dev/null && ok "vitest declaration form: $decl" || bad "vitest declaration form: $decl" "$(run "$R" || true)"
done

# FIX (codex pre-commit, round 7): a wholly commented-out test file registers no
# suite either — a real and ordinary way to end up red on day one.
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'import { it } from "vitest";\n// it("smoke", () => {});\nexport const a = 1;\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a line-commented declaration is not a suite" || bad "vitest: a line-commented declaration is not a suite" "$out"
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'import { it } from "vitest";\n/*\nit("smoke", () => {});\n*/\nexport const a = 1;\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a block-commented declaration is not a suite" || bad "vitest: a block-commented declaration is not a suite" "$out"
# ...and a real declaration below a comment is still found
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'import { it } from "vitest";\n// it("old", () => {});\nit("smoke", () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a live declaration below a commented one still counts" || bad "vitest: a live declaration below a commented one still counts" "$(run "$R" || true)"

# FIX (codex pre-commit, round 8): suite-like text inside a STRING is not a
# declaration either.
for src in 'const label = "it(";' "const label = 'describe(';" 'const label = `test(`;'; do
  R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'import { it, describe, test } from "vitest";\n%s\nexport const a = 1;\n' "$src" > "$R/a.test.ts"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: suite-like text in a string is not a suite ($src)" || bad "vitest: suite-like text in a string is not a suite ($src)" "$out"
done
# ...and a real declaration alongside such a string still counts
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'import { it } from "vitest";\nconst label = "it(";\nit(label, () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a live declaration beside a suite-like string still counts" || bad "vitest: a live declaration beside a suite-like string still counts" "$(run "$R" || true)"

# FIX (codex pre-commit, round 15): a type-only import is ERASED by TypeScript,
# so the call under it is unbound at run time and vitest throws.
for imp in 'import type { it } from "vitest";' 'import { type it } from "vitest";'; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf '%s\nit("smoke", () => {});\n' "$imp" > "$R/a.test.ts"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a type-only import does not bind ($imp)" || bad "vitest: a type-only import does not bind ($imp)" "$out"
done

# Round 32 regression: ESM permits no whitespace at all around `from`. This
# already works — revealing the specifier turns its quotes into spaces, which
# supplies the separator — so lock the behaviour in rather than leave it
# accidental. (Codex read this as a defect; the run below says otherwise.)
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import{it}from"vitest";it("smoke",()=>{});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a whitespace-free import still binds" || bad "vitest: a whitespace-free import still binds" "$(run "$R" || true)"

# FIX (codex pre-commit, round 29): an import written INSIDE a string literal is
# text, not an import — it binds nothing, so the bare call under it still throws.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'const hint = %s;\nit("smoke", () => {});\n' "'import { it } from \"vitest\"'" > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: an import quoted inside a string binds nothing" || bad "vitest: an import quoted inside a string binds nothing" "$out"

# FIX (codex pre-commit, round 13): a COMMENTED-OUT import binds nothing, so the
# bare call under it still throws. Imports are scanned with comments stripped
# (but strings kept — the import is identified by its "vitest" specifier).
R="$(fresh)"; rm "$R/smoke.test.ts"
printf '// import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a commented-out import does not bind the bare call" || bad "vitest: a commented-out import does not bind the bare call" "$out"

# FIX (codex pre-commit, round 13): `as` may carry any whitespace, newlines
# included — a literal " as " split would report drift on a suite that runs.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { test as\tscenario } from "vitest";\nscenario("smoke", () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a tab-separated import alias counts" || bad "vitest: a tab-separated import alias counts" "$(run "$R" || true)"
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import {\n  test as scenario,\n} from "vitest";\nscenario("smoke", () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a multi-line import alias counts" || bad "vitest: a multi-line import alias counts" "$(run "$R" || true)"

# FIX (codex pre-commit, round 12): vitest's `globals` default is FALSE, so a
# bare `it(...)` with no import throws "it is not defined" — still a red
# validate, and it was what this gate's own suggested snippet used to recommend.
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'it("smoke", () => {});\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a bare global with no import is not a runnable suite" || bad "vitest: a bare global with no import is not a runnable suite" "$out"
# ...unless the repo turns globals on, in which case the bare form really runs
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'it("smoke", () => {});\n' > "$R/a.test.ts"
printf 'export default { test: { globals: true, maxWorkers: 2 } };\n' > "$R/vitest.config.ts"
run "$R" >/dev/null && ok "vitest: globals:true makes the bare form count" || bad "vitest: globals:true makes the bare form count" "$(run "$R" || true)"
# ...and globals:false spelled out is still the default answer
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'it("smoke", () => {});\n' > "$R/a.test.ts"
printf 'export default { test: { globals: false } };\n' > "$R/vitest.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: globals:false leaves the bare form uncounted" || bad "vitest: globals:false leaves the bare form uncounted" "$out"

# FIX (codex pre-commit, round 9): vitest's API can be imported under a local
# name. That file runs, so reporting drift on it would block a valid repo.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { test as scenario } from "vitest";\nscenario("smoke", () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: an aliased declaration import counts" || bad "vitest: an aliased declaration import counts" "$(run "$R" || true)"
# ...but the alias only counts when it renames a real declaration API
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { expect as scenario } from "vitest";\nscenario("smoke");\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: an alias of a non-declaration API is not a suite" || bad "vitest: an alias of a non-declaration API is not a suite" "$out"

# FIX (codex pre-commit, round 10): a namespace import is a valid, collected
# suite too — and the leading [^.\w] that rejects `re.test(x)` would reject it,
# so the qualified form needs its own alternative.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import * as vitest from "vitest";\nvitest.it("smoke", () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a namespace-qualified declaration counts" || bad "vitest: a namespace-qualified declaration counts" "$(run "$R" || true)"
# ...but a qualified call on an UNRELATED namespace is still not a declaration.
# The file must ALSO carry a vitest namespace import, or the qualified branch is
# never built and this case would pass without exercising anything (found by
# break-probe: widening the branch to any \w+ left the suite green).
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import * as vitest from "vitest";\nimport * as helpers from "./helpers";\nhelpers.it("smoke", () => {});\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a qualified call on a non-vitest namespace is not a suite" || bad "vitest: a qualified call on a non-vitest namespace is not a suite" "$out"

# FIX (codex pre-commit, round 10): comments and strings must be recognised in
# ONE string-aware pass. A "https://..." URL is an ordinary line in a test file,
# and a regex comment-strip that runs first eats the rest of that line — real
# declaration included — reporting drift on a repo that is perfectly fine.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { it } from "vitest";\nconst url = "https://example.com"; it("smoke", () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a // inside a string does not open a comment" || bad "vitest: a // inside a string does not open a comment" "$(run "$R" || true)"
# ...and the mirror: a quote inside a comment must not open a string, which
# would otherwise swallow the live declaration after it
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { it } from "vitest";\n// it works, don\x27t remove\nit("smoke", () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a quote inside a comment does not open a string" || bad "vitest: a quote inside a comment does not open a string" "$(run "$R" || true)"

# FIX (codex pre-commit, round 27): only vitest's REAL modifiers count after the
# dot — `test.notARealModifier(...)` throws at run time, so it is not a suite.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { test } from "vitest";\ntest.notARealModifier("x", () => {});\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: an unknown modifier is not a declaration" || bad "vitest: an unknown modifier is not a declaration" "$out"
for mod in skip only todo concurrent fails sequential shuffle; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf 'import { test } from "vitest";\ntest.%s("x", () => {});\n' "$mod" > "$R/a.test.ts"
  run "$R" >/dev/null && ok "vitest terminal modifier test.$mod counts" || bad "vitest terminal modifier test.$mod counts" "$(run "$R" || true)"
done

# FIX (codex pre-commit, round 28): a FACTORY modifier returns a test function
# and registers nothing until that result is called, so `test.each([1])` alone
# leaves the file with no suite — vitest fails it, and so must this.
for mod in 'each([1])' 'for([1])' 'runIf(true)' 'skipIf(false)'; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf 'import { test } from "vitest";\ntest.%s;\n' "$mod" > "$R/a.test.ts"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest factory test.$mod alone registers nothing" || bad "vitest factory test.$mod alone registers nothing" "$out"
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf 'import { test } from "vitest";\ntest.%s("x", () => {});\n' "$mod" > "$R/a.test.ts"
  run "$R" >/dev/null && ok "vitest factory test.$mod called counts" || bad "vitest factory test.$mod called counts" "$(run "$R" || true)"
done
# FIX (codex pre-commit, round 33): the documented TAGGED-TEMPLATE form. It only
# broke because deleting the template turned it into a bare factory call; the
# scan masks strings now instead of deleting them, so the shape survives.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { test } from "vitest";\ntest.each`\n  a | b\n  ${1} | ${2}\n`("adds", ({ a, b }) => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a tagged-template each counts" || bad "vitest: a tagged-template each counts" "$(run "$R" || true)"
# ...but the template alone still registers nothing
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { test } from "vitest";\ntest.each`\n  a | b\n`;\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a tagged-template each never called registers nothing" || bad "vitest: a tagged-template each never called registers nothing" "$out"

# ...multi-line each-tables are the ordinary shape and must still be found
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { test } from "vitest";\ntest.each([\n  [1],\n  [2],\n])("adds %%i", (n) => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a multi-line each-table counts" || bad "vitest: a multi-line each-table counts" "$(run "$R" || true)"

# extend hands the API to a NEW name; the suite is written against that name
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { test } from "vitest";\nconst myTest = test.extend({});\nmyTest("x", () => {});\n' > "$R/a.test.ts"
run "$R" >/dev/null && ok "vitest: a test.extend binding counts when called" || bad "vitest: a test.extend binding counts when called" "$(run "$R" || true)"
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { test } from "vitest";\nconst myTest = test.extend({});\nexport default myTest;\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a test.extend binding never called registers nothing" || bad "vitest: a test.extend binding never called registers nothing" "$out"

# a METHOD call that merely ends in .test( is not a declaration
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'import { test } from "vitest";\nexport const r = /x/;\nexport const b = r.test("x");\n' > "$R/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest: a regex .test() call is not a suite declaration" || bad "vitest: a regex .test() call is not a suite declaration" "$out"

# FIX (codex pre-commit, round 11): a repo that configures its runner's
# collection away from the defaults gets an explicit hand-off, not a guess —
# claiming "no test file found" would BLOCK a repo whose suite runs fine.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'export default { test: { include: ["**/*.check.ts"], maxWorkers: 2 } };\n' > "$R/vitest.config.ts"
printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/smoke.check.ts"
out="$(run "$R" || true)"
run "$R" >/dev/null && ok "a custom vitest include hands the check off instead of blocking" || bad "a custom vitest include hands the check off instead of blocking" "$out"
echo "$out" | grep -q "note: vitest.config.ts declares its own test collection" && ok "the hand-off says so on stderr rather than passing silently" || bad "the hand-off says so on stderr rather than passing silently" "$out"

# ...but an `include` that is NOT under a test block (optimizeDeps, say) says
# nothing about collection and must not wave the check aside
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'export default { optimizeDeps: { include: ["react"] } };\n' > "$R/vite.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a non-test include does not wave the check aside" || bad "a non-test include does not wave the check aside" "$out"

# FIX (codex pre-commit, round 15): vite.config.* sorts BEFORE vitest.config.*,
# so stopping at the first config found would miss the settings in the later one
# and reject a repo that collects fine.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'export default { plugins: [] };\n' > "$R/vite.config.ts"
printf 'export default { test: { include: ["**/*.check.ts"] } };\n' > "$R/vitest.config.ts"
printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/smoke.check.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "note: vitest.config.ts declares its own test collection" && ok "the config scan looks past a vite.config with no test block" || bad "the config scan looks past a vite.config with no test block" "$out"

# FIX (codex pre-commit, round 18): ...and past one that HAS a test block but
# only sets globals — vitest uses the dedicated config, so its include must
# still be seen.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'export default { test: { globals: true } };\n' > "$R/vite.config.ts"
printf 'export default { test: { include: ["**/*.check.ts"] } };\n' > "$R/vitest.config.ts"
printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/smoke.check.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "note: vitest.config.ts declares its own test collection" && ok "the config scan looks past a globals-only test block" || bad "the config scan looks past a globals-only test block" "$out"

# ...but globals is NOT unioned (FIX, codex pre-commit round 19): vitest gives
# the dedicated config precedence rather than merging, and globals decides
# whether a bare it(...) is bound — the accept direction, so precedence rules.
R="$(fresh)"; rm "$R/smoke.test.ts" "$R/vitest.config.ts"; printf 'it("smoke", () => {});\n' > "$R/a.test.ts"
printf 'export default { test: { globals: true, maxWorkers: 2 } };\n' > "$R/vite.config.ts"
run "$R" >/dev/null && ok "globals:true in a lone vite.config counts" || bad "globals:true in a lone vite.config counts" "$(run "$R" || true)"
printf 'export default { test: { environment: "node" } };\n' > "$R/vitest.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a dedicated vitest.config overrides vite.config's globals" || bad "a dedicated vitest.config overrides vite.config's globals" "$out"

# FIX (codex pre-commit, round 14): `exclude` and `dir` change collection just
# as much as `include` — an exclude can drop the very file this scan found.
# includeSource (FIX, codex pre-commit round 20) is the sharpest case: in-source
# tests live behind `import.meta.vitest` inside ordinary source files, so a
# perfectly valid repo has NO *.test.* filename at all.
for key in 'exclude: ["**/*.test.ts"]' 'dir: "tests"' 'includeSource: ["src/**/*.ts"]'; do
  R="$(fresh)"   # smoke.test.ts kept: under these settings vitest may not collect it
  printf 'export default { test: { %s } };\n' "$key" > "$R/vitest.config.ts"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "note: vitest.config.ts declares its own test collection" && ok "a custom test.$key hands the check off" || bad "a custom test.$key hands the check off" "$out"
done

# FIX (codex pre-commit, round 22): a JS object may QUOTE its keys, and the
# earlier design stripped string literals before looking — erasing the very key
# names it was looking for.
for cfg in 'export default { test: { "include": ["**/*.check.ts"] } };' \
           'export default { "test": { include: ["**/*.check.ts"] } };' \
           "export default { test: { 'include': ['**/*.check.ts'] } };"; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf '%s\n' "$cfg" > "$R/vitest.config.ts"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "note: vitest.config.ts declares its own test collection" && ok "a quoted collection key hands the check off: $cfg" || bad "a quoted collection key hands the check off: $cfg" "$out"
done
# ...and a quoted globals key binds the bare form
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'it("smoke", () => {});\n' > "$R/a.test.ts"
printf 'export default { test: { "globals": true, maxWorkers: 2 } };\n' > "$R/vitest.config.ts"
run "$R" >/dev/null && ok "a quoted globals key counts" || bad "a quoted globals key counts" "$(run "$R" || true)"

# FIX (codex pre-commit, round 31): only the EXPORTED object is vitest's config.
# A `test: { … }` in an unrelated object earlier in the file configures nothing.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'const metadata = { test: { include: [] } };\nexport default { plugins: [] };\n' > "$R/vitest.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a test block outside the exported config is not a config" || bad "a test block outside the exported config is not a config" "$out"
# ...and the ordinary defineConfig wrapper still reads as a literal
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { defineConfig } from "vitest/config";\nexport default defineConfig({ test: { include: ["**/*.check.ts"] } });\n' > "$R/vitest.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "note: vitest.config.ts declares its own test collection" && ok "export default defineConfig({...}) is read as a literal config" || bad "export default defineConfig({...}) is read as a literal config" "$out"
# ...and a defineConfig with NO test key must stay a literal, not read as opaque:
# unpeeled, the wrapper call would look like an identifier and hand off on
# nothing (found by break-probe — the case above passes either way).
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'import { defineConfig } from "vitest/config";\nexport default defineConfig({ plugins: [] });\n' > "$R/vitest.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a defineConfig with no test key is still a literal config" || bad "a defineConfig with no test key is still a literal config" "$out"
# ...while exporting an IDENTIFIER is the indirect case: unevaluable, hand off
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'const config = { test: { include: ["**/*.check.ts"] } };\nexport default config;\n' > "$R/vitest.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "note: vitest.config.ts declares its own test collection" && ok "exporting an identifier hands the check off rather than blocking" || bad "exporting an identifier hands the check off rather than blocking" "$out"

# FIX (codex pre-commit, round 30): only the filenames vitest ACTUALLY resolves
# count as configs. A prefix match would take `vite.config.backup` for one —
# vitest ignores that file, collects by its defaults, and the repo stays red.
for f in vite.config.backup vitest.config.txt vitest.config.ts.bak; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf 'export default { test: { include: ["**/*.check.ts"] } };\n' > "$R/$f"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "DRIFT.*no test file found" && ok "$f is not a vitest config" || bad "$f is not a vitest config" "$out"
done
# ...and every extension vitest does resolve is honoured
for f in vitest.config.mts vitest.config.cjs vite.config.js vitest.workspace.ts; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf 'export default { test: { include: ["**/*.check.ts"] } };\n' > "$R/$f"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "note: $f declares its own test collection" && ok "$f is a vitest config" || bad "$f is a vitest config" "$out"
done

# FIX (codex pre-commit, round 26): a `test` config reached through an
# identifier or a shorthand property is unevaluable — its settings live where
# nothing static can follow — so it hands off rather than having the defaults
# enforced on it.
for cfg in 'const test = { include: ["**/*.check.ts"] };
export default { test };' \
           'export default { test: myTestConfig };'; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  printf '%s\n' "$cfg" > "$R/vitest.config.ts"
  printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/smoke.check.ts"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "note: vitest.config.ts declares its own test collection" && ok "an indirect test config hands the check off" || bad "an indirect test config hands the check off" "$out"
done
# ...but a config that never mentions `test` is not indirect, it is just a config
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'export default { plugins: [], optimizeDeps: { include: ["react"] } };\n' > "$R/vite.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a config with no test property is not indirect" || bad "a config with no test property is not indirect" "$out"

# FIX (codex pre-commit, round 24): keeping the strings also meant a `test: {`
# sitting inside an ordinary string VALUE looked like a real config, handing the
# check off on a repo vitest still collects by default. The block is now found
# on a string-masked copy and sliced out of the unmasked one.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'export default { label: "test: { include: [] }" };\n' > "$R/vitest.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a test block inside a string value is not a config" || bad "a test block inside a string value is not a config" "$out"

# ...and keeping the strings means the brace count must skip them: a `{` inside
# a string value would otherwise over-extend the test block and pull an
# unrelated optimizeDeps.include into it, waving the check aside on nothing.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'export default { test: { name: "{" }, optimizeDeps: { include: ["react"] } };\n' > "$R/vite.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a brace inside a string does not over-extend the test block" || bad "a brace inside a string does not over-extend the test block" "$out"

# FIX (codex pre-commit, round 12): ...and neither does one that merely FOLLOWS
# an empty test block. Searching everything after `test: {}` would find the
# unrelated key further down the file; the search is brace-scoped to the block.
R="$(fresh)"; rm "$R/smoke.test.ts"
printf 'export default { test: {}, optimizeDeps: { include: ["react"] } };\n' > "$R/vite.config.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "an include after an empty test block does not wave the check aside" || bad "an include after an empty test block does not wave the check aside" "$out"

# same hand-off on python, driven by pytest's own config keys
printf '[tool.pytest.ini_options]\npython_files = ["check_*.py"]\n' > "$PYR/pyproject.toml"
rm "$PYR/test_smoke.py"
run "$PYR" >/dev/null && ok "a custom pytest python_files hands the check off" || bad "a custom pytest python_files hands the check off" "$(run "$PYR" || true)"
# ...and a pyproject with no collection keys does not
printf '[tool.ruff]\nline-length = 100\n' > "$PYR/pyproject.toml"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a pyproject without collection keys does not wave the check aside" || bad "a pyproject without collection keys does not wave the check aside" "$out"

# FIX (codex pre-commit, round 15): the key must be in the file's OWN pytest
# section and not commented out — otherwise the hand-off becomes a bypass.
printf '[tool.ruff]\npython_files = ["check_*.py"]\n' > "$PYR/pyproject.toml"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a collection key in an unrelated section does not wave the check aside" || bad "a collection key in an unrelated section does not wave the check aside" "$out"
printf '[tool.pytest.ini_options]\n# python_files = ["check_*.py"]\n' > "$PYR/pyproject.toml"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a COMMENTED collection key does not wave the check aside" || bad "a COMMENTED collection key does not wave the check aside" "$out"
# ...and pytest.ini's own section name is honoured
printf '[pytest]\ntestpaths = suites\n' > "$PYR/pytest.ini"
run "$PYR" >/dev/null && ok "pytest.ini [pytest] testpaths hands the check off" || bad "pytest.ini [pytest] testpaths hands the check off" "$(run "$PYR" || true)"
# FIX (codex pre-commit, round 16): norecursedirs can hide the very directory
# the scan found a test in, so it changes collection just as much.
printf '[pytest]\nnorecursedirs = tests\n' > "$PYR/pytest.ini"
run "$PYR" >/dev/null && ok "pytest.ini norecursedirs hands the check off" || bad "pytest.ini norecursedirs hands the check off" "$(run "$PYR" || true)"
# FIX (codex pre-commit, round 23): addopts can carry --ignore/--deselect/-k/-m,
# each of which can reduce collection to nothing while a matching file sits
# right there. Treated conservatively: any addopts hands off.
printf '[pytest]\naddopts = --ignore=tests\n' > "$PYR/pytest.ini"
run "$PYR" >/dev/null && ok "pytest addopts hands the check off" || bad "pytest addopts hands the check off" "$(run "$PYR" || true)"
rm "$PYR/pytest.ini"

# FIX (codex pre-commit, round 22): pytest's INI parser takes `:` as a delimiter
# too, and TOML permits a quoted key — miss either and a real override reads as
# absent, so the gate enforces defaults on a repo that legitimately moved.
printf '[pytest]\npython_files: check_*.py\n' > "$PYR/pytest.ini"
run "$PYR" >/dev/null && ok "a colon-delimited pytest key hands the check off" || bad "a colon-delimited pytest key hands the check off" "$(run "$PYR" || true)"
rm "$PYR/pytest.ini"
printf '[tool.pytest.ini_options]\n"python_files" = ["check_*.py"]\n' > "$PYR/pyproject.toml"
run "$PYR" >/dev/null && ok "a quoted TOML pytest key hands the check off" || bad "a quoted TOML pytest key hands the check off" "$(run "$PYR" || true)"

rm "$PYR/pyproject.toml"; printf 'def test_smoke():\n    assert True\n' > "$PYR/test_smoke.py"

# a test file in an excluded directory must not satisfy the gate. .quality-kit-src
# is the load-bearing one: quality.yml clones the kit INSIDE the repo before this
# gate runs, and v0.4.1 exists because that directory kept getting scanned.
for d in node_modules dist .quality-kit-src; do
  R="$(fresh)"; rm "$R/smoke.test.ts"
  mkdir -p "$R/$d"; printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/$d/a.test.ts"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "DRIFT.*no test file found" && ok "a test file only in $d does not satisfy the gate" || bad "a test file only in $d does not satisfy the gate" "$out"
done

# python's validate chain has the same property — pytest exits 5 on an empty
# collection and make propagates it — so the gate applies there, with pytest's
# own collection rules (test_*.py / *_test.py) rather than vitest's.
rm "$PYR/test_smoke.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found.*pytest" && ok "python repo with no test file caught" || bad "python repo with no test file caught" "$out"
printf 'def smoke():\n    return True\n' > "$PYR/smoke.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "pytest does not collect smoke.py — not a test file" || bad "pytest does not collect smoke.py — not a test file" "$out"
rm "$PYR/smoke.py"; printf 'def test_x():\n    assert True\n' > "$PYR/foo_test.py"
run "$PYR" >/dev/null && ok "pytest collects foo_test.py — counts as a test file" || bad "pytest collects foo_test.py — counts as a test file" "$(run "$PYR" || true)"

# FIX (codex pre-commit): on pytest the FILENAME is not enough. pytest imports a
# matching module and still reports "no tests ran" (exit 5) when it declares no
# test item — the exact day-one failure this gate exists to catch — so a helper
# named test_helpers.py must not satisfy it. (Vitest is not the same case: it
# collects a matching file and fails it by name, so the ts arm stops at the
# filename; the ts fixtures deliberately carry no test call.)
rm "$PYR/foo_test.py"; printf 'HELPERS = 1\n\n\ndef make_fixture():\n    return HELPERS\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "pytest: a matching filename with no test item does not satisfy the gate" || bad "pytest: a matching filename with no test item does not satisfy the gate" "$out"
printf 'class TestThing:\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "pytest collects a class Test* — counts as a test file" || bad "pytest collects a class Test* — counts as a test file" "$(run "$PYR" || true)"

# FIX (codex pre-commit, round 2): a Test* CLASS is not by itself a collectable
# item — pytest still needs a test* method inside it, so `class TestHelpers: pass`
# collects zero and exits 5. Matching python_functions (which finds the indented
# method too) is both simpler and correct; a separate python_classes branch would
# pass this fixture.
printf 'class TestHelpers:\n    pass\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "pytest: a Test* class with no test method does not satisfy the gate" || bad "pytest: a Test* class with no test method does not satisfy the gate" "$out"

# FIX (codex pre-commit, round 3): ...and the mirror case — a test* method on a
# plain (non-Test*) class is not collected either. Only the ast knows the
# difference; any regex over the file text gets one of these two wrong.
printf 'class Helpers:\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "pytest: a test method on a non-Test class does not satisfy the gate" || bad "pytest: a test method on a non-Test class does not satisfy the gate" "$out"

# a nested def test_x inside a top-level function is not an item either
printf 'def helper():\n    def test_x():\n        assert True\n    return test_x\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "pytest: a nested test function does not satisfy the gate" || bad "pytest: a nested test function does not satisfy the gate" "$out"

# a top-level async test IS an item (pytest plugins collect it; pytest's own
# collector matches the name either way)
printf 'async def test_x():\n    assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "pytest collects a top-level async test" || bad "pytest collects a top-level async test" "$(run "$PYR" || true)"

# FIX (codex pre-commit, round 4): pytest's unittest integration collects ANY
# unittest.TestCase subclass in a collected module — python_classes does not
# govern it — so a `class SmokeTest(unittest.TestCase)` must not be reported as
# drift just because its name does not start with Test.
printf 'import unittest\n\n\nclass SmokeTest(unittest.TestCase):\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "pytest collects a unittest.TestCase subclass named Smoke*" || bad "pytest collects a unittest.TestCase subclass named Smoke*" "$(run "$PYR" || true)"
printf 'from unittest import TestCase\n\n\nclass SmokeTest(TestCase):\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "pytest collects a bare-imported TestCase subclass" || bad "pytest collects a bare-imported TestCase subclass" "$(run "$PYR" || true)"
# ...but the item requirement still holds: a TestCase subclass with no test method
printf 'import unittest\n\n\nclass SmokeTest(unittest.TestCase):\n    pass\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a TestCase subclass with no test method does not satisfy the gate" || bad "a TestCase subclass with no test method does not satisfy the gate" "$out"

# FIX (codex pre-commit, round 5): pytest REFUSES to collect a Test* class that
# defines a constructor — it warns and collects nothing — so such a class is not
# evidence of a test, however many test_* methods it carries.
for ctor in __init__ __new__; do
  printf 'class TestSmoke:\n    def %s(self):\n        pass\n\n    def test_x(self):\n        assert True\n' "$ctor" > "$PYR/test_helpers.py"
  out="$(run "$PYR" || true)"
  echo "$out" | grep -q "DRIFT.*no test file found" && ok "a Test* class with a $ctor does not satisfy the gate" || bad "a Test* class with a $ctor does not satisfy the gate" "$out"
done
# ...but the constructor exclusion does NOT apply to unittest.TestCase subclasses:
# TestCase defines its own __init__ and pytest collects them anyway
printf 'import unittest\n\n\nclass TestSmoke(unittest.TestCase):\n    def __init__(self, *a):\n        super().__init__(*a)\n\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "the constructor exclusion does not apply to TestCase subclasses" || bad "the constructor exclusion does not apply to TestCase subclasses" "$(run "$PYR" || true)"

# FIX (codex pre-commit, round 6): pytest follows inheritance — a class whose
# TestCase base is itself declared in the same module is still collected, so
# recognising only a DIRECT TestCase base would report drift on a valid suite.
printf 'import unittest\n\n\nclass Base(unittest.TestCase):\n    pass\n\n\nclass Smoke(Base):\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "pytest collects an indirect TestCase subclass" || bad "pytest collects an indirect TestCase subclass" "$(run "$PYR" || true)"
# ...but an unrelated same-module base chain is still not collectable
printf 'class Base:\n    pass\n\n\nclass Smoke(Base):\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a non-TestCase base chain does not satisfy the gate" || bad "a non-TestCase base chain does not satisfy the gate" "$out"

# FIX (codex pre-commit, round 7): pytest collects an INHERITED test_* method,
# and equally refuses a class whose __init__ is inherited — so neither question
# may stop at the class's own body.
printf 'class Base:\n    def test_x(self):\n        assert True\n\n\nclass TestSmoke(Base):\n    pass\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "pytest collects a test method inherited from a same-module base" || bad "pytest collects a test method inherited from a same-module base" "$(run "$PYR" || true)"
printf 'class Base:\n    def __init__(self):\n        pass\n\n\nclass TestSmoke(Base):\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a Test* class with an INHERITED constructor does not satisfy the gate" || bad "a Test* class with an INHERITED constructor does not satisfy the gate" "$out"

# FIX (codex pre-commit, round 9): "TestCase" is resolved from the module's own
# imports, not guessed from a name suffix — a local class merely NAMED
# FauxTestCase is not a unittest.TestCase and pytest collects nothing from it.
printf 'class FauxTestCase:\n    def test_x(self):\n        assert True\n\n\nclass Smoke(FauxTestCase):\n    pass\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a class merely NAMED *TestCase is not a unittest base" || bad "a class merely NAMED *TestCase is not a unittest base" "$out"
# ...and an aliased unittest import still resolves
printf 'from unittest import TestCase as TC\n\n\nclass Smoke(TC):\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "an aliased unittest.TestCase import still resolves" || bad "an aliased unittest.TestCase import still resolves" "$(run "$PYR" || true)"
printf 'import unittest as ut\n\n\nclass Smoke(ut.TestCase):\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "an aliased unittest module import still resolves" || bad "an aliased unittest module import still resolves" "$(run "$PYR" || true)"

# FIX (codex pre-commit, round 29): a FIXTURE named test_* is still a fixture —
# pytest excludes it from collection, so it cannot be the repo's only test.
printf 'import pytest\n\n\n@pytest.fixture\ndef test_client():\n    return 1\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a @pytest.fixture named test_* is not a test item" || bad "a @pytest.fixture named test_* is not a test item" "$out"
printf 'from pytest import fixture\n\n\n@fixture()\ndef test_client():\n    return 1\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a bare @fixture() named test_* is not a test item" || bad "a bare @fixture() named test_* is not a test item" "$out"
# ...but an ordinary decorator does not disqualify a real test
printf 'import pytest\n\n\n@pytest.mark.parametrize("x", [1])\ndef test_x(x):\n    assert x\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "a @pytest.mark decorator does not disqualify a test" || bad "a @pytest.mark decorator does not disqualify a test" "$(run "$PYR" || true)"

# FIX (codex pre-commit, round 29): a function-level `__test__ = False` disables
# that one item, and pytest reads the attribute at collection time.
printf 'def test_x():\n    assert True\n\n\ntest_x.__test__ = False\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a function opted out with test_x.__test__ = False is not an item" || bad "a function opted out with test_x.__test__ = False is not an item" "$out"
printf 'class TestSmoke:\n    def test_x(self):\n        assert True\n\n\nTestSmoke.__test__ = False\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a class opted out by attribute is not an item" || bad "a class opted out by attribute is not an item" "$out"
# FIX (codex pre-commit, round 32): the opt-out can sit in the CLASS body and
# disable that class's only method.
printf 'class TestSmoke:\n    def test_x(self):\n        assert True\n\n    test_x.__test__ = False\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a method opted out inside the class body is not an item" || bad "a method opted out inside the class body is not an item" "$out"
# ...and __test__ = True by attribute still collects
printf 'def test_x():\n    assert True\n\n\ntest_x.__test__ = True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "an attribute __test__ = True still collects" || bad "an attribute __test__ = True still collects" "$(run "$PYR" || true)"

# FIX (codex pre-commit, round 25): a base IMPORTED from another module may
# carry the test methods. Nothing static can see them, so "cannot tell" must not
# read as "no tests" — that would block a valid suite.
# FIX (codex pre-commit, round 27): and it must not count as evidence either —
# `Base` may declare nothing. Neither answer is knowable, so it hands OFF: the
# run is clean, and the note names the file.
printf 'from helpers import Base\n\n\nclass TestSmoke(Base):\n    pass\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
run "$PYR" >/dev/null && ok "a Test* class over an imported base does not block" || bad "a Test* class over an imported base does not block" "$out"
echo "$out" | grep -q "note: test_helpers.py declares a test class over a base imported" && ok "...and hands off by name rather than counting as a suite" || bad "...and hands off by name rather than counting as a suite" "$out"
# ...but a base this module CAN see is judged on its real contents
printf 'class Base:\n    pass\n\n\nclass TestSmoke(Base):\n    pass\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a Test* class over an empty same-module base does not count" || bad "a Test* class over an empty same-module base does not count" "$out"
# ...and an imported base does not rescue a class pytest would not collect anyway
printf 'from helpers import Base\n\n\nclass Smoke(Base):\n    pass\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "an imported base does not make a non-Test* class collectable" || bad "an imported base does not make a non-Test* class collectable" "$out"

# FIX (codex pre-commit, round 19): `__test__ = False` is pytest's own opt-out —
# it collects nothing from that module or class, however many test_* names it
# carries, so such a file is not proof of a suite.
printf '__test__ = False\n\n\ndef test_x():\n    assert True\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a module opted out with __test__ = False is not a test file" || bad "a module opted out with __test__ = False is not a test file" "$out"
printf 'class TestSmoke:\n    __test__ = False\n\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a class opted out with __test__ = False is not a test item" || bad "a class opted out with __test__ = False is not a test item" "$out"
# ...and __test__ = True (or absent) still collects
printf '__test__ = True\n\n\ndef test_x():\n    assert True\n' > "$PYR/test_helpers.py"
run "$PYR" >/dev/null && ok "__test__ = True still collects" || bad "__test__ = True still collects" "$(run "$PYR" || true)"

# FIX (codex pre-commit, round 18): unittest.TestCase reached through a dotted
# module path, in every standard import form. Each of these is collected by
# pytest, so reporting drift on one would block a valid suite.
while IFS='|' read -r head base; do
  [ -n "$head" ] || continue
  printf '%s\n\n\nclass Smoke(%s):\n    def test_x(self):\n        assert True\n' "$head" "$base" > "$PYR/test_helpers.py"
  run "$PYR" >/dev/null && ok "unittest base form: $head -> $base" || bad "unittest base form: $head -> $base" "$(run "$PYR" || true)"
done <<'ROWS'
import unittest.case|unittest.case.TestCase
from unittest import case|case.TestCase
import unittest.case as uc|uc.TestCase
from unittest import case as c|c.TestCase
import unittest as ut|ut.case.TestCase
from unittest.case import TestCase|TestCase
ROWS
# ...and a dotted base that has nothing to do with unittest is still not one
printf 'import helpers\n\n\nclass Smoke(helpers.TestCase):\n    def test_x(self):\n        assert True\n' > "$PYR/test_helpers.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "a dotted non-unittest TestCase base is not a unittest base" || bad "a dotted non-unittest TestCase base is not a unittest base" "$out"

# FIX (codex pre-commit, round 6): {arch} is also in pytest's norecursedirs
rm "$PYR/test_helpers.py"; mkdir -p "$PYR/{arch}"
printf 'def test_smoke():\n    assert True\n' > "$PYR/{arch}/test_smoke.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "pytest does not recurse into {arch} — does not satisfy the gate" || bad "pytest does not recurse into {arch} — does not satisfy the gate" "$out"
rm -rf "$PYR/{arch}"

# FIX (codex pre-commit, round 4): `*.egg` is a GLOB in pytest's norecursedirs,
# so it cannot be a literal in the skip set — a repo whose only match sits under
# vendor.egg/ really does collect nothing.
mkdir -p "$PYR/vendor.egg"
printf 'def test_smoke():\n    assert True\n' > "$PYR/vendor.egg/test_smoke.py"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "pytest does not recurse into *.egg — does not satisfy the gate" || bad "pytest does not recurse into *.egg — does not satisfy the gate" "$out"
rm -rf "$PYR/vendor.egg"

# ...and .egg is a pytest rule only: vitest happily collects under vendor.egg/
R="$(fresh)"; rm "$R/smoke.test.ts"; mkdir -p "$R/vendor.egg"; printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/vendor.egg/a.test.ts"
run "$R" >/dev/null && ok "the *.egg exclusion does not leak onto the ts profile" || bad "the *.egg exclusion does not leak onto the ts profile" "$(run "$R" || true)"

# FIX (codex pre-commit, round 3): the repo is untrusted input to this gate. A
# committed symlink named test_helpers.py pointing at /dev/zero must not be read
# — following it would hang the gate or exhaust its memory. `timeout` is the
# assertion here: a regression hangs rather than fails.
ln -s /dev/zero "$PYR/test_helpers.py"
out="$(timeout 30 env KIT_DIR="$KITROOT" bash "$CD" "$PYR" 2>&1 || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "pytest: a symlink to a special file is not read and does not satisfy the gate" || bad "pytest: a symlink to a special file is not read and does not satisfy the gate" "$out"
rm "$PYR/test_helpers.py"

# FIX (codex pre-commit): `cypress` is one of VITEST's default exclusions, not
# one of pytest's norecursedirs — unioning the two lists would reject a python
# repo whose cypress/test_smoke.py pytest really does collect.
mkdir -p "$PYR/cypress"
printf 'def test_smoke():\n    assert True\n' > "$PYR/cypress/test_smoke.py"
run "$PYR" >/dev/null && ok "python scan does not import vitest's cypress exclusion" || bad "python scan does not import vitest's cypress exclusion" "$(run "$PYR" || true)"
rm -rf "$PYR/cypress"

# ...while a ts repo keeps it: cypress IS a vitest default exclusion
R="$(fresh)"; rm "$R/smoke.test.ts"; mkdir -p "$R/cypress"; printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/cypress/a.test.ts"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest excludes cypress on the ts profile" || bad "vitest excludes cypress on the ts profile" "$out"

# FIX (codex pre-commit, round 2): vitest's default exclude has a FILE-level arm
# too — **/{karma,rollup,webpack,…}.config.* — so a candidate excluded by name
# must not satisfy the gate however well it matches the include.
for f in webpack.config.test.ts vitest.config.spec.ts prettier.config.test.mts; do
  R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/$f"
  out="$(run "$R" || true)"
  echo "$out" | grep -q "DRIFT.*no test file found" && ok "vitest excludes $f by name — does not satisfy the gate" || bad "vitest excludes $f by name — does not satisfy the gate" "$out"
done
# ...but only that exact prefix set: my.config.test.ts is NOT excluded
R="$(fresh)"; rm "$R/smoke.test.ts"; printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/my.config.test.ts"
run "$R" >/dev/null && ok "a non-listed *.config.test.ts is still collected" || bad "a non-listed *.config.test.ts is still collected" "$(run "$R" || true)"

# ...and build/ is a pytest norecursedirs entry but NOT a vitest exclusion
R="$(fresh)"; rm "$R/smoke.test.ts"; mkdir -p "$R/build"; printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > "$R/build/a.test.ts"
run "$R" >/dev/null && ok "vitest does not exclude build/ on the ts profile" || bad "vitest does not exclude build/ on the ts profile" "$(run "$R" || true)"

printf 'def test_smoke():\n    assert True\n' > "$PYR/test_smoke.py"

# --- overrides schema (static, no toolchain needed) ---
# helper: mutate a fresh fixture's .quality-kit.json, then run drift
qk_mut() { python3 -c "
import json,sys; p=sys.argv[1]; d=json.load(open(p)); exec(sys.argv[2]); json.dump(d,open(p,'w'))" "$1/.quality-kit.json" "$2"; }

R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['permanent']={'x/y':{'level':'off','why':''}}"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*why" && ok "empty why rejected" || bad "empty why rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['permanent']={'x/y':{'level':'off','why':'ok'}}; d['ruleOverrides']['burnDown']={'x/y':3}"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*both" && ok "rule in both sections rejected" || bad "rule in both sections rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['permanent']={'x/y':{'level':'error','why':'ok'}}"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*level" && ok "bad permanent level rejected" || bad "bad permanent level rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['burnDown']={'x/y':0}"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*positive" && ok "zero burnDown count rejected" || bad "zero burnDown count rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['burnDown']={'x/y':'many'}"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*positive" && ok "non-int burnDown count rejected" || bad "non-int burnDown count rejected" "$out"

# bool is an int subclass in python — {"rule": true} must not sail through as count 1
R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['burnDown']={'x/y':True}"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*positive" && ok "bool burnDown count rejected" || bad "bool burnDown count rejected (bool must not pass as count 1)" "$out"

R="$(fresh)"; qk_mut "$R" "d['ignoreOverrides']=[{'glob':'x'}]"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*ignoreOverrides" && ok "non-string ignoreOverrides rejected" || bad "non-string ignoreOverrides rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']='nope'"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*ruleOverrides" && ok "malformed ruleOverrides rejected" || bad "malformed ruleOverrides rejected" "$out"

# burnDown/permanent must each be an object, or the per-rule loops below would
# AttributeError on .items() instead of naming a remedy
R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']={'burnDown':'oops','permanent':{}}"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*must both be objects" && ok "non-object burnDown container rejected" || bad "non-object burnDown container rejected (would crash instead of naming a remedy)" "$out"

# a permanent[rule] entry that isn't an object would crash spec.get(...) below
R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['permanent']={'x/y':'off'}"
out="$(run "$R" || true)"
echo "$out" | grep -q "DRIFT.*must be an object with level and why" && ok "non-object permanent entry rejected" || bad "non-object permanent entry rejected (would crash instead of naming a remedy)" "$out"

# an ignore glob silences every rule on its path and hides it from the burn-down
# count, so it owes a why like a permanent rule-off does (ignoreOverridesWhy)
R="$(fresh)"; qk_mut "$R" "d['ignoreOverrides']=['src/generated/**']"
out="$(run "$R" || true)"
echo "$out" | grep -qF "DRIFT: ignoreOverrides[src/generated/**] needs a non-empty why" && ok "ignoreOverrides glob without a why rejected" || bad "ignoreOverrides glob without a why rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ignoreOverrides']=['src/generated/**']; d['ignoreOverridesWhy']={'src/generated/**':'  '}"
out="$(run "$R" || true)"
echo "$out" | grep -qF "DRIFT: ignoreOverrides[src/generated/**] needs a non-empty why" && ok "blank ignoreOverrides why rejected" || bad "blank ignoreOverrides why rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ignoreOverrides']=['src/generated/**']; d['ignoreOverridesWhy']=['codegen output']"
out="$(run "$R" || true)"
echo "$out" | grep -qF "DRIFT: ignoreOverridesWhy must be an object" && ok "non-object ignoreOverridesWhy rejected" || bad "non-object ignoreOverridesWhy rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ignoreOverridesWhy']={'vendor/**':'third-party code'}"
out="$(run "$R" || true)"
echo "$out" | grep -qF "DRIFT: ignoreOverridesWhy[vendor/**] justifies a glob that is not in ignoreOverrides" && ok "stale ignoreOverridesWhy entry rejected" || bad "stale ignoreOverridesWhy entry rejected" "$out"

R="$(fresh)"; qk_mut "$R" "d['ignoreOverrides']=['src/generated/**']; d['ignoreOverridesWhy']={'src/generated/**':'codegen output, regenerated on build'}"
run "$R" >/dev/null && ok "ignoreOverrides glob with a why stays clean" || bad "ignoreOverrides glob with a why stays clean" "$(run "$R" || true)"

# a well-formed override set is clean
R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['permanent']={'import/no-default-export':{'level':'off','why':'Next.js pages require default exports'}}; d['ignoreOverrides']=['src/generated/**']; d['ignoreOverridesWhy']={'src/generated/**':'codegen output, regenerated on build'}"
run "$R" >/dev/null && ok "valid overrides stay clean" || bad "valid overrides stay clean" "$(run "$R" || true)"

# warn IS renderable on a ts profile (oxlint has a warn severity) — only the
# python profile (ruff, no warn severity) must reject it; prove the positive
# direction, not just the python-side rejection below
R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['permanent']={'some/rule':{'level':'warn','why':'staged rollout'}}"
run "$R" >/dev/null && ok "warn level stays clean on ts profile" || bad "warn level stays clean on ts profile" "$(run "$R" || true)"

# python profile: warn is unrenderable in ruff, so it must be rejected there
python3 -c "
import json; p='$PYR/.quality-kit.json'; d=json.load(open(p))
d['ruleOverrides']={'burnDown':{},'permanent':{'F401':{'level':'warn','why':'staged'}}}
json.dump(d,open(p,'w'))"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*warn" && ok "python profile rejects warn level" || bad "python profile rejects warn level" "$out"
python3 -c "
import json; p='$PYR/.quality-kit.json'; d=json.load(open(p))
d['ruleOverrides']={'burnDown':{},'permanent':{}}; json.dump(d,open(p,'w'))"

# a hand-edited rendered ruff.toml must be caught (the rendered file is as
# byte-owned as a copied one — the declaration site is .quality-kit.json)
printf '\nextend-ignore = ["F401"]\n' >> "$PYR/ruff.toml"
out="$(run "$PYR" || true)"
echo "$out" | grep -q "DRIFT.*ruff.toml" && ok "hand-edited ruff.toml caught" || bad "hand-edited ruff.toml caught" "$out"
bash "$DIR/render-ruff.sh" "$PYR" > "$PYR/ruff.toml"

# --- #105: bounded test parallelism, no secrets in argv, ruleOverrides.drift ---
VMW=quality-kit/vitest-max-workers VSW=quality-kit/vitest-script-workers
XW=quality-kit/pytest-xdist-workers NSA=quality-kit/no-secret-argv
fresh_py() { # stamped python-profile fixture with one collected test
  local r; r="$(mktemp -d)"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf 'def test_smoke():\n    assert True\n' > test_smoke.py \
    && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init)
  stamp_quiet "$r" python
  echo "$r"
}
# gate <repo> — sets rc, errout (stderr alone) and out (stdout + stderr)
gate() { local e; e="$(mktemp)"; rc=0
  out="$(KIT_DIR="$KITROOT" bash "$CD" "$1" 2>"$e")" || rc=$?
  errout="$(cat "$e")"; rm -f "$e"; out="$out
$errout"; }
# drift_has <out> <needle>... — some DRIFT: line contains every needle
drift_has() { local l; l="$(echo "$1" | grep '^DRIFT:' || true)"; shift
  for n in "$@"; do l="$(echo "$l" | grep -F -- "$n" || true)"; done; [ -n "$l" ]; }
no_line() { ! echo "$out" | grep -qF -- "$1"; }
chk() { local n="$1"; shift; if "$@"; then ok "$n"; else bad "$n" "rc=$rc $out"; fi; }
add_scripts() { python3 -c "
import json,sys; p=sys.argv[1]; d=json.load(open(p)); d['scripts'].update(json.loads(sys.argv[2])); json.dump(d,open(p,'w'))" "$1/package.json" "$2"; }

R="$(fresh_node)"
printf 'export default { test: { globals: false } };\n' > "$R/vitest.config.ts"; gate "$R"
chk "#105 unbounded vitest.config.ts fails" [ "$rc" != 0 ]
chk "#105 unbounded vitest.config.ts names the rule and maxWorkers: 2" drift_has "$out" "$VMW" "maxWorkers: 2"
printf 'export default { test: { globals: false, maxWorkers: 2 } };\n' > "$R/vitest.config.ts"; gate "$R"
chk "#105 adding maxWorkers: 2 passes" [ "$rc" = 0 ]
chk "#105 adding maxWorkers: 2 leaves no vitest-max-workers line" no_line "$VMW"

R="$(fresh)"
printf 'import { defineConfig } from "vitest/config";\nexport default defineConfig({ test: { maxWorkers: 1 } });\n' > "$R/vitest.config.ts"; gate "$R"
chk "#105 defineConfig with maxWorkers 1 passes (nextjs)" [ "$rc" = 0 ]
chk "#105 defineConfig with maxWorkers 1 leaves no vitest-max-workers line" no_line "$VMW"

R="$(fresh_node)"; printf 'export default { test: { fileParallelism: false } };\n' > "$R/vitest.config.ts"; gate "$R"
chk "#105 fileParallelism false passes" [ "$rc" = 0 ]
chk "#105 fileParallelism false leaves no vitest-max-workers line" no_line "$VMW"

R="$(fresh_node)"; rm "$R/vitest.config.ts"; gate "$R"
chk "#105 no vitest or vite config fails" [ "$rc" != 0 ]
chk "#105 no vitest or vite config names the rule and maxWorkers: 2" drift_has "$out" "$VMW" "maxWorkers: 2"

for cfg in 'export default { test: { maxWorkers: 4 } };' 'export default { test: { maxWorkers: "50%" } };' \
           'export default { test: { // maxWorkers: 2
 globals: false } };' \
           'export default { test: { poolOptions: { threads: { maxThreads: 2 } } } };'; do
  R="$(fresh_node)"; printf '%s\n' "$cfg" > "$R/vitest.config.ts"; gate "$R"
  chk "#105 unbounded config fails: $cfg" [ "$rc" != 0 ]
  chk "#105 unbounded config is a vitest-max-workers DRIFT: $cfg" drift_has "$out" "$VMW"
done

R="$(fresh_node)"
printf 'export default { test: { maxWorkers: 2 } };\n' > "$R/vite.config.ts"
printf 'export default { test: { globals: false } };\n' > "$R/vitest.config.ts"; gate "$R"
chk "#105 a dedicated vitest config takes precedence over vite config" [ "$rc" != 0 ]
chk "#105 the unbounded dedicated config is the DRIFT" drift_has "$out" "$VMW"

R="$(fresh_node)"; rm "$R/vitest.config.ts"
printf 'export default { test: { maxWorkers: 2 } };\n' > "$R/vite.config.ts"; gate "$R"
chk "#105 vite.config.ts alone with a bound passes" [ "$rc" = 0 ]
chk "#105 vite.config.ts alone with a bound leaves no vitest-max-workers line" no_line "$VMW"

R="$(fresh_node)"; printf 'const test = { maxWorkers: 2 };\nexport default { test };\n' > "$R/vitest.config.ts"; gate "$R"
chk "#105 unevaluable test settings hand off: exit 0" [ "$rc" = 0 ]
chk "#105 unevaluable test settings hand off: a note: line names the rule" \
  bash -c 'echo "$1" | grep "^note:" | grep -qF -- "$2"' _ "$errout" "$VMW"
chk "#105 unevaluable test settings hand off: no vitest-max-workers DRIFT" eval '! drift_has "$out" "$VMW"'

P="$(fresh_py)"; gate "$P"
chk "#105 python profile is not subject to the Vitest rule" [ "$rc" = 0 ]
chk "#105 python profile prints no vitest-max-workers line" no_line "$VMW"

R="$(fresh_node)"; add_scripts "$R" '{"test:all": "vitest run --maxWorkers=100%"}'; gate "$R"
chk "#105 percentage workers in a script fails" [ "$rc" != 0 ]
chk "#105 percentage workers in a script names the rule and the script" drift_has "$out" "$VSW" "test:all"
R="$(fresh_node)"; add_scripts "$R" '{"t1": "vitest run --maxWorkers 8", "t2": "vitest --max-workers=4"}'; gate "$R"
chk "#105 space-separated and kebab-case raises fail" [ "$rc" != 0 ]
chk "#105 a space-separated raise names t1" drift_has "$out" "$VSW" "t1"
chk "#105 a kebab-case raise names t2" drift_has "$out" "$VSW" "t2"
R="$(fresh_node)"
add_scripts "$R" '{"t1": "vitest run --maxWorkers=2", "t2": "vitest run --maxWorkers 1", "t3": "vitest run --no-file-parallelism"}'; gate "$R"
chk "#105 bounded or serial script flags pass" [ "$rc" = 0 ]
chk "#105 bounded or serial script flags leave no vitest-script-workers line" no_line "$VSW"

P="$(fresh_py)"; printf '[tool.pytest.ini_options]\naddopts = "-n auto"\n' > "$P/pyproject.toml"; gate "$P"
chk "#105 pyproject addopts -n auto fails" [ "$rc" != 0 ]
chk "#105 pyproject addopts -n auto names the rule, the file and -n 2" drift_has "$out" "$XW" pyproject.toml "-n 2"
printf '[tool.pytest.ini_options]\naddopts = ["-n", "auto"]\n' > "$P/pyproject.toml"; gate "$P"
chk "#105 pyproject list-form addopts fails" [ "$rc" != 0 ]
chk "#105 pyproject list-form addopts is a pytest-xdist-workers DRIFT" drift_has "$out" "$XW"
rm "$P/pyproject.toml"; printf '[pytest]\naddopts = -n 8\n' > "$P/pytest.ini"; gate "$P"
chk "#105 pytest.ini -n 8 fails" [ "$rc" != 0 ]
chk "#105 pytest.ini -n 8 names the rule and pytest.ini" drift_has "$out" "$XW" pytest.ini
rm "$P/pytest.ini"; printf 'test-par: ; pytest -n 4 --dist loadgroup\n' >> "$P/Makefile"; gate "$P"
chk "#105 Makefile recipe -n 4 fails" [ "$rc" != 0 ]
chk "#105 Makefile recipe -n 4 names the rule and Makefile" drift_has "$out" "$XW" Makefile
P="$(fresh_py)"; printf 'test-par:\n\tpytest \\\n\t\t-n 8\n' >> "$P/Makefile"; gate "$P"
chk "#105 backslash-continued Makefile recipe -n 8 fails" [ "$rc" != 0 ]
chk "#105 backslash-continued Makefile recipe -n 8 names the rule and Makefile" drift_has "$out" "$XW" Makefile
P="$(fresh_py)"; printf 'test-log: ; pytest -q 2>&1 | tail -n 50\n' >> "$P/Makefile"; gate "$P"
chk "#105 -n in a command piped after pytest passes" [ "$rc" = 0 ]
chk "#105 -n in a command piped after pytest leaves no pytest-xdist-workers line" no_line "$XW"
P="$(fresh_py)"; printf 'test-par: ; pytest -q 2>&1 -n 8\n' >> "$P/Makefile"; gate "$P"
chk "#105 -n after a 2>&1 redirect still fails" [ "$rc" != 0 ]
P="$(fresh_py)"; printf 'test-all: ; pytest tests/unit && pytest -n auto tests/integration\n' >> "$P/Makefile"; gate "$P"
chk "#105 a second pytest on the line with -n auto fails" [ "$rc" != 0 ]
P="$(fresh_py)"; printf 'pytest-fast: ; pytest -n auto\n' >> "$P/Makefile"; gate "$P"
chk "#105 a pytest- target name does not hide its -n auto" [ "$rc" != 0 ]
P="$(fresh_py)"; printf '# pytest -n auto was too slow\n' >> "$P/Makefile"; gate "$P"
chk "#105 a Makefile comment naming -n auto passes" [ "$rc" = 0 ]

P="$(fresh_py)"; printf '[tool.pytest.ini_options]\naddopts = "-n 2"\n' > "$P/pyproject.toml"
printf 'test-par: ; pytest --numprocesses=1\n' >> "$P/Makefile"; gate "$P"
chk "#105 bounded xdist passes" [ "$rc" = 0 ]
chk "#105 bounded xdist leaves no pytest-xdist-workers line" no_line "$XW"
printf '[tool.other]\naddopts = "-n auto"\n' > "$P/pyproject.toml"; gate "$P"
chk "#105 -n outside the pytest section is ignored" [ "$rc" = 0 ]
chk "#105 -n outside the pytest section leaves no pytest-xdist-workers line" no_line "$XW"

R="$(fresh_node)"; add_scripts "$R" '{"deploy": "vercel deploy --prod --token abc123secret"}'; gate "$R"
chk "#105 vercel --token in a script fails" [ "$rc" != 0 ]
chk "#105 vercel --token names the rule, the script and the environment-variable advice" \
  drift_has "$out" "$NSA" deploy "environment variable"
chk "#105 vercel --token does not leak the value" no_line abc123secret

P="$(fresh_py)"; printf 'login: ; tool login --password=hunter2\n' >> "$P/Makefile"; gate "$P"
chk "#105 --password= in the Makefile fails" [ "$rc" != 0 ]
chk "#105 --password= in the Makefile names the rule and Makefile" drift_has "$out" "$NSA" Makefile
chk "#105 --password= in the Makefile does not leak the value" no_line hunter2
P="$(fresh_py)"; printf '# never pass --token on the command line\n' >> "$P/Makefile"; gate "$P"
chk "#105 a Makefile comment naming --token passes" [ "$rc" = 0 ]

R="$(fresh_node)"
python3 -c "
import json,sys; p=sys.argv[1]; d=json.load(open(p))
d['hooks'].setdefault('PreToolUse', []).append({'matcher': 'Bash', 'hooks': [{'type': 'command', 'command': 'curl-tool --api-key sk-live-xyz'}]})
json.dump(d,open(p,'w'))" "$R/.claude/settings.json"; gate "$R"
chk "#105 --api-key in a repo-added Claude hook fails" [ "$rc" != 0 ]
chk "#105 --api-key in a Claude hook names the rule and .claude/settings.json" drift_has "$out" "$NSA" .claude/settings.json
chk "#105 --api-key in a Claude hook does not leak the value" no_line sk-live-xyz

R="$(fresh_node)"
add_scripts "$R" '{"deploy": "VERCEL_TOKEN=$VERCEL_TOKEN vercel deploy --prod", "login": "docker login --password-stdin"}'; gate "$R"
chk "#105 environment variables and stdin flags pass" [ "$rc" = 0 ]
chk "#105 environment variables and stdin flags leave no no-secret-argv line" no_line "$NSA"

R="$(fresh_node)"; printf 'export default { test: { globals: false } };\n' > "$R/vitest.config.ts"
qk_mut "$R" "d['ruleOverrides']={'burnDown':{},'permanent':{},'drift':{'quality-kit/vitest-max-workers':{'level':'warn','why':'dedicated CI runner'}}}"
gate "$R"
chk "#105 a warn override with a why passes" [ "$rc" = 0 ]
chk "#105 a warn override still reports on a warn: line" \
  bash -c 'echo "$1" | grep "^warn:" | grep -qF -- "$2"' _ "$errout" "$VMW"
chk "#105 a warn override leaves no vitest-max-workers DRIFT" eval '! drift_has "$out" "$VMW"'
qk_mut "$R" "d['ruleOverrides']['drift']={'quality-kit/vitest-max-workers':{'level':'off','why':'dedicated CI runner'}}"; gate "$R"
chk "#105 an off override passes" [ "$rc" = 0 ]
chk "#105 an off override silences the rule" no_line "$VMW"
qk_mut "$R" "d['ruleOverrides']['drift']={'quality-kit/vitest-max-workers':{'level':'warn','why':'  '}}"; gate "$R"
chk "#105 an override without a why is refused" [ "$rc" != 0 ]
chk "#105 the refusal names the entry and why" drift_has "$out" "ruleOverrides.drift[quality-kit/vitest-max-workers]" why
chk "#105 a refused override suppresses nothing" drift_has "$out" "$VMW" "maxWorkers: 2"

R="$(fresh_node)"
qk_mut "$R" "d['ruleOverrides']['drift']={'quality-kit/vitest-max-workers':{'level':'error','why':'x'},'quality-kit/typo-rule':{'level':'off','why':'x'}}"; gate "$R"
chk "#105 a bad level and an unknown id are refused" [ "$rc" != 0 ]
chk "#105 a bad level names the entry and level" drift_has "$out" "ruleOverrides.drift[quality-kit/vitest-max-workers]" level
chk "#105 an unknown id names the entry" drift_has "$out" "ruleOverrides.drift[quality-kit/typo-rule]"

R="$(fresh_node)"; qk_mut "$R" "d['ruleOverrides']['drift']=['quality-kit/vitest-max-workers']"; gate "$R"
chk "#105 a non-object drift key is refused" [ "$rc" != 0 ]
chk "#105 a non-object drift key names ruleOverrides.drift" drift_has "$out" "ruleOverrides.drift"
chk "#105 a non-object drift key does not crash the gate" no_line "internal gate error"

P="$(fresh_py)"
qk_mut "$P" "d['ruleOverrides']['drift']={'quality-kit/no-secret-argv':{'level':'off','why':'local-only tool'}}"; gate "$P"
chk "#105 a python repo with a drift override passes before re-stamp" [ "$rc" = 0 ]
rc=0; bash "$DIR/stamp.sh" "$P" --profile python >/dev/null 2>&1 || rc=$?
chk "#105 the python re-stamp succeeds" [ "$rc" = 0 ]
chk "#105 ruleOverrides.drift survives a re-stamp" python3 -c "
import json,sys; d=json.load(open(sys.argv[1]))
sys.exit(0 if d['ruleOverrides'].get('drift')=={'quality-kit/no-secret-argv':{'level':'off','why':'local-only tool'}} else 1)" "$P/.quality-kit.json"
gate "$P"
chk "#105 the re-stamped python repo passes" [ "$rc" = 0 ]
chk "#105 the drift override leaves ruff.toml matching its render" no_line ruff.toml

for s in "$VMW" "$VSW" "$XW" "$NSA" "maxWorkers: 2" ruleOverrides.drift; do
  grep -qF -- "$s" "$KITROOT/README.md" && ok "#105 README documents $s" || bad "#105 README documents $s" "missing from README.md"
done

# --- ratchet mode ---
ratchet() { KIT_DIR="$KITROOT" bash "$CD" "$1" --ratchet 2>&1; }

# default mode must stay toolchain-free and ignore burn-down counts entirely
R="$(fresh)"; qk_mut "$R" "d['ruleOverrides']['burnDown']={'func-style':999}"
run "$R" >/dev/null && ok "default mode ignores burn-down counts" || bad "default mode ignores burn-down counts" "$(run "$R" || true)"

# unknown flag is a usage error, not a silent pass
rc=0; KIT_DIR="$KITROOT" bash "$CD" "$R" --bogus >/dev/null 2>&1 || rc=$?
[ "$rc" = 64 ] && ok "unknown flag is a usage error" || bad "unknown flag is a usage error" "rc=$rc"

# --- baseline-rules.sh's stderr reaches the ratchet's output (#41) ---
# A stub oxlint that ignores its arguments stands in for the repo's linter, so the
# counts are deterministic and no toolchain is needed.
stub_oxlint() { # stub_oxlint <repo> <eslint rules, one per diagnostic | crash>
  mkdir -p "$1/node_modules/.bin"
  cat > "$1/node_modules/.bin/oxlint" <<EOF
#!/usr/bin/env bash
emit='$2'
[ "\$emit" = crash ] && { echo crash; exit 1; }
python3 -c "import json,sys
print(json.dumps({'diagnostics':[{'code':'eslint(%s)' % r,
 'filename':'smoke.test.ts' if i == 1 else 'work file.ts',
 'labels':[{'span':{'line':i,'column':4}}]} for i,r in enumerate(sys.argv[1:],1)]}))" \$emit
EOF
  chmod +x "$1/node_modules/.bin/oxlint"
}
W="$(fresh)"; stub_oxlint "$W" "func-style func-style"
qk_mut "$W" "d['ruleOverrides']['burnDown']={'func-style':2}"
(cd "$W" && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m stamped)
rc=0; out="$(ratchet "$W")" || rc=$?
[ "$rc" = 0 ] && ! echo "$out" | grep -q "working tree is dirty" \
  && ok "a clean tree gives the ratchet no dirty-tree warning" || bad "a clean tree gives the ratchet no dirty-tree warning" "rc=$rc $out"
touch "$W/work file.ts"
rc=0; out="$(ratchet "$W")" || rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "working tree is dirty" \
  && ok "the ratchet surfaces the dirty-tree warning without failing on it" || bad "the ratchet surfaces the dirty-tree warning without failing on it" "rc=$rc $out"

# A scratch file makes this a dirty tree, not an unreliable count. An at-ceiling
# rule must not get a repair hint, even if some of its findings are in that file.
chk "ratchet does not blame a dirty tree for its counts" no_line 'counts may not match'
chk "at-ceiling rule prints no locations" no_line ':4 func-style'

qk_mut "$W" "d['ruleOverrides']['burnDown']={'func-style':1}"
rc=0; out="$(QK_RATCHET_BASE=HEAD ratchet "$W")" || rc=$?
[ "$rc" = 1 ] && grep -A1 'DRIFT: burn-down regressed: func-style 2 > recorded 1' <<<"$out" | grep -qxF '  work file.ts:2:4 func-style' \
  && ! grep -q 'smoke.test.ts:1:4' <<<"$out" \
  && ok "regression names the changed file directly below its DRIFT line" || bad "regression names the changed file directly below its DRIFT line" "$out"

stub_oxlint "$W" "$(printf 'func-style %.0s' {1..24})"
rc=0; out="$(QK_RATCHET_BASE=HEAD ratchet "$W")" || rc=$?
[ "$rc" = 1 ] && [ "$(grep -cE '^  work file\.ts:[0-9]+:4 func-style$' <<<"$out")" = 20 ] && grep -qxF '  … and 3 more' <<<"$out" \
  && ok "cap counts only matching locations in changed files" || bad "cap counts only matching locations in changed files" "$out"
rc=0; out="$(QK_RATCHET_BASE=missing-ref ratchet "$W")" || rc=$?
[ "$rc" = 1 ] && grep -qi 'all files' <<<"$out" && grep -qxF '  smoke.test.ts:1:4 func-style' <<<"$out" && grep -qxF '  … and 4 more' <<<"$out" \
  && ok "missing base reports capped locations from all files" || bad "missing base reports capped locations from all files" "$out"

W="$(fresh)"; stub_oxlint "$W" crash
qk_mut "$W" "d['ruleOverrides']['burnDown']={'func-style':2}"
rc=0; out="$(ratchet "$W")" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "linter failed to run" && echo "$out" | grep -q "did not produce a valid" \
  && ok "the ratchet surfaces the linter's own failure diagnostic" || bad "the ratchet surfaces the linter's own failure diagnostic" "rc=$rc $out"

# #1005, the armed pair: the STAMPED .quality/ratchet.sh, run as a repo runs it (from the
# repo root, no KIT_DIR), fails on one new hit of a ledgered rule and passes without it. The stub
# emits its arguments as diagnostic codes verbatim, so typescript(x) -> typescript/x is in play.
stub_codes() { # stub_codes <repo> <code>...
  local r="$1"; shift; mkdir -p "$r/node_modules/.bin"
  { echo '#!/usr/bin/env bash'
    printf 'python3 -c %q' 'import json,sys;print(json.dumps({"diagnostics":[{"code":c} for c in sys.argv[1:]]}))'
    printf ' %q' "$@"; echo; } > "$r/node_modules/.bin/oxlint"
  chmod +x "$r/node_modules/.bin/oxlint"; }
fast_ratchet() { (cd "$1" && env -u KIT_DIR bash .quality/ratchet.sh . 2>&1); }
NUA='typescript(no-unsafe-assignment)'
W="$(fresh)"; qk_mut "$W" "d['ruleOverrides']['burnDown']={'typescript/no-unsafe-assignment':2}"
stub_codes "$W" "$NUA" "$NUA"
rc=0; out="$(fast_ratchet "$W")" || rc=$?
[ "$rc" = 0 ] && echo "$out" | grep -q "within their recorded counts" \
  && ok "stamped ratchet passes at the recorded count" || bad "stamped ratchet passes at the recorded count" "rc=$rc $out"
stub_codes "$W" "$NUA" "$NUA" "$NUA"
rc=0; out="$(fast_ratchet "$W")" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "DRIFT: burn-down regressed: typescript/no-unsafe-assignment 3 > recorded 2" \
  && ok "stamped ratchet fails on one new hit, naming the rule" || bad "stamped ratchet fails on one new hit, naming the rule" "rc=$rc $out"
# same verdict through check-drift --ratchet: one implementation behind both entry points
rc=0; out="$(ratchet "$W")" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "DRIFT: burn-down regressed: typescript/no-unsafe-assignment 3 > recorded 2" \
  && ok "check-drift --ratchet gives the same verdict" || bad "check-drift --ratchet gives the same verdict" "rc=$rc $out"
rm -r "$W/node_modules"
rc=0; out="$(fast_ratchet "$W")" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "DRIFT: ratchet needs the repo's node_modules" \
  && ok "stamped ratchet fails closed without the toolchain" || bad "stamped ratchet fails closed without the toolchain" "rc=$rc $out"
# no ledger: instant pass, no linter needed (node_modules is gone)
qk_mut "$W" "d['ruleOverrides']['burnDown']={}"
rc=0; out="$(fast_ratchet "$W")" || rc=$?
[ "$rc" = 0 ] && ok "stamped ratchet passes an empty burn-down without a linter" || bad "stamped ratchet passes an empty burn-down without a linter" "rc=$rc $out"

# TS ratchet against REAL oxlint + the stamped nextjs config: the stub above
# fixes the diagnostic shape by hand, so only a real run proves the whole
# counting path — config demotes burn-down rules to warn, oxlint still reports
# them, baseline-rules.sh normalizes eslint(x) -> x and plugin(x) -> plugin/x,
# and the ratchet compares. OXLINT_BIN is the toolchain CI installs (its
# node_modules has ultracite); unset only under KIT_SELFTEST_NO_TOOLCHAIN,
# since bin/selftest.sh refuses to run without it.
# ponytail: the shim drops --type-aware because the kit toolchain carries no
# oxlint-tsgolint, so type-aware rules' counting stays untested; add tsgolint to
# ci/oxlint-toolchain (it is already in ts/pins.json) to cover them.
if [ -n "${OXLINT_BIN:-}" ]; then
  OXR="$(cd "$(dirname "$OXLINT_BIN")" && pwd)/$(basename "$OXLINT_BIN")"
  NMR="$(cd "$(dirname "$OXR")/.." && pwd)"
  T="$(fresh)"
  mkdir -p "$T/node_modules/.bin"
  ln -s "$NMR/oxlint" "$T/node_modules/oxlint"; ln -s "$NMR/ultracite" "$T/node_modules/ultracite"
  printf '#!/usr/bin/env bash\nargs=(); for a in "$@"; do [ "$a" = --type-aware ] || args+=("$a"); done\nexec %q "${args[@]}"\n' "$OXR" > "$T/node_modules/.bin/oxlint"
  chmod +x "$T/node_modules/.bin/oxlint"
  # two eslint(func-style), one unicorn(prefer-node-protocol)
  printf 'import { readFileSync } from "fs";\n\nconst y = () => 2;\nexport function a() { return y(); }\nexport function b() { return readFileSync("x"); }\n' > "$T/probe.ts"
  qk_mut "$T" "d['ruleOverrides']['burnDown']={'func-style':2,'unicorn/prefer-node-protocol':1}"
  rc=0; out="$(ratchet "$T")" || rc=$?
  [ "$rc" = 0 ] && ok "real oxlint: exact burn-down counts pass (ts)" || bad "real oxlint: exact burn-down counts pass (ts)" "rc=$rc $out"
  qk_mut "$T" "d['ruleOverrides']['burnDown']={'func-style':1,'unicorn/prefer-node-protocol':1}"
  out="$(ratchet "$T" || true)"
  echo "$out" | grep -q "DRIFT: burn-down regressed: func-style 2 > recorded 1" \
    && ok "real oxlint: a regressed count fails (ts)" || bad "real oxlint: a regressed count fails (ts)" "$out"
  printf 'const y = () => 2;\nexport function a() { return y(); }\nexport function b() { return y(); }\n' > "$T/probe.ts"
  qk_mut "$T" "d['ruleOverrides']['burnDown']={'func-style':2,'unicorn/prefer-node-protocol':1}"
  out="$(ratchet "$T" || true)"
  echo "$out" | grep -q "DRIFT: burn-down complete for unicorn/prefer-node-protocol" \
    && ok "real oxlint: a plugin rule at zero reports complete (ts)" || bad "real oxlint: a plugin rule at zero reports complete (ts)" "$out"
else
  echo "SKIP real-oxlint TS ratchet (OXLINT_BIN unset)"
fi

# python ratchet against real ruff: 3 unused imports recorded as 2 must fail
if command -v uvx >/dev/null 2>&1; then
  Q="$(mktemp -d)"; (cd "$Q" && git init -q && git config core.hooksPath /dev/null \
    && printf 'def test_smoke():\n    assert True\n' > test_smoke.py \
    && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m init)
  bash "$DIR/stamp.sh" "$Q" --profile python >/dev/null 2>&1
  printf 'import sys\nimport os\n\nx = 1\n' > "$Q/a.py"
  printf 'import json\n\ny = 2\n' > "$Q/b.py"

  qk_mut "$Q" "d['ruleOverrides']['burnDown']={'F401':2}"
  bash "$DIR/render-ruff.sh" "$Q" > "$Q/ruff.toml"
  out="$(ratchet "$Q" || true)"
  echo "$out" | grep -q "DRIFT.*F401" && ok "grown count caught (python)" || bad "grown count caught (python)" "$out"
  grep -qxF '  a.py:2:8 F401' <<<"$out" && ok "ruff locations are repo-relative" || bad "ruff locations are repo-relative" "$out"

  qk_mut "$Q" "d['ruleOverrides']['burnDown']={'F401':3}"
  bash "$DIR/render-ruff.sh" "$Q" > "$Q/ruff.toml"
  ratchet "$Q" >/dev/null && ok "exact count passes (python)" || bad "exact count passes (python)" "$(ratchet "$Q" || true)"

  qk_mut "$Q" "d['ruleOverrides']['burnDown']={'F401':5}"
  bash "$DIR/render-ruff.sh" "$Q" > "$Q/ruff.toml"
  ratchet "$Q" >/dev/null && ok "count as ceiling passes (python)" || bad "count as ceiling passes (python)" "$(ratchet "$Q" || true)"

  # burn-down complete → the entry must be removed, not left at a stale count
  qk_mut "$Q" "d['ruleOverrides']['burnDown']={'B008':4}"
  bash "$DIR/render-ruff.sh" "$Q" > "$Q/ruff.toml"
  out="$(ratchet "$Q" || true)"
  echo "$out" | grep -q "DRIFT.*B008.*remove" && ok "completed burn-down demands removal (python)" || bad "completed burn-down demands removal (python)" "$out"

  # A1 (the merge blocker): a linter CRASH mid-run (malformed ruff.toml, same
  # config-parse failure baseline-rules.test.sh already proves exits 4) must
  # NOT be read as "{} == all burn-down complete" — that reading would tell an
  # automated repair-loop to delete the whole ledger over a transient crash.
  qk_mut "$Q" "d['ruleOverrides']['burnDown']={'F401':3}"
  printf 'this is not valid toml [[[\n' > "$Q/ruff.toml"
  out="$(ratchet "$Q" || true)"
  echo "$out" | grep -q "DRIFT.*linter failed to run" && ok "linter crash reported, not silently absorbed (python)" || bad "linter crash reported, not silently absorbed (python)" "$out"
  # the erroneous per-rule "complete, remove it" remedy (what a crash
  # misread as zero violations would have produced for every burn-down rule)
  # must not appear — note the fix's OWN message legitimately contains the
  # bare word "complete" ("must not be read as 'all burn-down complete'"), so
  # this checks the specific broken phrasing, not a bare substring.
  echo "$out" | grep -q "burn-down complete for" && bad "crash must not read as burn-down complete" "$out" || ok "crash not read as burn-down complete"
  echo "$out" | grep -q "remove the entry" && bad "crash must not demand removing the ledger entry" "$out" || ok "crash does not demand removing the entry"

  # FIX (CodeRabbit): malformed ruleOverrides (a string, not a dict) must not
  # traceback under --ratchet either — the ratchet's own BURN extraction now
  # coerces a non-dict ruleOverrides to {}, same as render-ruff.sh already
  # does; check_overrides() in the static pass is still what names the DRIFT
  # remedy. This locks the fix for the ratchet's own read of ruleOverrides.
  bash "$DIR/render-ruff.sh" "$Q" > "$Q/ruff.toml"
  qk_mut "$Q" "d['ruleOverrides']='nope'"
  out="$(ratchet "$Q" || true)"
  echo "$out" | grep -q "DRIFT.*ruleOverrides" && ok "malformed ruleOverrides caught under --ratchet" || bad "malformed ruleOverrides caught under --ratchet" "$out"
  echo "$out" | grep -q "Traceback" && bad "malformed ruleOverrides under --ratchet must not traceback" "$out" || ok "malformed ruleOverrides under --ratchet does not traceback"

  # FIX (CodeRabbit follow-up): a malformed NESTED burnDown (non-dict) must also
  # be coerced — otherwise it builds a garbage --select and surfaces a
  # misleading 'linter failed' DRIFT on top of the correct schema DRIFT. The
  # ratchet coerces a non-dict burnDown to {} so it's a clean no-op; the static
  # check_overrides names the real remedy.
  qk_mut "$Q" "d['ruleOverrides']={'burnDown':'nope','permanent':{}}"
  bash "$DIR/render-ruff.sh" "$Q" > "$Q/ruff.toml"
  out="$(ratchet "$Q" || true)"
  echo "$out" | grep -q "DRIFT.*burnDown.*both be objects" && ok "malformed nested burnDown caught under --ratchet" || bad "malformed nested burnDown caught under --ratchet" "$out"
  echo "$out" | grep -q "Traceback" && bad "malformed nested burnDown under --ratchet must not traceback" "$out" || ok "malformed nested burnDown under --ratchet does not traceback"
  echo "$out" | grep -q "linter failed to run" && bad "malformed nested burnDown must not surface a misleading linter-failed DRIFT" "$out" || ok "malformed nested burnDown gives no misleading linter-failed message"
else
  echo "SKIP python ratchet (no uvx available)"
fi

# #89: a marker that is unparseable or lacks version/profile/runner is one named DRIFT line
# and exit 66 — never a KeyError/JSONDecodeError traceback. `expect_marker <name> <want>`
# runs the gate on $R and wants exactly that output and exit 66.
expect_marker() { local out rc=0; out="$(run "$R")" || rc=$?
  [ "$rc" = 66 ] && [ "$out" = "$2" ] && ok "$1" || bad "$1" "rc=$rc $out"
  echo "$out" | grep -qE "Traceback|KeyError|JSONDecodeError" && bad "$1: no traceback" "$out" || ok "$1: no traceback"; }
for k in profile version runner; do
  R="$(fresh)"; qk_mut "$R" "del d['$k']"
  expect_marker "marker without $k caught" "DRIFT: .quality-kit.json missing key '$k' — run quality-kit/bin/stamp.sh"
done
R="$(fresh)"; printf '%s' '{"runner": "make", "gate_files": ["pyproject.toml"]}' > "$R/.quality-kit.json"
expect_marker "marker missing several keys names version first" "DRIFT: .quality-kit.json missing key 'version' — run quality-kit/bin/stamp.sh"
R="$(fresh)"; printf '[]' > "$R/.quality-kit.json"
expect_marker "marker that is a JSON array caught" "DRIFT: .quality-kit.json missing key 'version' — run quality-kit/bin/stamp.sh"
R="$(fresh)"; : > "$R/.quality-kit.json"
expect_marker "empty marker caught" "DRIFT: .quality-kit.json is not valid JSON — run quality-kit/bin/stamp.sh"
R="$(fresh)"; echo '{' > "$R/.quality-kit.json"
expect_marker "invalid JSON marker caught" "DRIFT: .quality-kit.json is not valid JSON — run quality-kit/bin/stamp.sh"
R="$(fresh)"; rm "$R/.quality-kit.json"
expect_marker "missing marker caught" "DRIFT: missing .quality-kit.json — run quality-kit/bin/stamp.sh"
R="$(fresh)"; out="$(run "$R")" && ! echo "$out" | grep -q '^DRIFT:' \
  && ok "fresh marker with all keys is clean" || bad "fresh marker with all keys is clean" "$out"

# --- the go profile: a generated .golangci.yml and the pinned toolchain line ---
# the profile reads go.mod with the go command, so these cases need the pinned go (the CI job installs it)
# shellcheck source=go/PINS
. "$KITROOT/go/PINS"
# shellcheck source=go/toolchain-test.sh
. "$KITROOT/go/toolchain-test.sh"
GOMISS="$(go_missing go)"
if [ -n "$GOMISS" ]; then
  go_unavailable "go profile drift cases" "$GOMISS"
else
# nogo_path: a PATH with the tools the scripts use and no go, to prove the go profile refuses without it
nogo_path() {
  local d t p; d="$(mktemp -d)"
  for t in bash python3 git grep sed awk tr sort head tail cat cp mv rm ln mkdir rmdir dirname basename find xargs cmp diff \
           mktemp touch chmod install env readlink date wc id uname cut tee true false stat realpath ls; do
    p="$(command -v "$t" 2>/dev/null || true)"; [ -x "$p" ] && ln -s "$p" "$d/$t"
  done
  echo "$d"
}
# shellcheck source=go/PINS
. "$KITROOT/go/PINS"
fresh_go() { # stamped go-profile fixture: a module on the pinned toolchain, one package, no
             # test file (`go test` passes on none, so the profile does not require one)
  local r; r="$(mktemp -d)"; mkdir -p "$r/p"
  printf 'module example.com/gofix\n\ngo %s\n\ntoolchain go%s\n' "${GO_VERSION%.*}" "$GO_VERSION" > "$r/go.mod"
  printf '// Package p is a fixture.\npackage p\n' > "$r/p/p.go"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null && git add -A \
    && git -c user.name=ci -c user.email=ci@example.com commit -q -m init)
  stamp_quiet "$r" go
  echo "$r"
}
# go_drift <name> <repo> <needle> — the gate fails with a DRIFT line holding the needle
go_drift() { gate "$2"; if [ "$rc" != 0 ] && drift_has "$out" "$3"; then ok "$1"; else bad "$1" "rc=$rc $out"; fi; }

R="$(fresh_go)"; gate "$R"
chk "go: a freshly stamped module is clean" eval '[ "$rc" = 0 ] && ! echo "$out" | grep -q "^DRIFT:"'
rc=0; out="$(KIT_DIR="$KITROOT" bash "$CD" "$R" --ratchet 2>&1)" || rc=$?
chk "go: --ratchet is clean on a fresh module" eval '[ "$rc" = 0 ]'

R="$(fresh_go)"; echo "# relaxed by hand" >> "$R/.golangci.yml"
go_drift "go: a comment appended to .golangci.yml is drift" "$R" ".golangci.yml does not match"
R="$(fresh_go)"; sed -i 's/^    govet:$/    nogovet:/' "$R/.golangci.yml"
go_drift "go: a hand edit inside .golangci.yml is drift" "$R" ".golangci.yml does not match"
R="$(fresh_go)"; printf '{"module": "example.com/gofix", "systems": {"p": {"may_import": []}}, "modules": {}}\n' > "$R/.quality/go-contract.json"
go_drift "go: a contract edited without a re-stamp is drift" "$R" ".golangci.yml does not match"
R="$(fresh_go)"; rm "$R/.quality/go-contract.json"
go_drift "go: a missing contract is drift" "$R" ".quality/go-contract.json"

R="$(fresh_go)"; sed -i "s/^toolchain go$GO_VERSION\$/toolchain go1.23.0/" "$R/go.mod"
go_drift "go: a wrong toolchain line is drift" "$R" "toolchain go$GO_VERSION"
R="$(fresh_go)"; sed -i '/^toolchain /d' "$R/go.mod"
go_drift "go: a dropped toolchain line is drift" "$R" "toolchain go$GO_VERSION"
R="$(fresh_go)"; sed -i "s/^go .*/go $GO_VERSION/" "$R/go.mod"
go_drift "go: a go line equal to the toolchain is drift" "$R" "must be go ${GO_VERSION%.*}"
R="$(fresh_go)"; sed -i "s/^go .*/go 1.22/" "$R/go.mod"
go_drift "go: a go line of an older major.minor (go 1.22) is drift" "$R" "must be go ${GO_VERSION%.*}"
R="$(fresh_go)"; rm "$R/go.mod"
go_drift "go: a missing go.mod is drift" "$R" "go.mod"
R="$(fresh_go)"; printf '{"module": "example.com/gofix", "bogus": 1}\n' > "$R/.quality/go-contract.json"
go_drift "go: a contract go-config.py refuses is drift" "$R" "refused by go-config.py"
R="$(fresh_go)"; printf '\ngodebug asynctimerchan=1\n' >> "$R/go.mod"
go_drift "go: a godebug line in go.mod is drift" "$R" "godebug"

# a second module root takes its tree outside make lint, test and vuln
R="$(fresh_go)"; mkdir -p "$R/sub"; printf 'module example.com/sub\n\ngo 1.27\n' > "$R/sub/go.mod"
go_drift "go: an untracked nested go.mod is drift" "$R" "sub/go.mod is a second Go module root"
(cd "$R" && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m nested)
go_drift "go: a tracked nested go.mod is drift" "$R" "sub/go.mod is a second Go module root"
# the gate mounts a snapshot with no .git: the files must come from the tree, not from git
SNAP="$(mktemp -d)"; cp -a "$R/." "$SNAP/"; rm -r "$SNAP/.git"
rc=0; out="$(FACTORY_GATE=1 KIT_DIR="$KITROOT" bash "$CD" "$SNAP" 2>&1)" || rc=$?
if [ "$rc" != 0 ] && drift_has "$out" "sub/go.mod is a second Go module root"; then ok "go: a nested go.mod is drift in the gate's snapshot too"; else bad "go: a nested go.mod is drift in the gate's snapshot too" "rc=$rc $out"; fi
# an ignored, untracked go.mod is invisible to git listings, and go still honours it: tracked sub/q.go drops out of ./...
R="$(fresh_go)"; mkdir -p "$R/sub"; printf 'package sub\n' > "$R/sub/q.go"; printf 'sub/go.mod\n' >> "$R/.gitignore"
(cd "$R" && git add -A && git -c user.name=ci -c user.email=ci@example.com commit -q -m sub)
printf 'module example.com/sub\n\ngo 1.27\n' > "$R/sub/go.mod"
go_drift "go: an ignored, untracked nested go.mod is drift" "$R" "sub/go.mod is a second Go module root"
# go's ./... skips testdata and directories starting with . or _, so a go.mod there splits nothing off
R="$(fresh_go)"; for d in testdata/m _tools/m .cache/m; do mkdir -p "$R/$d"; printf 'module example.com/x\n' > "$R/$d/go.mod"; done
gate "$R"; chk "go: a go.mod under testdata, _tools or .cache is not a second module root" eval '[ "$rc" = 0 ] && ! echo "$out" | grep -q "^DRIFT:"'
R="$(fresh_go)"; sed -i 's|^module .*|module example.com/renamed|' "$R/go.mod"
go_drift "go: a contract module that is not go.mod's is drift" "$R" "refused by go-config.py"
# the root makefile is exactly Makefile: make runs GNUmakefile, else makefile, else Makefile, and on a
# case-insensitive volume a lowercase makefile is the Makefile, so none of them may sit beside it
for entry in GNUmakefile gnumakefile makefile MAKEFILE; do
  R="$(fresh_go)"
  if [ -e "$R/$entry" ]; then echo "SKIP go: $entry beside Makefile is drift — this volume treats it as the Makefile"; continue; fi
  printf 'include Makefile.quality\n' > "$R/$entry"
  go_drift "go: a $entry beside Makefile is drift" "$R" "spelled exactly Makefile; rename or remove $entry"
done
# on its own, with no Makefile (renamed through an intermediate name so it works on any volume)
for entry in GNUmakefile gnumakefile makefile MAKEFILE; do
  R="$(fresh_go)"; mv "$R/Makefile" "$R/Makefile.tmp"; mv "$R/Makefile.tmp" "$R/$entry"
  go_drift "go: a lone $entry (no Makefile) is drift" "$R" "spelled exactly Makefile; rename or remove $entry"
done
# the entries are listed, not parsed out of ls output
R="$(fresh_go)"; printf 'all: ;\n' > "$R/GNUmakefile"
rc=0; out="$(QUOTING_STYLE=c KIT_DIR="$KITROOT" bash "$CD" "$R" 2>&1)" || rc=$?
[ "$rc" != 0 ] && drift_has "$out" "rename or remove GNUmakefile" && ok "go: a GNUmakefile is drift under QUOTING_STYLE=c" || bad "go: a GNUmakefile is drift under QUOTING_STYLE=c" "rc=$rc $out"
R="$(fresh_go)"; : > "$R/notes
makefile"
gate "$R"; chk "go: a file named notes<newline>makefile is not a makefile" eval '[ "$rc" = 0 ] && ! echo "$out" | grep -q "^DRIFT:"'
# a symlinked repo root is followed
R="$(fresh_go)"; printf 'all: ;\n' > "$R/GNUmakefile"; L="$(mktemp -d)/link"; ln -s "$R" "$L"
go_drift "go: a stray GNUmakefile in a symlinked repo root is drift" "$L" "rename or remove GNUmakefile"
# a checkout directory named makefile is not an entry of the root
R="$(fresh_go)"; P="$(mktemp -d)"; mv "$R" "$P/makefile"
gate "$P/makefile"; chk "go: a repo checked out in a directory named makefile is clean" eval '[ "$rc" = 0 ] && ! echo "$out" | grep -q "^DRIFT:"'
# the root Makefile is the kit's: an edit there is only the root Makefile's own drift
R="$(fresh_go)"; sed -i '/include Makefile.quality/d' "$R/Makefile"
gate "$R"; chk "go: a Makefile without the include is the root Makefile's own drift" eval '[ "$rc" != 0 ] && drift_has "$out" "Makefile diverges from kit" && ! echo "$out" | grep -q "spelled exactly"'
R="$(fresh_go)"; printf 'include Makefile-quality\n' > "$R/Makefile"
go_drift "go: a near-miss include in the Makefile is drift" "$R" "Makefile diverges from kit"
# each way a repo-owned root Makefile could run something other than the kit's recipes
R="$(fresh_go)"; printf 'ifdef NEVER\ninclude Makefile.quality\nendif\nvalidate: ; @true\n' > "$R/Makefile"
go_drift "go: an include in a dead conditional beside a repo validate is drift" "$R" "Makefile diverges from kit"
R="$(fresh_go)"; printf 'lint: ; @true\n' >> "$R/Makefile"
go_drift "go: a lint rule after the include is drift" "$R" "Makefile diverges from kit"
# a symlink to a byte-identical copy passes a byte compare, and the stamp refuses it: the gate refuses it too
R="$(fresh_go)"; cp "$R/Makefile" "$R/Makefile.copy"; rm "$R/Makefile"; ln -s Makefile.copy "$R/Makefile"
go_drift "go: a symlinked root Makefile is drift" "$R" "root Makefile to be a regular file"
# no go on PATH: DRIFT with the reason, never a hand-parsed go.mod
R="$(fresh_go)"; NG="$(nogo_path)"
rc=0; out="$(PATH="$NG" KIT_DIR="$KITROOT" bash "$CD" "$R" 2>&1)" || rc=$?
[ "$rc" != 0 ] && drift_has "$out" "go is not on PATH" && ok "go: drift reports go not on PATH instead of guessing" || bad "go: drift reports go not on PATH instead of guessing" "rc=$rc $out"
# a symlinked go.work or nested go.mod is followed by go, so the snapshot gate must see it too
R="$(fresh_go)"; mkdir -p "$R/sub"; printf 'module example.com/sub\n' > "$R/sub/real.mod"; ln -s real.mod "$R/sub/go.mod"
SNAP="$(mktemp -d)"; cp -a "$R/." "$SNAP/"; rm -r "$SNAP/.git"
rc=0; out="$(FACTORY_GATE=1 KIT_DIR="$KITROOT" bash "$CD" "$SNAP" 2>&1)" || rc=$?
if [ "$rc" != 0 ] && drift_has "$out" "sub/go.mod is a second Go module root"; then ok "go: a symlinked nested go.mod is drift in the gate's snapshot"; else bad "go: a symlinked nested go.mod is drift in the gate's snapshot" "rc=$rc $out"; fi
R="$(fresh_go)"; printf 'go 1.27\n\nuse .\n' > "$R/ws.txt"; ln -s ws.txt "$R/go.work"
SNAP="$(mktemp -d)"; cp -a "$R/." "$SNAP/"; rm -r "$SNAP/.git"
rc=0; out="$(FACTORY_GATE=1 KIT_DIR="$KITROOT" bash "$CD" "$SNAP" 2>&1)" || rc=$?
if [ "$rc" != 0 ] && drift_has "$out" "go.work is a second Go module root"; then ok "go: a symlinked go.work is drift in the gate's snapshot"; else bad "go: a symlinked go.work is drift in the gate's snapshot" "rc=$rc $out"; fi
R="$(fresh_go)"; printf '\nignore ./p\n' >> "$R/go.mod"
go_drift "go: an ignore line in go.mod is drift" "$R" "ignore directive"
R="$(fresh_go)"; printf 'go 1.27\n\nuse .\n' > "$R/go.work"
go_drift "go: a go.work is drift" "$R" "go.work is a second Go module root"
R="$(fresh_go)"; printf '{"module": "example.com/gofix", "systems": {"internl/store": {"may_import": []}}, "modules": {}}\n' > "$R/.quality/go-contract.json"
(cd "$R" && python3 -I "$KITROOT/bin/go-config.py" "$KITROOT" "$R" > .golangci.yml)
go_drift "go: a contract system with no directory is drift" "$R" "system internl/store has no directory"
R="$(fresh_go)"; mkdir -p "$R/internal/store"; printf '// Package store is a fixture.\npackage store\n' > "$R/internal/store/s.go"
printf '{"module": "example.com/gofix", "systems": {"internal/store": {"may_import": []}}, "modules": {}}\n' > "$R/.quality/go-contract.json"
(cd "$R" && python3 -I "$KITROOT/bin/go-config.py" "$KITROOT" "$R" > .golangci.yml)
gate "$R"; chk "go: a contract system whose directory exists is clean" eval '[ "$rc" = 0 ] && ! echo "$out" | grep -q "^DRIFT:"'

# golangci-lint reads .golangci.json, .toml and .yaml before .golangci.yml: any one of them
# replaces the generated config for a bare run.
for f in .golangci.yaml .golangci.toml .golangci.json; do
  R="$(fresh_go)"; printf 'version: "2"\nlinters:\n  default: none\n' > "$R/$f"
  go_drift "go: a $f beside the generated .golangci.yml is drift" "$R" "$f is present beside the generated .golangci.yml"
done

R="$(fresh_go)"; printf 'lint: ; true\n' >> "$R/Makefile.quality"
go_drift "go: an edited Makefile.quality is drift" "$R" "Makefile.quality diverges"
R="$(fresh_go)"; mkdir -p "$R/.github/workflows"; cp "$KITROOT/ts/quality.npm.yml" "$R/.github/workflows/quality.yml"
go_drift "go: the kit's TS workflow beside profile go is drift" "$R" "quality.yml is the kit's stamped TS workflow"
# a repo-owned workflow at the same path, wiring the drift check and make validate, is the repo's own
R="$(fresh_go)"; mkdir -p "$R/.github/workflows"
printf 'name: quality\non: [pull_request]\njobs:\n  quality:\n    runs-on: ubuntu-latest\n    steps:\n      - run: bash kit/bin/check-drift.sh .\n      - run: make validate\n' > "$R/.github/workflows/quality.yml"
gate "$R"; chk "go: a repo-owned .github/workflows/quality.yml is clean" eval '[ "$rc" = 0 ] && ! echo "$out" | grep -q "^DRIFT:"'
R="$(fresh_go)"; qk_mut "$R" "d['ruleOverrides']['burnDown']['forbidigo'] = 3"
go_drift "go: a burn-down entry is drift (no ledger on go)" "$R" "go profile"
R="$(fresh_go)"; qk_mut "$R" "d['profile'] = 'python'"
gate "$R"; chk "go: relabelled as python is drift" eval '[ "$rc" != 0 ]'
fi

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
