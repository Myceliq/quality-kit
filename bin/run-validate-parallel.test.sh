#!/usr/bin/env bash
# What: behavior tests for bin/run-validate-parallel.sh. Where: quality-kit/bin.
# Why:  parallelizing validate stages must cut wall-clock safely, preserve validate:repo and
#       lifecycle-hook ordering by default, honor .quality-kit.json opt-in/opt-out controls,
#       never swallow a failure, and fall back to serial for non-standard commands.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
RVP="$DIR/run-validate-parallel.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

# Stub npm/pnpm: delegates to $TEST_LOG and optional sleep/fail env vars per script name.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/npm" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
[ "${1:-}" = run ] || { echo "unexpected: $*" >&2; exit 2; }
script="$2"
[ -z "${MGR_LOG:-}" ] || echo "$(basename "$0"):$script" >> "$MGR_LOG"
echo "start:$script" >> "$TEST_LOG"
safe="${script//:/_}"
if [ -n "${SYNC_DIR:-}" ] && [[ "$script" == format:check || "$script" == lint || "$script" == typecheck || "$script" == validate:repo ]]; then
  touch "$SYNC_DIR/$safe.started"
  synced=0
  for _ in $(seq 1 100); do
    if [ -f "$SYNC_DIR/unit_tests.started" ] && [ -f "$SYNC_DIR/format_check.started" ] \
      && [ -f "$SYNC_DIR/lint.started" ] && [ -f "$SYNC_DIR/typecheck.started" ] \
      && { [ "${SYNC_WAIT_REPO:-0}" != 1 ] || [ -f "$SYNC_DIR/validate_repo.started" ]; }; then
      synced=1
      break
    fi
    sleep 0.02
  done
  [ "$synced" = 1 ] || { echo "sync timeout: $script" >&2; exit 1; }
fi
if [ -n "${BUILD_SYNC_DIR:-}" ] && [ "$script" = build ]; then
  touch "$BUILD_SYNC_DIR/build.started"
fi
if [ -n "${BUILD_SYNC_DIR:-}" ] && [ "$script" = validate:repo ]; then
  build_synced=0
  for _ in $(seq 1 100); do
    if [ -f "$BUILD_SYNC_DIR/build.started" ]; then
      build_synced=1
      break
    fi
    sleep 0.02
  done
  [ "$build_synced" = 1 ] || { echo "sync timeout waiting for build.started in validate:repo" >&2; exit 1; }
fi
if [ -n "${STAGE_SLEEP:-}" ]; then sleep "$STAGE_SLEEP"; fi
echo "end:$script" >> "$TEST_LOG"
if [ "${FAIL_STAGE:-}" = "$script" ]; then
  echo "boom:$script" >&2
  exit 1
fi
echo "ok:$script"
EOF
cp "$TMP/bin/npm" "$TMP/bin/pnpm"
chmod +x "$TMP/bin/npm" "$TMP/bin/pnpm"

STD_CMD="npm run format:check && npm run lint && npm run typecheck && npm run test:unit && npm run validate:repo --if-present && npm run build"

unit_tests() {
  echo "start:unit_tests" >> "$TEST_LOG"
  if [ -n "${SYNC_DIR:-}" ]; then
    touch "$SYNC_DIR/unit_tests.started"
    synced=0
    for _ in $(seq 1 100); do
      if [ -f "$SYNC_DIR/format_check.started" ] && [ -f "$SYNC_DIR/lint.started" ] \
        && [ -f "$SYNC_DIR/typecheck.started" ] \
        && { [ "${SYNC_WAIT_REPO:-0}" != 1 ] || [ -f "$SYNC_DIR/validate_repo.started" ]; }; then
        synced=1
        break
      fi
      sleep 0.02
    done
    [ "$synced" = 1 ] || { echo "sync timeout: unit_tests" >&2; return 1; }
  fi
  if [ -n "${BUILD_SYNC_DIR:-}" ]; then
    build_synced=0
    for _ in $(seq 1 100); do
      if [ -f "$BUILD_SYNC_DIR/build.started" ]; then
        build_synced=1
        break
      fi
      sleep 0.02
    done
    [ "$build_synced" = 1 ] || { echo "sync timeout waiting for build.started" >&2; return 1; }
  fi
  if [ -n "${STAGE_SLEEP:-}" ]; then sleep "$STAGE_SLEEP"; fi
  echo "end:unit_tests" >> "$TEST_LOG"
  if [ "${FAIL_STAGE:-}" = "unit_tests" ]; then echo "boom:unit_tests" >&2; return 1; fi
  echo "ok:unit_tests base=${base:-} changed=${changed:-}"
}
export -f unit_tests

# 1a. Default mode: static checks + unit_tests run concurrently; validate:repo strictly AFTER all 4; build strictly AFTER validate:repo
export TEST_LOG="$TMP/log1a" SYNC_DIR="$TMP/sync1a" SYNC_WAIT_REPO=0 base=abc changed=src/a.ts
mkdir -p "$SYNC_DIR" "$TMP/d-default"
: > "$TEST_LOG"
rc=0
out="$(cd "$TMP/d-default" && PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
wave1_end="$(grep -nE '^end:(format:check|lint|typecheck|unit_tests)$' "$TEST_LOG" | tail -n 1 | cut -d: -f1 || echo 999)"
repo_start="$(grep -n '^start:validate:repo$' "$TEST_LOG" | cut -d: -f1 || echo 0)"
repo_end="$(grep -n '^end:validate:repo$' "$TEST_LOG" | cut -d: -f1 || echo 999)"
build_start="$(grep -n '^start:build$' "$TEST_LOG" | cut -d: -f1 || echo 0)"
if [ "$rc" = 0 ] \
  && [ -f "$SYNC_DIR/unit_tests.started" ] \
  && [ "$repo_start" -gt "$wave1_end" ] \
  && [ "$build_start" -gt "$repo_end" ] \
  && grep -q 'ok:unit_tests base=abc changed=src/a.ts' <<<"$out" \
  && grep -q 'validate-parallel: 6 stage(s) ran, 0 failed, 0 skipped' <<<"$out"; then
  ok "default mode runs static+unit concurrently, then validate:repo, then build"
else
  bad "default mode runs static+unit concurrently, then validate:repo, then build" \
    "rc=$rc wave1_end=$wave1_end repo_start=$repo_start repo_end=$repo_end build_start=$build_start log=$(cat "$TEST_LOG") out=$out"
fi

# 1b. Opt-in parallelValidateOverlap: true runs validate:repo concurrently with unit_tests and launches build as soon as static checks pass
export TEST_LOG="$TMP/log1b" SYNC_DIR="$TMP/sync1b" SYNC_WAIT_REPO=1 BUILD_SYNC_DIR="$TMP/buildsync1b"
mkdir -p "$SYNC_DIR" "$BUILD_SYNC_DIR" "$TMP/d-par-repo"
printf '{"parallelValidateOverlap": true}\n' > "$TMP/d-par-repo/.quality-kit.json"
: > "$TEST_LOG"
rc=0
out="$(cd "$TMP/d-par-repo" && PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
unset BUILD_SYNC_DIR
build_start="$(grep -n '^start:build$' "$TEST_LOG" | cut -d: -f1 || echo 0)"
pre_last="$(grep -nE '^end:(format:check|lint|typecheck)$' "$TEST_LOG" | tail -n 1 | cut -d: -f1 || echo 999)"
unit_end="$(grep -n '^end:unit_tests$' "$TEST_LOG" | cut -d: -f1 || echo 0)"
repo_end="$(grep -n '^end:validate:repo$' "$TEST_LOG" | cut -d: -f1 || echo 0)"
if [ "$rc" = 0 ] \
  && [ -f "$SYNC_DIR/unit_tests.started" ] && [ -f "$SYNC_DIR/validate_repo.started" ] \
  && [ "$build_start" -gt "$pre_last" ] && [ "$build_start" -lt "$unit_end" ] && [ "$build_start" -lt "$repo_end" ] \
  && grep -q 'validate-parallel: 6 stage(s) ran, 0 failed, 0 skipped' <<<"$out"; then
  ok "parallelValidateOverlap: true overlaps validate:repo, unit_tests, and build after static checks"
else
  bad "parallelValidateOverlap: true overlaps validate:repo, unit_tests, and build after static checks" \
    "rc=$rc build_start=$build_start pre_last=$pre_last unit_end=$unit_end repo_end=$repo_end log=$(cat "$TEST_LOG") out=$out"
fi
unset SYNC_DIR SYNC_WAIT_REPO

# 1c. Default mode without validate:repo in chain: unit_tests runs concurrently with static checks; build waits for ALL of Wave 1
mkdir -p "$TMP/d-no-repo" "$TMP/sync1c"
printf '{"scripts":{"format:check":"x","lint":"x","typecheck":"x","test:unit":"x","build":"x"}}\n' > "$TMP/d-no-repo/package.json"
export TEST_LOG="$TMP/log1c" SYNC_DIR="$TMP/sync1c" SYNC_WAIT_REPO=0
: > "$TEST_LOG"
rc=0
out="$(cd "$TMP/d-no-repo" && PATH="$TMP/bin:$PATH" bash "$RVP" "npm run format:check && npm run lint && npm run typecheck && npm run test:unit && npm run build" 2>&1)" || rc=$?
unset SYNC_DIR SYNC_WAIT_REPO
pre_last="$(grep -nE '^end:(format:check|lint|typecheck)$' "$TEST_LOG" | tail -n 1 | cut -d: -f1 || echo 999)"
unit_end="$(grep -n '^end:unit_tests$' "$TEST_LOG" | cut -d: -f1 || echo 999)"
build_start="$(grep -n '^start:build$' "$TEST_LOG" | cut -d: -f1 || echo 0)"
if [ "$rc" = 0 ] && [ "$build_start" -gt "$pre_last" ] && [ "$build_start" -gt "$unit_end" ] \
  && grep -q 'validate-parallel: 5 stage(s) ran, 0 failed, 0 skipped' <<<"$out"; then
  ok "default mode waits for static checks and unit_tests before starting build"
else
  bad "default mode waits for static checks and unit_tests before starting build" \
    "rc=$rc build_start=$build_start pre_last=$pre_last unit_end=$unit_end log=$(cat "$TEST_LOG") out=$out"
fi

# 1f. Required validate:repo (no --if-present) missing from package.json falls back to serial (default and overlap)
for ov in "default" "overlap"; do
  d="$TMP/d-req-repo-$ov"
  mkdir -p "$d"
  printf '{"scripts":{"test:unit":"x","build":"x"}}\n' > "$d/package.json"
  [ "$ov" = "overlap" ] && printf '{"parallelValidateOverlap": true}\n' > "$d/.quality-kit.json"
  export TEST_LOG="$TMP/log_req_$ov" FAIL_STAGE=validate:repo
  : > "$TEST_LOG"
  rc=0
  out="$(cd "$d" && PATH="$TMP/bin:$PATH" bash "$RVP" "npm run test:unit && npm run validate:repo && npm run build" 2>&1)" || rc=$?
  unset FAIL_STAGE
  if [ "$rc" != 0 ] && grep -q 'required validate:repo script is missing from package.json — running serially' <<<"$out" \
    && [ "$(grep -c '^start:build$' "$TEST_LOG" || true)" = 0 ]; then
    ok "required validate:repo missing from package.json falls back to serial and skips build ($ov)"
  else
    bad "required validate:repo missing from package.json falls back to serial and skips build ($ov)" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
  fi
done

# 1d. parallelValidate: false opts out cleanly to serial execution
mkdir -p "$TMP/d-optout"
printf '{"parallelValidate": false}\n' > "$TMP/d-optout/.quality-kit.json"
export TEST_LOG="$TMP/log1d"
: > "$TEST_LOG"
rc=0
out="$(cd "$TMP/d-optout" && PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
want_serial="$(printf '%s\n' start:format:check end:format:check start:lint end:lint start:typecheck end:typecheck start:unit_tests end:unit_tests start:validate:repo end:validate:repo start:build end:build)"
if [ "$rc" = 0 ] && grep -q 'parallelValidate is false in .quality-kit.json — running serially' <<<"$out" \
  && [ "$(cat "$TEST_LOG")" = "$want_serial" ]; then
  ok "parallelValidate: false falls back cleanly to strict serial order"
else
  bad "parallelValidate: false falls back cleanly to strict serial order" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi

# 1e. Lifecycle hooks (posttest:unit, prebuild, postbuild) trigger serial fallback
for hook in posttest:unit prebuild postbuild; do
  d="$TMP/d-hook-${hook//:/_}"
  mkdir -p "$d"
  printf '{"scripts":{"%s":"echo hook"}}\n' "$hook" > "$d/package.json"
  export TEST_LOG="$TMP/log_hook_${hook//:/_}"
  : > "$TEST_LOG"
  rc=0
  out="$(cd "$d" && PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
  if [ "$rc" = 0 ] && grep -q "lifecycle hook $hook is defined in package.json — running serially" <<<"$out" \
    && [ "$(cat "$TEST_LOG")" = "$want_serial" ]; then
    ok "lifecycle hook $hook falls back to strict serial order"
  else
    bad "lifecycle hook $hook falls back to strict serial order" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
  fi
done

# 2. Wall-clock speedup: parallelValidateOverlap: true finishes 6 x 0.5s stages in < 3s serial
export TEST_LOG="$TMP/log2" STAGE_SLEEP=0.5
: > "$TEST_LOG"
SECONDS=0
rc=0
out="$(cd "$TMP/d-par-repo" && PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
par_s=$SECONDS
if [ "$rc" = 0 ] && [ "$par_s" -lt 3 ]; then
  ok "parallel validate finishes 6 x 0.5s stages in ${par_s}s (< 3s serial)"
else
  bad "parallel validate finishes 6 x 0.5s stages in ${par_s}s (< 3s serial)" "rc=$rc elapsed=${par_s}s out=$out"
fi
unset STAGE_SLEEP

# 3. Armed negative: failing static check fails the gate and skips Wave 2 & Wave 3
export TEST_LOG="$TMP/log3" FAIL_STAGE=typecheck
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
if [ "$rc" = 1 ] && grep -q 'boom:typecheck' <<<"$out" \
  && grep -q 'skipped: static check failed' <<<"$out" \
  && [ "$(grep -c '^start:validate:repo$' "$TEST_LOG" || true)" = 0 ] \
  && [ "$(grep -c '^start:build$' "$TEST_LOG" || true)" = 0 ] \
  && grep -q 'validate-parallel: 4 stage(s) ran, 1 failed, 2 skipped' <<<"$out"; then
  ok "armed: failing static check fails the gate and skips validate:repo and build"
else
  bad "armed: failing static check fails the gate and skips validate:repo and build" "rc=$rc out=$out log=$(cat "$TEST_LOG")"
fi

# 4. Armed negative: failing unit_tests fails the gate and skips Wave 2 & Wave 3
export TEST_LOG="$TMP/log4" FAIL_STAGE=unit_tests
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
if [ "$rc" = 1 ] && grep -q 'boom:unit_tests' <<<"$out" \
  && [ "$(grep -c '^start:validate:repo$' "$TEST_LOG" || true)" = 0 ] \
  && [ "$(grep -c '^start:build$' "$TEST_LOG" || true)" = 0 ] \
  && grep -q 'validate-parallel: 4 stage(s) ran, 1 failed, 2 skipped' <<<"$out"; then
  ok "armed: failing unit_tests fails the gate and skips validate:repo and build"
else
  bad "armed: failing unit_tests fails the gate and skips validate:repo and build" "rc=$rc out=$out"
fi

# 5. Armed negative: failing build fails the gate
export TEST_LOG="$TMP/log5" FAIL_STAGE=build
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
if [ "$rc" = 1 ] && grep -q 'boom:build' <<<"$out" \
  && grep -q 'validate-parallel: 6 stage(s) ran, 1 failed, 0 skipped' <<<"$out"; then
  ok "armed: failing build fails the gate"
else
  bad "armed: failing build fails the gate" "rc=$rc out=$out"
fi
unset FAIL_STAGE

# 6. node profile (no build stage) and pnpm commands run concurrently using pnpm
export TEST_LOG="$TMP/log6" MGR_LOG="$TMP/mgr6" SYNC_DIR="$TMP/sync6" SYNC_WAIT_REPO=0
mkdir -p "$SYNC_DIR"
: > "$TEST_LOG"; : > "$MGR_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "pnpm run format:check && pnpm run lint && pnpm run typecheck && pnpm run test:unit" 2>&1)" || rc=$?
unset MGR_LOG SYNC_DIR SYNC_WAIT_REPO
want_mgrs="$(printf '%s\n' pnpm:format:check pnpm:lint pnpm:typecheck | LC_ALL=C sort)"
got_mgrs="$(LC_ALL=C sort "$TMP/mgr6")"
if [ "$rc" = 0 ] \
  && [ -f "$TMP/sync6/unit_tests.started" ] && [ -f "$TMP/sync6/format_check.started" ] \
  && [ -f "$TMP/sync6/lint.started" ] && [ -f "$TMP/sync6/typecheck.started" ] \
  && [ "$got_mgrs" = "$want_mgrs" ] \
  && grep -q 'validate-parallel: 4 stage(s) ran, 0 failed, 0 skipped' <<<"$out"; then
  ok "pnpm validate without build runs all 4 stages in parallel via pnpm"
else
  bad "pnpm validate without build runs all 4 stages in parallel via pnpm" "rc=$rc mgrs=[$got_mgrs] log=$(cat "$TEST_LOG") out=$out"
fi

# 7. Unknown, reordered, and non-standard validate strings fall back to serial with exact execution logs
check_fb() { # check_fb <cmd> <expected TEST_LOG lines>
  local cmd="$1" want="$2" got
  export TEST_LOG="$TMP/log_fb"
  : > "$TEST_LOG"
  rc=0
  out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "$cmd" 2>&1)" || rc=$?
  got="$(cat "$TEST_LOG")"
  if [ "$rc" = 0 ] && grep -q 'non-standard validate command — running serially' <<<"$out" && [ "$got" = "$want" ]; then
    ok "unknown/non-standard command falls back to serial with exact log: $cmd"
  else
    bad "unknown/non-standard command falls back to serial with exact log: $cmd" "rc=$rc got=[$got] want=[$want] out=$out"
  fi
}
check_fb "npm run build && npm run test:unit" "$(printf '%s\n' start:build end:build start:unit_tests end:unit_tests)"
check_fb "npm run validate:repo && npm run test:unit" "$(printf '%s\n' start:validate:repo end:validate:repo start:unit_tests end:unit_tests)"
check_fb "npm run generate && npm run test:unit" "$(printf '%s\n' start:generate end:generate start:unit_tests end:unit_tests)"
check_fb "npm run lint && FOO=1 npm run test:unit" "$(printf '%s\n' start:lint end:lint start:unit_tests end:unit_tests)"
check_fb "npm run lint; npm run test:unit" "$(printf '%s\n' start:lint end:lint start:unit_tests end:unit_tests)"
check_fb "npm run lint && npm run test:unit && npm run test:unit" "$(printf '%s\n' start:lint end:lint start:unit_tests end:unit_tests start:test:unit end:test:unit)"
check_fb "npm run lint && npm run other" "$(printf '%s\n' start:lint end:lint start:other end:other)"
check_fb "npm run test:unit" "$(printf '%s\n' start:unit_tests end:unit_tests)"

# Verify pnpm serial fallback substitutes the full token (never `punit_tests`)
export TEST_LOG="$TMP/log_pnpm_fb"
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "pnpm run generate && pnpm run test:unit" 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -q 'ok:unit_tests' <<<"$out" \
  && [ "$(cat "$TEST_LOG")" = "$(printf '%s\n' start:generate end:generate start:unit_tests end:unit_tests)" ]; then
  ok "pnpm serial fallback replaces the complete pnpm run test:unit token"
else
  bad "pnpm serial fallback replaces the complete pnpm run test:unit token" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi
# Armed negative on serial fallback: failing first stage in `;` aborts under -e
export TEST_LOG="$TMP/log_fb_semi" FAIL_STAGE=lint
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "npm run lint; npm run test:unit" 2>&1)" || rc=$?
if [ "$rc" != 0 ] && grep -q 'boom:lint' <<<"$out" && [ "$(grep -c '^start:unit_tests$' "$TEST_LOG" || true)" = 0 ]; then
  ok "armed: failing first command in ';' serial fallback aborts under errexit"
else
  bad "armed: failing first command in ';' serial fallback aborts under errexit" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi
# Armed negative on serial fallback: failing left side of pipeline fails under pipefail
export TEST_LOG="$TMP/log_fb_pipe" FAIL_STAGE=lint
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "npm run lint | cat && npm run test:unit" 2>&1)" || rc=$?
if [ "$rc" != 0 ] && grep -q 'boom:lint' <<<"$out" && [ "$(grep -c '^start:unit_tests$' "$TEST_LOG" || true)" = 0 ]; then
  ok "armed: failing pipeline in serial fallback fails under pipefail"
else
  bad "armed: failing pipeline in serial fallback fails under pipefail" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi
unset FAIL_STAGE

# 8. QK_VALIDATE_PARALLEL=0 forces serial execution
export TEST_LOG="$TMP/log8"
: > "$TEST_LOG"
rc=0
out="$(QK_VALIDATE_PARALLEL=0 PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -q 'QK_VALIDATE_PARALLEL=0 — running serially' <<<"$out" && [ "$(cat "$TEST_LOG")" = "$want_serial" ]; then
  ok "QK_VALIDATE_PARALLEL=0 runs strictly serially"
else
  bad "QK_VALIDATE_PARALLEL=0 runs strictly serially" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi

# 9. Missing unit_tests function fails closed with exit 64
rc=0
out="$(env -u BASH_FUNC_unit_tests%% bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
[ "$rc" = 64 ] && grep -q 'unit_tests function must be exported' <<<"$out" \
  && ok "missing exported unit_tests fails closed (exit 64)" \
  || bad "missing exported unit_tests fails closed (exit 64)" "rc=$rc out=$out"

# 10. Planted re.py (imported by the parser) in cwd is not imported (python3 -I)
mkdir -p "$TMP/evil"
echo 'raise SystemExit("evil re.py ran")' > "$TMP/evil/re.py"
ctrl_rc=0
ctrl_out="$(cd "$TMP/evil" && python3 -c 'import re' 2>&1)" || ctrl_rc=$?
[ "$ctrl_rc" != 0 ] && grep -q 'evil re.py ran' <<<"$ctrl_out" \
  && ok "control: bare python3 imports the planted re.py" \
  || bad "control: bare python3 imports the planted re.py" "rc=$ctrl_rc out=$ctrl_out"
export TEST_LOG="$TMP/log10"
: > "$TEST_LOG"
rc=0
out="$(cd "$TMP/evil" && PATH="$TMP/bin:$PATH" bash "$RVP" "$STD_CMD" 2>&1)" || rc=$?
if [ "$rc" = 0 ] && [ "$(grep -c 'evil re.py ran' <<<"$out" || true)" = 0 ]; then
  ok "planted re.py in cwd is ignored (python3 -I)"
else
  bad "planted re.py in cwd is ignored (python3 -I)" "rc=$rc out=$out"
fi

# 11. SIGTERM cancels running stage process groups (no orphaned TERM-ignoring descendants)
export TMP
unit_tests_hang() {
  (trap '' TERM; echo "$BASHPID" > "$TMP/rvp-child.pid"; exec sleep 30) &
  wait
}
export -f unit_tests_hang
export TEST_LOG="$TMP/log11"
: > "$TEST_LOG"
(
  unit_tests() { unit_tests_hang; }
  export -f unit_tests
  PATH="$TMP/bin:$PATH" exec bash "$RVP" "npm run lint && npm run test:unit"
) >"$TMP/rvp-term.out" 2>&1 &
rvp_pid=$!
for _ in $(seq 1 50); do [ -f "$TMP/rvp-child.pid" ] && break; sleep 0.05; done
rvp_child="$(cat "$TMP/rvp-child.pid" 2>/dev/null || true)"
kill -TERM "$rvp_pid" 2>/dev/null || true
wait "$rvp_pid" 2>/dev/null || true
if [ -n "$rvp_child" ] && ! kill -0 "$rvp_child" 2>/dev/null; then
  ok "SIGTERM terminates stage process groups including TERM-ignoring children"
else
  [ -n "$rvp_child" ] && kill -KILL "$rvp_child" 2>/dev/null || true
  bad "SIGTERM terminates stage process groups including TERM-ignoring children" "child=$rvp_child"
fi

# 12. Armed negative: parallel unit_tests preserves pipefail (false | cat fails)
export TEST_LOG="$TMP/log12"
: > "$TEST_LOG"
rc=0
out="$(
  unit_tests() { false | cat; }
  export -f unit_tests
  PATH="$TMP/bin:$PATH" bash "$RVP" "npm run lint && npm run test:unit" 2>&1
)" || rc=$?
if [ "$rc" = 1 ] && grep -q 'validate-parallel: 2 stage(s) ran, 1 failed, 0 skipped' <<<"$out"; then
  ok "armed: parallel unit_tests fails on failing pipeline (pipefail preserved)"
else
  bad "armed: parallel unit_tests fails on failing pipeline (pipefail preserved)" "rc=$rc out=$out"
fi

# 13. Armed negative: option-like validate string is not parsed as bash -c flags (`--`)
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "-n" 2>&1)" || rc=$?
if [ "$rc" != 0 ] && grep -q 'command not found' <<<"$out"; then
  ok "armed: leading-dash fallback string is passed after --, not parsed as bash option"
else
  bad "armed: leading-dash fallback string is passed after --, not parsed as bash option" "rc=$rc out=$out"
fi

# 14. Absolute executable path `/usr/bin/npm run test:unit` is not rewritten to `/usr/bin/unit_tests`
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "$TMP/bin/npm run test:unit" 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -q 'ok:test:unit' <<<"$out" && [ "$(grep -c 'unit_tests' <<<"$out" || true)" = 0 ]; then
  ok "absolute path npm run test:unit is not rewritten in serial fallback"
else
  bad "absolute path npm run test:unit is not rewritten in serial fallback" "rc=$rc out=$out"
fi

# 15. Quoted text matching npm run test:unit is not rewritten in serial fallback
export TEST_LOG="$TMP/log15"
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "echo 'npm run test:unit' && npm run test:unit" 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -q 'ok:unit_tests' <<<"$out" && grep -q '^npm run test:unit$' <<<"$out" \
  && [ "$(cat "$TEST_LOG")" = "$(printf '%s\n' start:unit_tests end:unit_tests)" ]; then
  ok "quoted npm run test:unit is preserved while the real command becomes unit_tests"
else
  bad "quoted npm run test:unit is preserved while the real command becomes unit_tests" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi

# 16. Mid-word '#' is not a shell comment in serial fallback
export TEST_LOG="$TMP/log16"
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "echo foo#bar && npm run test:unit" 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -q '^foo#bar$' <<<"$out" \
  && [ "$(cat "$TEST_LOG")" = "$(printf '%s\n' start:unit_tests end:unit_tests)" ]; then
  ok "mid-word '#' does not suppress unit_tests substitution in serial fallback"
else
  bad "mid-word '#' does not suppress unit_tests substitution in serial fallback" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi

# 17. Expansion suffix (`test:unit${SUFFIX}`) is not rewritten to `unit_tests${SUFFIX}` in serial fallback
export TEST_LOG="$TMP/log17"
: > "$TEST_LOG"
rc=0
out="$(SUFFIX="" PATH="$TMP/bin:$PATH" bash "$RVP" 'FOO=1 npm run test:unit${SUFFIX}' 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -q '^ok:test:unit$' <<<"$out" \
  && [ "$(cat "$TEST_LOG")" = "$(printf '%s\n' start:test:unit end:test:unit)" ]; then
  ok "script name with expansion suffix is not rewritten in serial fallback"
else
  bad "script name with expansion suffix is not rewritten in serial fallback" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi

# 18. Unquoted escaped delimiter (`\;`) is not treated as a command boundary in serial fallback
export TEST_LOG="$TMP/log18"
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" 'echo foo\; npm run test:unit && npm run test:unit' 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -q '^foo; npm run test:unit$' <<<"$out" \
  && [ "$(cat "$TEST_LOG")" = "$(printf '%s\n' start:unit_tests end:unit_tests)" ]; then
  ok "escaped semicolon does not trigger premature unit_tests substitution in serial fallback"
else
  bad "escaped semicolon does not trigger premature unit_tests substitution in serial fallback" "rc=$rc log=$(cat "$TEST_LOG") out=$out"
fi

# 19. Adjacent output redirection (`>file`) is a valid token boundary in serial fallback
export TEST_LOG="$TMP/log19"
: > "$TEST_LOG"
rc=0
out="$(PATH="$TMP/bin:$PATH" bash "$RVP" "npm run test:unit>$TMP/redir.out" 2>&1)" || rc=$?
if [ "$rc" = 0 ] && grep -q '^ok:unit_tests' "$TMP/redir.out" 2>/dev/null \
  && [ "$(cat "$TEST_LOG")" = "$(printf '%s\n' start:unit_tests end:unit_tests)" ]; then
  ok "adjacent redirection is a valid token boundary in serial fallback"
else
  bad "adjacent redirection is a valid token boundary in serial fallback" "rc=$rc redir=$(cat "$TMP/redir.out" 2>/dev/null || true) log=$(cat "$TEST_LOG") out=$out"
fi

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
