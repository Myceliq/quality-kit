#!/usr/bin/env bash
# What: run a standard `&&`-chained `validate` script's independent stages in parallel.
# Where: quality-kit/bin; called by the stamped TS quality.yml templates on pull_request and
#        merge_group runs with the caller's `unit_tests` bash function exported.
# Why:  running format:check, lint, typecheck, test:unit, validate:repo and build serially leaves
#       most of CI's wall-clock waiting on one stage at a time. Only the known independent kit
#       stages (format:check, lint, typecheck, test:unit, validate:repo, build) are parallelized,
#       with each stage launched without eval in its own process group:
#         - static checks (format:check, lint, typecheck) and non-build stages (test:unit,
#           validate:repo) start together immediately;
#         - `build` starts only after every static check passes (avoiding any race on .next/types/
#           against tsc/oxlint and skipping a slow build when static checks already failed).
#       Any unknown or non-standard validate string falls back to serial eval unchanged.
set -euo pipefail

[ "$#" -eq 1 ] || { echo "usage: run-validate-parallel.sh <validate-cmd>" >&2; exit 64; }
validate_cmd="$1"

declare -F unit_tests >/dev/null 2>&1 || {
  echo "run-validate-parallel: unit_tests function must be exported by the caller" >&2
  exit 64
}

serial_fallback() {
  local replaced
  echo "validate-parallel: $1 — running serially"
  # Replace the complete `<npm|pnpm> run test:unit` token so `pnpm run test:unit` never becomes `punit_tests`.
  if ! replaced="$(python3 -I - "$validate_cmd" <<'PY'
import re, sys
cmd = sys.argv[1]
tok = re.compile(r"(?:npm|pnpm) run test:unit(?![A-Za-z0-9_.:/-])")
i, n, quote, esc, at_cmd = 0, len(cmd), "", False, True
out = cmd
while i < n:
    c = cmd[i]
    if quote == "'":
        if c == "'":
            quote = ""
        i += 1
    elif quote == '"':
        if esc:
            esc = False
        elif c == "\\":
            esc = True
        elif c == '"':
            quote = ""
        i += 1
    elif c == "#":
        j = cmd.find("\n", i)
        if j == -1:
            break
        i = j + 1
        at_cmd = True
    elif c in ("'", '"'):
        quote = c
        at_cmd = False
        i += 1
    elif c in " \t":
        i += 1
    elif c in ";|\n({":
        at_cmd = True
        i += 1
    elif c == "&":
        if i + 1 < n and cmd[i + 1] == "&":
            i += 2
        else:
            i += 1
        at_cmd = True
    elif at_cmd:
        m = tok.match(cmd, i)
        if m:
            out = cmd[:i] + "unit_tests" + cmd[m.end():]
            break
        at_cmd = False
        i += 1
    else:
        i += 1
if not out.strip():
    sys.exit(1)
print(out)
PY
)"; then
    echo "validate-parallel: failed to prepare serial fallback command" >&2
    exit 1
  fi
  if [ -z "${replaced//[[:space:]]/}" ]; then
    echo "validate-parallel: empty serial fallback command" >&2
    exit 1
  fi
  # exec outside any OR-list preserves GitHub Actions' bash -eo pipefail and the exact exit status.
  exec bash -eo pipefail -c -- "$replaced"
}

if [ "${QK_VALIDATE_PARALLEL:-1}" = "0" ]; then
  serial_fallback "QK_VALIDATE_PARALLEL=0"
fi

# -I: caller runs inside the untrusted change's checkout directory.
parse_ok=1
parsed="$(python3 -I - "$validate_cmd" <<'PY'
import re, sys

cmd = sys.argv[1]
if "\n" in cmd or "\r" in cmd:
    sys.exit(1)
parts = cmd.split(" && ")
if len(parts) < 2:
    sys.exit(1)

ALLOWED = {"format:check", "lint", "typecheck", "test:unit", "validate:repo", "build"}
pat = re.compile(r"^(npm|pnpm) run ([A-Za-z0-9:._-]+)( --if-present)?$")
seen = set()
unit_count = 0
rows = []
for part in parts:
    m = pat.fullmatch(part)
    if not m:
        sys.exit(1)
    mgr, script, if_present = m.group(1), m.group(2), (m.group(3) or "").strip()
    if script not in ALLOWED or script in seen:
        sys.exit(1)
    seen.add(script)
    is_unit = 1 if script == "test:unit" else 0
    if is_unit:
        if if_present:
            sys.exit(1)
        unit_count += 1
    rows.append(f"{mgr}\t{script}\t{if_present or '-'}\t{is_unit}")

if unit_count != 1:
    sys.exit(1)
# `build` must be last so parallelizing never runs a later stage before a build it depends on.
names = [r.split("\t")[1] for r in rows]
if "build" in names and names[-1] != "build":
    sys.exit(1)
print("\n".join(rows))
PY
)" || parse_ok=0
if [ "$parse_ok" = 0 ]; then
  serial_fallback "non-standard validate command"
fi

work="$(mktemp -d)"
pids=()
pgids=()
runner_prefix=(setsid bash)
if ! command -v setsid >/dev/null 2>&1; then
  # macOS lacks the setsid CLI; python3 is already required above, so use os.setsid() for a real PGID.
  runner_prefix=(python3 -I -c 'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' bash)
fi

stop_group() { # stop_group <pid> <sig>
  local p="$1" sig="$2"
  case "$p" in
    "" | 0 | 1 | *[!0-9]*) return 0 ;;
  esac
  kill "-$sig" -- "-$p" 2>/dev/null || kill "-$sig" "$p" 2>/dev/null || true
}

cleanup() {
  local p
  for p in "${pgids[@]:-}"; do
    stop_group "$p" TERM
  done
  rm -rf "$work"
}
on_signal() {
  local p i
  for p in "${pgids[@]:-}"; do
    stop_group "$p" TERM
  done
  for i in 1 2 3 4 5 6 7 8 9 10; do
    alive=0
    for p in "${pgids[@]:-}"; do
      case "$p" in "" | 0 | 1 | *[!0-9]*) continue ;; esac
      { kill -0 -- "-$p" 2>/dev/null || kill -0 "$p" 2>/dev/null; } && alive=1
    done
    [ "$alive" = 0 ] && break
    sleep 0.2
  done
  for p in "${pgids[@]:-}"; do
    stop_group "$p" KILL
  done
  wait 2>/dev/null || true
  rm -rf "$work"
  exit 143
}
trap cleanup EXIT
trap on_signal INT TERM HUP

mgrs=()
scripts=()
if_presents=()
is_units=()
kinds=() # pre | build | other
while IFS=$'\t' read -r mgr script if_present is_unit; do
  [ "$if_present" = "-" ] && if_present=""
  mgrs+=("$mgr")
  scripts+=("$script")
  if_presents+=("$if_present")
  is_units+=("$is_unit")
  case "$script" in
    format:check | lint | typecheck) kinds+=(pre) ;;
    build) kinds+=(build) ;;
    *) kinds+=(other) ;;
  esac
done <<<"$parsed"

stage_label() {
  if [ "${is_units[$1]}" = 1 ]; then
    printf '%s' "unit_tests"
  elif [ -n "${if_presents[$1]}" ]; then
    printf '%s run %s %s' "${mgrs[$1]}" "${scripts[$1]}" "${if_presents[$1]}"
  else
    printf '%s run %s' "${mgrs[$1]}" "${scripts[$1]}"
  fi
}

launch_stage() {
  local idx="$1"
  local log="$work/$idx.log"
  local secfile="$work/$idx.sec"
  # Launch each stage in its own session so cancellation terminates all child processes too.
  "${runner_prefix[@]}" -c '
    is_unit="$1"; mgr="$2"; script="$3"; if_present="$4"
    log="$5"; secfile="$6"
    start_s=$SECONDS
    rc=0
    if [ "$is_unit" = 1 ]; then
      set +euo pipefail
      (set -eo pipefail; unit_tests) >"$log" 2>&1 </dev/null
      rc=$?
    else
      argv=("$mgr" run "$script")
      [ -z "$if_present" ] || argv+=("$if_present")
      set +euo pipefail
      "${argv[@]}" >"$log" 2>&1 </dev/null
      rc=$?
    fi
    echo "$((SECONDS - start_s))" >"$secfile"
    exit "$rc"
  ' _ "${is_units[$idx]}" "${mgrs[$idx]}" "${scripts[$idx]}" "${if_presents[$idx]}" \
      "$log" "$secfile" </dev/null >/dev/null 2>&1 &
  pids[idx]=$!
  pgids[idx]=${pids[$idx]}
}

reap_stage() { # reap_stage <idx>: wait for leader, retain pgid only while descendants remain live
  local idx="$1" wrc=0 pg="${pgids[$1]:-}"
  wait "${pids[$idx]}" 2>/dev/null || wrc=$?
  pids[idx]=""
  if [ -n "$pg" ] && ! kill -0 -- "-$pg" 2>/dev/null; then
    pgids[idx]=""
  fi
  wait_rcs[idx]="$wrc"
}

pre_indices=()
other_indices=()
build_indices=()
for i in "${!scripts[@]}"; do
  case "${kinds[$i]}" in
    pre) pre_indices+=("$i") ;;
    build) build_indices+=("$i") ;;
    *) other_indices+=("$i") ;;
  esac
done

# Start static checks and independent stages (test:unit and validate:repo) together.
for i in "${pre_indices[@]}" "${other_indices[@]}"; do
  launch_stage "$i"
done

# Gate build on static checks using wait's exit status (never a writable .rc file).
wait_rcs=()
pre_failed=0
for i in "${pre_indices[@]}"; do
  reap_stage "$i"
  if [ "${wait_rcs[$i]}" -ne 0 ]; then
    pre_failed=1
  fi
done

skipped=()
for i in "${build_indices[@]}"; do
  if [ "$pre_failed" = 0 ]; then
    launch_stage "$i"
  else
    skipped[i]=1
  fi
done

# Wait for every launched stage to finish so logs are complete and never interleaved.
for i in "${!scripts[@]}"; do
  if [ -n "${pids[$i]:-}" ]; then
    reap_stage "$i"
  fi
done

failed=0
ran=0
skip_count=0
for i in "${!scripts[@]}"; do
  label="$(stage_label "$i")"
  if [ "${skipped[$i]:-0}" = 1 ]; then
    skip_count=$((skip_count + 1))
    echo "=== $label (skipped: static check failed) ==="
    continue
  fi
  ran=$((ran + 1))
  dur="$(cat "$work/$i.sec" 2>/dev/null || echo '?')"
  rc="${wait_rcs[$i]:-missing}"
  echo "=== $label (exit $rc, ${dur}s) ==="
  [ -f "$work/$i.log" ] && cat "$work/$i.log"
  if [ "$rc" != "0" ]; then
    failed=$((failed + 1))
  fi
done

echo "validate-parallel: $ran stage(s) ran, $failed failed, $skip_count skipped"
[ "$failed" -eq 0 ] || exit 1
