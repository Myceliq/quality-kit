#!/usr/bin/env bash
# What: tests for the turn-end gate's per-tree skip and project lock (hooks/stop-validate.sh).
# Where: quality-kit/hooks. Why: an unchanged GREEN tree must not re-run the full validate:fast on every
# turn (a red tree is re-validated), and sessions sharing one project must never run two validates at once.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
SV="$DIR/stop-validate.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
T="$(mktemp -d)"; trap 'touch "$T/release"; rm -rf "$T"' EXIT
export RELEASE="$T/release"

RED='echo ran >> "$$WITNESS"; exit 1'
GREEN='echo ran >> "$$WITNESS"; exit 0'
mk() { # $1=dir $2=validate-fast recipe → committed fixture repo with the hook installed at .quality/
  mkdir -p "$1/.quality"
  cp "$SV" "$1/.quality/stop-validate.sh"
  printf '{"runner":"make"}' > "$1/.quality-kit.json"
  printf 'validate-fast:\n\t@%s\n' "$2" > "$1/Makefile"
  git -C "$1" init -q
  git -C "$1" config core.hooksPath /dev/null
  git -C "$1" add -A
  git -C "$1" -c user.name=t -c user.email=t@t commit -q -m fixture
}
hook() { # $1=dir to run the hook from, $2=payload → rc, err (stderr only)
  set +e; err=$( (cd "$1" && printf '%s' "$2" | bash .quality/stop-validate.sh) 2>&1 >/dev/null ); rc=$?; set -e
}
lines() { if [ -f "$1" ]; then wc -l < "$1" | tr -d ' '; else echo 0; fi; }

# --- A red run records no fingerprint (kit#160): an unchanged red tree is re-validated and blocks
# again. The green arm below differs only in the recipe's exit status and is skipped. ---
export WITNESS="$T/w1"
mk "$T/r1" "$RED"; printf 'x' > "$T/r1/code.ts"
hook "$T/r1" '{}'
[ "$rc" = 2 ] && echo "$err" | grep -q 'validate:fast FAILED' && [ "$(lines "$WITNESS")" = 1 ] \
  && ok "first run on a dirty red tree blocks" || bad "first run on a dirty red tree blocks" "rc=$rc lines=$(lines "$WITNESS") err=$err"
hook "$T/r1" '{}'
[ "$rc" = 2 ] && echo "$err" | grep -q 'validate:fast FAILED' && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "unchanged red tree is re-validated and blocks again" || bad "unchanged red tree is re-validated and blocks again" "rc=$rc lines=$(lines "$WITNESS") err=$err"

# --- A red run writes no fingerprint record ---
[ ! -e "$(git -C "$T/r1" rev-parse --absolute-git-dir)/quality-kit-stop-fingerprint" ] \
  && ok "a red run writes no fingerprint record" || bad "a red run writes no fingerprint record" "record exists"

# --- A released red round does not silence the next turn ---
export WITNESS="$T/w8"
mk "$T/r8" "$RED"; printf 'x' > "$T/r8/code.ts"
hook "$T/r8" '{"stop_hook_active":true}'; rc1=$rc; err1=$err; l1=$(lines "$WITNESS")
hook "$T/r8" '{}'
[ "$rc1" = 0 ] && [ "$err1" = '[quality-kit] validate:fast still red after a blocked round — releasing stop; pre-commit and CI will gate.' ] \
  && [ "$l1" = 1 ] && [ "$rc" = 2 ] && echo "$err" | grep -q 'validate:fast FAILED' && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "a released red round does not silence the next turn" \
  || bad "a released red round does not silence the next turn" "rc1=$rc1 l1=$l1 err1=$err1 rc=$rc lines=$(lines "$WITNESS") err=$err"

# --- An unchanged tree after a green run is skipped ---
export WITNESS="$T/w2"
mk "$T/r2" "$GREEN"; printf 'x' > "$T/r2/code.ts"
hook "$T/r2" '{}'; rc1=$rc
hook "$T/r2" '{}'
[ "$rc1" = 0 ] && [ "$rc" = 0 ] && [ "$(lines "$WITNESS")" = 1 ] \
  && ok "unchanged tree after a green run is skipped" || bad "unchanged tree after a green run is skipped" "rc1=$rc1 rc=$rc lines=$(lines "$WITNESS")"

# --- The recorded fingerprint never shows in the working tree, after the skipped run ---
st=$(git -C "$T/r2" status --porcelain --untracked-files=all)
[ "$st" = '?? code.ts' ] && ok "fingerprint is not in the working tree" || bad "fingerprint is not in the working tree" "status=$st"

# --- A green fingerprint lives in the git dir, never in the working tree ---
export WITNESS="$T/w9"
mk "$T/r9" "$GREEN"; printf 'x' > "$T/r9/code.ts"
hook "$T/r9" '{}'
st=$(git -C "$T/r9" status --porcelain --untracked-files=all)
[ "$rc" = 0 ] && [ -f "$(git -C "$T/r9" rev-parse --absolute-git-dir)/quality-kit-stop-fingerprint" ] && [ "$st" = '?? code.ts' ] \
  && ok "green fingerprint is in the git dir, not the working tree" \
  || bad "green fingerprint is in the git dir, not the working tree" "rc=$rc status=$st"

# --- Re-editing an already-dirty file re-runs the gate ---
export WITNESS="$T/w3"
mk "$T/r3" "$GREEN"; printf 'x' > "$T/r3/code.ts"
hook "$T/r3" '{}'
printf 'y' >> "$T/r3/code.ts"
hook "$T/r3" '{}'
[ "$rc" = 0 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "re-editing a dirty file re-runs the gate" || bad "re-editing a dirty file re-runs the gate" "rc=$rc lines=$(lines "$WITNESS")"

# --- A new commit re-runs the gate ---
export WITNESS="$T/w4"
mk "$T/r4" "$GREEN"; printf 'x' > "$T/r4/code.ts"
hook "$T/r4" '{}'
printf 'o' > "$T/r4/other.ts"
git -C "$T/r4" add other.ts && git -C "$T/r4" -c user.name=t -c user.email=t@t commit -q -m other
hook "$T/r4" '{}'
[ "$rc" = 0 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "a new commit re-runs the gate" || bad "a new commit re-runs the gate" "rc=$rc lines=$(lines "$WITNESS")"

# --- The fingerprint is kept per working tree ---
export WITNESS="$T/w5"
mk "$T/r5" "$GREEN"; printf 'x' > "$T/r5/code.ts"
hook "$T/r5" '{}'
git -C "$T/r5" worktree add -q --detach "$T/r5-linked"
printf 'x' > "$T/r5-linked/code.ts"
hook "$T/r5" "{\"cwd\":\"$T/r5-linked\"}"
[ "$rc" = 0 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "fingerprint is kept per working tree" || bad "fingerprint is kept per working tree" "rc=$rc lines=$(lines "$WITNESS")"

# --- A failing git status still validates on every run ---
export WITNESS="$T/w6"
mk "$T/r6" "$GREEN"; printf 'x' > "$T/r6/code.ts"
mkdir -p "$T/gitshim"
cat > "$T/gitshim/git" <<EOF
#!/usr/bin/env bash
[ "\$1" = status ] && exit 1
exec "$(command -v git)" "\$@"
EOF
chmod +x "$T/gitshim/git"
set +e
(cd "$T/r6" && echo '{}' | PATH="$T/gitshim:$PATH" bash .quality/stop-validate.sh 2>/dev/null); rc1=$?
(cd "$T/r6" && echo '{}' | PATH="$T/gitshim:$PATH" bash .quality/stop-validate.sh 2>/dev/null); rc=$?
set -e
[ "$rc1" = 0 ] && [ "$rc" = 0 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "failing git status validates on every run" || bad "failing git status validates on every run" "rc1=$rc1 rc=$rc lines=$(lines "$WITNESS")"

# --- Clean tree, npm runner: no runner, linter or test process starts ---
mkdir -p "$T/c/.quality" "$T/cbin"
cp "$SV" "$T/c/.quality/stop-validate.sh"
printf '{"runner":"npm"}' > "$T/c/.quality-kit.json"
git -C "$T/c" init -q && git -C "$T/c" config core.hooksPath /dev/null
git -C "$T/c" add -A && git -C "$T/c" -c user.name=t -c user.email=t@t commit -q -m fixture
for tool in npm make oxlint tsgolint vitest; do
  printf '#!/usr/bin/env bash\necho %s >> "%s"\n' "$tool" "$T/clean-log" > "$T/cbin/$tool"
  chmod +x "$T/cbin/$tool"
done
set +e; (cd "$T/c" && echo '{}' | PATH="$T/cbin:$PATH" bash .quality/stop-validate.sh); rc=$?; set -e
[ "$rc" = 0 ] && [ ! -s "$T/clean-log" ] \
  && ok "clean tree starts no runner, linter or test process" \
  || bad "clean tree starts no runner, linter or test process" "rc=$rc log=$(cat "$T/clean-log" 2>/dev/null)"

# --- A second hook in the same project never validates alongside the first (kit#172) ---
# The holder (A) validates until $RELEASE exists. While it holds the lock, B is never validated in
# parallel: a wait that runs out BLOCKS the turn (exit 2), never exits 0 unvalidated, with the
# usual one-round stop_hook_active release; a lock freed within the wait is taken and B validates.
mk "$T/A" 'touch started; i=0; while [ ! -e "$$RELEASE" ] && [ $$i -lt 300 ]; do sleep 0.1; i=$$((i+1)); done; exit 0'
git -C "$T/A" worktree add -q --detach "$T/B"
printf 'x' > "$T/A/code.ts"; printf 'x' > "$T/B/code.ts"
(cd "$T/A" && echo '{}' | bash .quality/stop-validate.sh >/dev/null 2>&1) & apid=$!
for _ in $(seq 300); do [ -e "$T/A/started" ] && break; sleep 0.1; done
QK_STOP_LOCK_WAIT=1 hook "$T/B" "{\"cwd\":\"$T/B\"}"
released=$([ -e "$RELEASE" ] && echo yes || echo no)
[ "$rc" = 2 ] && [ "$released" = no ] && [ ! -e "$T/B/started" ] \
  && [ "$err" = "[quality-kit] another validate:fast held this project's lock for 1s — this tree was NOT validated. Run validate:fast yourself before ending the turn." ] \
  && ok "a busy lock past the wait blocks the turn unvalidated" \
  || bad "a busy lock past the wait blocks the turn unvalidated" "rc=$rc released=$released err=$err"
QK_STOP_LOCK_WAIT=1 hook "$T/B" "{\"cwd\":\"$T/B\",\"stop_hook_active\":true}"
[ "$rc" = 0 ] && [ ! -e "$T/B/started" ] \
  && [ "$err" = "[quality-kit] another validate:fast held this project's lock for 1s again after a blocked round — releasing stop unvalidated; pre-commit and CI will gate." ] \
  && ok "a busy lock after a blocked round releases the stop" \
  || bad "a busy lock after a blocked round releases the stop" "rc=$rc err=$err"
# The lock wait is cut to what is left of the shared budget, whatever QK_STOP_LOCK_WAIT says.
t0=$(date +%s)
QK_STOP_BUDGET=3 QK_STOP_LOCK_WAIT=60 hook "$T/B" "{\"cwd\":\"$T/B\"}"
took=$(( $(date +%s) - t0 ))
# Hook start-up counts against the budget, so the wait it reports is 0-3s, never QK_STOP_LOCK_WAIT.
[ "$rc" = 2 ] && [ "$took" -le 6 ] && [ ! -e "$T/B/started" ] \
  && [[ "$err" == "[quality-kit] another validate:fast held this project's lock for "[0-3]"s — this tree was NOT validated. Run validate:fast yourself before ending the turn." ]] \
  && ok "the lock wait never outlasts the turn-end budget" \
  || bad "the lock wait never outlasts the turn-end budget" "rc=$rc took=${took}s err=$err"
set +e
(cd "$T/B" && printf '%s' "{\"cwd\":\"$T/B\"}" | QK_STOP_LOCK_WAIT=25 bash .quality/stop-validate.sh >/dev/null 2>&1) & bpid=$!
set -e
sleep 1
[ ! -e "$T/B/started" ] && ok "a waiting hook does not validate while the lock is held" \
  || bad "a waiting hook does not validate while the lock is held" "B started before release"
touch "$RELEASE"
set +e; wait "$apid"; arc=$?; wait "$bpid"; brc=$?; set -e
[ "$arc" = 0 ] && ok "the holding hook exits 0 after release" || bad "the holding hook exits 0 after release" "rc=$arc"
[ "$brc" = 0 ] && [ -e "$T/B/started" ] \
  && ok "a lock freed within the wait is taken and the tree validates" \
  || bad "a lock freed within the wait is taken and the tree validates" "rc=$brc"

# --- A validate:fast slower than the budget blocks the turn and is killed (kit#172) ---
# Without the shared deadline the runtime kills the hook at 120s and the turn ends unvalidated.
export WITNESS="$T/w10"
# The background child ignores TERM, so only the group-wide KILL stops it writing "late".
mk "$T/r10" '( trap "" TERM; sleep 8; echo late >> "$$WITNESS" ) & echo start >> "$$WITNESS"; sleep 8; echo end >> "$$WITNESS"'
printf 'x' > "$T/r10/code.ts"
t0=$(date +%s)
QK_STOP_BUDGET=3 hook "$T/r10" '{}'
took=$(( $(date +%s) - t0 ))
[ "$rc" = 2 ] && [ "$took" -le 6 ] \
  && [ "$err" = '[quality-kit] validate:fast did not finish within the turn-end budget (3s) — this tree was NOT validated. Run validate:fast yourself before ending the turn.' ] \
  && ok "a validate slower than the budget blocks the turn" \
  || bad "a validate slower than the budget blocks the turn" "rc=$rc took=${took}s err=$err"
sleep 7
[ "$(cat "$WITNESS" 2>/dev/null)" = start ] \
  && ok "the overrunning validate's process group is killed" \
  || bad "the overrunning validate's process group is killed" "witness=$(tr '\n' ' ' < "$WITNESS")"
QK_STOP_BUDGET=3 hook "$T/r10" '{"stop_hook_active":true}'
# Either budget message may fire (start-up can use the whole budget under load); both release.
[ "$rc" = 0 ] \
  && [[ "$err" == "[quality-kit] "*"turn-end budget (3s)"*" again after a blocked round — releasing stop unvalidated; pre-commit and CI will gate." ]] \
  && ok "an overrun after a blocked round releases the stop" \
  || bad "an overrun after a blocked round releases the stop" "rc=$rc err=$err"

# --- The lock is released after a red run ---
export WITNESS="$T/w7"
mk "$T/r7" "$RED"
git -C "$T/r7" worktree add -q --detach "$T/r7-linked"
printf 'x' > "$T/r7/code.ts"; printf 'x' > "$T/r7-linked/code.ts"
hook "$T/r7" '{}'; rc1=$rc
hook "$T/r7" "{\"cwd\":\"$T/r7-linked\"}"
[ "$rc1" = 2 ] && [ "$rc" = 2 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "the lock is released after a red run" || bad "the lock is released after a red run" "rc1=$rc1 rc=$rc lines=$(lines "$WITNESS")"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
