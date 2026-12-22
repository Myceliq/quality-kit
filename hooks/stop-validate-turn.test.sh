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

# --- A second hook in the same project blocks the turn while the first is validating (kit#172) ---
HOLDER='touch started; i=0; while [ ! -e "$$RELEASE" ] && [ $$i -lt 300 ]; do sleep 0.1; i=$$((i+1)); done; exit 0'
mk "$T/A" "$HOLDER"
git -C "$T/A" worktree add -q --detach "$T/B"
printf 'x' > "$T/A/code.ts"; printf 'x' > "$T/B/code.ts"
(cd "$T/A" && echo '{}' | bash .quality/stop-validate.sh >/dev/null 2>&1) & apid=$!
for _ in $(seq 300); do [ -e "$T/A/started" ] && break; sleep 0.1; done
hook "$T/B" "{\"cwd\":\"$T/B\"}"
released=$([ -e "$RELEASE" ] && echo yes || echo no)
[ "$rc" = 2 ] && [ "$released" = no ] && [ ! -e "$T/B/started" ] \
  && [ "$err" = '[quality-kit] another validate:fast is running for this project — could not validate this tree; run validate:fast yourself before ending the turn.' ] \
  && ok "a second hook in the same project blocks while the first validates" \
  || bad "a second hook in the same project blocks while the first validates" "rc=$rc released=$released err=$err"

# --- A busy-lock block records no fingerprint ---
[ ! -e "$(git -C "$T/B" rev-parse --absolute-git-dir)/quality-kit-stop-fingerprint" ] \
  && ok "a busy-lock block records no fingerprint" || bad "a busy-lock block records no fingerprint" "record exists"
touch "$RELEASE"
set +e; wait "$apid"; arc=$?; set -e
[ "$arc" = 0 ] && ok "the holding hook exits 0 after release" || bad "the holding hook exits 0 after release" "rc=$arc"

# --- A blocked tree validates once the lock is free ---
hook "$T/B" "{\"cwd\":\"$T/B\"}"
[ "$rc" = 0 ] && [ -e "$T/B/started" ] \
  && ok "a blocked tree validates once the lock is free" || bad "a blocked tree validates once the lock is free" "rc=$rc err=$err"

# --- Busy lock with stop_hook_active true releases the stop ---
rm -f "$RELEASE"
mk "$T/A2" "$HOLDER"
git -C "$T/A2" worktree add -q --detach "$T/B2"
printf 'x' > "$T/A2/code.ts"; printf 'x' > "$T/B2/code.ts"
(cd "$T/A2" && echo '{}' | bash .quality/stop-validate.sh >/dev/null 2>&1) & apid=$!
for _ in $(seq 300); do [ -e "$T/A2/started" ] && break; sleep 0.1; done
hook "$T/B2" "{\"cwd\":\"$T/B2\",\"stop_hook_active\":true}"
[ "$rc" = 0 ] && [ ! -e "$T/B2/started" ] \
  && [ "$err" = '[quality-kit] another validate:fast is still running for this project after a blocked round — releasing stop; pre-commit and CI will gate.' ] \
  && [ ! -e "$(git -C "$T/B2" rev-parse --absolute-git-dir)/quality-kit-stop-fingerprint" ] \
  && ok "busy lock with stop_hook_active true releases the stop" \
  || bad "busy lock with stop_hook_active true releases the stop" "rc=$rc err=$err"
touch "$RELEASE"
set +e; wait "$apid"; set -e

# --- A validate:fast slower than the budget blocks the turn and is killed (kit#174) ---
# Without the deadline the runtime kills the hook at 120s and the turn ends unvalidated. The
# background child ignores TERM, so only the group-wide KILL stops it writing "late".
export WITNESS="$T/w10"
mk "$T/r10" '( trap "" TERM; sleep 8; echo late >> "$$WITNESS" ) & echo start >> "$$WITNESS"; sleep 8; echo end >> "$$WITNESS"'
printf 'x' > "$T/r10/code.ts"
t0=$(date +%s)
QK_STOP_BUDGET=3 hook "$T/r10" '{}'
took=$(( $(date +%s) - t0 ))
[ "$rc" = 2 ] && [ "$took" -le 6 ] \
  && [ "$err" = '[quality-kit] validate:fast did not finish within the turn-end budget (3s) — could not validate this tree; run validate:fast yourself before ending the turn.' ] \
  && ok "a validate slower than the budget blocks the turn" \
  || bad "a validate slower than the budget blocks the turn" "rc=$rc took=${took}s err=$err"
sleep 7
[ "$(cat "$WITNESS" 2>/dev/null)" = start ] \
  && ok "the overrunning validate's process group is killed" \
  || bad "the overrunning validate's process group is killed" "witness=$(tr '\n' ' ' < "$WITNESS")"
QK_STOP_BUDGET=3 hook "$T/r10" '{"stop_hook_active":true}'
[ "$rc" = 0 ] \
  && [ "$err" = '[quality-kit] validate:fast overran the turn-end budget (3s) again after a blocked round — releasing stop; pre-commit and CI will gate.' ] \
  && ok "an overrun after a blocked round releases the stop" \
  || bad "an overrun after a blocked round releases the stop" "rc=$rc err=$err"
# A budget already spent at the run's start is an overrun too, not a pass, and starts nothing.
export WITNESS="$T/w11"
QK_STOP_BUDGET=0 hook "$T/r10" '{}'
[ "$rc" = 2 ] && [ ! -e "$WITNESS" ] \
  && [ "$err" = '[quality-kit] validate:fast did not finish within the turn-end budget (0s) — could not validate this tree; run validate:fast yourself before ending the turn.' ] \
  && ok "a spent budget blocks the turn without starting the run" \
  || bad "a spent budget blocks the turn without starting the run" "rc=$rc started=$([ -e "$WITNESS" ] && echo yes || echo no) err=$err"

# --- A runner that exits but leaves a child holding its output is an overrun, not a hang ---
# The child keeps stdout open past the budget; without the wrapper reading to EOF itself, the
# hook's `$(...)` waits for it and the runtime's timeout ends the turn unvalidated.
export WITNESS="$T/w12"
mk "$T/r12" 'sleep 8 & echo ran >> "$$WITNESS"; exit 0'
printf 'x' > "$T/r12/code.ts"
t0=$(date +%s)
QK_STOP_BUDGET=3 hook "$T/r12" '{}'
took=$(( $(date +%s) - t0 ))
[ "$rc" = 2 ] && [ "$took" -le 6 ] \
  && [ "$err" = '[quality-kit] validate:fast did not finish within the turn-end budget (3s) — could not validate this tree; run validate:fast yourself before ending the turn.' ] \
  && ok "a leaked child holding the output pipe is an overrun" \
  || bad "a leaked child holding the output pipe is an overrun" "rc=$rc took=${took}s err=$err"

# --- A signal that ends the hook ends the run too (#208) ---
# The run has its own session, so a signal to the hook's process group does not reach it. The
# preload writes down the group the wrapper gives the run; with SIGNAL_AT_START it also sends the
# signal the moment that group exists, before Popen has returned: the wrapper cannot name the run yet.
mkdir -p "$T/preload"
cat > "$T/preload/sitecustomize.py" <<'EOF'
import os, signal, subprocess
real = subprocess.Popen.__init__
def init(self, *a, **kw):
    real(self, *a, **kw)
    if kw.get("start_new_session"):
        with open(os.environ["RUN_GROUP"], "w") as f:
            f.write(str(self.pid))
        if os.environ.get("SIGNAL_AT_START"):
            os.killpg(0, signal.Signals["SIG" + os.environ["SIGNAL_AT_START"]])
subprocess.Popen.__init__ = init
if os.environ.get("SIGNAL_AT_KILL"):
    killpg = os.killpg
    def killpg_then_signal(*a):
        killpg(*a)
        os.kill(os.getpid(), signal.SIGTERM)
    os.killpg = killpg_then_signal
EOF
mk "$T/r15" 'trap "" TERM INT HUP; echo up >> "$$WITNESS"; sleep 30'
printf 'x' > "$T/r15/code.ts"
export RUN_GROUP="$T/group"
until_true() { local i; for i in $(seq 50); do "$@" 2>/dev/null && return 0; sleep 0.1; done; return 1; }
run_gone() { ! kill -0 -- "-$(cat "$RUN_GROUP")" 2>/dev/null; }
signalled() { # $1=signal $2=1 to send it at the run's start → sets started, gone
  export WITNESS="$T/w15.$1.$2"; rm -f "$RUN_GROUP"
  set -m  # the hook gets a process group of its own, as under the runtime
  (cd "$T/r15" && export PYTHONPATH="$T/preload" && { [ "$2" = 0 ] || export SIGNAL_AT_START="$1"; } \
    && printf '{}' | bash .quality/stop-validate.sh) >/dev/null 2>&1 &
  local hook=$!
  set +m
  started=no; gone=no
  if [ "$2" = 0 ]; then
    until_true test -s "$WITNESS" && ! run_gone && started=yes
    kill -s "$1" -- "-$hook"
    sleep 0.3; kill -s "$1" -- "-$hook" 2>/dev/null || true  # a second one must not save the run
  else
    until_true test -s "$RUN_GROUP" && started=yes
  fi
  if [ "$started" = yes ] && until_true run_gone; then gone=yes; fi
  wait "$hook" 2>/dev/null || true
  # Leave nothing behind when the case is red.
  [ "$gone" = yes ] || kill -s KILL -- "-$(cat "$RUN_GROUP")" 2>/dev/null || true
}
for sig in TERM INT HUP; do
  signalled "$sig" 0
  [ "$started$gone" = yesyes ] && ok "SIG$sig to the hook ends a run that ignores it" \
    || bad "SIG$sig to the hook ends a run that ignores it" "started=$started gone=$gone"
  signalled "$sig" 1
  [ "$started$gone" = yesyes ] && ok "SIG$sig while the run is being started ends the run" \
    || bad "SIG$sig while the run is being started ends the run" "started=$started gone=$gone"
done
# A signal while the deadline is ending the run: it still gets its KILL.
rm -f "$RUN_GROUP"
PYTHONPATH="$T/preload" SIGNAL_AT_KILL=1 QK_STOP_BUDGET=3 WITNESS="$T/w17" hook "$T/r15" '{}'
[ "$rc" = 2 ] && grep -q 'did not finish within the turn-end budget' <<<"$err" && test -s "$T/w17" && until_true run_gone \
  && ok "a signal during the deadline's kill changes nothing: the run is killed and reported as an overrun" \
  || { bad "a signal during the deadline's kill changes nothing: the run is killed and reported as an overrun" "rc=$rc err=$err"
       kill -s KILL -- "-$(cat "$RUN_GROUP")" 2>/dev/null || true; }

# --- The run's own exit 124 is a red run with its output, not an overrun ---
# make turns a recipe's 124 into its own 2, so this runner is a stub npm that exits 124 itself.
mk "$T/r13" "$GREEN"
printf '{"runner":"npm"}' > "$T/r13/.quality-kit.json"
printf 'x' > "$T/r13/code.ts"
mkdir -p "$T/bin124"
printf '#!/usr/bin/env bash\necho own-124-output\nexit 124\n' > "$T/bin124/npm"
chmod +x "$T/bin124/npm"
PATH="$T/bin124:$PATH" hook "$T/r13" '{}'
[ "$rc" = 2 ] && grep -q 'validate:fast FAILED' <<<"$err" && grep -q 'own-124-output' <<<"$err" \
  && ok "a run exiting 124 itself is reported red with its output" \
  || bad "a run exiting 124 itself is reported red with its output" "rc=$rc err=$err"

# --- A zero-padded budget is read in base 10, not as octal ---
export WITNESS="$T/w14"
mk "$T/r14" "$GREEN"
printf 'x' > "$T/r14/code.ts"
QK_STOP_BUDGET=08 hook "$T/r14" '{}'
[ "$rc" = 0 ] && [ "$(lines "$WITNESS")" = 1 ] \
  && ok "a zero-padded budget validates normally" \
  || bad "a zero-padded budget validates normally" "rc=$rc lines=$(lines "$WITNESS") err=$err"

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
