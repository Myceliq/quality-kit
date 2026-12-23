#!/usr/bin/env bash
# What: behavior tests for stamp.sh. Where: quality-kit/bin.
# Why:  the stamper is the fleet's write path — idempotency and merge
#       correctness decide whether re-stamps are safe PRs or repo damage.
# selftest-lane: golangci-lint
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
S="$DIR/stamp.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

mk_ts_repo() {
  local r; r="$(mktemp -d)"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null && printf '{"name":"fix","scripts":{"dev":"next dev","build":"next build"},"devDependencies":{"typescript":"^5"}}' > package.json \
    && printf '{"compilerOptions":{"jsx":"preserve"}}' > tsconfig.json \
    && printf '# Fixture\nrepo docs\n' > AGENTS.md \
    && printf '// @ts-ignore\nexport const a=1;\n' > legacy.ts \
    && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m init)
  echo "$r"
}

R="$(mk_ts_repo)"
first_out="$(bash "$S" "$R" --profile nextjs 2>&1)"
echo "$first_out"

for f in .quality/format-changed.sh .quality/stop-validate.sh .quality/suppression-baseline.json \
         .quality/manifest.sha256 .quality-kit.json oxlint.config.ts oxfmt.config.ts \
         tsconfig.quality.json .github/workflows/quality.yml .claude/settings.json \
         .quality/ratchet.sh .quality/baseline-rules.sh .quality/run-changed.sh; do
  [ -f "$R/$f" ] && ok "stamped $f" || bad "stamped $f" "missing"
done
# #1005: the stamped ratchet; #154: the changed-files runner validate:fast calls. All byte-owned
# like the hooks.
for f in .quality/ratchet.sh .quality/baseline-rules.sh .quality/run-changed.sh; do
  [ -x "$R/$f" ] && grep -q "  $f\$" "$R/.quality/manifest.sha256" \
    && ok "$f is executable and in the manifest" || bad "$f is executable and in the manifest" "$(cat "$R/.quality/manifest.sha256")"
done

# The nextjs config loads the kit's custom React rules from jsPlugins files. Each
# one the stamped config names must be stamped and hashed: a missing one fails the
# repo's lint at config load, and an unhashed one is a stamped file nothing guards.
msg="$(python3 - "$R" 2>&1 <<'PY'
import os, re, sys
r = sys.argv[1]
m = re.search(r"jsPlugins:\s*\[([^\]]*)\]", open(os.path.join(r, "oxlint.config.ts")).read())
paths = [os.path.normpath(p) for p in re.findall(r'"([^"]+)"', m[1])] if m else []
hashed = {l.rstrip("\n").split("  ", 1)[-1] for l in open(os.path.join(r, ".quality/manifest.sha256"))}
assert paths, "the stamped oxlint.config.ts names no jsPlugins file"
for p in paths:
    assert os.path.isfile(os.path.join(r, p)), f"{p} is not stamped"
    assert p in hashed, f"{p} is not in .quality/manifest.sha256"
PY
)" && ok "every jsPlugins file the stamped config loads is stamped and in the manifest" \
  || bad "every jsPlugins file the stamped config loads is stamped and in the manifest" "$msg"

# The stamp writes no Codex project hooks, and says where the Codex turn-end gate lives instead.
# That gate is off until the operator installs and approves it, silently; losing this line is
# how the kit goes back to shipping a gate nobody knows is off. Assert the activation
# conditions and the config boundary, not just the first clause.
[ ! -e "$R/.codex" ] && ok "stamp writes no .codex/" || bad "stamp writes no .codex/" "$(ls -A "$R/.codex")"
echo "$first_out" | grep -q "hooks/codex-stop.sh, OFF until it is installed and approved once per machine, and it runs only in projects Codex trusts" \
  && ok "stamp names the Codex gate's activation conditions" \
  || bad "stamp names the Codex gate's activation conditions" "$first_out"
echo "$first_out" | grep -Fq 'does not read or write $CODEX_HOME/hooks.json and does not write config.toml, default ~/.codex' \
  && ok "stamp states the kit does not install the hook or grant trust itself" \
  || bad "stamp states the kit does not install the hook or grant trust itself" "$first_out"

python3 -c "
import json
qk=json.load(open('$R/.quality-kit.json'))
kit_version=open('$DIR/../VERSION').read().strip()
assert qk=={'version':kit_version,'profile':'nextjs','runner':'npm','pendingFlags':[],
            'ruleOverrides':{'burnDown':{},'permanent':{}},'ignoreOverrides':[]}, qk
p=json.load(open('$R/package.json'))
assert p['scripts']['dev']=='next dev', 'existing scripts preserved'
assert 'validate' in p['scripts'] and 'validate:fast' in p['scripts']
assert p['devDependencies']['oxlint']=='1.95.0' and p['devDependencies']['typescript']=='7.0.2'
# the stamper writes the Node floor its own drift gate enforces — a fresh stamp
# must never be red on the kit's own new gate
assert p['engines']['node']==json.load(open('$DIR/../ts/engines.json'))['node'], p.get('engines')
base=json.load(open('$R/.quality/suppression-baseline.json'))
assert base['ts-ignore']==1, base   # counted from legacy.ts, not zeroed
ts=json.load(open('$R/tsconfig.json'))
assert ts['extends']=='./tsconfig.quality.json'
" && ok "merges + baseline + tsconfig extends" || bad "merges + baseline + tsconfig extends" "assertion failed"

grep -q 'quality-kit:begin' "$R/AGENTS.md" && grep -q '# Fixture' "$R/AGENTS.md" \
  && ok "AGENTS.md section appended, original kept" || bad "AGENTS.md section" "marker or original missing"

# #80: the stamped block NAMES the suppression families and never spells a directive. A consumer's
# suppression sweep greps all of HEAD for these exact tokens, prose included, so a block that
# quotes them is counted as five un-gated suppressions in every stamped repo's AGENTS.md.
block="$(sed -n '/<!-- quality-kit:begin -->/,/<!-- quality-kit:end -->/p' "$R/AGENTS.md")"
hits="$(printf '%s\n' "$block" | grep -nF -e 'oxlint-disable' -e '@ts-expect-error' -e '@ts-ignore' -e 'noqa' -e 'type: ignore' || true)"
[ "$(printf '%s\n' "$block" | wc -l)" -gt 10 ] && printf '%s\n' "$block" | grep -q 'Never add lint/type suppressions' && [ -z "$hits" ] \
  && ok "stamped AGENTS.md block spells no suppression directive" \
  || bad "stamped AGENTS.md block spells no suppression directive" "${hits:-block or its suppression rule is missing}"

# tsconfig extends chain: pre-existing extends preserved, not clobbered
# (TS 5+ array form, quality fragment appended last so its strict flags govern)
E="$(mktemp -d)"
(cd "$E" && git init -q && git config core.hooksPath /dev/null \
  && printf '{"extends":"@base/x","compilerOptions":{}}' > tsconfig.json \
  && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m init)
bash "$S" "$E" --profile nextjs
python3 -c "
import json
ts=json.load(open('$E/tsconfig.json'))
assert ts['extends']==['@base/x','./tsconfig.quality.json'], ts
" && ok "tsconfig extends chain preserved" || bad "tsconfig extends chain preserved" "assertion failed"
(cd "$E" && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m stamped)
bash "$S" "$E" --profile nextjs
[ -z "$(cd "$E" && git status --porcelain)" ] && ok "idempotent re-stamp (extends array)" || bad "idempotent re-stamp (extends array)" "$(cd "$E" && git status --porcelain)"

# idempotency: second stamp changes nothing
(cd "$R" && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m stamped)
bash "$S" "$R" --profile nextjs
[ -z "$(cd "$R" && git status --porcelain)" ] && ok "idempotent re-stamp" || bad "idempotent re-stamp" "$(cd "$R" && git status --porcelain)"

# Upgrade from a kit that stamped .codex/hooks.json: the re-stamp removes that file, because the
# previous manifest lists it. The fixture is the 0.5.8 Stop entry, hashed into the manifest the
# way that stamp wrote it. The control arm is the same file NOT in the manifest — a hooks file
# the repo owns — and it must survive untouched.
old_codex_hooks() { # $1=repo → writes the hooks file an earlier kit stamped
  mkdir -p "$1/.codex"
  cat > "$1/.codex/hooks.json" <<'EOF'
{
  "hooks": {
    "Stop": [
      { "matcher": "", "hooks": [ { "type": "command", "command": "bash \"$(git rev-parse --show-toplevel)\"/.quality/stop-validate.sh", "timeout": 120 } ] }
    ]
  }
}
EOF
}
old_codex_hooks "$R"
(cd "$R" && sha256sum .codex/hooks.json >> .quality/manifest.sha256)
up_out="$(bash "$S" "$R" --profile nextjs 2>&1)"
[ ! -e "$R/.codex" ] && echo "$up_out" | grep -q "removed .codex/hooks.json" \
  && ok "re-stamp removes a .codex/hooks.json an earlier stamp wrote" \
  || bad "re-stamp removes a .codex/hooks.json an earlier stamp wrote" "$(ls -A "$R/.codex" 2>&1) / $up_out"
grep -q 'codex' "$R/.quality/manifest.sha256" \
  && bad "new manifest no longer lists .codex/hooks.json" "$(cat "$R/.quality/manifest.sha256")" \
  || ok "new manifest no longer lists .codex/hooks.json"
old_codex_hooks "$R"; before="$(sha256sum < "$R/.codex/hooks.json")"
bash "$S" "$R" --profile nextjs >/dev/null 2>&1
[ "$(sha256sum < "$R/.codex/hooks.json" 2>/dev/null)" = "$before" ] \
  && ok "re-stamp leaves a .codex/hooks.json it never stamped" \
  || bad "re-stamp leaves a .codex/hooks.json it never stamped" "removed or rewritten"
rm -r "$R/.codex"

# refuses to clobber a locally-modified stamped file without --force
echo hacked >> "$R/oxlint.config.ts"
rc=0; bash "$S" "$R" --profile nextjs 2>/dev/null || rc=$?
[ "$rc" = 65 ] && ok "refuses modified without --force" || bad "refuses modified without --force" "rc=$rc"
bash "$S" "$R" --profile nextjs --force
grep -q hacked "$R/oxlint.config.ts" && bad "--force restores" "still hacked" || ok "--force restores"

# python profile
P="$(mktemp -d)"; (cd "$P" && git init -q && git config core.hooksPath /dev/null && git -c user.name=test -c user.email=test@test.local commit -q --allow-empty -m init)
bash "$S" "$P" --profile python
[ -f "$P/ruff.toml" ] && [ -f "$P/Makefile.quality" ] && grep -q 'include Makefile.quality' "$P/Makefile" \
  && ok "python profile stamps + Makefile include" || bad "python profile" "files missing"
python3 -c "import json; assert json.load(open('$P/.quality-kit.json'))['runner']=='make'" \
  && ok "python runner=make" || bad "python runner=make" "wrong runner"
# #1005: validate-fast runs the stamped ratchet after lint, before typecheck; validate does not.
out="$(cd "$P" && make --no-print-directory -n validate-fast | tr '\n' '|')"
[ "$out" = "ruff format --check .|ruff check .|bash .quality/ratchet.sh .|pyright|pytest -q|" ] \
  && ! (cd "$P" && make -n validate | grep -q ratchet) \
  && ok "python validate-fast runs the ratchet between lint and typecheck" \
  || bad "python validate-fast runs the ratchet between lint and typecheck" "$out"
out="$(cd "$P" && make --no-print-directory -s ratchet 2>&1)" && [ "$out" = "ratchet: no burn-down entries" ] \
  && ok "python make ratchet passes an empty burn-down" || bad "python make ratchet passes an empty burn-down" "$out"
# The real run, not -n: make -n prints a `-`-prefixed (ignore-errors) recipe without the `-`, so
# only executing validate-fast proves a regression stops it. Stub ruff passes format and lint and
# counts two F401 for the ratchet; pyright/pytest stubs log, so a run past the ratchet shows.
PV="$(mktemp -d)"; cp -r "$P/." "$PV/"; mkdir "$PV/.stubs"
printf '#!/usr/bin/env bash\ncase "$*" in *--output-format*) echo %s ;; esac\nexit 0\n' \
  "'[{\"code\":\"F401\"},{\"code\":\"F401\"}]'" > "$PV/.stubs/ruff"
for t in pyright pytest; do printf '#!/usr/bin/env bash\necho %s >> "%s/.stubs/ran"\n' "$t" "$PV" > "$PV/.stubs/$t"; done
chmod +x "$PV/.stubs/"*
python3 -c "import json,sys; p=sys.argv[1]; d=json.load(open(p)); d['ruleOverrides']['burnDown']={'F401':1}; json.dump(d,open(p,'w'))" "$PV/.quality-kit.json"
rc=0; out="$(cd "$PV" && PATH="$PV/.stubs:$PATH" make --no-print-directory validate-fast 2>&1)" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "DRIFT: burn-down regressed: F401 2 > recorded 1" && [ ! -e "$PV/.stubs/ran" ] \
  && ok "python validate-fast stops on a burn-down regression, before typecheck and tests" \
  || bad "python validate-fast stops on a burn-down regression, before typecheck and tests" "rc=$rc ran=$(cat "$PV/.stubs/ran" 2>/dev/null) $out"

rc=0; bash "$S" "$R" --profile bogus 2>/dev/null || rc=$?
[ "$rc" = 64 ] && ok "unknown profile usage error" || bad "unknown profile usage error" "rc=$rc"

# repo-owned override keys survive a re-stamp byte-exact (same contract as
# pendingFlags) — a reset here would wipe the ratchet's memory
O="$(mktemp -d)"
(cd "$O" && git init -q && git config core.hooksPath /dev/null \
  && printf '{"name":"o"}' > package.json && printf '{}' > tsconfig.json \
  && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m init)
bash "$S" "$O" --profile node >/dev/null
python3 -c "
import json
p='$O/.quality-kit.json'; d=json.load(open(p))
d['ruleOverrides']['burnDown']={'func-style':12}
d['ruleOverrides']['permanent']={'import/no-default-export':{'level':'off','why':'framework requires it'}}
d['ignoreOverrides']=['src/generated/**']
d['ignoreOverridesWhy']={'src/generated/**':'codegen output'}
d['customRepoKey']='keep'                # hypothetical future top-level key, unknown to the stamper
d['ruleOverrides']['futureSubkey']={}     # hypothetical future ruleOverrides subkey, unknown to the stamper
json.dump(d,open(p,'w'))"
bash "$S" "$O" --profile node >/dev/null
python3 -c "
import json
d=json.load(open('$O/.quality-kit.json'))
assert d['ruleOverrides']['burnDown']=={'func-style':12}, d
assert d['ruleOverrides']['permanent']['import/no-default-export']['why']=='framework requires it', d
assert d['ignoreOverrides']==['src/generated/**'], d
assert d.get('ignoreOverridesWhy')=={'src/generated/**':'codegen output'}, d
assert d.get('customRepoKey')=='keep', f'stamper dropped an unknown top-level repo-owned key on re-stamp: {d}'
assert d['ruleOverrides'].get('futureSubkey')=={}, f'stamper dropped an unknown ruleOverrides subkey on re-stamp: {d}'
" && ok "override keys survive re-stamp" || bad "override keys survive re-stamp" "assertion failed"

# engines.node is setdefault, not canonical-wins: a repo that declared a
# STRICTER floor made a real decision, and clobbering it to the kit's ">=22.12.0"
# would silently LOWER a floor while looking like a routine re-stamp.
G="$(mktemp -d)"
(cd "$G" && git init -q && git config core.hooksPath /dev/null \
  && printf '{"name":"g","engines":{"node":">=24.0.0","npm":">=10"}}' > package.json \
  && printf '{}' > tsconfig.json \
  && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m init)
bash "$S" "$G" --profile node >/dev/null 2>&1
python3 -c "
import json
e=json.load(open('$G/package.json'))['engines']
assert e['node']=='>=24.0.0', f'stamper lowered a stricter engines.node floor: {e}'
assert e['npm']=='>=10', f'stamper dropped a repo-owned engines key: {e}'
" && ok "stamp never lowers a stricter engines.node" || bad "stamp never lowers a stricter engines.node" "assertion failed"

# FIX (codex pre-commit, round 17): npm requires engines to be an OBJECT, and a
# malformed non-object one must not crash the stamper on the very repo it is
# supposed to repair.
B="$(mktemp -d)"
(cd "$B" && git init -q && git config core.hooksPath /dev/null \
  && printf '{"name":"b","engines":"node >=20"}' > package.json \
  && printf '{}' > tsconfig.json \
  && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m init)
rc=0; bash "$S" "$B" --profile node >/dev/null 2>&1 || rc=$?
[ "$rc" = 0 ] && ok "stamp survives a non-object engines" || bad "stamp survives a non-object engines" "rc=$rc"
python3 -c "
import json
e=json.load(open('$B/package.json'))['engines']
want=json.load(open('$DIR/../ts/engines.json'))['node']
assert isinstance(e, dict) and e['node']==want, e
" && ok "a non-object engines is replaced with the kit floor" || bad "a non-object engines is replaced with the kit floor" "assertion failed"

# first stamp without a toolchain must still succeed, leaving burnDown empty and
# naming the follow-up command (stamp itself stays offline and deterministic).
# Deterministic regardless of the HOST's own tooling: baseline-rules.sh checks
# THIS repo's own node_modules/.bin/oxlint (never populated here — no npm ci
# ran), not any globally installed linter, so this can't flake on a box that
# happens to have oxlint/ruff/uvx on PATH.
N="$(mktemp -d)"
(cd "$N" && git init -q && git config core.hooksPath /dev/null \
  && printf '{"name":"n"}' > package.json && printf '{}' > tsconfig.json \
  && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m init)
out="$(bash "$S" "$N" --profile node 2>&1)"
python3 -c "
import json
d=json.load(open('$N/.quality-kit.json'))
assert d['ruleOverrides']['burnDown']=={}, d
" && ok "first stamp without toolchain leaves burnDown empty" || bad "first stamp without toolchain leaves burnDown empty" "assertion failed"
echo "$out" | grep -q "baseline-rules.sh" && ok "stamp names the baseline follow-up" || bad "stamp names the baseline follow-up" "$out"
# stamp dirties the tree by design before it seeds, so baseline-rules.sh warns —
# and that warning is the operator's only hint the counts may not match CI
echo "$out" | grep -q "working tree is dirty" && ok "stamp surfaces baseline-rules.sh's dirty-tree warning" || bad "stamp surfaces baseline-rules.sh's dirty-tree warning" "$out"

# a re-stamp must NOT regenerate or reset an existing burn-down
python3 -c "
import json; p='$N/.quality-kit.json'; d=json.load(open(p))
d['ruleOverrides']['burnDown']={'func-style':7}; json.dump(d,open(p,'w'))"
bash "$S" "$N" --profile node >/dev/null 2>&1
python3 -c "
import json
d=json.load(open('$N/.quality-kit.json'))
assert d['ruleOverrides']['burnDown']=={'func-style':7}, d
" && ok "re-stamp does not regenerate the burn-down" || bad "re-stamp does not regenerate the burn-down" "assertion failed"

# --- the seed records what the ratchet will measure, not the discovery pass (#41) ---
# The discovery pass lints the repo before any burn-down rule is demoted to warn;
# the ratchet counts it with the ledger in place. Where the two disagree, a
# single-pass seed is red on day one. The stub oxlint makes that disagreement
# deterministic: it reports one set while burnDown is {} and another once seeded.
KITROOT="$(cd "$DIR/.." && pwd)"
stub_repo() { # stub_repo <rules while burnDown is {}> <rules once seeded> — each a
              # space-separated list of eslint rules (one per diagnostic), or `crash`
  local r; r="$(mktemp -d)"
  # shaped like fresh() in check-drift.test.sh, so the drift gate is clean on it
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf '{"name":"fix","dependencies":{"next":"^16.3.1"},"scripts":{"build":"true"}}' > package.json \
    && printf '{"lockfileVersion":3,"packages":{"node_modules/next":{"version":"16.3.1"}}}' > package-lock.json \
    && printf 'import { it } from "vitest";\nit("smoke", () => {});\n' > smoke.test.ts \
    && printf 'export default { test: { maxWorkers: 2 } };\n' > vitest.config.ts \
    && printf '{}' > tsconfig.json && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m init)
  mkdir -p "$r/node_modules/.bin"
  cat > "$r/node_modules/.bin/oxlint" <<EOF
#!/usr/bin/env bash
seeded="\$(python3 -c "import json,sys;print(bool(json.load(open(sys.argv[1]))['ruleOverrides']['burnDown']))" "\$(dirname "\$0")/../../.quality-kit.json")"
[ "\$seeded" = True ] && emit='$2' || emit='$1'
[ "\$emit" = crash ] && { echo crash; exit 1; }
python3 -c "import json,sys;print(json.dumps({'diagnostics':[{'code':'eslint(%s)' % r} for r in sys.argv[1:]]}))" \$emit
EOF
  chmod +x "$r/node_modules/.bin/oxlint"
  echo "$r"
}
burn_is() { python3 -c "
import json,sys
got=json.load(open(sys.argv[1]))['ruleOverrides']['burnDown']
sys.exit(0 if got==json.loads(sys.argv[2]) else 1)" "$1/.quality-kit.json" "$2"; }
ratchet() { KIT_DIR="$KITROOT" bash "$DIR/check-drift.sh" "$1" --ratchet 2>&1; }

T="$(stub_repo "func-style func-style no-console no-console no-console" "func-style func-style func-style func-style")"
rc=0; out="$(bash "$S" "$T" --profile nextjs 2>&1)" || rc=$?
[ "$rc" = 0 ] && burn_is "$T" '{"func-style": 4}' \
  && ok "seed records the ratchet's recount, not the discovery pass" \
  || bad "seed records the ratchet's recount, not the discovery pass" "rc=$rc burnDown=$(cat "$T/.quality-kit.json") out=$out"
grep -q '"burnDownSeeded": true' "$T/.quality-kit.json" \
  && ok "a non-empty seed carries the burnDownSeeded marker" || bad "a non-empty seed carries the burnDownSeeded marker" "$(cat "$T/.quality-kit.json")"
echo "$out" | grep "no-console" | grep -q "dropped" \
  && ok "a rule the recount measures at zero is dropped by name" || bad "a rule the recount measures at zero is dropped by name" "$out"
echo "$out" | grep -qF "seeded ruleOverrides.burnDown with 1 rules" \
  && ok "the seed summary counts the recorded rules" || bad "the seed summary counts the recorded rules" "$out"
rc=0; dout="$(ratchet "$T")" || rc=$?
[ "$rc" = 0 ] && ! echo "$dout" | grep -qE "burn-down (complete|regressed)" \
  && ok "a freshly seeded ledger is ratchet-clean on day one" || bad "a freshly seeded ledger is ratchet-clean on day one" "rc=$rc $dout"

# negative control: the single-pass numbers under the SAME fixture go red both ways
python3 -c "
import json,sys; p=sys.argv[1]; d=json.load(open(p))
d['ruleOverrides']['burnDown']={'func-style':2,'no-console':3}; json.dump(d,open(p,'w'))" "$T/.quality-kit.json"
rc=0; dout="$(ratchet "$T")" || rc=$?
[ "$rc" != 0 ] && echo "$dout" | grep -qF "burn-down complete for no-console" \
  && echo "$dout" | grep -qF "burn-down regressed: func-style 4 > recorded 2" \
  && ok "the single-pass ledger is red under the same fixture" || bad "the single-pass ledger is red under the same fixture" "rc=$rc $dout"

T="$(stub_repo "no-console no-console no-console" "")"
rc=0; out="$(bash "$S" "$T" --profile nextjs 2>&1)" || rc=$?
[ "$rc" = 0 ] && burn_is "$T" '{}' \
  && ok "a seed whose every rule recounts to zero leaves an empty ledger" \
  || bad "a seed whose every rule recounts to zero leaves an empty ledger" "rc=$rc burnDown=$(cat "$T/.quality-kit.json") out=$out"
echo "$out" | grep "no-console" | grep -q "dropped" \
  && ok "the all-zero seed names the dropped rule" || bad "the all-zero seed names the dropped rule" "$out"
ratchet "$T" >/dev/null && ok "the all-zero seed is ratchet-clean" || bad "the all-zero seed is ratchet-clean" "$(ratchet "$T" || true)"

# a crashed recount must not leave the discovery pass's numbers behind as the ledger
T="$(stub_repo "func-style func-style" crash)"
rc=0; out="$(bash "$S" "$T" --profile nextjs 2>&1)" || rc=$?
[ "$rc" = 0 ] && burn_is "$T" '{}' \
  && ok "a failed recount leaves no first-pass numbers behind" \
  || bad "a failed recount leaves no first-pass numbers behind" "rc=$rc burnDown=$(cat "$T/.quality-kit.json") out=$out"
! grep -q burnDownSeeded "$T/.quality-kit.json" \
  && ok "an empty ledger is not marked seeded" || bad "an empty ledger is not marked seeded" "$(cat "$T/.quality-kit.json")"
echo "$out" | grep -q "baseline-rules.sh" && echo "$out" | grep -q "did not produce a valid" \
  && ok "a failed recount surfaces the linter's own diagnostic" || bad "a failed recount surfaces the linter's own diagnostic" "$out"

# ORDERING REGRESSION: on a python first stamp the burn-down is seeded and THEN
# ruff.toml is rendered. Reverse the two and the rendered file omits every rule
# just seeded — the repo goes red on day one and can never match a fresh render.
if command -v uvx >/dev/null 2>&1 || command -v ruff >/dev/null 2>&1; then
  Y="$(mktemp -d)"
  (cd "$Y" && git init -q && git config core.hooksPath /dev/null \
    && printf 'import sys\nimport os\n\nx = 1\n' > a.py \
    && printf 'def test_smoke():\n    assert True\n' > test_smoke.py \
    && git add -A && git -c user.name=test -c user.email=test@test.local commit -q -m init)
  bash "$S" "$Y" --profile python >/dev/null 2>&1
  python3 -c "
import json
d=json.load(open('$Y/.quality-kit.json'))
burn=d['ruleOverrides']['burnDown']
assert burn, 'first stamp should have seeded a burn-down from the real violations'
assert all(type(v) is int and v > 0 for v in burn.values()), f'seed recorded a non-positive count: {burn}'
toml=open('$Y/ruff.toml').read()
for rule in burn:
    assert rule in toml, (f'seeded rule {rule} missing from rendered ruff.toml — '
                          'the render ran BEFORE the seed; swap the two blocks in stamp.sh')
" && ok "python first stamp renders ruff.toml AFTER seeding" || bad "python first stamp renders ruff.toml AFTER seeding" "assertion failed"
  # and the freshly stamped python repo must be drift-clean
  KIT_DIR="$(cd "$(dirname "$S")/.." && pwd)" bash "$(dirname "$S")/check-drift.sh" "$Y" >/dev/null 2>&1 \
    && ok "python first stamp is drift-clean" || bad "python first stamp is drift-clean" "drift gate rejected a fresh stamp"
  ratchet "$Y" >/dev/null \
    && ok "python first stamp is ratchet-clean on day one" || bad "python first stamp is ratchet-clean on day one" "$(ratchet "$Y" || true)"
else
  echo "SKIP python first-stamp ordering (no ruff/uvx available)"
fi

# --- the stamped workflow must match the repo's real package manager (#7) -----
# The workflow hardcodes an install command and a setup-node cache key, and
# check-drift reads that manager's lockfile, so stamping the wrong variant hands
# back CI that cannot install plus a drift gate red on a file the repo will never
# have. npm and pnpm each get their own variant; everything else is refused, and
# each refusal case asserts that NOTHING was written — a half-stamped repo is its
# own problem.
pm_repo() { # pm_repo <lockfiles> [package.json contents] [pnpm lockfileVersion]
  local r; r="$(mktemp -d)"
  (
    cd "$r"
    git init -q && git config core.hooksPath /dev/null
    printf '%s' "${2:-{\"name\":\"pm\"\}}" > package.json
    printf '{"compilerOptions":{"jsx":"preserve"}}' > tsconfig.json
    # pnpm-lock.yaml gets a REAL generation header: stamp.sh has to know which
    # pnpm can read it, so a placeholder file would exercise nothing but the
    # unknown-generation refusal. Default 9.0 — what pnpm 9-11 write today.
    for f in $1; do
      case "$f" in
        pnpm-lock.yaml) printf "lockfileVersion: '%s'\n" "${3:-9.0}" > "$f" ;;
        *)              printf 'lock\n' > "$f" ;;
      esac
    done
    git add -A && git -c user.name=t -c user.email=t@t.local commit -q -m init
  ) >/dev/null
  echo "$r"
}

refuses() { # refuses <name> <repo> <expected-substring>
  local name="$1" repo="$2" want="$3" out rc=0
  out="$(bash "$S" "$repo" --profile nextjs 2>&1)" || rc=$?
  if [ "$rc" = 0 ]; then
    bad "$name" "stamp SUCCEEDED on an unsupported manager"
  elif ! printf '%s' "$out" | grep -q "$want"; then
    bad "$name" "wrong message: $out"
  elif [ -e "$repo/.quality-kit.json" ] || [ -e "$repo/.github/workflows/quality.yml" ]; then
    bad "$name" "refused but left the repo half-stamped"
  else
    ok "$name"
  fi
}

stamps_variant() { # stamps_variant <name> <repo> <ts/quality.*.yml>
  local name="$1" repo="$2" want="$3" rc=0
  bash "$S" "$repo" --profile nextjs >/dev/null 2>&1 || rc=$?
  if [ "$rc" != 0 ]; then
    bad "$name" "stamp refused a supported repo (exit $rc)"
  elif ! cmp -s "$(dirname "$S")/../$want" "$repo/.github/workflows/quality.yml"; then
    bad "$name" "stamped workflow is not $want"
  else
    ok "$name"
  fi
}

refuses "yarn repo is refused (out of scope, not treated as npm)" "$(pm_repo yarn.lock)" 'detected \[yarn\]'
refuses "bun repo is refused" "$(pm_repo bun.lockb)" 'detected \[bun\]'

# A declaration naming something the kit does not serve must REFUSE, not fall
# through to npm. Emitting no signal for it made a deno repo look identical to a
# bare one, so it got a green stamp carrying `npm ci` CI — the silent-npm
# outcome #7's scope note forbids by name.
refuses "an unrecognised packageManager is refused, not silently treated as npm" \
  "$(pm_repo '' '{"name":"pm","packageManager":"deno@2.1.4"}')" 'detected \[unsupported:deno\]'
# Case-sensitively: corepack does not resolve 'Deno' either, and a detector that
# lowercased would eventually turn 'PNPM@9' into a supported manager by accident.
refuses "a mixed-case unrecognised packageManager is refused" \
  "$(pm_repo '' '{"name":"pm","packageManager":"Deno@2"}')" 'detected \[unsupported:Deno\]'
# The signal is PREFIXED, and that is what makes sanitising safe: 'pnpm!@9.0.0' is
# a name corepack cannot resolve, and stripping the '!' to make the token safe for
# the signal list would otherwise promote it to a supported manager and stamp the
# pnpm workflow for it (codex, round 2). No supported value contains a colon.
refuses "a near-miss of a supported name is not sanitised INTO one" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm!@9.0.0"}')" 'detected \[pnpm unsupported:pnpm\]'
# ...and a declaration with no usable name is still positive evidence of a broken
# declaration. Defaulting it to npm is the same silent-npm bug wearing a
# different value, so each of these refuses under a placeholder name.
for bad_pm in '""' '"@1.2.3"' '{"name":"pnpm"}' 'null'; do
  refuses "packageManager $bad_pm is refused rather than defaulting to npm" \
    "$(pm_repo '' "{\"name\":\"pm\",\"packageManager\":$bad_pm}")" 'detected \[unsupported:unnamed\]'
done

# Two lockfiles is ambiguous. Picking one is how a repo gets CI for a manager it
# does not use, so it fails closed rather than resolving.
refuses "two lockfiles are ambiguous and refused, not resolved" \
  "$(pm_repo 'package-lock.json pnpm-lock.yaml')" 'detected \[npm pnpm\]'

# ...and a declaration contradicting the lockfile is ambiguous, not resolved either way.
refuses "a packageManager contradicting the lockfile is refused" \
  "$(pm_repo package-lock.json '{"name":"pm","packageManager":"pnpm@9.1.0"}')" 'detected \[npm pnpm\]'

# Each supported manager gets ITS OWN workflow, byte-for-byte. Asserting the
# stamp merely succeeded would pass while every pnpm repo received `npm ci`,
# which is the whole of #7.
stamps_variant "an npm repo is stamped with the npm workflow" \
  "$(pm_repo package-lock.json)" ts/quality.npm.yml
stamps_variant "a pnpm repo is stamped with the pnpm workflow, not npm's" \
  "$(pm_repo pnpm-lock.yaml)" ts/quality.pnpm.yml

# A declared manager is the only signal a repo has before its first lockfile is
# committed — otherwise a fresh pnpm repo looks like a bare repo and gets npm CI.
stamps_variant "a declared packageManager picks the variant without a lockfile" \
  "$(pm_repo '' '{"name":"pm","packageManager":"pnpm@9.1.0"}')" ts/quality.pnpm.yml

# --- the stamped pnpm CI must be able to READ the committed lockfile (#7) -----
# quality.pnpm.yml runs `corepack enable pnpm`, which resolves `latest` unless the
# repo declares an exact version. The lockfile generations are not interchangeable
# in EITHER direction (both measured, both ERR_PNPM_LOCKFILE_BREAKING_CHANGE: pnpm
# 11 on a 6.0 lockfile, pnpm 8.15.9 on a 9.0 one), so a stamp that ignores the
# generation succeeds and hands back CI that cannot install — #7's own failure.
refuses "a generation-6 pnpm lockfile with no packageManager is refused" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm"}' 6.0)" 'ERR_PNPM_LOCKFILE_BREAKING_CHANGE'
# the refusal has to carry the remedy, not just the diagnosis — an operator (or a
# repair-loop agent) that is told only "refused" reaches for --force next
refuses "the generation-6 refusal names the exact pnpm 8 remedy" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm"}' 6.0)" 'pnpm@8.15.9'
stamps_variant "a generation-6 lockfile with an exact pnpm 8 declaration stamps" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm@8.15.9"}' 6.0)" ts/quality.pnpm.yml
# corepack rejects a RANGE outright ("expected a semver version", corepack 0.35.0),
# so `pnpm@8.x` is not a lesser form of the remedy above — it is a second red CI.
refuses "a range packageManager is refused (corepack wants an exact version)" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm@8.x"}' 6.0)" 'expected a semver version'
# the mirror: pnpm 8 cannot read a generation-9 lockfile either, so a stale pin
# left behind by a lockfile migration is equally guaranteed-red CI
refuses "an exact pnpm 8 declaration against a generation-9 lockfile is refused" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm@8.15.9"}' 9.0)" 'refuses to read'
stamps_variant "a generation-9 lockfile stamps with no declaration needed" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm"}' 9.0)" ts/quality.pnpm.yml
# a hash-suffixed exact version is what `corepack use` writes, and corepack
# resolves it — refusing it would reject the field the kit tells repos to add.
# The digest below is the REAL one `corepack use pnpm@8.15.9` writes (0.35.0).
PNPM8_SHA='sha512.499434c9d8fdd1a2794ebf4552b3b25c0a633abcee5bb15e7b5de90f32f47b513aca98cd5cfd001c31f0db454bc3804edccd578501e4ca293a6816166bbd9f81'
stamps_variant "an exact version with corepack's integrity suffix is accepted" \
  "$(pm_repo pnpm-lock.yaml "{\"name\":\"pm\",\"packageManager\":\"pnpm@8.15.9+$PNPM8_SHA\"}" 6.0)" ts/quality.pnpm.yml
# ...but the suffix is corepack's integrity spec, which it parses and verifies the
# download against, so a malformed one is one more guaranteed-red install. Passing
# it through unvalidated would let anything after a `+` stamp (codex, round 1).
refuses "a malformed integrity suffix is refused, not passed through" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm@8.15.9+garbage"}' 6.0)" 'expected a semver version'
# A digest of the wrong length can NEVER match what the tarball hashes to, so it is
# not merely unverifiable here — it is already known-bad (codex, round 4).
refuses "a truncated digest is refused, not accepted as well-formed" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm@8.15.9+sha512.abc"}' 6.0)" 'expected a semver version'
refuses "an unknown digest algorithm is refused" \
  "$(pm_repo pnpm-lock.yaml "{\"name\":\"pm\",\"packageManager\":\"pnpm@8.15.9+md5.${PNPM8_SHA#sha512.}\"}" 6.0)" 'expected a semver version'
# "exact version" means SEMVER-exact. corepack rejects a leading zero and an empty
# prerelease identifier with the same "expected a semver version" (both measured,
# corepack 0.35.0), so a looser check would wave through a declaration CI cannot
# resolve (codex, round 5) — while a VALID prerelease must still stamp.
refuses "a leading-zero version is refused (not semver, corepack rejects it)" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm@09.0.0"}' 9.0)" 'expected a semver version'
refuses "an empty prerelease identifier is refused" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm@8.15.9-alpha."}' 6.0)" 'expected a semver version'
stamps_variant "a valid prerelease version still stamps" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm@8.15.9-alpha.1"}' 6.0)" ts/quality.pnpm.yml
# The detector's name rule and the stamper's validation have to agree about WHICH
# declarations are about pnpm, or one slips between them: `pnpm @9.0.0` detects as
# pnpm, corepack cannot resolve it, and a stricter reading in the stamper would
# skip validation and stamp it as if nothing were declared (codex, round 3).
refuses "a declaration with stray whitespace is refused, not skipped over" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":"pnpm @9.0.0"}' 9.0)" 'expected a semver version'
# corepack does not trim the field either — a padded value gets "Unsupported
# package manager specification" (measured), so the stamper must validate the raw
# string rather than a normalised copy CI never sees (codex, round 7).
refuses "a padded declaration is refused, not normalised into a valid one" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm","packageManager":" pnpm@9.0.0 "}' 9.0)" 'expected a semver version'
# an unrecognised generation fails closed like the drift gate's schema reader:
# the kit cannot name the pnpm that reads it, so it will not guess one
refuses "an unrecognised lockfile generation is refused, not guessed" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm"}' 5.4)" 'a generation this kit does not know'
# ...and a corrupt header is not gen 6 because it starts with a 6 (codex, round 6)
refuses "a malformed lockfileVersion is not read as its leading digit" \
  "$(pm_repo pnpm-lock.yaml '{"name":"pm"}' 6.not-a-version)" 'a generation this kit does not know'

# The two workflow variants are byte-owned COPIES, so they drift silently: a
# checkout SHA bumped in one and not the other is a version skew nobody sees
# until a stamped repo's CI behaves differently from its neighbour's. Strip the
# comments, the blank lines and the manager-specific lines, and what is left must be
# identical. The filter names those lines exactly: dropping every line that merely
# mentions `npm` would hide the shared `npm run test:unit` selection logic.
qy_common() { # the eval line stays compared: only npm's pre/post hook wrapper is stripped from it
  grep -vE 'corepack|Enable pnpm|cache:|npm ci|pnpm install|exec p?npm run validate' "$1" \
    | sed -E 's/npm run prevalidate --if-present && //; s/ && npm run postvalidate --if-present//' \
    | grep -vE '^\s*(#|$)' || true; }
if [ "$(qy_common "$(dirname "$S")/../ts/quality.npm.yml")" = "$(qy_common "$(dirname "$S")/../ts/quality.pnpm.yml")" ]; then
  ok "the npm and pnpm workflows differ only in manager-specific lines"
else
  bad "the npm and pnpm workflows differ only in manager-specific lines" \
    "$(diff <(qy_common "$(dirname "$S")/../ts/quality.npm.yml") <(qy_common "$(dirname "$S")/../ts/quality.pnpm.yml") || true)"
fi

# No signal at all stays allowed on purpose: stamping before the first install
# reconcile is an existing flow, and refusing it would break re-stamps for the two
# repos already on the kit. NO EVIDENCE and evidence of a manager the kit does not
# serve are different cases and must not collapse into one another — this is the
# half that has to keep defaulting, and it defaults to the npm workflow.
BAREM="$(pm_repo '')"
stamps_variant "a repo with no lockfile and no declaration still stamps as npm" \
  "$BAREM" ts/quality.npm.yml
[ -f "$BAREM/.quality-kit.json" ] \
  && ok "the bare-repo stamp is complete" \
  || bad "the bare-repo stamp is complete" "no .quality-kit.json"

# A missing python3 must fail loudly, not quietly downgrade detection. It was always
# a hard requirement (the merges below are a python3 heredoc); swallowing its absence
# during detection would turn a declared pnpm repo back into a silent npm stamp.
# PATH is cut down to just what stamp.sh uses before the guard, so python3 is genuinely
# unreachable rather than merely shadowed.
NOPY="$(mktemp -d)/bin"; mkdir -p "$NOPY"
for b in bash dirname cat; do ln -s "$(command -v "$b")" "$NOPY/$b"; done
PMR="$(pm_repo '' '{"name":"pm","packageManager":"pnpm@9.1.0"}')"
rc=0
out="$(PATH="$NOPY" bash "$S" "$PMR" --profile nextjs 2>&1)" || rc=$?
if [ "$rc" = 0 ]; then
  bad "a missing python3 is refused, not silently downgraded" "stamp SUCCEEDED without python3"
elif printf '%s' "$out" | grep -q "python3 is required"; then
  ok "a missing python3 is refused, not silently downgraded"
else
  bad "a missing python3 is refused, not silently downgraded" "wrong message: $out"
fi

# Python profiles never write quality.yml or read package-lock.json, so a stray JS
# lockfile is none of this check's business.
PYR="$(mktemp -d)"
(cd "$PYR" && git init -q && git config core.hooksPath /dev/null \
   && printf 'lock\n' > pnpm-lock.yaml \
   && git add -A && git -c user.name=t -c user.email=t@t.local commit -q -m init) >/dev/null
bash "$S" "$PYR" --profile python >/dev/null 2>&1 \
  && [ -f "$PYR/.quality-kit.json" ] \
  && ok "a python repo with a stray JS lockfile is unaffected" \
  || bad "a python repo with a stray JS lockfile is unaffected" "refused"

# tsconfig is JSONC: tsc accepts comments and trailing commas, so a commented
# tsconfig must neither crash the stamper (it did: JSONDecodeError on
# booking-platform) nor lose its comments to a json rewrite.
mk_jsonc_repo() {  # $1 = tsconfig.json body
  local r; r="$(mktemp -d)"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null \
    && printf '%s' "$1" > tsconfig.json \
    && git add -A && git -c user.name=t -c user.email=t@t.local commit -q -m init) >/dev/null
  echo "$r"
}
JC="$(mk_jsonc_repo '{
  "compilerOptions": {
    "strict": true,
    // keep: explicit .ts specifiers /* not a block */
    "paths": { "@/*": ["./src/*"] },
  },
  /* block comment */
  "include": ["**/*.ts"],
}
')"
bash "$S" "$JC" --profile nextjs >/dev/null 2>&1 && python3 -c "
s=open('$JC/tsconfig.json').read()
assert s.startswith('{\n  \"extends\": \"./tsconfig.quality.json\",\n  \"compilerOptions\"'), s
for keep in ('// keep: explicit .ts specifiers /* not a block */', '/* block comment */',
             '\"./src/*\"', '\"**/*.ts\"'):
    assert keep in s, keep
" && ok "commented tsconfig without extends: extends inserted, comments kept" \
  || bad "commented tsconfig without extends: extends inserted, comments kept" "$(cat "$JC/tsconfig.json")"

JK="$(mk_jsonc_repo '{
  // already stamped
  "compilerOptions": { "paths": { "@/*": ["./src/*"] } },
  "extends": "./tsconfig.quality.json",
}
')"
before="$(sha256sum < "$JK/tsconfig.json")"
bash "$S" "$JK" --profile nextjs >/dev/null 2>&1 && [ "$before" = "$(sha256sum < "$JK/tsconfig.json")" ] \
  && ok "commented tsconfig already correct: byte-identical" \
  || bad "commented tsconfig already correct: byte-identical" "$(cat "$JK/tsconfig.json")"

JX="$(mk_jsonc_repo '{
  // chained base
  "extends": "@base/x",
  "compilerOptions": {}
}
')"
before="$(sha256sum < "$JX/tsconfig.json")"
rc=0; out="$(bash "$S" "$JX" --profile nextjs 2>&1)" || rc=$?
if [ "$rc" != 0 ] && printf '%s' "$out" | grep -Fq 'set it by hand to "extends": ["@base/x", "./tsconfig.quality.json"]' \
   && printf '%s' "$out" | grep -Fq "$JX/tsconfig.json" \
   && [ "$before" = "$(sha256sum < "$JX/tsconfig.json")" ]; then
  ok "commented tsconfig with a different extends: refused, file untouched"
else
  bad "commented tsconfig with a different extends: refused, file untouched" "rc=$rc out=$out"
fi

# plain JSON keeps the json-rewrite path, unchanged
JP="$(mk_jsonc_repo '{"compilerOptions":{"strict":true}}')"
bash "$S" "$JP" --profile nextjs >/dev/null 2>&1 && python3 -c "
import json
s=open('$JP/tsconfig.json').read()
assert s==json.dumps({'compilerOptions':{'strict':True},'extends':'./tsconfig.quality.json'},indent=2)+'\n', s
" && ok "plain tsconfig: json rewrite as before" || bad "plain tsconfig: json rewrite as before" "$(cat "$JP/tsconfig.json")"

# #80: a kit pin is a floor. A repo AHEAD of the pin keeps its version (the stamper never writes the
# lockfile, so a downgrade can never pass `npm ci`); behind, missing or not an exact version, it gets
# the pin. The versions are derived from ts/pins.json, so the case survives the next pin bump.
PN="$(mktemp -d)"
python3 - "$DIR/../ts/pins.json" "$PN" <<'PY'
import json, sys
pins = json.load(open(sys.argv[1]))
ahead = lambda v: ".".join(v.split(".")[:-1] + [str(int(v.split(".")[-1]) + 1)])
dd = {
    "vitest": ahead(pins["vitest"]),   # one patch ahead: must survive
    "oxlint": "0.0.1",                 # behind: raised
    # behind numerically, AHEAD as a string ("9" > "5"): raised only by a numeric compare
    "oxfmt": "0.9.0",
    "typescript": "^99",               # a range is not an exact version: pinned
    "ultracite": ahead(pins["ultracite"]) + ".1",  # ahead but not X.Y.Z, so npm cannot install it: pinned
}
assert tuple(map(int, pins["oxfmt"].split("."))) > (0, 9, 0) and pins["oxfmt"] < "0.9.0", pins["oxfmt"]
json.dump({"name": "fix", "scripts": {"build": "next build"}, "devDependencies": dd}, open(sys.argv[2] + "/package.json", "w"))
json.dump(dd, open(sys.argv[2] + "/before.json", "w"))
PY
(cd "$PN" && git init -q && git config core.hooksPath /dev/null && printf '{}' > tsconfig.json)
if bash "$S" "$PN" --profile nextjs >/dev/null 2>&1 && msg="$(python3 - "$DIR/../ts/pins.json" "$PN" <<'PY'
import json, sys
pins = json.load(open(sys.argv[1]))
before = json.load(open(sys.argv[2] + "/before.json"))
got = json.load(open(sys.argv[2] + "/package.json"))["devDependencies"]
want = dict(pins, vitest=before["vitest"])
print({k: (got.get(k), want[k]) for k in want if got.get(k) != want[k]})
sys.exit(got != want)
PY
)"; then
  ok "a devDependency ahead of the kit pin survives; behind, missing or a range is pinned"
else
  bad "a devDependency ahead of the kit pin survives; behind, missing or a range is pinned" "${msg:-stamp failed}"
fi

# --- the go profile -----------------------------------------------------------
# shellcheck source=go/PINS
. "$DIR/../go/PINS"
# shellcheck source=go/toolchain-test.sh
. "$DIR/../go/toolchain-test.sh"
# nogo_path: a PATH with the tools the scripts use and no go, to prove the go profile refuses without it
nogo_path() {
  local d t p; d="$(mktemp -d)"
  for t in bash python3 git grep sed awk tr sort head tail cat cp mv rm ln mkdir rmdir dirname basename find xargs cmp diff \
           mktemp touch chmod install env readlink date wc id uname cut tee true false stat realpath ls; do
    p="$(command -v "$t" 2>/dev/null || true)"; [ -x "$p" ] && ln -s "$p" "$d/$t"
  done
  echo "$d"
}
# mk_go_repo [<toolchain line>] [<go version>] — a committed module with one package, no Go
# binary needed. The go line defaults to the pin's language version, below its toolchain.
mk_go_repo() {
  local r; r="$(mktemp -d)"
  mkdir -p "$r/p"
  printf 'module example.com/gofix\n\ngo %s\n' "${2:-${GO_VERSION%.*}}" > "$r/go.mod"
  if [ -n "${1:-}" ]; then printf '\n%s\n' "$1" >> "$r/go.mod"; fi
  printf '// Package p is a fixture.\npackage p\n' > "$r/p/p.go"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null && git add -A \
    && git -c user.name=test -c user.email=test@test.local commit -q -m init)
  echo "$r"
}
go_refused() { # <name> <repo> <needle>
  local rc=0 out; out="$(bash "$S" "$2" --profile go 2>&1)" || rc=$?
  if [ "$rc" != 0 ] && echo "$out" | grep -qF -- "$3" && [ ! -e "$2/.quality-kit.json" ] && [ ! -e "$2/.golangci.yml" ]; then
    ok "$1"
  else
    bad "$1" "rc=$rc $out"
  fi
}
# no go on PATH: refuse, never parse go.mod by hand
R="$(mk_go_repo "toolchain go$GO_VERSION")"; NG="$(nogo_path)"
rc=0; out="$(PATH="$NG" bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 78 ] && echo "$out" | grep -q "go is not on PATH" && [ ! -e "$R/.quality-kit.json" ] \
  && ok "go: stamp refuses, writing nothing, when go is not on PATH" || bad "go: stamp refuses, writing nothing, when go is not on PATH" "rc=$rc $out"
# --- go: make fuzz discovers every Fuzz target in every package -------------
# A fake `go` on PATH prints a canned `go test -list` and records each -fuzz call, so nothing
# fuzzes here. Two targets in one package, none in a second, one in a third, and a Test name
# that is not a Fuzz target.
FZ="$(mktemp -d)"; mkdir -p "$FZ/bin"
cp "$DIR/../go/Makefile.quality" "$FZ/Makefile"
cat > "$FZ/bin/go" <<'SH'
#!/usr/bin/env bash
# A canned module: a has FuzzOne, FuzzTwo and TestKeep; b has no test files; c has FuzzThree; d has no
# tests. `-list RE PATTERN` prints, for each package of PATTERN, the names matching RE and then the
# package's result line, as go does, and refuses any pattern but ./... . With GOFLAGS=-json and no
# -json=false it prints events instead, as go does.
case " $* " in
  *" -list "*)
    [ -z "${FAKE_LIST_FAIL:-}" ] || { echo "# example.com/fz/c: build failed"; exit 1; }
    [ -z "${FAKE_LIST_JUNK:-}" ] || { echo "something else entirely"; exit 0; }
    args=("$@"); re=""; pat="${args[${#args[@]}-1]}"
    for i in "${!args[@]}"; do [ "${args[$i]}" = -list ] && re="${args[$((i + 1))]}"; done
    case "${GOFLAGS:-}" in
      *-json*) case " $* " in *" -json=false "*) ;; *) echo '{"Action":"start","Package":"example.com/fz/a"}'; exit 0 ;; esac ;;
    esac
    [ "$pat" = './...' ] || { echo "unexpected package pattern $pat" >&2; exit 2; }
    emit() { # <result line> <names...>
      local res="$1" n; shift
      for n in "$@"; do if [[ $n =~ $re ]]; then echo "$n"; fi; done
      printf '%b\n' "$res"
    }
    emit 'ok  \texample.com/fz/a\t0.004s' FuzzOne FuzzTwo TestKeep
    emit '?   \texample.com/fz/b\t[no test files]'
    emit 'ok  \texample.com/fz/c\t0.003s' FuzzThree
    emit 'ok  \texample.com/fz/d\t0.002s' ;;
  *" -fuzz="*) echo "$*" >> "$FAKE_LOG"; [ -z "${FAKE_FUZZ_FAIL:-}" ] || exit 1 ;;
  *) echo "unexpected go $*" >&2; exit 2 ;;
esac
SH
chmod +x "$FZ/bin/go"
fz() { (cd "$FZ" && : > "$FZ/log" && PATH="$FZ/bin:$PATH" FAKE_LOG="$FZ/log" make fuzz FUZZTIME=7s "$@" 2>&1); }
rc=0; out="$(fz)" || rc=$?
want="test -run ^\$ -fuzz=^FuzzOne\$ -fuzztime=7s example.com/fz/a
test -run ^\$ -fuzz=^FuzzTwo\$ -fuzztime=7s example.com/fz/a
test -run ^\$ -fuzz=^FuzzThree\$ -fuzztime=7s example.com/fz/c"
[ "$rc" = 0 ] && [ "$(cat "$FZ/log")" = "$want" ] \
  && ok "go: make fuzz runs each Fuzz target in its own package, one at a time" \
  || bad "go: make fuzz runs each Fuzz target in its own package, one at a time" "rc=$rc $out | log: $(cat "$FZ/log")"
rc=0; out="$(FAKE_LIST_FAIL=1 fz)" || rc=$?
[ "$rc" != 0 ] && [ ! -s "$FZ/log" ] && echo "$out" | grep -q 'build failed' \
  && ok "go: make fuzz fails when the target listing fails" || bad "go: make fuzz fails when the target listing fails" "rc=$rc $out"
rc=0; out="$(FAKE_FUZZ_FAIL=1 fz)" || rc=$?
[ "$rc" != 0 ] && [ "$(wc -l < "$FZ/log")" -eq 1 ] \
  && ok "go: make fuzz stops at the first failing target" || bad "go: make fuzz stops at the first failing target" "rc=$rc $out | log: $(cat "$FZ/log")"
# GOFLAGS=-json turns the listing into events: the target asks for plain output, so it still finds all three
rc=0; out="$(GOFLAGS=-json fz)" || rc=$?
[ "$rc" = 0 ] && [ "$(wc -l < "$FZ/log")" -eq 3 ] \
  && ok "go: make fuzz still finds its targets under GOFLAGS=-json" || bad "go: make fuzz still finds its targets under GOFLAGS=-json" "rc=$rc $out | log: $(cat "$FZ/log")"
# output with no package result line at all is not "no targets"
rc=0; out="$(FAKE_LIST_JUNK=1 fz)" || rc=$?
[ "$rc" != 0 ] && [ ! -s "$FZ/log" ] && echo "$out" | grep -q 'no package result line' \
  && ok "go: make fuzz fails on listing output it does not recognise" || bad "go: make fuzz fails on listing output it does not recognise" "rc=$rc $out"
rm -r "$FZ"

# --- go: the factory's sealed gate holds back `make vuln`, and drops `-race` only without cgo -----
# govulncheck fetches its database from vuln.go.dev, and the factory's sealed gate (FACTORY_GATE=1)
# runs with no network. Ruling (software-factory#5346, option 3): skip that one network step there
# and keep the vulnerability check everywhere else. validate_args sets the make arguments of the
# `make validate` case below: under the flag `vuln` alone is held done (make -o) and a SKIP line
# names it, so format, lint and the unit tests still run; without the flag the whole target runs,
# and a VULN line says so, so every CI log shows the vulnerability check ran.
# The -race skip is a separate decision from the vuln skip. `go test -race` needs cgo (CGO_ENABLED=1
# and a C compiler) and the sealed gate has neither, so -race cannot run there. The alternative is a C
# compiler in the gate image. Under the flag AND with cgo confirmed absent only, the case puts a
# case-local `go` first on its PATH (norace_go) that drops `-race` from `go test` alone and runs the
# real go, by the absolute path resolved before the PATH changed, with everything else as given; a
# SKIP line names it. `make -o vuln validate` still runs the stamped test-unit recipe itself (its
# -shuffle=on, -p and environment), minus -race, and the case fails if no `-race` was dropped, so the
# SKIP line never claims a drop that did not happen. CI keeps -race: it runs this suite without the
# flag, so no case-local go. The stamped test-unit is unchanged; this is the kit's own stamp test.
# cgo_ok [dir]: 0 when cgo is available in dir's go environment (CGO_ENABLED=1 and `go env CC`
# resolves there), 1 when it is confirmed absent, 2 when `go env` itself failed. Only 1 drops -race:
# a failed probe keeps it, so the real run decides and fails loudly.
cgo_ok() {
  local enabled cc
  enabled="$(cd "${1:-.}" && GOTOOLCHAIN=local go env CGO_ENABLED 2>/dev/null)" || return 2
  [ "$enabled" = 1 ] || return 1
  cc="$(cd "${1:-.}" && GOTOOLCHAIN=local go env CC 2>/dev/null)" || return 2
  cc="${cc%% *}"
  [ -n "$cc" ] && (cd "${1:-.}" && command -v "$cc" >/dev/null 2>&1) || return 1
}
# validate_args [dir]: dir is the module the case runs in, where cgo is probed. Sets VALIDATE_ARGS
# and, when -race is dropped, NORACE_GO to the real go the case-local one runs (resolved on the
# caller's PATH).
validate_args() {
  local cgo=0
  VALIDATE_ARGS=(validate); NORACE_GO=
  if [ "${FACTORY_GATE:-}" = 1 ]; then
    VALIDATE_ARGS=(-o vuln validate)
    echo "SKIP go: make vuln — govulncheck fetches vuln.go.dev and FACTORY_GATE=1 (the factory's sealed gate) has no network; the rest of make validate runs"
    cgo_ok "${1:-.}" || cgo=$?
    if [ "$cgo" = 1 ]; then
      NORACE_GO="$(command -v go)"
      echo "SKIP go: -race needs cgo and FACTORY_GATE=1 (the factory's sealed gate) has none; the tests still run; CI runs them with -race"
    fi
  else
    echo "VULN go: make validate runs vuln (govulncheck ./...): FACTORY_GATE is not 1"
  fi
}
# norace_go <dir> <real go>: writes <dir>/go. For `go test` it drops each argument that is exactly
# `-race` and then touches <dir>/dropped; every other argument and every other go command pass
# through unchanged. It execs <real go>, an absolute path, never a PATH lookup that could find itself.
norace_go() {
  printf '#!/bin/sh\nif [ "${1:-}" = test ]; then\n  for a; do shift; if [ "$a" = -race ]; then : > "%s/dropped"; else set -- "$@" "$a"; fi; done\nfi\nexec "%s" "$@"\n' \
    "$1" "$2" > "$1/go"
  chmod +x "$1/go"
}
# run_validate_case <run>: the case itself, `<run> make VALIDATE_ARGS`. <run> puts RACE_WRAP (when
# set) first on its PATH. RACE_WRAP is set for that one call only and its directory is removed after,
# so nothing else ever runs through the case-local go.
run_validate_case() {
  local wrap rc=0
  [ -n "$NORACE_GO" ] || { "$1" make "${VALIDATE_ARGS[@]}"; return; }
  case "$NORACE_GO" in
    /*) ;;
    *) echo "go: the real go for the case-local one is not an absolute path: '$NORACE_GO'"; return 1 ;;
  esac
  wrap="$(mktemp -d)"
  norace_go "$wrap" "$NORACE_GO"
  RACE_WRAP="$wrap" "$1" make "${VALIDATE_ARGS[@]}" || rc=$?
  if [ "$rc" = 0 ] && [ ! -e "$wrap/dropped" ]; then
    echo "go: the SKIP line says -race was dropped, but no go test received -race"; rc=1
  fi
  rm -r "$wrap"
  return "$rc"
}
# Both arms against the stamped go/Makefile.quality itself, its tools replaced by stubs that log
# their calls, so this needs no toolchain and no network and runs everywhere (it sits before the
# pinned-go branch below for that reason).
# The stub `go` answers `go env CGO_ENABLED` / `go env CC` from FAKE_CGO / FAKE_CC, refuses -race
# without cgo and an unknown GOFLAGS flag the way the real one does, and logs the argv it received;
# `cc` is a stub C compiler. The Makefile is copied from a path with a space in it, as a kit checkout
# may have.
gate_before="${FACTORY_GATE-unset}"
VT="$(mktemp -d)"; mkdir "$VT/bin" "$VT/a kit"
for t in gofumpt goimports golangci-lint govulncheck cc; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls"\n' "$t" "$VT" > "$VT/bin/$t"; chmod +x "$VT/bin/$t"
done
cat > "$VT/bin/go" <<GO
#!/bin/sh
case "\$1 \$2" in
  "env CGO_ENABLED") [ -z "\${FAKE_ENV_FAIL:-}" ] || exit 1; echo "\${FAKE_CGO:-1}"; exit 0 ;;
  "env CC") echo "\${FAKE_CC:-cc}"; exit 0 ;;
esac
echo "go \$*" >> "$VT/calls"
case " \${GOFLAGS:-} " in
  *" -not-a-flag "*) echo "go: parsing \\\$GOFLAGS: unknown flag -not-a-flag" >&2; exit 2 ;;
esac
case " \$* " in
  *" -race "*) [ "\${FAKE_CGO:-1}" = 1 ] || { echo "go: -race requires cgo; enable cgo by setting CGO_ENABLED=1" >&2; exit 2; } ;;
esac
GO
chmod +x "$VT/bin/go"
cp "$DIR/../go/Makefile.quality" "$VT/a kit/Makefile.quality"
cp "$VT/a kit/Makefile.quality" "$VT/Makefile"
vt() { (cd "$VT" && PATH="${RACE_WRAP:+$RACE_WRAP:}$VT/bin:$PATH" "$@" 2>&1); }
# vrun <FACTORY_GATE> <FAKE_CGO> <FAKE_CC>: the case with the stubs, then one `go test -race after`
# call outside it (no case-local go may be left on the PATH for it).
# vrun runs only inside $(...), so its exports and the GO_TEST_P unset stay in that subshell: the
# arms pin the default `-p 4` whatever the caller sets.
vrun() {
  local rc=0
  : > "$VT/calls"
  unset GO_TEST_P
  export FACTORY_GATE="$1" FAKE_CGO="$2" FAKE_CC="$3"
  PATH="$VT/bin:$PATH" validate_args "$VT"
  run_validate_case vt || rc=$?
  vt go test -race after >/dev/null || true
  return "$rc"
}
gotest() { echo "$calls" | grep '^go test' | grep -v ' after$'; }
rc=0; out="$(vrun 1 1 cc)" || rc=$?; calls="$(cat "$VT/calls")"
[ "$rc" = 0 ] && echo "$out" | grep -qF "SKIP go: make vuln — govulncheck fetches vuln.go.dev" \
  && ! echo "$out" | grep -q '^VULN' && ! echo "$out" | grep -qF 'SKIP go: -race' && ! echo "$calls" | grep -q '^govulncheck' \
  && echo "$calls" | grep -q '^gofumpt -l' && echo "$calls" | grep -q '^golangci-lint run' \
  && [ "$(gotest)" = "go test -race -shuffle=on -p 4 ./..." ] \
  && ok "go: under FACTORY_GATE=1 with cgo make validate skips vuln alone and runs -race" \
  || bad "go: under FACTORY_GATE=1 with cgo make validate skips vuln alone and runs -race" "rc=$rc out=$out calls=$calls"
rc=0; out="$(vrun "" 1 cc)" || rc=$?; calls="$(cat "$VT/calls")"
[ "$rc" = 0 ] && ! echo "$out" | grep -q '^SKIP' && echo "$out" | grep -qF "VULN go: make validate runs vuln" \
  && echo "$calls" | grep -qx 'govulncheck ./...' && [ "$(gotest)" = "go test -race -shuffle=on -p 4 ./..." ] \
  && ok "go: without FACTORY_GATE make validate runs vuln and -race" \
  || bad "go: without FACTORY_GATE make validate runs vuln and -race" "rc=$rc out=$out calls=$calls"
for cgo in "0 cc" "1 no-such-cc"; do
  rc=0; out="$(vrun 1 $cgo)" || rc=$?; calls="$(cat "$VT/calls")"
  [ "$rc" = 0 ] && [ "$(echo "$out" | grep -cF "SKIP go: -race needs cgo and FACTORY_GATE=1")" = 1 ] \
    && [ "$(gotest)" = "go test -shuffle=on -p 4 ./..." ] \
    && echo "$calls" | grep -q '^golangci-lint run' && echo "$calls" | grep -qx 'go test -race after' \
    && ok "go: under FACTORY_GATE=1 without cgo ($cgo) the stamped test-unit runs with only -race dropped, and nothing after the case" \
    || bad "go: under FACTORY_GATE=1 without cgo ($cgo) the stamped test-unit runs with only -race dropped, and nothing after the case" "rc=$rc out=$out calls=$calls"
done
rc=0; out="$(FAKE_ENV_FAIL=1 vrun 1 0 cc)" || rc=$?; calls="$(cat "$VT/calls")"
[ "$rc" != 0 ] && ! echo "$out" | grep -qF 'SKIP go: -race' && [ "$(gotest)" = "go test -race -shuffle=on -p 4 ./..." ] \
  && ok "go: under FACTORY_GATE=1 a failed cgo probe keeps -race (no skip)" \
  || bad "go: under FACTORY_GATE=1 a failed cgo probe keeps -race (no skip)" "rc=$rc out=$out calls=$calls"
rc=0; out="$(vrun "" 0 cc)" || rc=$?; calls="$(cat "$VT/calls")"
[ "$rc" != 0 ] && ! echo "$out" | grep -qF 'SKIP go: -race' && echo "$out" | grep -qF -- '-race requires cgo' \
  && [ "$(gotest)" = "go test -race -shuffle=on -p 4 ./..." ] \
  && ok "go: without FACTORY_GATE and without cgo -race is still asked for and fails loudly" \
  || bad "go: without FACTORY_GATE and without cgo -race is still asked for and fails loudly" "rc=$rc out=$out calls=$calls"
# Armed: a setting the recipe itself makes (an invalid GOFLAGS) reaches the real go under the flag
# without cgo, so the case fails there too.
sed 's/^test-unit: ; go test/test-unit: ; GOFLAGS=-not-a-flag go test/' "$VT/a kit/Makefile.quality" > "$VT/Makefile"
rc=0; out="$(vrun 1 0 cc)" || rc=$?; calls="$(cat "$VT/calls")"
[ "$rc" != 0 ] && echo "$out" | grep -qF 'unknown flag -not-a-flag' && [ "$(gotest)" = "go test -shuffle=on -p 4 ./..." ] \
  && ok "go: armed — under FACTORY_GATE=1 without cgo a broken test-unit recipe still fails the case" \
  || bad "go: armed — under FACTORY_GATE=1 without cgo a broken test-unit recipe still fails the case" "rc=$rc out=$out calls=$calls"
# Armed: a stamped recipe that lost -race fails the case under the flag without cgo, rather than
# passing behind a SKIP line that names a drop that never happened.
sed 's/^test-unit: ; go test -race /test-unit: ; go test /' "$VT/a kit/Makefile.quality" > "$VT/Makefile"
rc=0; out="$(vrun 1 0 cc)" || rc=$?; calls="$(cat "$VT/calls")"
[ "$rc" != 0 ] && echo "$out" | grep -qF 'no go test received -race' && [ "$(gotest)" = "go test -shuffle=on -p 4 ./..." ] \
  && ok "go: armed — under FACTORY_GATE=1 without cgo a test-unit recipe without -race fails the case" \
  || bad "go: armed — under FACTORY_GATE=1 without cgo a test-unit recipe without -race fails the case" "rc=$rc out=$out calls=$calls"
cp "$VT/a kit/Makefile.quality" "$VT/Makefile"
# Armed: a real go found by a relative PATH entry is refused, not exec'd from wherever make runs.
rc=0; out="$(cd "$VT" && : > calls && unset GO_TEST_P && export FACTORY_GATE=1 FAKE_CGO=0 FAKE_CC=cc \
  && PATH="bin:$PATH" validate_args . && run_validate_case vt)" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -qF "not an absolute path: 'bin/go'" && ! grep -q '^go test' "$VT/calls" \
  && ok "go: the case-local go refuses a real go that is not an absolute path" \
  || bad "go: the case-local go refuses a real go that is not an absolute path" "rc=$rc out=$out"
# The case-local go itself, against a real go that prints each argument it receives in brackets.
VW="$(mktemp -d)"; mkdir "$VW/w" "$VW/v"
printf '#!/bin/sh\nprintf "[%%s]" "$@"\n' > "$VW/real go"; chmod +x "$VW/real go"
norace_go "$VW/w" "$VW/real go"; norace_go "$VW/v" "$VW/real go"
out="$("$VW/w/go" test -race 'a b' -racex -race=1 ./...)"
[ "$out" = "[test][a b][-racex][-race=1][./...]" ] && [ -e "$VW/w/dropped" ] \
  && ok "go: the case-local go drops exactly -race from go test and passes every other argument as given" \
  || bad "go: the case-local go drops exactly -race from go test and passes every other argument as given" "out=$out"
out="$("$VW/v/go" vet -race 'a b')"
[ "$out" = "[vet][-race][a b]" ] && [ ! -e "$VW/v/dropped" ] \
  && ok "go: the case-local go leaves every command but go test unchanged" \
  || bad "go: the case-local go leaves every command but go test unchanged" "out=$out"
rm -r "$VW"
# The arms set FACTORY_GATE only inside their own subshells: the real case below must still see the
# caller's value (in a sealed gate, 1).
[ "${FACTORY_GATE-unset}" = "$gate_before" ] \
  && ok "go: the stub arms leave the suite's FACTORY_GATE as they found it" \
  || bad "go: the stub arms leave the suite's FACTORY_GATE as they found it" "before=$gate_before after=${FACTORY_GATE-unset}"
rm -r "$VT"

# the profile reads go.mod with the go command, so these cases need the pinned go (the CI job installs it)
GOMISS="$(go_missing go)"
if [ -n "$GOMISS" ]; then
  go_unavailable "go profile stamp cases" "$GOMISS"
else
GOR="$(mk_go_repo "toolchain go$GO_VERSION")"
rc=0; out="$(bash "$S" "$GOR" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && ok "go: stamp succeeds on a module with the pinned toolchain" || bad "go: stamp succeeds on a module with the pinned toolchain" "rc=$rc $out"
for flags in "" "--select errcheck --locations $GOR.locations"; do
  # shellcheck disable=SC2086 # flags is a word list
  rc=0; baseline_out="$(bash "$DIR/baseline-rules.sh" "$GOR" $flags 2>"$GOR.baseline-err")" || rc=$?
  L="go: baseline is empty and succeeds${flags:+ with --select and --locations}"
  [ "$rc" = 0 ] && [ "$baseline_out" = '{}' ] && ! grep -q 'oxlint' "$GOR.baseline-err" \
    && ok "$L" || bad "$L" "rc=$rc out=$baseline_out stderr=$(cat "$GOR.baseline-err")"
done
[ "$(cat "$GOR.locations")" = '[]' ] && ok "go: baseline writes an empty locations file" \
  || bad "go: baseline writes an empty locations file" "$(cat "$GOR.locations" 2>&1)"
cmp -s "$DIR/../go/Makefile.quality" "$GOR/Makefile.quality" \
  && ok "go: Makefile.quality is the kit's" || bad "go: Makefile.quality is the kit's" "missing or different"
cmp -s "$DIR/../go/Makefile.root" "$GOR/Makefile" && grep -qx 'include Makefile.quality' "$GOR/Makefile" \
  && ok "go: the root Makefile is the kit's, including Makefile.quality" || bad "go: the root Makefile is the kit's, including Makefile.quality" "$(cat "$GOR/Makefile" 2>&1)"
# The skeleton, with go.mod's module path filled in: an empty one lets no package import its own module.
python3 -c "
import json, sys
want = dict(json.load(open(sys.argv[1])), module='example.com/gofix')
assert json.load(open(sys.argv[2])) == want" "$DIR/../go/go-contract.json" "$GOR/.quality/go-contract.json" 2>/dev/null \
  && ok "go: the contract skeleton is stamped with the module path" || bad "go: the contract skeleton is stamped with the module path" "$(cat "$GOR/.quality/go-contract.json" 2>&1)"
python3 -I "$DIR/go-config.py" "$DIR/.." "$GOR" > "$GOR.want" 2>&1 || true
cmp -s "$GOR.want" "$GOR/.golangci.yml" \
  && ok "go: .golangci.yml is go-config.py's output" || bad "go: .golangci.yml is go-config.py's output" "missing or different"
grep -q '  \.golangci\.yml$' "$GOR/.quality/manifest.sha256" && grep -q '  Makefile\.quality$' "$GOR/.quality/manifest.sha256" \
  && grep -q '  Makefile$' "$GOR/.quality/manifest.sha256" \
  && ok "go: .golangci.yml, Makefile.quality and Makefile are in the manifest" || bad "go: .golangci.yml, Makefile.quality and Makefile are in the manifest" "$(cat "$GOR/.quality/manifest.sha256" 2>&1)"
grep -q 'go-contract\.json' "$GOR/.quality/manifest.sha256" 2>/dev/null \
  && bad "go: the contract is repo-owned, not in the manifest" "$(cat "$GOR/.quality/manifest.sha256")" || ok "go: the contract is repo-owned, not in the manifest"
python3 -c "
import json, sys
d = json.load(open(sys.argv[1]))
assert (d['profile'], d['runner']) == ('go', 'make'), d" "$GOR/.quality-kit.json" 2>/dev/null \
  && ok "go: .quality-kit.json says profile go, runner make" || bad "go: .quality-kit.json says profile go, runner make" "$(cat "$GOR/.quality-kit.json" 2>&1)"
left=""
for f in package.json tsconfig.json tsconfig.quality.json oxlint.config.ts oxfmt.config.ts ruff.toml pyrightconfig.json .github/workflows/quality.yml; do
  if [ -e "$GOR/$f" ]; then left="$left $f"; fi
done
[ -z "$left" ] && ok "go: no TS or python file is stamped" || bad "go: no TS or python file is stamped" "$left"
# the stamped AGENTS.md describes this profile's pipeline, not the npm one
am="$(sed -n '/<!-- quality-kit:begin -->/,/<!-- quality-kit:end -->/p' "$GOR/AGENTS.md")"
grep -qF 'make validate' <<<"$am" && grep -qF 'govulncheck' <<<"$am" && grep -qF 'go-contract.json' <<<"$am" \
  && ! grep -qiF 'npm run' <<<"$am" && ! grep -qF 'typecheck' <<<"$am" && ! grep -qF 'merge-queue' <<<"$am" \
  && ok "go: the stamped AGENTS.md block describes the go pipeline" || bad "go: the stamped AGENTS.md block describes the go pipeline" "$am"
echo "$out" | grep -q 'toolchain not ready\|burn-down' \
  && bad "go: no burn-down seeding (the go profile keeps no ledger)" "$out" || ok "go: no burn-down seeding (the go profile keeps no ledger)"

# A second stamp leaves an edited contract alone and regenerates .golangci.yml from it.
printf '{"module": "example.com/gofix", "systems": {"p": {"may_import": []}}, "modules": {}}\n' > "$GOR.contract"
mkdir -p "$GOR/.quality"; cp "$GOR.contract" "$GOR/.quality/go-contract.json"
rc=0; out="$(bash "$S" "$GOR" --profile go 2>&1)" || rc=$?
cmp -s "$GOR.contract" "$GOR/.quality/go-contract.json" \
  && ok "go: a re-stamp leaves an edited go-contract.json untouched" || bad "go: a re-stamp leaves an edited go-contract.json untouched" "rc=$rc $out"
python3 -I "$DIR/go-config.py" "$DIR/.." "$GOR" > "$GOR.want" 2>&1 || true
[ "$rc" = 0 ] && cmp -s "$GOR.want" "$GOR/.golangci.yml" && grep -q 'example.com/gofix/p' "$GOR/.golangci.yml" \
  && ok "go: a re-stamp regenerates .golangci.yml from the edited contract" || bad "go: a re-stamp regenerates .golangci.yml from the edited contract" "rc=$rc $out"

# Refusals, each before any file is written: the toolchain line is what pins every module to
# the Go the profile's tools are built for.
go_refused "go: a wrong toolchain line is refused" "$(mk_go_repo 'toolchain go1.23.0')" "toolchain go$GO_VERSION"
go_refused "go: a toolchain line with a suffix is refused" "$(mk_go_repo "toolchain go$GO_VERSION.1")" "toolchain go$GO_VERSION"
# not a Go version at all: go's own parser rejects it
go_refused "go: a toolchain line with other bytes for the dots is refused" "$(mk_go_repo "toolchain go$(printf '%s' "$GO_VERSION" | tr . x)")" "go cannot parse"
go_refused "go: a module with no toolchain line is refused" "$(mk_go_repo)" "toolchain go$GO_VERSION"
# go drops a toolchain line equal to the go line and refuses to build until it is gone
go_refused "go: a go line equal to the toolchain is refused" "$(mk_go_repo "toolchain go$GO_VERSION" "$GO_VERSION")" "go mod edit -go=${GO_VERSION%.*}"
go_refused "go: a go line above the toolchain is refused" "$(mk_go_repo "toolchain go$GO_VERSION" 9.0.0)" "must be go ${GO_VERSION%.*}"
# the same major.minor with a higher patch is past the pin: only the sort -V bound refuses it
go_refused "go: a go line of the pin's major.minor above the pin is refused" "$(mk_go_repo "toolchain go$GO_VERSION" "${GO_VERSION%.*}.$((${GO_VERSION##*.} + 1))")" "must be go ${GO_VERSION%.*}"
# go.mod whitespace is insignificant: an indented directive and CRLF line endings are still a module
R="$(mk_go_repo "toolchain go$GO_VERSION")"; sed -i 's/^module /  module\t/' "$R/go.mod"
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && grep -q '"module": "example.com/gofix"' "$R/.quality/go-contract.json" \
  && ok "go: an indented module line is read into the contract" || bad "go: an indented module line is read into the contract" "rc=$rc $out"
R="$(mk_go_repo "toolchain go$GO_VERSION")"; sed -i 's/$/\r/' "$R/go.mod"
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && grep -q '"module": "example.com/gofix"' "$R/.quality/go-contract.json" \
  && ok "go: a CRLF go.mod is read into the contract" || bad "go: a CRLF go.mod is read into the contract" "rc=$rc $out"
# no module line at all: refused, never an empty module that blocks every intra-module import
R="$(mk_go_repo "toolchain go$GO_VERSION")"; sed -i '/^module /d' "$R/go.mod"
go_refused "go: a go.mod with no module line is refused" "$R" "module"
# the contract's module must be the go.mod's
R="$(mk_go_repo "toolchain go$GO_VERSION")"; mkdir "$R/.quality"
printf '{"module": "example.com/other", "systems": {}, "modules": {}}\n' > "$R/.quality/go-contract.json"
go_refused "go: a contract module that is not go.mod's is refused" "$R" "is not the go.mod's module"
# a module-looking line inside a block is not the module directive
# (before the real module line, so a parser that takes the first match reads "v1.0.0")
R="$(mk_go_repo "toolchain go$GO_VERSION")"; { printf 'exclude (\n\tmodule v1.0.0\n)\n'; cat "$R/go.mod"; } > "$R/go.mod.new"; mv "$R/go.mod.new" "$R/go.mod"
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && grep -q '"module": "example.com/gofix"' "$R/.quality/go-contract.json" \
  && ok "go: a module-looking line in an exclude block is not read as the module" || bad "go: a module-looking line in an exclude block is not read as the module" "rc=$rc $out"
# go's own parser decides: unspaced block delimiters, and a Unicode line separator inside a comment
R="$(mk_go_repo "toolchain go$GO_VERSION")"; { printf 'exclude(\n\tmodule v1.0.0\n)\nmodule(\n\texample.com/gofix\n)//c\n'; grep -v '^module ' "$R/go.mod"; } > "$R/go.mod.new"; mv "$R/go.mod.new" "$R/go.mod"
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && grep -q '"module": "example.com/gofix"' "$R/.quality/go-contract.json" \
  && ok "go: an unspaced exclude( ... ) block and module( ... ) are read as go reads them" || bad "go: an unspaced exclude( ... ) block and module( ... ) are read as go reads them" "rc=$rc $out"
R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf '// a comment\xe2\x80\xa8module v1.0.0\n' >> "$R/go.mod"
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && grep -q '"module": "example.com/gofix"' "$R/.quality/go-contract.json" \
  && ok "go: a Unicode line separator inside a // comment hides nothing" || bad "go: a Unicode line separator inside a // comment hides nothing" "rc=$rc $out"
# the root makefile is exactly Makefile: make runs GNUmakefile, else makefile, else Makefile, and on a
# case-insensitive volume a lowercase makefile is the Makefile, so none of them may sit beside it
for entry in GNUmakefile gnumakefile makefile MAKEFILE; do
  R="$(mk_go_repo "toolchain go$GO_VERSION")"; cp "$DIR/../go/Makefile.root" "$R/Makefile"
  if [ -e "$R/$entry" ]; then echo "SKIP go: $entry beside Makefile is refused — this volume treats it as the Makefile"; continue; fi
  printf 'include Makefile.quality\n' > "$R/$entry"
  go_refused "go: a $entry beside Makefile is refused" "$R" "spelled exactly Makefile; rename or remove $entry"
done
# on its own, with no Makefile (so it runs on any volume: a lone lowercase makefile is what a
# case-insensitive volume shows as the Makefile)
for entry in GNUmakefile gnumakefile makefile MAKEFILE; do
  R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf 'include Makefile.quality\n' > "$R/$entry"
  go_refused "go: a lone $entry (no Makefile) is refused" "$R" "spelled exactly Makefile; rename or remove $entry"
done
# the entries are listed, not parsed out of ls output: a quoting style does not hide one, and a name
# holding a newline is one name, not a phantom makefile
R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf 'all: ;\n' > "$R/GNUmakefile"
rc=0; out="$(QUOTING_STYLE=c bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 78 ] && echo "$out" | grep -qF "rename or remove GNUmakefile" \
  && ok "go: a GNUmakefile is refused under QUOTING_STYLE=c" || bad "go: a GNUmakefile is refused under QUOTING_STYLE=c" "rc=$rc $out"
R="$(mk_go_repo "toolchain go$GO_VERSION")"; cp "$DIR/../go/Makefile.root" "$R/Makefile"; : > "$R/notes
makefile"
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && ok "go: a file named notes<newline>makefile is not a makefile" || bad "go: a file named notes<newline>makefile is not a makefile" "rc=$rc $out"
# a symlinked repo root is followed
R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf 'all: ;\n' > "$R/GNUmakefile"; L="$(mktemp -d)/link"; ln -s "$R" "$L"
rc=0; out="$(bash "$S" "$L" --profile go 2>&1)" || rc=$?
[ "$rc" = 78 ] && echo "$out" | grep -qF "rename or remove GNUmakefile" && [ ! -e "$R/.quality-kit.json" ] \
  && ok "go: a stray GNUmakefile in a symlinked repo root is refused" || bad "go: a stray GNUmakefile in a symlinked repo root is refused" "rc=$rc $out"
# a checkout directory named makefile is not an entry of the root
R="$(mk_go_repo "toolchain go$GO_VERSION")"; cp "$DIR/../go/Makefile.root" "$R/Makefile"; P="$(mktemp -d)"; mv "$R" "$P/makefile"
rc=0; out="$(bash "$S" "$P/makefile" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && ok "go: a repo checked out in a directory named makefile is stamped" || bad "go: a repo checked out in a directory named makefile is stamped" "rc=$rc $out"
# The root Makefile is the kit's: a repo's own one could hold the include in a dead conditional, define
# its own validate, or override lint after the include. It is refused, nothing written; --force replaces it.
for body in 'include Makefile-quality' $'ifdef NEVER\ninclude Makefile.quality\nendif\nvalidate: ; @true' \
            $'include Makefile.quality\nlint: ; @true'; do
  R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf '%s\n' "$body" > "$R/Makefile"
  go_refused "go: a repo-owned root Makefile is refused (${body%%$'\n'*}...)" "$R" "the go profile owns the root Makefile"
done
rc=0; out="$(bash "$S" "$R" --profile go --force 2>&1)" || rc=$?
[ "$rc" = 0 ] && cmp -s "$DIR/../go/Makefile.root" "$R/Makefile" \
  && ok "go: --force replaces a repo-owned root Makefile with the kit's" || bad "go: --force replaces a repo-owned root Makefile with the kit's" "rc=$rc $out"
# A Makefile an earlier kit stamped (its bytes recorded in the manifest) upgrades without --force; the
# same file edited after that stamp is the repo's own and is refused.
R="$(mk_go_repo "toolchain go$GO_VERSION")"; bash "$S" "$R" --profile go >/dev/null 2>&1
printf '# an earlier kit\ninclude Makefile.quality\n' > "$R/Makefile"
(cd "$R" && sed -i "/  Makefile\$/d" .quality/manifest.sha256 && sha256sum Makefile >> .quality/manifest.sha256)
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 0 ] && cmp -s "$DIR/../go/Makefile.root" "$R/Makefile" \
  && ok "go: an earlier kit's stamped Makefile upgrades without --force" || bad "go: an earlier kit's stamped Makefile upgrades without --force" "rc=$rc $out"
printf 'lint: ; @true\n' >> "$R/Makefile"
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 78 ] && echo "$out" | grep -qF "the go profile owns the root Makefile" \
  && ok "go: a stamped Makefile edited since is refused" || bad "go: a stamped Makefile edited since is refused" "rc=$rc $out"
# a symlinked Makefile is refused even with --force, and its target is not written
for f in "" --force; do
  R="$(mk_go_repo "toolchain go$GO_VERSION")"; OUT="$(mktemp -d)"; printf 'all: ;\n' > "$OUT/target"; ln -s "$OUT/target" "$R/Makefile"
  rc=0; out="$(bash "$S" "$R" --profile go $f 2>&1)" || rc=$?
  [ "$rc" = 78 ] && echo "$out" | grep -qF "root Makefile to be a regular file, not a symlink" && [ "$(cat "$OUT/target")" = 'all: ;' ] \
    && [ ! -e "$R/.quality-kit.json" ] \
    && ok "go: a symlinked root Makefile is refused${f:+ with $f}, its target untouched" || bad "go: a symlinked root Makefile is refused${f:+ with $f}, its target untouched" "rc=$rc $out"
done
# an older language version brings back per-loop variables and pre-1.23 timers
go_refused "go: a go line of an older major.minor (go 1.22) is refused" "$(mk_go_repo "toolchain go$GO_VERSION" 1.22)" "must be go ${GO_VERSION%.*}"
# a godebug directive can bring back old runtime behaviour, in either syntax
R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf '\ngodebug asynctimerchan=1\n' >> "$R/go.mod"
go_refused "go: a godebug line in go.mod is refused" "$R" "godebug"
R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf '\ngodebug (\n\tasynctimerchan=1\n)\n' >> "$R/go.mod"
go_refused "go: a godebug block in go.mod is refused" "$R" "godebug"
R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf '\n  godebug asynctimerchan=1\n' >> "$R/go.mod"
go_refused "go: an indented godebug line in go.mod is refused" "$R" "godebug"
# an ignore directive (Go 1.25+) drops directories from ./..., and so from lint, test and vuln
R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf '\nignore ./p\n' >> "$R/go.mod"
go_refused "go: an ignore line in go.mod is refused" "$R" "ignore directive"
R="$(mk_go_repo "toolchain go$GO_VERSION")"; printf '\nignore (\n\t./p\n)\n' >> "$R/go.mod"
go_refused "go: an ignore block in go.mod is refused" "$R" "ignore directive"
go_refused "go: a go line of an older major.minor with a patch (go 1.26.9) is refused" "$(mk_go_repo "toolchain go$GO_VERSION" 1.26.9)" "must be go ${GO_VERSION%.*}"
# the accepted forms: the bare major.minor and a patch below the pin's
for gl in "${GO_VERSION%.*}" "${GO_VERSION%.*}.0"; do
  R="$(mk_go_repo "toolchain go$GO_VERSION" "$gl")"
  rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
  [ "$rc" = 0 ] && ok "go: go $gl under toolchain go$GO_VERSION is accepted" || bad "go: go $gl under toolchain go$GO_VERSION is accepted" "rc=$rc $out"
done
R="$(mk_go_repo "toolchain go$GO_VERSION")"; rm "$R/go.mod"
go_refused "go: a repo with no go.mod is refused" "$R" "go.mod"
# a contract go-config.py refuses is refused before anything is written, exit 78
R="$(mk_go_repo "toolchain go$GO_VERSION")"; mkdir -p "$R/.quality"
printf '{"module": "example.com/gofix", "bogus": 1}\n' > "$R/.quality/go-contract.json"
rc=0; out="$(bash "$S" "$R" --profile go 2>&1)" || rc=$?
[ "$rc" = 78 ] && echo "$out" | grep -qF "unknown contract key 'bogus'" && echo "$out" | grep -qF "go-config.py refused" \
  && [ ! -e "$R/.quality-kit.json" ] && [ ! -e "$R/.golangci.yml" ] \
  && ok "go: a contract go-config.py refuses is refused with exit 78, nothing written" \
  || bad "go: a contract go-config.py refuses is refused with exit 78, nothing written" "rc=$rc $out"

# --- go: make fuzz against the real go: every Fuzz target of every package runs ---
# Two packages with one target each, a Test that is not a target, and a package with no tests. 1x runs a
# target once, so this stays short. Each fuzz callback writes its own marker file, and TestKeep fails if
# make fuzz ever selects it, so the case proves the targets ran, not just that they were announced.
RF="$(mktemp -d)"; mkdir -p "$RF/a" "$RF/b" "$RF/c" "$RF/marks"
cp "$DIR/../go/Makefile.quality" "$RF/Makefile"
printf 'module example.com/rf\n\ngo %s\n' "${GO_VERSION%.*}" > "$RF/go.mod"
fz_target() { # <dir> <package> <Fuzz name> [extra source]
  printf 'package %s\n\nimport (\n\t"os"\n\t"path/filepath"\n\t"testing"\n)\n\nfunc %s(f *testing.F) {\n\tf.Add(1)\n\tf.Fuzz(func(t *testing.T, i int) {\n\t\t_ = i\n\t\tif err := os.WriteFile(filepath.Join(os.Getenv("FUZZ_MARKS"), "%s"), nil, 0o600); err != nil {\n\t\t\tt.Fatal(err)\n\t\t}\n\t})\n}\n%s' \
    "$2" "$3" "$3" "${4:-}" > "$RF/$1/$1_test.go"
}
fz_target a a FuzzA $'\nfunc TestKeep(t *testing.T) { t.Fatal("make fuzz ran an ordinary test") }\n'
fz_target b b FuzzB
printf 'package c\n' > "$RF/c/c.go"
rc=0; out="$(cd "$RF" && FUZZ_MARKS="$RF/marks" GOTOOLCHAIN=local GOFLAGS=-p=2 timeout 120 make fuzz FUZZTIME=1x 2>&1)" || rc=$?
[ "$rc" = 0 ] && [ -e "$RF/marks/FuzzA" ] && [ -e "$RF/marks/FuzzB" ] && ! echo "$out" | grep -q "TestKeep" \
  && ok "go: make fuzz runs every Fuzz target of every package with the real go" \
  || bad "go: make fuzz runs every Fuzz target of every package with the real go" "rc=$rc marks=[$(ls "$RF/marks" | tr '\n' ' ')] $out"
# the control: the same module's ordinary tests do run TestKeep, so its Fatal is live
rc=0; out="$(cd "$RF" && GOTOOLCHAIN=local GOFLAGS=-p=2 timeout 120 go test ./a 2>&1)" || rc=$?
[ "$rc" != 0 ] && echo "$out" | grep -q "make fuzz ran an ordinary test" \
  && ok "go: control — TestKeep fails when it runs" || bad "go: control — TestKeep fails when it runs" "rc=$rc $out"
rm -r "$RF"

# --- go: `make validate` passes on a freshly stamped module, with the pinned tools ---
# Heavy (compiles, lints, fetches the vulnerability database, but not under FACTORY_GATE=1: see
# validate_args above), so it runs under nice and only
# with every pinned tool on PATH (golangci-lint may come from GOLANGCI_BIN, as in CI). Without
# them it FAILs, or SKIPs under the explicit KIT_SELFTEST_NO_TOOLCHAIN opt-out (go/toolchain-test.sh).
GOT="$(mktemp -d)"; mkdir -p "$GOT/bin"
if [ -n "${GOLANGCI_BIN:-}" ] && GLB="$(command -v "$GOLANGCI_BIN")"; then
  case "$GLB" in /*) ;; *) GLB="$PWD/$GLB" ;; esac
  ln -s "$GLB" "$GOT/bin/golangci-lint"
fi
GOPATHS="$GOT/bin:$PATH"
# golangci-lint is found on PATH here (make lint runs it by name), so GOLANGCI_BIN is linked in above
missing="$(PATH="$GOPATHS" GOLANGCI_BIN= go_missing go golangci-lint gofumpt goimports govulncheck make)"
if [ -n "$missing" ]; then
  go_unavailable "go: make validate on a stamped module" "$missing"
else
  V="$GOT/m"; mkdir -p "$V/p"
  (cd "$V" && PATH="$GOPATHS" GOTOOLCHAIN=local go mod init example.com/gofix 2>/dev/null \
    && PATH="$GOPATHS" GOTOOLCHAIN=local go mod edit -go="${GO_VERSION%.*}" -toolchain="go$GO_VERSION")
  cat > "$V/p/p.go" <<'GO'
// Package p is the stamp fixture's one clean package.
package p

// Add returns the sum of a and b.
func Add(a, b int) int { return a + b }
GO
  cat > "$V/p/p_test.go" <<'GO'
package p_test

import (
	"testing"

	"example.com/gofix/p"
)

func TestAdd(t *testing.T) {
	t.Parallel()

	if got := p.Add(1, 2); got != 1+2 {
		t.Fatalf("Add(1, 2) = %d", got)
	}
}
GO
  (cd "$V" && git init -q && git config core.hooksPath /dev/null && git add -A \
    && git -c user.name=test -c user.email=test@test.local commit -q -m init)
  rc=0; out="$(bash "$S" "$V" --profile go 2>&1)" || rc=$?
  [ "$rc" = 0 ] || bad "go: stamp the validate fixture" "rc=$rc $out"
  # -p 4 and a soft memory cap: shared-machine load caps, harmless on a CI runner.
  mkrun() { (cd "$V" && PATH="${RACE_WRAP:+$RACE_WRAP:}$GOPATHS" GOTOOLCHAIN=local GOFLAGS=-p=4 GOMEMLIMIT=2GiB nice -n 10 "$@" 2>&1); }
  mk() { mkrun make "$@"; }
  PATH="$GOPATHS" validate_args "$V"
  label="go: make ${VALIDATE_ARGS[*]}${NORACE_GO:+ (-race dropped)} passes on a freshly stamped module"
  rc=0; out="$(run_validate_case mkrun)" || rc=$?
  [ "$rc" = 0 ] && ok "$label" || bad "$label" "rc=$rc $out"
  rc=0; out="$(mk fuzz FUZZTIME=1s)" || rc=$?
  [ "$rc" = 0 ] && ok "go: make fuzz passes on a module with no Fuzz targets" || bad "go: make fuzz passes on a module with no Fuzz targets" "rc=$rc $out"
  # Armed: the same targets fail on a misformatted file and on a forbidden call.
  printf 'package p\n\nfunc   Sub(a, b int) int { return a - b }\n' > "$V/p/sub.go"
  rc=0; out="$(mk format-check)" || rc=$?
  [ "$rc" != 0 ] && echo "$out" | grep -q 'p/sub.go' \
    && ok "go: armed — make format-check fails on a misformatted file" || bad "go: armed — make format-check fails on a misformatted file" "rc=$rc $out"
  rm "$V/p/sub.go"
  printf '%s\n' 'package p' '' 'import "fmt"' '' '// Hello prints.' 'func Hello() { fmt.Println("hi") }' > "$V/p/hello.go"
  rc=0; out="$(mk validate)" || rc=$?
  [ "$rc" != 0 ] && echo "$out" | grep -q 'forbidigo' \
    && ok "go: armed — make validate fails on a forbidden fmt.Println" || bad "go: armed — make validate fails on a forbidden fmt.Println" "rc=$rc $out"
  # golangci-lint reads a .golangci.yaml before .golangci.yml. One that turns everything off but
  # ineffassign (golangci-lint refuses a config with no linter at all) silences a bare run (the
  # control, so the case below is not vacuous); `make lint` still reads the generated file and
  # reports the forbidden call.
  printf 'version: "2"\nlinters:\n  default: none\n  enable: [ineffassign]\n' > "$V/.golangci.yaml"
  rc=0; out="$(cd "$V" && PATH="$GOPATHS" GOTOOLCHAIN=local GOFLAGS=-p=4 GOMEMLIMIT=2GiB nice -n 10 golangci-lint run ./... 2>&1)" || rc=$?
  [ "$rc" = 0 ] && ! echo "$out" | grep -q 'forbidigo' \
    && ok "go: control — a bare golangci-lint run obeys a sibling .golangci.yaml" || bad "go: control — a bare golangci-lint run obeys a sibling .golangci.yaml" "rc=$rc $out"
  rc=0; out="$(mk lint)" || rc=$?
  [ "$rc" != 0 ] && echo "$out" | grep -q 'forbidigo' \
    && ok "go: make lint uses .golangci.yml when a .golangci.yaml disables everything" || bad "go: make lint uses .golangci.yml when a .golangci.yaml disables everything" "rc=$rc $out"
fi
rm -rf "$GOT"
fi

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
