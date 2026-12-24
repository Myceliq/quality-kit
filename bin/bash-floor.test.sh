#!/usr/bin/env bash
# What: tests for the Bash >=4.4 version guard duplicated in every script that
#       uses a Bash 4+ feature (mapfile -d, declare -A), and for one pattern
#       no script with pipefail may use (c).
# Where: quality-kit/bin.
# Why:  the guard exists so a Mac's stock Bash 3.2 fails loudly with one
#       sentence instead of a raw syntax/builtin error mid-commit (#34). A
#       broken predicate or a script that gained a 4+ feature without the
#       guard would reintroduce exactly that silent-shaped failure.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

# (a) The predicate as a seam: BASH_VERSINFO is readonly, so it is driven here
# via a function that takes major/minor as input rather than the real array.
check_version() {
  local major="$1" minor="$2"
  ( (( major > 4 || (major == 4 && minor >= 4) )) )
}

msg_for() {
  local major="$1" minor="$2"
  echo "quality-kit needs bash >= 4.4 (this is $major.$minor.0); macOS ships 3.2 — brew install bash"
}

if check_version 3 2; then
  bad "predicate refuses 3.2" "accepted"
else
  ok "predicate refuses 3.2"
fi

if check_version 4 3; then
  bad "predicate refuses 4.3" "accepted"
else
  ok "predicate refuses 4.3"
fi

if check_version 4 4; then
  ok "predicate accepts 4.4"
else
  bad "predicate accepts 4.4" "refused"
fi

if check_version 5 2; then
  ok "predicate accepts 5.2"
else
  bad "predicate accepts 5.2" "refused"
fi

case "$(msg_for 3 2)" in
  *"brew install bash"*) ok "message names brew install bash" ;;
  *) bad "message names brew install bash" "$(msg_for 3 2)" ;;
esac

# (b) Every file under bin/ and hooks/ (excluding *.test.sh) that uses a Bash
# 4+ feature also contains the guard string.
guard_missing() {
  local dir="$1" missing=""
  while IFS= read -r -d '' f; do
    if grep -qE 'mapfile|readarray|declare -A|local -A' -- "$f" \
      && ! grep -q 'needs bash >= 4.4' -- "$f"; then
      missing="$missing $f"
    fi
  done < <(find "$dir" -name '*.sh' -not -name '*.test.sh' -print0)
  echo "$missing"
}

missing="$(guard_missing "$ROOT/bin")$(guard_missing "$ROOT/hooks")"
if [ -z "${missing// /}" ]; then
  ok "every 4+ feature site is guarded"
else
  bad "every 4+ feature site is guarded" "unguarded:$missing"
fi

# Negative arm: strip the guard from a copy of loc-budget.sh and confirm the
# same check fails, naming the file — otherwise (b) could pass vacuously.
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/hooks"
cp "$ROOT/bin/loc-budget.sh" "$T/bin/loc-budget.sh"
sed -i '/needs bash >= 4.4/,+3d' "$T/bin/loc-budget.sh"
if grep -q 'needs bash >= 4.4' "$T/bin/loc-budget.sh"; then
  bad "negative arm setup" "guard still present after strip"
else
  neg_missing="$(guard_missing "$T/bin")"
  case "$neg_missing" in
    *loc-budget.sh*) ok "negative arm: missing guard is caught, naming the file" ;;
    *) bad "negative arm: missing guard is caught, naming the file" "got:$neg_missing" ;;
  esac
fi

# (c) No shell file pipes echo or printf into `grep -q` (#226). grep -q leaves at its first match; if
# the writer is not done, it fails with "Broken pipe" and pipefail turns the match into a failure, so
# a negated check passes. Use a here-string: grep -q … <<<"$out".
# Nor does one read `! grep … <<<"$out"` as a pass: when bash cannot write a long here-string to its
# temporary file, grep never runs, and that passes too. Use [ "$(grep -c … <<<"$out")" = 0 ], where
# no count is no pass. `if !`, `elif !` and `|| !` are left alone: they lead to the failing branch.
# Files without pipefail count as well: a sourced one runs under its caller's.
# ponytail: reads single lines; a pipe wrapped over two lines is not seen. None is written that way.
pipe='|' here='<<<' s='[[:space:]]'
pipe_re="^$s*([^#[:space:]].*)?\\b(echo|printf)\\b.*[^|]\\|$s*[ef]?grep$s+([^|]*$s)?-([a-zA-Z]*q|-quiet|-silent)"
pipe_re+="|^$s*(([^#[:space:]].*)?(&&|[;{(])$s*)?!$s+grep$s.*<<<"
pipe_uses() { # pipe_uses <dir>: <path>:<line>:<text> of each use; a status above 1 is a failed scan
  cd "$1" || return 2
  grep -rnE --include='*.sh' --include=git-pre-commit --exclude-dir=.git --exclude-dir=node_modules -e "$pipe_re" .
}
# <path>:<text on the line>. Each holds another script's text, and that script sets no pipefail.
pipe_exempt=(
  "./bin/selftest.test.sh:\"if env $pipe grep -q '^QK_STAGED_FILES='"  # a fixture suite
  "./ts/validate-fast.test.sh:PREV='npm run format:check"               # an npm script, run by sh
)
mkdir -p "$T/pipe" "$T/locked"
planted=("! echo \"\$out\" $pipe grep -q bad" "[ 1 ] && ! grep -q bad $here\"\$out\"" "! grep -q bad $here\"\$out\" && ok")
allowed=("echo x |$pipe grep -q x f" "if ! grep -q x $here\"\$out\"; then bad; fi" "[ 1 ] || ! grep -q x $here\"\$out\"")
printf '%s\n' "${planted[@]}" "${allowed[@]}" >"$T/pipe/planted.sh"
want="$(for i in "${!planted[@]}"; do echo "./planted.sh:$((i + 1)):${planted[i]}"; done)"
got="$(pipe_uses "$T/pipe")" || true
: >"$T/locked/locked.sh"
chmod 000 "$T/locked/locked.sh"
locked=0
(pipe_uses "$T/locked") >/dev/null 2>&1 || locked=$?
[ "$(id -u)" -ne 0 ] || locked=2 # root reads any file, so this arm cannot show anything there
scan=0
uses="$(pipe_uses "$ROOT")" || scan=$?
exempted=0 refused=""
while IFS= read -r use; do
  for e in "${pipe_exempt[@]}"; do
    if [ "${use%%:*}" = "${e%%:*}" ] && [[ "$use" == *"${e#*:}"* ]]; then exempted=$((exempted + 1)); continue 2; fi
  done
  [ -z "$use" ] || refused+=$'\n'"$use"
done <<<"$uses"
name="no shell file pipes echo or printf into grep -q or negates a here-string search"
if [ "$got" != "$want" ]; then
  bad "$name" "want exactly the planted uses, got: $got"
elif [ "$locked" -le 1 ]; then
  bad "$name" "a file the scan cannot read went unnoticed (status $locked)"
elif [ "$scan" -gt 1 ]; then
  bad "$name" "the scan failed (status $scan), so nothing is known"
elif [ -n "$refused" ]; then
  bad "$name" "use a here-string, and count to show an absence:$refused"
elif [ "$exempted" -ne "${#pipe_exempt[@]}" ]; then
  bad "$name" "$exempted uses match the ${#pipe_exempt[@]} exempt entries"
else
  ok "$name"
fi

echo "bash-floor: done, $fail failed"
exit "$fail"
