#!/usr/bin/env bash
# What: discover every *.test.sh suite in the repo and run all of them or, when QK_STAGED_FILES is
#       set, only the suites its staged paths select (full set on shared, unmapped or unusable lists).
# Why:  quality-kit gates the fleet; its own tests must be discovered, not
#       hand-enumerated, so new suites are automatically included and an empty
#       glob fails closed instead of silently passing.
set -euo pipefail

# `CDPATH=` on the cd itself: with CDPATH exported and a RELATIVE argument, bash's
# `cd` PRINTS the directory it resolved to, and the command substitution swallows
# that line too — ROOT comes out as the path twice over and the `cd "$ROOT"` below
# then fails on a path that does not exist. Measured: with CDPATH set,
# `ROOT="$(cd bin/.. && pwd)"` yields "<path>\n<path>". A stamped repo's CI invokes
# this as `bash .quality-kit-src/bin/selftest.sh` — relative — so the trigger is one
# exported variable away in an environment the kit does not own.
# `validate` is the kit's single self-gate command: it requires the pinned oxlint
# toolchain and refuses loudly (non-zero, naming the missing toolchain) when it
# is absent, instead of running the integration suites as silent skips. The five
# suites below — ts/oxlint-clean, ts/oxfmt-clean, ts/oxlint-overrides,
# ts/kit-checkout-ignored, ts/unmatched-pattern — each exit 0 printing SKIP when OXLINT_BIN/OXFMT_BIN
# are unset, so without this guard a missing toolchain reads as a green run.
# KIT_SELFTEST_NO_TOOLCHAIN=1 opts OUT explicitly (the stamped consumer `Kit
# self-test` step sets it: that step runs before install on purpose and can never
# have a toolchain). Opt-out is a NAMED var, never mere absence — absence-is-skip
# is the hole this guard closes (#40), and the opt-out keeps working when set to
# any non-empty value so callers need not agree on a spelling.
if [ -z "${KIT_SELFTEST_NO_TOOLCHAIN:-}" ]; then
  missing=()
  [ -n "${OXLINT_BIN:-}" ] || missing+=("OXLINT_BIN")
  [ -n "${OXFMT_BIN:-}" ] || missing+=("OXFMT_BIN")
  # #72: VITEST_BIN joins the pair ahead of its consumer (#72's real-vitest cross-check suite,
  # not landed yet): required now so that suite can never read as a silent skip — the #40 hole.
  [ -n "${VITEST_BIN:-}" ] || missing+=("VITEST_BIN")
  if [ "${#missing[@]}" -gt 0 ]; then
    echo "selftest: refusing — missing required toolchain: ${missing[*]} (install it exactly as .github/workflows/tests.yml does: npm ci in ci/oxlint-toolchain, then export OXLINT_BIN/OXFMT_BIN/VITEST_BIN)" >&2
    exit 1
  fi
fi

ROOT="$(CDPATH= cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# Staged-path scoping (#152): the pre-commit hook passes the commit's staged paths as a
# NUL-separated list in the file QK_STAGED_FILES names (hooks/git-pre-commit). Read HERE, before
# the scrub below strips QK_STAGED_FILES from every suite's env. Unset (CI, plain `make validate`)
# means the full set with no selection line. Set but missing, unreadable or empty falls back to the
# full set — an unusable list must never become a run of zero suites.
scoped=0
full_reason=""
staged=()
if [ -n "${QK_STAGED_FILES+set}" ]; then
  scoped=1
  if [ -f "$QK_STAGED_FILES" ] && [ -r "$QK_STAGED_FILES" ]; then
    while IFS= read -r -d '' p || [ -n "$p" ]; do
      [ -z "$p" ] || staged+=("$p")
    done <"$QK_STAGED_FILES"
    [ "${#staged[@]}" -gt 0 ] || full_reason="the staged list is empty"
    # The hook's list is ACMR only: a deleted path (or a rename's source) is absent from it, so a
    # commit that removes a covered file would scope away the suites that copy it. Ask git directly.
    if [ -z "$full_reason" ] && [ -n "$(git diff --cached --name-only --no-renames --diff-filter=D 2>/dev/null | head -n 1)" ]; then
      full_reason="the commit stages a deletion or rename"
    fi
  else
    full_reason="the staged list '$QK_STAGED_FILES' is missing or unreadable"
  fi
fi

# Suites build their own fixture repos and hooks; they must never inherit the CALLER's gate knobs
# or git context (#63). The factory commit path runs this runner from inside a pre-commit hook,
# under an env exporting CODEX_HOOK_REQUIRE_GATE=1: every fixture hook read REQUIRE_GATE=1 and
# blocked, and an inherited GIT_INDEX_FILE pointed fixture repos at the OUTER index. Scrubbed once
# here, the one entry point every suite runs through, rather than per suite. QK_TEST_* are the
# suites' own knobs (e.g. QK_TEST_UTF8_LOCALE) and are deliberately kept.
# awk, not grep: the substitution inherits errexit+pipefail, so a no-match grep (a plain git hook,
# no gate knob set) would end it before `git rev-parse` ran and leak exactly the git context.
while IFS= read -r v; do
  unset "$v"
done < <(compgen -e | awk '/^(REVIEW_HOOK_|CODEX_HOOK_|QK_)/ && !/^QK_TEST_/'; git rev-parse --local-env-vars)

# `bin/selftest.test.sh` is deliberately NOT excluded. Excluding it looks like recursion avoidance
# and is not: that suite copies this runner into throwaway roots and runs it THERE, against its own
# fixtures, so nothing re-enters this tree. What the exclusion actually bought was a runner whose
# own tests CI never ran — free to regress unnoticed, in the one file that decides whether every
# other suite gets executed at all.
#
# find writes to a FILE and its status is checked, rather than being piped straight into the read
# loop. In `done < <(find …)` the exit status belongs to the process substitution and is discarded,
# so an unreadable directory or an I/O error mid-traversal would yield a SHORT list that then ran
# and passed — the silent partial run, which is the same failure as the empty glob this guards
# against, only harder to notice because something did execute.
found="$(mktemp)"
trap 'rm -f "$found"' EXIT
find . -name '*.test.sh' \
  -not -path './.git/*' \
  -not -path '*/node_modules/*' \
  -print0 >"$found" || {
    echo "selftest: discovery failed — the suite list is incomplete, refusing to report on it" >&2
    exit 1
  }

suites=()
while IFS= read -r -d '' suite; do
  suites+=("$suite")
done < <(sort -z <"$found")

if [ "${#suites[@]}" -eq 0 ]; then
  echo "selftest: no *.test.sh suites discovered" >&2
  exit 1
fi

# A suite is selected when it is staged itself or its text names a staged path's basename. A staged
# shared file (the runner, its gate wiring, the toolchain pins) or any staged path that selects no
# suite forces the full set: an unmapped change is exactly where a scoped run would miss something.
# ponytail: shared files are a hard-coded list and the mapping is a basename substring match; move
# both to a manifest if suites start covering files they never name.
if [ "$scoped" -eq 1 ] && [ -z "$full_reason" ]; then
  texts=()
  for i in "${!suites[@]}"; do
    texts[i]="$(<"${suites[i]}")"
  done
  keep=()
  for p in "${staged[@]}"; do
    case "$p" in
      bin/selftest.sh | Makefile | .quality-kit.json | .github/workflows/tests.yml | ts/pins.json \
        | ci/oxlint-toolchain/* | ci/install-go-tools.sh | bin/lib* | ts/oxlint.config.*.ts | ts/package-scripts.*.json)
        full_reason="shared file $p is staged"
        break
        ;;
    esac
    hit=0
    for i in "${!suites[@]}"; do
      if [ "${suites[i]}" = "./$p" ] || [[ "${texts[i]}" == *"${p##*/}"* ]]; then
        keep[i]=1
        hit=1
      fi
    done
    if [ "$hit" -eq 0 ]; then
      full_reason="staged path $p selects no suite"
      break
    fi
  done
fi
if [ "$scoped" -eq 1 ]; then
  if [ -n "$full_reason" ]; then
    echo "selftest: full run — $full_reason"
  else
    selected=()
    for i in "${!suites[@]}"; do
      [ -z "${keep[i]:-}" ] || selected+=("${suites[i]}")
    done
    echo "selftest: scoped to ${#selected[@]} of ${#suites[@]} suite(s) by staged paths"
    suites=("${selected[@]}")
  fi
fi

# Suites run a few at a time. Each lane walks the same list and claims a suite by creating its .claim
# file with noclobber, which only one lane can win, so no `wait -n` is needed (macOS bash 3.2 has
# none). KIT_SELFTEST_JOBS sets the number of lanes; 1 runs the suites one after another.
jobs="${KIT_SELFTEST_JOBS:-}"
if [ -z "$jobs" ]; then
  jobs="$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)"
  [ "$jobs" -le 4 ] || jobs=4
fi
case "$jobs" in
  0* | *[!0-9]*)
    echo "selftest: KIT_SELFTEST_JOBS must be a positive whole number, got '$jobs'" >&2
    exit 1
    ;;
esac

# golangci-lint refuses to run beside another one (#211: one lock, $TMPDIR/golangci-lint.lock). Every
# suite gets a TMPDIR of its own, so a run elsewhere on the machine cannot fail one here. A suite that
# runs the real binary says so with a line that is exactly $EXCLUSIVE, and all of those belong to lane
# 1: a linter uses every CPU, so one at a time. In any other suite's TMPDIR the lock cannot be taken,
# so there the binary always exits 3. A suite that lacks the line fails on that unless it accepts any
# lint failure: a case that expects one must check the finding, not only the status.
EXCLUSIVE='# selftest-lane: golangci-lint'
work="$(mktemp -d)"
trap 'rm -f "$found"; rm -r "$work" 2>/dev/null </dev/null || true' EXIT
for i in "${!suites[@]}"; do
  if grep -qxF -- "$EXCLUSIVE" "${suites[i]}"; then : >"$work/$i.exclusive"; fi
done

# Claim suites in Longest Processing Time (LPT) order when running multiple lanes, while keeping
# `suites` sorted alphabetically so reporting order is unchanged. Exclusive suites start first on
# lane 1, and larger suites (byte size is a zero-maintenance proxy for runtime) fill the other
# lanes immediately so slow suites do not stall at the end of a run.
claim_order=()
if [ "$jobs" -eq 1 ]; then
  for i in "${!suites[@]}"; do claim_order+=("$i"); done
else
  while IFS= read -r idx; do
    [ -z "$idx" ] || claim_order+=("$idx")
  done < <(
    for i in "${!suites[@]}"; do
      excl=0
      [ ! -e "$work/$i.exclusive" ] || excl=1
      sz="$(wc -c < "${suites[i]}" | tr -d '[:space:]')"
      printf '%d\t%d\t%d\n' "$excl" "$sz" "$i"
    done | sort -t$'\t' -k1,1nr -k2,2nr -k3,3n | cut -f3
  )
  # Fail closed to alphabetical order if size/sort failed or dropped any discovered suite.
  if [ "${#claim_order[@]}" -ne "${#suites[@]}" ]; then
    claim_order=()
    for i in "${!suites[@]}"; do claim_order+=("$i"); done
  fi
fi
run_suite() { # run_suite <index> — its whole output in $work/<index>.out, then its status in .rc
  local suite="${suites[$1]}" rc=0
  mkdir "$work/$1.tmp"
  [ -e "$work/$1.exclusive" ] || mkdir "$work/$1.tmp/golangci-lint.lock"
  # The reset: a lane is a background job, where bash ignores SIGINT and SIGQUIT, and bash 5.3 hands
  # that on to the suite, whose own programs could then not be interrupted.
  (trap - INT QUIT; TMPDIR="$work/$1.tmp" exec bash "$suite") >"$work/$1.out" 2>&1 </dev/null || rc=$?
  if [ "$rc" -ne 0 ] && [ ! -e "$work/$1.exclusive" ] && grep -q 'parallel golangci-lint is running' "$work/$1.out"; then
    echo "selftest: ${suite#./} runs the real golangci-lint without the line '$EXCLUSIVE'" >>"$work/$1.out"
  fi
  # Renamed into place: the reader below must never see a status that is still empty.
  echo "$rc" >"$work/$1.rc.new"
  mv "$work/$1.rc.new" "$work/$1.rc"
}
lane() { # lane <number> — prints the index of each suite it has finished
  local i
  for i in ${claim_order[@]+"${claim_order[@]}"}; do
    if [ -e "$work/$i.exclusive" ] && [ "$1" -ne 1 ]; then continue; fi
    # noclobber, not mkdir: uutils' mkdir (Ubuntu 26.04) can succeed for two lanes at once.
    (set -C; : >"$work/$i.claim") 2>/dev/null || continue
    run_suite "$i"
    echo "$i"
  done
}

# COUNTED, not flagged. `fail=1` made the summary say "1 failed" whether one suite failed or nine
# — and that line is the one a reader scans to size the damage before opening the log.
failed=0
passed_cases=0
failed_cases=0
report() { # report <index> — the suite's output, whole; no recorded status is a failure
  local rc="" case_count
  echo "=== ${suites[$1]#./} ==="
  if [ -f "$work/$1.out" ]; then
    cat "$work/$1.out"
    case_count="$(grep -c '^PASS ' "$work/$1.out" || true)"
    passed_cases=$((passed_cases + case_count))
    case_count="$(grep -c '^FAIL ' "$work/$1.out" || true)"
    failed_cases=$((failed_cases + case_count))
  fi
  if [ -f "$work/$1.rc" ]; then rc="$(<"$work/$1.rc")"; else echo "selftest: ${suites[$1]#./} never reported a result"; fi
  [ "$rc" = 0 ] || failed=$((failed + 1))
}
# Reported in list order, each suite as soon as it and all before it are done. The read ends when
# every lane has gone; a suite without a status by then is reported as failed.
next=0
while read -r _; do
  while [ "$next" -lt "${#suites[@]}" ] && [ -f "$work/$next.rc" ]; do
    report "$next"
    next=$((next + 1))
  done
done < <(
  for ((n = 1; n <= jobs; n++)); do lane "$n" & done
  wait
)
while [ "$next" -lt "${#suites[@]}" ]; do
  report "$next"
  next=$((next + 1))
done

echo "selftest: ${#suites[@]} suite(s) ran, $failed failed"
echo "selftest: $passed_cases case(s) passed, $failed_cases failed in ${#suites[@]} suite(s)"
# The exit status is a boolean, so the count is clamped rather than returned: `exit 256` wraps to
# 0 and would report a catastrophic run as success.
[ "$failed" -eq 0 ] || exit 1
