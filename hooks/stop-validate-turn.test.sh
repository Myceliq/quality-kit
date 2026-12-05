#!/usr/bin/env bash
# What: tests for the turn-end gate's per-tree skip and project lock (hooks/stop-validate.sh).
# Where: quality-kit/hooks. Why: an unchanged tree must not re-run the full validate:fast on every
# turn, and sessions sharing one project must never run two validates at once.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
SV="$DIR/stop-validate.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
T="$(mktemp -d)"; trap 'touch "$T/release"; rm -rf "$T"' EXIT
export RELEASE="$T/release"
mkdir -p "$T/lock"; export QUALITY_KIT_LOCK_DIR="$T/lock"  # keep a real session's lock off this suite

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

# --- Reproduces the defect: an unchanged dirty tree re-runs the full gate on every turn ---
export WITNESS="$T/w1"
mk "$T/r1" "$RED"; printf 'x' > "$T/r1/code.ts"
hook "$T/r1" '{}'
[ "$rc" = 2 ] && echo "$err" | grep -q 'validate:fast FAILED' && [ "$(lines "$WITNESS")" = 1 ] \
  && ok "first run on a dirty red tree blocks" || bad "first run on a dirty red tree blocks" "rc=$rc lines=$(lines "$WITNESS") err=$err"
hook "$T/r1" '{}'
[ "$rc" = 0 ] && [ -z "$err" ] && [ "$(lines "$WITNESS")" = 1 ] \
  && ok "unchanged dirty tree is not re-validated" || bad "unchanged dirty tree is not re-validated" "rc=$rc lines=$(lines "$WITNESS") err=$err"

# --- The recorded fingerprint never shows in the working tree ---
st=$(git -C "$T/r1" status --porcelain --untracked-files=all)
[ "$st" = '?? code.ts' ] && ok "fingerprint is not in the working tree" || bad "fingerprint is not in the working tree" "status=$st"

# --- An unchanged tree after a green run is skipped too ---
export WITNESS="$T/w2"
mk "$T/r2" "$GREEN"; printf 'x' > "$T/r2/code.ts"
hook "$T/r2" '{}'; rc1=$rc
hook "$T/r2" '{}'
[ "$rc1" = 0 ] && [ "$rc" = 0 ] && [ "$(lines "$WITNESS")" = 1 ] \
  && ok "unchanged tree after a green run is skipped" || bad "unchanged tree after a green run is skipped" "rc1=$rc1 rc=$rc lines=$(lines "$WITNESS")"

# --- Re-editing an already-dirty file re-runs the gate ---
export WITNESS="$T/w3"
mk "$T/r3" "$RED"; printf 'x' > "$T/r3/code.ts"
hook "$T/r3" '{}'
printf 'y' >> "$T/r3/code.ts"
hook "$T/r3" '{}'
[ "$rc" = 2 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "re-editing a dirty file re-runs the gate" || bad "re-editing a dirty file re-runs the gate" "rc=$rc lines=$(lines "$WITNESS")"

# --- A new commit re-runs the gate ---
export WITNESS="$T/w4"
mk "$T/r4" "$RED"; printf 'x' > "$T/r4/code.ts"
hook "$T/r4" '{}'
printf 'o' > "$T/r4/other.ts"
git -C "$T/r4" add other.ts && git -C "$T/r4" -c user.name=t -c user.email=t@t commit -q -m other
hook "$T/r4" '{}'
[ "$rc" = 2 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "a new commit re-runs the gate" || bad "a new commit re-runs the gate" "rc=$rc lines=$(lines "$WITNESS")"

# --- The fingerprint is kept per working tree ---
export WITNESS="$T/w5"
mk "$T/r5" "$RED"; printf 'x' > "$T/r5/code.ts"
hook "$T/r5" '{}'
git -C "$T/r5" worktree add -q --detach "$T/r5-linked"
printf 'x' > "$T/r5-linked/code.ts"
hook "$T/r5" "{\"cwd\":\"$T/r5-linked\"}"
[ "$rc" = 2 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "fingerprint is kept per working tree" || bad "fingerprint is kept per working tree" "rc=$rc lines=$(lines "$WITNESS")"

# --- A failing git status still validates on every run ---
export WITNESS="$T/w6"
mk "$T/r6" "$RED"; printf 'x' > "$T/r6/code.ts"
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
[ "$rc1" = 2 ] && [ "$rc" = 2 ] && [ "$(lines "$WITNESS")" = 2 ] \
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

# --- A second hook in the same project skips while the first is validating ---
mk "$T/A" 'touch started; i=0; while [ ! -e "$$RELEASE" ] && [ $$i -lt 300 ]; do sleep 0.1; i=$$((i+1)); done; exit 0'
git -C "$T/A" worktree add -q --detach "$T/B"
printf 'x' > "$T/A/code.ts"; printf 'x' > "$T/B/code.ts"
(cd "$T/A" && echo '{}' | bash .quality/stop-validate.sh >/dev/null 2>&1) & apid=$!
for _ in $(seq 300); do [ -e "$T/A/started" ] && break; sleep 0.1; done
hook "$T/B" "{\"cwd\":\"$T/B\"}"
released=$([ -e "$RELEASE" ] && echo yes || echo no)
[ "$rc" = 0 ] && [ "$released" = no ] && [ ! -e "$T/B/started" ] \
  && [ "$err" = '[quality-kit] another validate:fast is running for this project — skipping the turn-end gate.' ] \
  && ok "a second hook in the same project skips while the first validates" \
  || bad "a second hook in the same project skips while the first validates" "rc=$rc released=$released err=$err"
touch "$RELEASE"
set +e; wait "$apid"; arc=$?; set -e
[ "$arc" = 0 ] && ok "the holding hook exits 0 after release" || bad "the holding hook exits 0 after release" "rc=$arc"

# --- A skipped tree validates on its next run ---
hook "$T/B" "{\"cwd\":\"$T/B\"}"
[ "$rc" = 0 ] && [ -e "$T/B/started" ] \
  && ok "a skipped tree validates on its next run" || bad "a skipped tree validates on its next run" "rc=$rc err=$err"

# --- The lock is released after a red run ---
export WITNESS="$T/w7"
mk "$T/r7" "$RED"
git -C "$T/r7" worktree add -q --detach "$T/r7-linked"
printf 'x' > "$T/r7/code.ts"; printf 'x' > "$T/r7-linked/code.ts"
hook "$T/r7" '{}'; rc1=$rc
hook "$T/r7" "{\"cwd\":\"$T/r7-linked\"}"
[ "$rc1" = 2 ] && [ "$rc" = 2 ] && [ "$(lines "$WITNESS")" = 2 ] \
  && ok "the lock is released after a red run" || bad "the lock is released after a red run" "rc1=$rc1 rc=$rc lines=$(lines "$WITNESS")"

# --- A hook in another repository skips while the first validates (the lock is box-wide) ---
rm -f "$RELEASE"
mk "$T/D" 'touch started; i=0; while [ ! -e "$$RELEASE" ] && [ $$i -lt 300 ]; do sleep 0.1; i=$$((i+1)); done; exit 0'
mk "$T/E" 'touch started; exit 0'
printf 'x' > "$T/D/code.ts"; printf 'x' > "$T/E/code.ts"
(cd "$T/D" && echo '{}' | bash .quality/stop-validate.sh >/dev/null 2>&1) & dpid=$!
for _ in $(seq 300); do [ -e "$T/D/started" ] && break; sleep 0.1; done
hook "$T/E" '{}'
[ "$rc" = 0 ] && [ ! -e "$T/E/started" ] \
  && [ "$err" = '[quality-kit] another validate:fast is running for this project — skipping the turn-end gate.' ] \
  && ok "a hook in another repository skips while the first validates" \
  || bad "a hook in another repository skips while the first validates" "rc=$rc err=$err"
touch "$RELEASE"; wait "$dpid" || true

# --- A turn that edits one file lints that file only ---
mkdir -p "$T/L/.quality" "$T/lbin"
cp "$SV" "$T/L/.quality/stop-validate.sh"
printf '{"runner":"npm"}' > "$T/L/.quality-kit.json"
printf '{"scripts":{"validate:fast":"npm run lint -- --quiet && true"}}' > "$T/L/package.json"
printf 'a' > "$T/L/base.ts"; printf 'a' > "$T/L/code.ts"
git -C "$T/L" init -q && git -C "$T/L" config core.hooksPath /dev/null
git -C "$T/L" add -A && git -C "$T/L" -c user.name=t -c user.email=t@t commit -q -m fixture
printf 'b' >> "$T/L/code.ts"
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "$T/oxlint-log" > "$T/lbin/oxlint"
chmod +x "$T/lbin/oxlint"
set +e; (cd "$T/L" && echo '{}' | PATH="$T/lbin:$PATH" bash .quality/stop-validate.sh >/dev/null 2>&1); rc=$?; set -e
[ "$rc" = 0 ] && [ "$(cat "$T/oxlint-log" 2>/dev/null)" = '--type-aware --quiet -- code.ts' ] \
  && ok "a turn that edits one file lints that file only" \
  || bad "a turn that edits one file lints that file only" "rc=$rc log=$(cat "$T/oxlint-log" 2>/dev/null)"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
