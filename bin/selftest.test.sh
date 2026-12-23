#!/usr/bin/env bash
# What: tests for selftest.sh. Where: quality-kit/bin.
# Why:  the self-test runner gates the kit's own suites; a missed exclusion,
#       silent empty glob, or recursion into its own suite would let broken
#       code through.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
SELFTEST="$DIR/selftest.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

mkroot() {
  local root="$1"
  mkdir -p "$root/bin"
  cp "$SELFTEST" "$root/bin/selftest.sh"
  chmod +x "$root/bin/selftest.sh"
}

tmpbase="$(mktemp -d)"
cleanup() { rm -rf "$tmpbase"; }
trap cleanup EXIT

# The runner under test now refuses when the toolchain vars are unset, so every
# fixture run below sets dummies. The fixtures are trivial scripts that never
# read them — the vars only get the copied runner past its guard, the same way
# CI's real values get the real runner past it. The missing-toolchain cases
# strip them again with `env -u`.
export OXLINT_BIN=/nonexistent/oxlint OXFMT_BIN=/nonexistent/oxfmt VITEST_BIN=/nonexistent/vitest
# The guard's opt-out must never leak INTO a fixture from this suite's own
# environment: under `KIT_SELFTEST_NO_TOOLCHAIN=1 make validate` (the stamped
# consumer shape) the refusal cases below would inherit the opt-out and pass
# vacuously. Stripped per-case beside the toolchain vars, never exported here.

# --- one passing suite ---
root="$tmpbase/pass"
mkroot "$root"
printf '%s\n' 'echo pass-ok' > "$root/pass.test.sh"
chmod +x "$root/pass.test.sh"
rc=0; out="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^=== pass.test.sh ===$' <<<"$out" \
   && grep -q 'selftest: 1 suite(s) ran, 0 failed' <<<"$out"; then
  ok "single passing suite"
else
  bad "single passing suite" "rc=$rc out=$out"
fi

# --- case total decreases by one when a PASS case is removed ---
root="$tmpbase/cases"
mkroot "$root"
printf '%s\n' 'echo "PASS first"; echo "PASS second"' > "$root/cases.test.sh"
rc=0; out="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc=$?
first="$(grep '^selftest: [0-9][0-9]* case(s) passed' <<<"$out" || true)"
printf '%s\n' 'echo "PASS first"' > "$root/cases.test.sh"
rc2=0; out2="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc2=$?
second="$(grep '^selftest: [0-9][0-9]* case(s) passed' <<<"$out2" || true)"
if [ "$rc" -eq 0 ] && [ "$rc2" -eq 0 ] \
   && [ "$first" = 'selftest: 2 case(s) passed, 0 failed in 1 suite(s)' ] \
   && [ "$second" = 'selftest: 1 case(s) passed, 0 failed in 1 suite(s)' ]; then
  ok "case total counts PASS lines"
else
  bad "case total counts PASS lines" "first=$first second=$second"
fi

# --- failing suite makes runner fail closed ---
root="$tmpbase/fail"
mkroot "$root"
printf '%s\n' 'echo "FAIL fail-ok"; exit 1' > "$root/fail.test.sh"
chmod +x "$root/fail.test.sh"
rc=0; out="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] \
   && grep -q '^=== fail.test.sh ===$' <<<"$out" \
   && grep -q 'selftest: 1 suite(s) ran, 1 failed' <<<"$out" \
   && grep -q 'selftest: 0 case(s) passed, 1 failed in 1 suite(s)' <<<"$out"; then
  ok "failing suite fails closed"
else
  bad "failing suite fails closed" "rc=$rc out=$out"
fi

# --- a suite that fails ONLY by exit status still fails the runner ---
# A suite killed or dying under `set -e` never reaches its own FAIL line, so its exit status is the
# only signal. A runner deriving `failed` from the FAIL-line count instead would exit 0 here.
root="$tmpbase/crash"
mkroot "$root"
printf '%s\n' 'echo crashed; exit 1' > "$root/crash.test.sh"
chmod +x "$root/crash.test.sh"
rc=0; out="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] \
   && grep -q 'selftest: 1 suite(s) ran, 1 failed' <<<"$out" \
   && grep -q 'selftest: 0 case(s) passed, 0 failed in 1 suite(s)' <<<"$out"; then
  ok "a suite failing only by exit status fails closed"
else
  bad "a suite failing only by exit status fails closed" "rc=$rc out=$out"
fi

# --- the summary COUNTS failures, it does not flag them ---
# A `fail=1` accumulator reports "1 failed" whether one suite failed or nine, and that line is what
# a reader scans to size the damage before opening the log. Three failures must say three.
root="$tmpbase/multifail"
mkroot "$root"
for n in 1 2 3; do
  printf '%s\n' "echo 'FAIL bad-$n'; exit 1" > "$root/bad$n.test.sh"
  chmod +x "$root/bad$n.test.sh"
done
printf '%s\n' 'echo good; exit 0' > "$root/good.test.sh"
chmod +x "$root/good.test.sh"
rc=0; out="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 1 ] && grep -q 'selftest: 4 suite(s) ran, 3 failed' <<<"$out" \
   && grep -q 'selftest: 0 case(s) passed, 3 failed in 4 suite(s)' <<<"$out"; then
  ok "the summary counts every failure, and the exit stays 1"
else
  bad "the summary counts every failure" "rc=$rc out=$out"
fi

# --- a suite named selftest.test.sh is discovered like any other ---
# It used to be excluded by name, which looked like recursion avoidance and was not: this file
# only ever runs COPIES of the runner in throwaway roots. The exclusion bought a runner whose own
# tests CI never ran — in the one file that decides whether every other suite executes at all.
#
# Asserted in a temp root, deliberately. Invoking the REAL runner from here would recurse for
# real: it would discover this file, run it, and this case would invoke the runner again.
root="$tmpbase/ownsuite"
mkroot "$root"
printf '%s\n' 'echo own-ok; exit 0' > "$root/bin/selftest.test.sh"
chmod +x "$root/bin/selftest.test.sh"
rc=0; out="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && grep -q '^=== bin/selftest.test.sh ===$' <<<"$out"; then
  ok "a suite named selftest.test.sh is discovered, not skipped by name"
else
  bad "a suite named selftest.test.sh is discovered" "rc=$rc out=$out"
fi

# --- excluded paths are skipped ---
root="$tmpbase/excluded"
mkroot "$root"
printf '%s\n' 'echo good' > "$root/good.test.sh"
mkdir -p "$root/.git" "$root/node_modules"
printf '%s\n' 'exit 1' > "$root/.git/bad.test.sh"
printf '%s\n' 'exit 1' > "$root/node_modules/bad.test.sh"
chmod +x "$root/good.test.sh" "$root/.git/bad.test.sh" "$root/node_modules/bad.test.sh"
rc=0; out="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^=== good.test.sh ===$' <<<"$out" \
   && grep -q 'selftest: 1 suite(s) ran, 0 failed' <<<"$out" \
   && ! grep -q 'bad.test.sh' <<<"$out"; then
  ok "excluded paths are skipped"
else
  bad "excluded paths are skipped" "rc=$rc out=$out"
fi

# --- zero suites discovered is a failure ---
root="$tmpbase/empty"
mkroot "$root"
rc=0; out="$(cd "$root" && bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'no \*\.test\.sh suites discovered' <<<"$out"; then
  ok "zero suites discovered fails closed"
else
  bad "zero suites discovered fails closed" "rc=$rc out=$out"
fi

# --- a missing toolchain refuses loudly instead of passing as skips ---
# The config-integration suites exit 0 printing SKIP when OXLINT_BIN/OXFMT_BIN
# are unset, so without the guard a missing toolchain reads as a green run.
# (TDD: this case failed before the guard existed — the copied runner exited 0.)
root="$tmpbase/notoolchain"
mkroot "$root"
printf '%s\n' 'echo skip-ok' > "$root/skip.test.sh"
chmod +x "$root/skip.test.sh"
rc=0; out="$(cd "$root" && env -u OXLINT_BIN -u OXFMT_BIN -u VITEST_BIN -u KIT_SELFTEST_NO_TOOLCHAIN bash bin/selftest.sh 2>&1)" || rc=$?
line="$(grep 'missing required toolchain' <<<"$out" || true)"
if [ "$rc" -ne 0 ] && grep -qF 'toolchain: OXLINT_BIN OXFMT_BIN VITEST_BIN (' <<<"$line"; then
  ok "missing toolchain refuses loudly, naming the toolchain"
else
  bad "missing toolchain refuses loudly" "rc=$rc out=$out"
fi

# --- the refusal names exactly the missing var ---
# Matched on the `toolchain:` prefix, not the bare var name: the install hint
# later in the same line names both vars either way.
root="$tmpbase/halftoolchain"
mkroot "$root"
printf '%s\n' 'echo skip-ok' > "$root/skip.test.sh"
chmod +x "$root/skip.test.sh"
rc=0; out="$(cd "$root" && env -u OXFMT_BIN -u KIT_SELFTEST_NO_TOOLCHAIN bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'toolchain: OXFMT_BIN (' <<<"$out"; then
  ok "the refusal names exactly the missing var"
else
  bad "the refusal names exactly the missing var" "rc=$rc out=$out"
fi

# --- VITEST_BIN alone missing refuses too (#72) ---
# VITEST_BIN is required for #72's real-vitest suite (not landed yet); its absence
# must refuse like a missing oxlint (#40), naming only it.
root="$tmpbase/novitest"
mkroot "$root"
printf '%s\n' 'echo skip-ok' > "$root/skip.test.sh"
chmod +x "$root/skip.test.sh"
rc=0; out="$(cd "$root" && env -u VITEST_BIN -u KIT_SELFTEST_NO_TOOLCHAIN bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && grep -qF 'toolchain: VITEST_BIN (' <<<"$out"; then
  ok "missing VITEST_BIN alone refuses, naming it"
else
  bad "missing VITEST_BIN alone refuses" "rc=$rc out=$out"
fi

# --- the explicit opt-out keeps skip semantics for the stamped pre-install step ---
# The stamped consumer `Kit self-test` step sets KIT_SELFTEST_NO_TOOLCHAIN=1: it runs
# before install and can never have a toolchain. Opt-out is a NAMED var, never mere
# absence — the case above (absence refuses) and this one (named opt-out skips) are
# the paired arms, differing only in the env payload.
root="$tmpbase/optout"
mkroot "$root"
printf '%s\n' 'echo skip-ok' > "$root/skip.test.sh"
chmod +x "$root/skip.test.sh"
rc=0; out="$(cd "$root" && env -u OXLINT_BIN -u OXFMT_BIN -u VITEST_BIN KIT_SELFTEST_NO_TOOLCHAIN=1 bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && grep -q '1 suite(s) ran, 0 failed' <<<"$out"; then
  ok "explicit opt-out keeps skip semantics without a toolchain"
else
  bad "explicit opt-out keeps skip semantics without a toolchain" "rc=$rc out=$out"
fi

# --- an empty opt-out is NOT an opt-out ---
# KIT_SELFTEST_NO_TOOLCHAIN="" must refuse exactly like unset: otherwise an exported-but-empty
# var in some CI environment silently re-opens the #40 hole.
root="$tmpbase/emptyoptout"
mkroot "$root"
printf '%s\n' 'echo skip-ok' > "$root/skip.test.sh"
chmod +x "$root/skip.test.sh"
rc=0; out="$(cd "$root" && env -u OXLINT_BIN -u OXFMT_BIN -u VITEST_BIN KIT_SELFTEST_NO_TOOLCHAIN="" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] && grep -q 'missing required toolchain' <<<"$out"; then
  ok "empty opt-out still refuses"
else
  bad "empty opt-out still refuses" "rc=$rc out=$out"
fi

# --- suites never inherit the caller's gate knobs or git context (#63) ---
# The commit path runs this runner from INSIDE a pre-commit hook, under a factory env that
# exports CODEX_HOOK_REQUIRE_GATE=1: every fixture hook then read REQUIRE_GATE=1 and blocked,
# and an inherited GIT_INDEX_FILE pointed fixture repos at the outer index. The fixture suite
# fails if any of them reaches it; QK_TEST_* is the suites' own knob family and must survive.
root="$tmpbase/envscrub"
mkroot "$root"
cat > "$root/env.test.sh" <<'SUITE'
leaked="$(env | grep -E '^(REVIEW_HOOK_|CODEX_HOOK_|QK_STAGED_FILES=|GIT_INDEX_FILE=|GIT_DIR=|GIT_WORK_TREE=)' || true)"
[ -z "$leaked" ] || { echo "leaked: $leaked"; exit 1; }
[ "${QK_TEST_UTF8_LOCALE:-}" = "C.UTF-8" ] || { echo "QK_TEST_ knob was stripped"; exit 1; }
SUITE
rc=0; out="$(cd "$root" && CODEX_HOOK_REQUIRE_GATE=1 REVIEW_HOOK_REQUIRE_GATE=1 \
  QK_STAGED_FILES=/nonexistent GIT_INDEX_FILE=/nonexistent/index GIT_DIR=/nonexistent/.git \
  GIT_WORK_TREE=/nonexistent QK_TEST_UTF8_LOCALE=C.UTF-8 bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && grep -q '1 suite(s) ran, 0 failed' <<<"$out"; then
  ok "suites never inherit the caller's gate knobs or git context"
else
  bad "suites never inherit the caller's gate knobs or git context" "rc=$rc out=$out"
fi
# The plain-git-hook arm: git context only, no gate knob to scrub. A knob filter that fails on
# no match must not take the git half down with it.
rc=0; out="$(cd "$root" && GIT_INDEX_FILE=/nonexistent/index GIT_DIR=/nonexistent/.git \
  GIT_WORK_TREE=/nonexistent QK_TEST_UTF8_LOCALE=C.UTF-8 bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && grep -q '1 suite(s) ran, 0 failed' <<<"$out"; then
  ok "git context is scrubbed even when no gate knob is set"
else
  bad "git context is scrubbed even when no gate knob is set" "rc=$rc out=$out"
fi

# --- staged-path scoping (#152) ---
# The pre-commit hook hands the runner a NUL-separated staged list via QK_STAGED_FILES. A suite runs
# when it is staged itself or its text names a staged path's basename; shared files, an empty or
# unreadable list, and any unmapped path all fall back to the full set — never a run of zero suites.
mkab() {
  local root="$1"
  mkroot "$root"
  printf '%s\n' '# exercises alpha.sh' 'echo "PASS alpha"' > "$root/bin/alpha.test.sh"
  printf '%s\n' 'echo "PASS beta"' > "$root/bin/beta.test.sh"
}
stage() {
  local list="$1"; shift
  printf '%s\0' "$@" > "$list"
}

root="$tmpbase/scope-target"
mkab "$root"
stage "$tmpbase/scope-target.list" bin/alpha.sh
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-target.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -qx '=== bin/alpha.test.sh ===' <<<"$out" \
   && ! grep -q '=== bin/beta.test.sh ===' <<<"$out" \
   && grep -qx 'selftest: scoped to 1 of 2 suite(s) by staged paths' <<<"$out" \
   && grep -q 'selftest: 1 suite(s) ran, 0 failed' <<<"$out" \
   && grep -q 'selftest: 1 case(s) passed, 0 failed in 1 suite(s)' <<<"$out"; then
  ok "a staged target selects only the suite that names it"
else
  bad "a staged target selects only the suite that names it" "rc=$rc out=$out"
fi

root="$tmpbase/scope-self"
mkab "$root"
stage "$tmpbase/scope-self.list" bin/beta.test.sh
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-self.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '=== bin/beta.test.sh ===' <<<"$out" \
   && ! grep -q '=== bin/alpha.test.sh ===' <<<"$out" \
   && grep -q 'selftest: 1 suite(s) ran, 0 failed' <<<"$out"; then
  ok "a staged suite file selects itself"
else
  bad "a staged suite file selects itself" "rc=$rc out=$out"
fi

root="$tmpbase/scope-union"
mkab "$root"
printf '%s\n' 'echo "PASS gamma"' > "$root/bin/gamma.test.sh"
stage "$tmpbase/scope-union.list" bin/alpha.sh bin/beta.test.sh
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-union.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '=== bin/alpha.test.sh ===' <<<"$out" \
   && grep -q '=== bin/beta.test.sh ===' <<<"$out" \
   && ! grep -q '=== bin/gamma.test.sh ===' <<<"$out" \
   && grep -q 'selftest: scoped to 2 of 3 suite(s) by staged paths' <<<"$out" \
   && grep -q 'selftest: 2 suite(s) ran, 0 failed' <<<"$out"; then
  ok "several staged paths select the union of their suites"
else
  bad "several staged paths select the union of their suites" "rc=$rc out=$out"
fi

root="$tmpbase/scope-armed"
mkab "$root"
printf '%s\n' '# exercises alpha.sh' 'echo "FAIL alpha"; exit 1' > "$root/bin/alpha.test.sh"
stage "$tmpbase/scope-armed.list" bin/alpha.sh
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-armed.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -ne 0 ] \
   && grep -q 'selftest: 1 suite(s) ran, 1 failed' <<<"$out" \
   && grep -q 'selftest: 0 case(s) passed, 1 failed in 1 suite(s)' <<<"$out"; then
  ok "a scoped run still fails when its selected suite is broken"
else
  bad "a scoped run still fails when its selected suite is broken" "rc=$rc out=$out"
fi

root="$tmpbase/scope-noleak"
mkroot "$root"
printf '%s\n' '# env.test.sh' "if env | grep -q '^QK_STAGED_FILES='; then echo leaked; exit 1; fi" > "$root/bin/env.test.sh"
stage "$tmpbase/scope-noleak.list" bin/env.test.sh
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-noleak.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q 'selftest: scoped to 1 of 1 suite(s) by staged paths' <<<"$out" \
   && grep -q 'selftest: 1 suite(s) ran, 0 failed' <<<"$out"; then
  ok "a scoped run does not leak the staged list into suites"
else
  bad "a scoped run does not leak the staged list into suites" "rc=$rc out=$out"
fi

root="$tmpbase/scope-shared"
mkab "$root"
for shared in bin/selftest.sh Makefile .quality-kit.json .github/workflows/tests.yml ts/pins.json \
              ci/oxlint-toolchain/package-lock.json bin/libfoo.sh; do
  stage "$tmpbase/scope-shared.list" "$shared"
  rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-shared.list" bash bin/selftest.sh 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ] \
     && grep -q '=== bin/alpha.test.sh ===' <<<"$out" \
     && grep -q '=== bin/beta.test.sh ===' <<<"$out" \
     && grep -q '^selftest: full run' <<<"$out" \
     && grep -q 'selftest: 2 suite(s) ran, 0 failed' <<<"$out" \
     && ! grep -q 'selftest: scoped to' <<<"$out"; then
    ok "shared path $shared alone forces the full set"
  else
    bad "shared path $shared alone forces the full set" "rc=$rc out=$out"
  fi
done

root="$tmpbase/scope-shared-mixed"
mkab "$root"
stage "$tmpbase/scope-shared-mixed.list" bin/alpha.sh Makefile
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-shared-mixed.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^selftest: full run' <<<"$out" \
   && grep -q 'selftest: 2 suite(s) ran, 0 failed' <<<"$out"; then
  ok "a shared path beside a scoped path still forces the full set"
else
  bad "a shared path beside a scoped path still forces the full set" "rc=$rc out=$out"
fi

root="$tmpbase/scope-emptylist"
mkab "$root"
: > "$tmpbase/scope-emptylist.list"
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-emptylist.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^selftest: full run' <<<"$out" \
   && grep -q 'selftest: 2 suite(s) ran, 0 failed' <<<"$out"; then
  ok "an empty staged list runs the full set"
else
  bad "an empty staged list runs the full set" "rc=$rc out=$out"
fi

root="$tmpbase/scope-missinglist"
mkab "$root"
rc=0; out="$(cd "$root" && QK_STAGED_FILES=/nonexistent/qk-staged-files bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^selftest: full run' <<<"$out" \
   && grep -q 'selftest: 2 suite(s) ran, 0 failed' <<<"$out"; then
  ok "a missing staged-list file runs the full set"
else
  bad "a missing staged-list file runs the full set" "rc=$rc out=$out"
fi

root="$tmpbase/scope-unmapped"
mkab "$root"
stage "$tmpbase/scope-unmapped.list" docs/unmapped-zz.md
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-unmapped.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^selftest: full run' <<<"$out" \
   && grep -q 'selftest: 2 suite(s) ran, 0 failed' <<<"$out"; then
  ok "a staged path no suite covers runs the full set"
else
  bad "a staged path no suite covers runs the full set" "rc=$rc out=$out"
fi

root="$tmpbase/scope-unmapped-mixed"
mkab "$root"
stage "$tmpbase/scope-unmapped-mixed.list" bin/alpha.sh docs/unmapped-zz.md
rc=0; out="$(cd "$root" && QK_STAGED_FILES="$tmpbase/scope-unmapped-mixed.list" bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q '^selftest: full run' <<<"$out" \
   && grep -q 'selftest: 2 suite(s) ran, 0 failed' <<<"$out"; then
  ok "an unmapped path beside a mapped path still runs the full set"
else
  bad "an unmapped path beside a mapped path still runs the full set" "rc=$rc out=$out"
fi

root="$tmpbase/scope-unset"
mkab "$root"
rc=0; out="$(cd "$root" && env -u QK_STAGED_FILES bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] \
   && grep -q 'selftest: 2 suite(s) ran, 0 failed' <<<"$out" \
   && grep -q 'selftest: 2 case(s) passed, 0 failed in 2 suite(s)' <<<"$out" \
   && ! grep -q '^selftest: scoped to' <<<"$out" \
   && ! grep -q '^selftest: full run' <<<"$out"; then
  ok "no staged list means a full run with no selection line"
else
  bad "no staged list means a full run with no selection line" "rc=$rc out=$out"
fi

# --- suites run a few at a time (KIT_SELFTEST_JOBS) ---
# meet A B: a suite body that passes only while the suite that touches B is running beside it.
meet() { printf 'touch "%s"; for _ in $(seq 100); do [ -e "%s" ] && { echo "PASS met"; exit 0; }; sleep 0.1; done; echo "FAIL met nobody"; exit 1\n' "$1" "$2"; }
# alone LOCK: a suite body that fails when another suite holding LOCK runs at the same time.
alone() { printf '(set -C; : >"%s") || { echo "FAIL not alone"; exit 1; }; sleep 0.3; rm "%s"; echo "PASS alone"\n' "$1" "$1"; }
runner() { # runner <root> <jobs> — sets rc and out
  rc=0; out="$(cd "$1" && KIT_SELFTEST_JOBS="$2" bash bin/selftest.sh 2>&1)" || rc=$?
}

root="$tmpbase/jobs-two"
mkroot "$root"
meet "$root/a.up" "$root/b.up" > "$root/a.test.sh"
meet "$root/b.up" "$root/a.up" > "$root/b.test.sh"
runner "$root" 2
if [ "$rc" -eq 0 ] && grep -qx 'selftest: 2 case(s) passed, 0 failed in 2 suite(s)' <<<"$out"; then
  ok "two lanes run two suites at the same time"
else
  bad "two lanes run two suites at the same time" "rc=$rc out=$out"
fi

root="$tmpbase/jobs-one"
mkroot "$root"
for n in a b c; do alone "$root/lock" > "$root/$n.test.sh"; done
runner "$root" 1
if [ "$rc" -eq 0 ] && grep -qx 'selftest: 3 case(s) passed, 0 failed in 3 suite(s)' <<<"$out"; then
  ok "KIT_SELFTEST_JOBS=1 runs one suite at a time"
else
  bad "KIT_SELFTEST_JOBS=1 runs one suite at a time" "rc=$rc out=$out"
fi

for n in 0 -1 two 08; do
  runner "$root" "$n"
  if [ "$rc" -ne 0 ] && grep -qF "KIT_SELFTEST_JOBS must be a positive whole number, got '$n'" <<<"$out" && ! grep -q '^===' <<<"$out"; then
    ok "KIT_SELFTEST_JOBS=$n is refused"
  else
    bad "KIT_SELFTEST_JOBS=$n is refused" "rc=$rc out=$out"
  fi
done

# The first suite finishes last and the others print while it runs, one of them failing: the report
# must still be each suite's output whole, in list order, exactly as one lane prints it.
root="$tmpbase/jobs-order"
mkroot "$root"
printf 'echo "a one"; sleep 1; echo "PASS a"\n' > "$root/a.test.sh"
printf 'echo "b one"; sleep 0.2; echo "FAIL b"; exit 1\n' > "$root/b.test.sh"
printf 'echo "c one"; sleep 0.3; echo "PASS c"\n' > "$root/c.test.sh"
printf 'echo "PASS d"\n' > "$root/d.test.sh"
runner "$root" 1; serial="$out"
runner "$root" 3
want='=== a.test.sh ===
a one
PASS a
=== b.test.sh ===
b one
FAIL b
=== c.test.sh ===
c one
PASS c
=== d.test.sh ===
PASS d
selftest: 4 suite(s) ran, 1 failed
selftest: 3 case(s) passed, 1 failed in 4 suite(s)'
if [ "$rc" -eq 1 ] && [ "$out" = "$want" ]; then
  ok "a suite failing in the middle fails the run, and the report is whole and in list order"
else
  bad "a suite failing in the middle fails the run, and the report is whole and in list order" "rc=$rc out=$out"
fi
[ "$serial" = "$out" ] && ok "one lane and three lanes print the same report" || bad "one lane and three lanes print the same report" "serial=$serial"

root="$tmpbase/jobs-killed"
mkroot "$root"
printf 'echo "PASS a"\n' > "$root/a.test.sh"
printf 'echo "PASS b"; kill -KILL $$\n' > "$root/b.test.sh"
printf 'echo "PASS c"\n' > "$root/c.test.sh"
runner "$root" 2
if [ "$rc" -eq 1 ] && grep -qx 'selftest: 3 suite(s) ran, 1 failed' <<<"$out" \
   && grep -qx 'selftest: 3 case(s) passed, 0 failed in 3 suite(s)' <<<"$out"; then
  ok "a suite killed by a signal fails the run"
else
  bad "a suite killed by a signal fails the run" "rc=$rc out=$out"
fi

# A suite that takes its lane down with it: neither it nor, with one lane, any suite after it has a
# status. Each is still in the report, as failed: suites reported == suites discovered.
root="$tmpbase/jobs-lost"
mkroot "$root"
printf 'echo "PASS a"\n' > "$root/a.test.sh"
printf 'echo "PASS b"; kill -KILL $PPID\n' > "$root/b.test.sh"
printf 'echo "PASS c"\n' > "$root/c.test.sh"
for n in 1 2; do
  runner "$root" "$n"
  lost="$(grep -c 'never reported a result$' <<<"$out" || true)"
  if [ "$rc" -eq 1 ] && [ "$(grep -c '^=== ' <<<"$out")" -eq 3 ] \
     && grep -qx 'selftest: b.test.sh never reported a result' <<<"$out" \
     && [ "$lost" -eq "$((3 - n))" ] && grep -qx "selftest: 3 suite(s) ran, $lost failed" <<<"$out"; then
    ok "a suite that never reports is reported as failed (lanes: $n)"
  else
    bad "a suite that never reports is reported as failed (lanes: $n)" "rc=$rc out=$out"
  fi
done

# uutils' mkdir can tell two callers at once that each made the directory; this one always does.
root="$tmpbase/claim"
mkroot "$root"
mkdir "$root/stub"
printf '#!/bin/sh\n"%s" "$@" 2>/dev/null\nexit 0\n' "$(command -v mkdir)" > "$root/stub/mkdir"
chmod +x "$root/stub/mkdir"
for n in a b c; do printf 'echo ran >> "%s"; sleep 0.3; echo "PASS %s"\n' "$root/$n.ran" "$n" > "$root/$n.test.sh"; done
PATH="$root/stub:$PATH" runner "$root" 4
if [ "$rc" -eq 0 ] && [ "$(cat "$root"/*.ran | wc -l)" -eq 3 ]; then
  ok "each suite runs once when mkdir succeeds for every caller"
else
  bad "each suite runs once when mkdir succeeds for every caller" "rc=$rc runs=$(cat "$root"/*.ran | wc -l) out=$out"
fi

root="$tmpbase/sigint"
mkroot "$root"
# bash cannot trap a signal that was ignored when it started.
printf '%s\n' "trap 'echo \"PASS int\"; exit 0' INT" 'kill -INT $$' 'echo "FAIL SIGINT is ignored"; exit 1' > "$root/a.test.sh"
runner "$root" 4
if [ "$rc" -eq 0 ] && grep -qx 'PASS int' <<<"$out"; then
  ok "a suite can interrupt its own programs"
else
  bad "a suite can interrupt its own programs" "rc=$rc out=$out"
fi

# --- a run that ends early stops its lanes and suites, then removes their files ---
gone() { # gone <pid file>... — each file names processes, and all of them have ended within 5 s
  local p f _
  for f in "$@"; do [ -s "$f" ] || return 1; done
  for _ in $(seq 50); do
    for p in $(cat "$@"); do ! kill -0 "$p" 2>/dev/null || { sleep 0.1; continue 2; }; done
    return 0
  done
  return 1
}
long() { # long <pid file> <first command> — a suite body that runs for two minutes, with a child
  printf '%s\necho $$ > "%s.new"; sleep 60 & echo $! >> "%s.new"; mv "%s.new" "%s"; wait; sleep 60\n' "$2" "$1" "$1" "$1" "$1"
}
# ended <root> <signal> <command>... — runs it as a process group of its own, sends it the signal once
# b and c are up, and prints its status. "KILL-group" does what hooks/stop-validate.sh does: SIGTERM
# to the group, then SIGKILL as soon as its leader has gone. Python starts it, because a background
# job of this shell would have SIGINT ignored; it also gives up when b and c do not come up.
ended() {
  python3 - "$@" <<'PY'
import os, signal, subprocess, sys, time
root, how, *cmd = sys.argv[1:]
p = subprocess.Popen(cmd, cwd=root, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
end = time.time() + 20
while not all(os.path.exists(f"{root}/{n}.pid") for n in "bc") and p.poll() is None and time.time() < end:
    time.sleep(0.05)
if how == "KILL-group":
    os.killpg(p.pid, signal.SIGTERM)
else:
    p.send_signal(getattr(signal, "SIG" + how))
try:
    rc = p.wait(15)
except subprocess.TimeoutExpired:
    rc = "never ended"
if how == "KILL-group" or rc == "never ended":
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
print(128 - rc if isinstance(rc, int) and rc < 0 else rc)
PY
}
early() { # early <case> <expected status> <status> <root> [files are left]
  if [ "$3" = "$2" ] && gone "$4/b.pid" "$4/c.pid" && { [ "$#" -gt 4 ] || [ -z "$(ls -A "$4/tmp")" ]; }; then
    ok "$1"
  else
    bad "$1" "status=$3 pids=$(cat "$4"/[bc].pid 2>&1 | paste -sd' ' -) files=$(ls -A "$4/tmp")"
    kill -9 $(cat "$4"/[bc].pid 2>/dev/null) 2>/dev/null || true
  fi
}
mkearly() { # mkearly <name> [first command of b] — sets root: a runner with two long suites
  root="$tmpbase/early-$1"
  mkroot "$root"
  mkdir "$root/tmp"
  long "$root/b.pid" "${2:-}" > "$root/b.test.sh"
  long "$root/c.pid" "" > "$root/c.test.sh"
  printf 'validate:\n\t@bash bin/selftest.sh\n' > "$root/Makefile"
}
export KIT_SELFTEST_JOBS=3
mkearly term
early "SIGTERM to a run ends its suites and their children, then removes their files" 143 \
  "$(TMPDIR="$root/tmp" ended "$root" TERM bash bin/selftest.sh)" "$root"
mkearly int
early "so does SIGINT" 130 "$(TMPDIR="$root/tmp" ended "$root" INT bash bin/selftest.sh)" "$root"
mkearly deaf "trap '' TERM"
early "a suite that ignores SIGTERM is killed" 143 \
  "$(TMPDIR="$root/tmp" ended "$root" TERM bash bin/selftest.sh)" "$root"
mkearly kill "trap '' TERM"
early "suites do not outlive a runner that is killed outright" 137 \
  "$(TMPDIR="$root/tmp" ended "$root" KILL bash bin/selftest.sh)" "$root" left
mkearly hook "trap '' TERM"
early "nor the Stop hook's kill of make and the runner" 143 \
  "$(TMPDIR="$root/tmp" ended "$root" KILL-group sh -c 'make validate')" "$root" left

# More than a pipe holds, printed once b and c are up. The status is 141, or 1 where SIGPIPE is ignored.
mkearly pipe
printf 'for _ in $(seq 200); do [ ! -e "%s" ] || [ ! -e "%s" ] || break; sleep 0.1; done; seq 100000\n' "$root/b.pid" "$root/c.pid" > "$root/a.test.sh"
rc=0; (cd "$root" && TMPDIR="$root/tmp" timeout -k 5 40 bash bin/selftest.sh 2>/dev/null | head -n 1 >/dev/null; exit "${PIPESTATUS[0]}") || rc=$?
case "$rc" in 1) rc=141 ;; esac
early "so does a reader that closes the run's stdout" 141 "$rc" "$root"

# The narrowest moment: SIGTERM right after the lanes were started, before the runner's next command.
mkearly launch
printf '%s\n' 'unset BASH_ENV' "trap 'if [ \"\$BASH_COMMAND\" = \"set +m\" ]; then echo \$! > \"$root/lanes.pid\"; kill -TERM \$\$; fi' DEBUG" > "$root/env"
rc=0; (cd "$root" && TMPDIR="$root/tmp" BASH_ENV="$root/env" timeout -k 5 40 bash bin/selftest.sh >/dev/null 2>&1) || rc=$?
if [ "$rc" -eq 143 ] && gone "$root/lanes.pid" && [ -z "$(ls -A "$root/tmp")" ]; then
  ok "SIGTERM while the lanes are being started leaves none behind"
else
  bad "SIGTERM while the lanes are being started leaves none behind" "rc=$rc files=$(ls -A "$root/tmp")"
  kill -9 $(cat "$root/lanes.pid") 2>/dev/null || true
fi
unset KIT_SELFTEST_JOBS

# --- suites that run the real golangci-lint share one lane (#211) ---
marker='# selftest-lane: golangci-lint'
root="$tmpbase/lane"
mkroot "$root"
# a, a marked suite, holds the lock until it has met d, an ordinary one.
{ echo "$marker"; printf '(set -C; : >"%s") || { echo "FAIL not alone"; exit 1; }\n(' "$root/lock"
  meet "$root/a.up" "$root/d.up"; printf ') || exit 1\nrm "%s"\n' "$root/lock"; } > "$root/a.test.sh"
for n in b c; do { echo "$marker"; alone "$root/lock"; } > "$root/$n.test.sh"; done
meet "$root/d.up" "$root/a.up" > "$root/d.test.sh"
runner "$root" 4
if [ "$rc" -eq 0 ] && grep -qx 'selftest: 4 case(s) passed, 0 failed in 4 suite(s)' <<<"$out"; then
  ok "marked suites run one after another while the others run beside them"
else
  bad "marked suites run one after another while the others run beside them" "rc=$rc out=$out"
fi

# The stub takes the lock where the real one does; go/golangci-rules.test.sh holds the pinned binary
# to that path. The two arms differ only in the marker line.
root="$tmpbase/unmarked"
mkroot "$root"
printf '%s\n' '#!/bin/sh' '(: >"${TMPDIR:-/tmp}/golangci-lint.lock") 2>/dev/null || { echo "Error: parallel golangci-lint is running"; exit 3; }' > "$root/golangci-lint"
chmod +x "$root/golangci-lint"
mkdir "$root/tmp"
printf '"%s/golangci-lint" && echo "PASS linted"\n' "$root" > "$root/lint.test.sh"
rc=0; out="$(cd "$root" && TMPDIR="$root/tmp" KIT_SELFTEST_JOBS=1 bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 1 ] && grep -qxF "selftest: lint.test.sh runs the real golangci-lint without the line '$marker'" <<<"$out"; then
  ok "a suite that runs golangci-lint without the marker fails even on its own, and is told why"
else
  bad "a suite that runs golangci-lint without the marker fails even on its own, and is told why" "rc=$rc out=$out"
fi
{ echo "$marker"; cat "$root/lint.test.sh"; } > "$root/marked"; mv "$root/marked" "$root/lint.test.sh"
rc=0; out="$(cd "$root" && TMPDIR="$root/tmp" KIT_SELFTEST_JOBS=1 bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'selftest: 1 case(s) passed, 0 failed in 1 suite(s)' <<<"$out"; then
  ok "the same suite with the marker passes"
else
  bad "the same suite with the marker passes" "rc=$rc out=$out"
fi
# A run elsewhere on the machine holds the lock in the TMPDIR this runner was given.
rm -f "$root/tmp/golangci-lint.lock"; mkdir "$root/tmp/golangci-lint.lock"
rc=0; TMPDIR="$root/tmp" "$root/golangci-lint" >/dev/null || rc=$?
[ "$rc" -eq 3 ] || bad "armed: the outer lock is taken" "rc=$rc"
rc=0; out="$(cd "$root" && TMPDIR="$root/tmp" KIT_SELFTEST_JOBS=1 bash bin/selftest.sh 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && grep -qx 'selftest: 1 case(s) passed, 0 failed in 1 suite(s)' <<<"$out"; then
  ok "a marked suite passes while a golangci-lint outside the run holds the lock"
else
  bad "a marked suite passes while a golangci-lint outside the run holds the lock" "rc=$rc out=$out"
fi

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
