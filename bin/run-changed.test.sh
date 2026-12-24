#!/usr/bin/env bash
# What: behavior tests for run-changed.sh, against fixture repos and a PATH stand-in for npm that
#       records each invocation's argument vector, and can remove a file as it runs.
#       Where: quality-kit/bin.
# Why:  validate:fast format-checks and lints through this runner (#154); a wrong changed list is
#       either a silently skipped gate or the whole-repo run it exists to avoid. Stand-in, not
#       npm: the suite runs (and can never SKIP) on a box with no node.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
RC_SH="$DIR/run-changed.sh"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin"
# npm stand-in: one log line per invocation, each argument in brackets, so a path with a space
# reads as one argument; exits FAKE_NPM_RC.
cat >"$T/bin/npm" <<'EOF'
#!/usr/bin/env bash
printf '[%s]' "$@" >> "$NPM_LOG"; echo >> "$NPM_LOG"
[ -z "${FAKE_NPM_REMOVES:-}" ] || rm "$FAKE_NPM_REMOVES"
exit "${FAKE_NPM_RC:-0}"
EOF
chmod +x "$T/bin/npm"
export NPM_LOG="$T/npm.log" PATH="$T/bin:$PATH"
unset QK_STAGED_FILES

fixture() { # $1=var → a committed repo holding src/sum.ts, src/sum.test.ts, README.md
  local r; r="$(mktemp -d "$T/fx.XXXXXX")"
  (cd "$r" && git init -q && git config core.hooksPath /dev/null && mkdir src \
    && printf 'export const sum = (a: number, b: number) => a + b;\n' > src/sum.ts \
    && printf 'import { sum } from "./sum";\nsum(1, 2);\n' > src/sum.test.ts \
    && printf '# fixture\n' > README.md \
    && git add -A && git -c user.name=t -c user.email=t@t commit -q -m fixture) \
    || { echo "FAIL fixture repo was not built"; exit 1; }
  printf -v "$1" '%s' "$r"
}
run() { # $1=dir, then run-changed.sh's arguments; [VAR=value...] go before via RUN_ENV → rc, out, err
  local d="$1"; shift
  : > "$NPM_LOG"
  set +e; out=$(cd "$d" && env "${RUN_ENV[@]}" bash "$RC_SH" "$@" 2>"$T/err"); rc=$?; set -e
  err="$(cat "$T/err")"; RUN_ENV=()
}
RUN_ENV=()
log() { cat "$NPM_LOG"; }
edit_sum() { printf 'export const two = 2;\n' >> "$1/src/sum.ts"; }

fixture R; edit_sum "$R"; run "$R" lint --quiet
[ "$rc" = 0 ] && [ "$(log)" = '[run][lint][--][--quiet][src/sum.ts]' ] \
  && ok "one unstaged TS edit is the only file passed" || bad "one unstaged TS edit is the only file passed" "rc=$rc npm=$(log)"

fixture R; edit_sum "$R"; git -C "$R" add src/sum.ts; run "$R" format:check
[ "$(log)" = '[run][format:check][--][src/sum.ts]' ] \
  && ok "staged-only edit is picked up without the hook variable" || bad "staged-only edit is picked up without the hook variable" "rc=$rc npm=$(log)"

fixture R; printf 'export const x = 1;\n' > "$R/src/extra.ts"; run "$R" lint --quiet
[ "$(log)" = '[run][lint][--][--quiet][src/extra.ts]' ] \
  && ok "untracked new TS file is included" || bad "untracked new TS file is included" "rc=$rc npm=$(log)"

fixture R; edit_sum "$R"; printf 'export const x = 1;\n' > "$R/src/extra.ts"; run "$R" lint --quiet
case "$(log)" in
  '[run][lint][--][--quiet][src/sum.ts][src/extra.ts]'|'[run][lint][--][--quiet][src/extra.ts][src/sum.ts]')
    ok "two changed TS files go to one npm call" ;;
  *) bad "two changed TS files go to one npm call" "rc=$rc npm=$(log)" ;;
esac

fixture R; printf 'export const x = 1;\n' > "$R/src/my file.ts"; run "$R" lint --quiet
[ "$(log)" = '[run][lint][--][--quiet][src/my file.ts]' ] \
  && ok "path with a space stays one argument" || bad "path with a space stays one argument" "rc=$rc npm=$(log)"

fixture R; echo more >> "$R/README.md"; run "$R" lint --quiet
[ "$rc" = 0 ] && [ ! -s "$NPM_LOG" ] && grep -qxF 'lint: no changed TS/JS files — skipping' <<<"$out" \
  && ok "non-TS change skips without calling npm" || bad "non-TS change skips without calling npm" "rc=$rc npm=$(log) out=$out"

fixture R; run "$R" format:check
[ "$rc" = 0 ] && [ ! -s "$NPM_LOG" ] && grep -qxF 'format:check: no changed TS/JS files — skipping' <<<"$out" \
  && ok "empty change skips" || bad "empty change skips" "rc=$rc npm=$(log) out=$out"

fixture R; ln -s sum.ts "$R/src/config.ts"; git -C "$R" add src/config.ts
git -C "$R" -c user.name=t -c user.email=t@t commit -q -m symlink
rm "$R/src/config.ts"; printf 'export const config = 1;\n' > "$R/src/config.ts"; run "$R" lint --quiet
[ "$rc" = 0 ] && [ "$(log)" = '[run][lint][--][--quiet][src/config.ts]' ] \
  && ok "symlink changed to regular TS file is included" || bad "symlink changed to regular TS file is included" "rc=$rc npm=$(log)"

fixture R; rm "$R/src/sum.ts"; run "$R" lint --quiet
[ ! -s "$NPM_LOG" ] && grep -qxF 'lint: no changed TS/JS files — skipping' <<<"$out" \
  && ok "deleted TS file is not passed" || bad "deleted TS file is not passed" "rc=$rc npm=$(log) out=$out"

fixture R; edit_sum "$R"; printf 'export const x = 1;\n' > "$R/src/extra.ts"
printf 'src/sum.ts\0' > "$T/staged"; RUN_ENV=(QK_STAGED_FILES="$T/staged"); run "$R" lint --quiet
[ "$(log)" = '[run][lint][--][--quiet][src/sum.ts]' ] \
  && ok "hook-provided staged list wins over the working tree" || bad "hook-provided staged list wins over the working tree" "rc=$rc npm=$(log)"

fixture R; edit_sum "$R"; : > "$T/empty"; RUN_ENV=(QK_STAGED_FILES="$T/empty"); run "$R" lint --quiet
[ "$rc" = 0 ] && [ ! -s "$NPM_LOG" ] && grep -qxF 'lint: no changed TS/JS files — skipping' <<<"$out" \
  && ok "empty hook-provided list skips" || bad "empty hook-provided list skips" "rc=$rc npm=$(log) out=$out"

fixture R; edit_sum "$R"; RUN_ENV=(FAKE_NPM_RC=1); run "$R" lint --quiet
[ "$rc" = 1 ] && ok "npm failure is the script's failure" || bad "npm failure is the script's failure" "rc=$rc npm=$(log)"

for f in src/sum.ts src/extra.ts; do
  fixture R; edit_sum "$R"; printf 'export const x = 1;\n' > "$R/src/extra.ts"
  RUN_ENV=(FAKE_NPM_REMOVES="$f"); run "$R" format:check --no-error-on-unmatched-pattern
  [ "$rc" = 1 ] && grep -qF "run-changed: $f went away while format:check ran" <<<"$err" \
    && ok "a file that goes away during the check fails it ($f)" \
    || bad "a file that goes away during the check fails it ($f)" "rc=$rc err=$err npm=$(log)"
done

fixture R; edit_sum "$R"; RUN_ENV=(FAKE_NPM_REMOVES=src/sum.ts FAKE_NPM_RC=3); run "$R" lint --quiet
[ "$rc" = 3 ] && ok "npm's own failure is kept when a file goes away" || bad "npm's own failure is kept when a file goes away" "rc=$rc err=$err"

fixture R; run "$R"
[ "$rc" = 64 ] && grep -qF 'usage: run-changed.sh <npm-script> [arg...]' <<<"$err" && [ ! -s "$NPM_LOG" ] \
  && ok "missing usage argument is refused" || bad "missing usage argument is refused" "rc=$rc err=$err npm=$(log)"

for want in 0 1; do
  fixture R; edit_sum "$R"; RUN_ENV=(QK_STAGED_FILES=/nonexistent/qk-staged FAKE_NPM_RC="$want"); run "$R" lint --quiet
  [ "$rc" = "$want" ] && grep -qF 'run-changed: cannot list changed files' <<<"$err" && [ "$(log)" = '[run][lint][--][--quiet]' ] \
    && ok "unreadable hook list falls back to the whole repo (npm rc $want)" \
    || bad "unreadable hook list falls back to the whole repo (npm rc $want)" "rc=$rc err=$err npm=$(log)"
done

NG="$(mktemp -d "$T/nogit.XXXXXX")"; RUN_ENV=(GIT_CEILING_DIRECTORIES="$T"); run "$NG" format:check
grep -qF 'run-changed: cannot list changed files' <<<"$err" && [ "$(log)" = '[run][format:check][--]' ] \
  && ok "not a git repo falls back to the whole repo" || bad "not a git repo falls back to the whole repo" "rc=$rc err=$err npm=$(log)"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
