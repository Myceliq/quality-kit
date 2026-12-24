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

# (c) No file with pipefail pipes echo or printf into `grep -q` (#226). grep -q leaves at its first
# match; if the writer is not done, it fails with "Broken pipe" and pipefail turns the match into a
# failure, so a negated check passes. Use a here-string: grep -q … <<<"$out".
# Nor does one read `! grep … <<<"$out"` as a pass: when bash cannot write a long here-string to its
# temporary file, grep never runs, and that passes too. Use [ "$(grep -c … <<<"$out")" = 0 ], where
# no count is no pass. `if !`, `elif !` and `|| !` are left alone: they lead to the failing branch.
# ponytail: reads single lines; a pipe wrapped over two lines is not seen. None is written that way.
pipe='|' here='<<<'
pipe_re='\b(echo|printf)\b.*[^|]\|[[:space:]]*[ef]?grep[[:space:]]+([^|]*[[:space:]])?-([a-zA-Z]*q|-quiet|-silent)'
pipe_re="^[[:space:]]*([^#[:space:]].*)?($pipe_re|(&&|[{(])[[:space:]]*![[:space:]]+grep[[:space:]].*<<<)"
pipe_uses() { # pipe_uses <dir>: <path>:<line>:<text> of each use
  (cd "$1" && find . \( -name .git -o -name node_modules \) -prune -o \
    -type f \( -name '*.sh' -o -name git-pre-commit \) -exec grep -lZ pipefail {} + \
    | xargs -0 grep -nHE "$pipe_re") || true
}
# <path>:<text on the line>. Each holds another script's text, and that script sets no pipefail.
pipe_exempt=(
  "./bin/selftest.test.sh:\"if env $pipe grep -q '^QK_STAGED_FILES='"  # a fixture suite
  "./ts/validate-fast.test.sh:PREV='npm run format:check"               # an npm script, run by sh
)
P="$T/pipe"
mkdir -p "$P"
printf '%s\n' 'set -o pipefail' "! echo \"\$out\" $pipe grep -q bad" "echo x |$pipe grep -q x f" \
  "[ 1 ] && ! grep -q bad $here\"\$out\"" "if ! grep -q x $here\"\$out\"; then bad; fi" >"$P/planted.sh"
printf '%s\n' "echo \"\$out\" $pipe grep -q x" >"$P/no-option.sh"
planted="$(pipe_uses "$P")"
exempted=0 refused=""
while IFS= read -r use; do
  for e in "${pipe_exempt[@]}"; do
    if [ "${use%%:*}" = "${e%%:*}" ] && [[ "$use" == *"${e#*:}"* ]]; then exempted=$((exempted + 1)); continue 2; fi
  done
  [ -z "$use" ] || refused+=$'\n'"$use"
done <<<"$(pipe_uses "$ROOT")"
if [ "$planted" != "./planted.sh:2:! echo \"\$out\" $pipe grep -q bad"$'\n'"./planted.sh:4:[ 1 ] && ! grep -q bad $here\"\$out\"" ]; then
  bad "no file with pipefail pipes echo or printf into grep -q or negates a here-string search" "want the two planted uses, got: $planted"
elif [ -n "$refused" ]; then
  bad "no file with pipefail pipes echo or printf into grep -q or negates a here-string search" "use a here-string, and count to show an absence:$refused"
elif [ "$exempted" -ne "${#pipe_exempt[@]}" ]; then
  bad "no file with pipefail pipes echo or printf into grep -q or negates a here-string search" "$exempted uses match the ${#pipe_exempt[@]} exempt entries"
else
  ok "no file with pipefail pipes echo or printf into grep -q or negates a here-string search"
fi

echo "bash-floor: done, $fail failed"
exit "$fail"
