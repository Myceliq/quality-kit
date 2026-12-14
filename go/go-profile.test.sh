#!/usr/bin/env bash
# What: the go profile end to end — stamp.sh --profile go, the .golangci.yml rendered from the
#       repo's .quality/go-contract.json, check-drift.sh on a go repo, and the stamped
#       go/Makefile.quality. The cases that need go, or go and the pinned golangci-lint, SKIP
#       without them; CI installs both.
# Where: quality-kit/go.
# Why:  the contract is the one lever a go repo holds over its own lint policy. Each case here
#       is a way that lever could stop working silently: a re-stamp eating the contract, a
#       contract edit the config never sees, a hand edit the drift gate misses, or a target
#       that runs some other linter than the pin.
set -euo pipefail
unset FACTORY_GATE   # check-drift.sh skips the suppression budget under it; see check-drift.test.sh
DIR="$(CDPATH= cd "$(dirname "$0")" && pwd)"
KIT="$(CDPATH= cd "$DIR/.." && pwd)"
S="$KIT/bin/stamp.sh"
KV="$(cat "$KIT/VERSION")"
read -r PIN VULN < <(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["golangci-lint"]["version"], p["govulncheck"]["version"])' "$DIR/pins.json")
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# repo [MODULE]: a fresh git repo holding only go.mod, committed.
repo() {
  local r; r="$(mktemp -d -p "$TMP")"
  printf 'module %s\n\ngo 1.23\n' "${1:-example.com/minimal}" >"$r/go.mod"
  commit "$r"
  echo "$r"
}
commit() { (cd "$1" && { [ -d .git ] || { git init -q && git config core.hooksPath /dev/null; }; } \
  && git add -A && git -c user.name=t -c user.email=t@t.local commit -q --allow-empty -m wip); }
minimal() { # the minimal package the profile must accept
  cat >"$1/minimal.go" <<'EOF'
// Package minimal is the smallest package the go profile must accept.
package minimal

// Twice returns n added to itself.
func Twice(n int) int {
	return n + n
}
EOF
}
stamp() { bash "$S" "$1" --profile go "${@:2}"; }
stamp_quiet() { local log; log="$(mktemp -p "$TMP")"; stamp "$@" >"$log" 2>&1 || { cat "$log" >&2; return 1; }; }
drift() { KIT_DIR="$KIT" bash "$KIT/bin/check-drift.sh" "$1" 2>&1; }
contract() { printf '%s\n' "$2" >"$1/.quality/go-contract.json"; }
drift_line() { # drift_line OUTPUT NEEDLE...: a DRIFT: line holding every needle
  local out="$1" l n hit; shift
  while IFS= read -r l; do
    [[ "$l" == DRIFT:* ]] || continue
    hit=1; for n in "$@"; do [[ "$l" == *"$n"* ]] || hit=0; done
    [ "$hit" = 1 ] && return 0
  done <<<"$out"
  return 1
}

# --- a fresh go stamp writes the go file set, and nothing of the other profiles ---------------
R="$(repo)"
rc=0; out="$(stamp "$R" 2>&1)" || rc=$?
[ "$rc" = 0 ] && grep -qF "stamped $R (profile=go, kit=$KV)" <<<"$out" \
  && ok "go stamp exits 0 and names profile=go" || bad "go stamp exits 0 and names profile=go" "rc=$rc $out"
for f in .golangci.yml Makefile.quality .quality/go-contract.json; do
  [ -f "$R/$f" ] && ok "go stamp writes $f" || bad "go stamp writes $f" "missing"
done
cmp -s "$DIR/Makefile.quality" "$R/Makefile.quality" \
  && ok "Makefile.quality is the kit's go/Makefile.quality" || bad "Makefile.quality is the kit's go/Makefile.quality" "differs"
[ "$(grep -cx 'include Makefile.quality' "$R/Makefile")" = 1 ] \
  && ok "the root Makefile includes Makefile.quality once" || bad "the root Makefile includes Makefile.quality once" "$(cat "$R/Makefile")"
python3 - "$R/.quality-kit.json" "$KV" <<'PY' && ok ".quality-kit.json says profile go, runner make, an empty burn-down" || bad ".quality-kit.json says profile go, runner make, an empty burn-down" "$(cat "$R/.quality-kit.json")"
import json, sys
d = json.load(open(sys.argv[1]))
assert (d["profile"], d["runner"], d["version"]) == ("go", "make", sys.argv[2]), d
assert d["ruleOverrides"]["burnDown"] == {}, d
PY
stray=""
for f in package.json tsconfig.json tsconfig.quality.json oxlint.config.ts oxfmt.config.ts .github/workflows/quality.yml ruff.toml pyrightconfig.json; do
  [ -e "$R/$f" ] && stray="$stray $f"
done
[ -z "$stray" ] && ok "go stamp writes no TypeScript or Python artifact" || bad "go stamp writes no TypeScript or Python artifact" "$stray"
grep -q 'seed the burn-down' <<<"$out" && bad "go stamp names no burn-down seed" "$out" || ok "go stamp names no burn-down seed"

# --- the skeleton contract is stdlib-only ---------------------------------------------------
python3 - "$R/.quality/go-contract.json" <<'PY' && ok "the skeleton contract allows the standard library only" || bad "the skeleton contract allows the standard library only" "$(cat "$R/.quality/go-contract.json")"
import json, sys
assert json.load(open(sys.argv[1])) == {"systems": {"all": {"files": ["$all"], "allow": ["$gostd"]}}, "modules": {}}
PY

# --- generation is deterministic --------------------------------------------------------------
cp "$R/.golangci.yml" "$TMP/first.yml"
stamp_quiet "$R"; cp "$R/.golangci.yml" "$TMP/second.yml"
stamp_quiet "$R"
cmp -s "$TMP/first.yml" "$TMP/second.yml" && cmp -s "$TMP/second.yml" "$R/.golangci.yml" \
  && ok "re-stamping an unchanged contract renders byte-identical .golangci.yml" || bad "re-stamping an unchanged contract renders byte-identical .golangci.yml" "$(diff "$TMP/first.yml" "$R/.golangci.yml" || true)"
[ "$(grep -cx 'include Makefile.quality' "$R/Makefile")" = 1 ] \
  && ok "re-stamps keep one include line" || bad "re-stamps keep one include line" "$(cat "$R/Makefile")"

# --- the repo-owned contract survives re-stamps, and is never hashed ---------------------------
R="$(repo)"; stamp_quiet "$R"
OWN='{"systems": {"all": {"files": ["$all"], "allow": ["$gostd", "example.com/minimal"]}}, "modules": {"example.com/dep": "local stand-in dependency"}}'
contract "$R" "$OWN"; cp "$R/.quality/go-contract.json" "$TMP/own.json"
for flag in "" --force; do
  rc=0; stamp "$R" $flag >/dev/null 2>&1 || rc=$?
  [ "$rc" = 0 ] && cmp -s "$TMP/own.json" "$R/.quality/go-contract.json" \
    && ok "re-stamp ${flag:-without --force} keeps the repo's contract byte-identical" \
    || bad "re-stamp ${flag:-without --force} keeps the repo's contract byte-identical" "rc=$rc $(cat "$R/.quality/go-contract.json")"
done
! grep -q 'go-contract\.json' "$R/.quality/manifest.sha256" && grep -q '  \.golangci\.yml$' "$R/.quality/manifest.sha256" \
  && ok "the manifest hashes .golangci.yml and not the contract" || bad "the manifest hashes .golangci.yml and not the contract" "$(cat "$R/.quality/manifest.sha256")"

# --- a hand-edited .golangci.yml blocks a re-stamp without --force -----------------------------
echo '# hand edit' >>"$R/.golangci.yml"
rc=0; stamp "$R" >/dev/null 2>&1 || rc=$?
[ "$rc" = 65 ] && ok "a hand-edited .golangci.yml refuses a re-stamp (65)" || bad "a hand-edited .golangci.yml refuses a re-stamp (65)" "rc=$rc"
stamp_quiet "$R" --force
grep -q '# hand edit' "$R/.golangci.yml" && bad "--force re-renders .golangci.yml" "still hand-edited" || ok "--force re-renders .golangci.yml"

# --- a contract change changes the generated config --------------------------------------------
R="$(repo)"; stamp_quiet "$R"
if grep -q 'example.com/dep' "$R/.golangci.yml"; then bad "a contract module reaches .golangci.yml" "the skeleton render already names example.com/dep"; else
  contract "$R" '{"systems": {"all": {"files": ["$all"], "allow": ["$gostd"]}}, "modules": {"example.com/dep": "local stand-in dependency"}}'
  stamp_quiet "$R"
  grep -q 'example.com/dep' "$R/.golangci.yml" && ok "a contract module reaches .golangci.yml" || bad "a contract module reaches .golangci.yml" "$(cat "$R/.golangci.yml")"
fi

# --- a module without a reason is refused, by the stamp and by the drift gate -------------------
for why in '""' '"   "'; do
  R="$(repo)"; stamp_quiet "$R"
  contract "$R" "{\"systems\": {\"all\": {\"files\": [\"\$all\"], \"allow\": [\"\$gostd\"]}}, \"modules\": {\"example.com/dep\": $why}}"
  rc=0; err="$(stamp "$R" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" != 0 ] && grep -qF 'example.com/dep' <<<"$err" \
    && ok "stamp refuses a module whose reason is $why" || bad "stamp refuses a module whose reason is $why" "rc=$rc $err"
  rc=0; out="$(drift "$R")" || rc=$?
  [ "$rc" = 1 ] && drift_line "$out" .quality/go-contract.json example.com/dep \
    && ok "check-drift refuses a module whose reason is $why, naming it" || bad "check-drift refuses a module whose reason is $why, naming it" "rc=$rc $out"
done

# --- an unparseable or missing contract is refused ----------------------------------------------
R="$(repo)"; stamp_quiet "$R"
printf '{not json' >"$R/.quality/go-contract.json"
rc=0; out="$(drift "$R")" || rc=$?
[ "$rc" = 1 ] && drift_line "$out" .quality/go-contract.json \
  && ok "check-drift refuses an unparseable contract" || bad "check-drift refuses an unparseable contract" "rc=$rc $out"
rm "$R/.quality/go-contract.json"
rc=0; out="$(drift "$R")" || rc=$?
[ "$rc" = 1 ] && drift_line "$out" .quality/go-contract.json \
  && ok "check-drift refuses a missing contract" || bad "check-drift refuses a missing contract" "rc=$rc $out"

# --- a fresh go stamp of the minimal package is drift-clean -------------------------------------
M="$(repo)"; minimal "$M"; commit "$M"; stamp_quiet "$M"
rc=0; out="$(drift "$M")" || rc=$?
[ "$rc" = 0 ] && [ ! -e "$M/package.json" ] && [ ! -e "$M/tsconfig.json" ] && grep -qF "drift gate clean (kit $KV, profile go)" <<<"$out" \
  && ok "a fresh go stamp is drift-clean without package.json or tsconfig.json" || bad "a fresh go stamp is drift-clean without package.json or tsconfig.json" "rc=$rc $out"

# --- hand edits and stale renders fail the drift gate --------------------------------------------
R="$(repo)"; stamp_quiet "$R"; echo '# hand edit' >>"$R/.golangci.yml"
rc=0; out="$(drift "$R")" || rc=$?
[ "$rc" = 1 ] && drift_line "$out" .golangci.yml \
  && ok "a hand-edited .golangci.yml fails the drift gate" || bad "a hand-edited .golangci.yml fails the drift gate" "rc=$rc $out"

R="$(repo)"; stamp_quiet "$R"
contract "$R" '{"systems": {"all": {"files": ["$all"], "allow": ["$gostd"]}}, "modules": {"example.com/dep": "local stand-in dependency"}}'
rc=0; out="$(drift "$R")" || rc=$?
[ "$rc" = 1 ] && drift_line "$out" .golangci.yml \
  && ok "a contract edit without a re-stamp fails the drift gate" || bad "a contract edit without a re-stamp fails the drift gate" "rc=$rc $out"
stamp_quiet "$R"
rc=0; out="$(drift "$R")" || rc=$?
[ "$rc" = 0 ] && ok "the re-stamp after a contract edit is drift-clean" || bad "the re-stamp after a contract edit is drift-clean" "rc=$rc $out"

R="$(repo)"; stamp_quiet "$R"; echo 'lint: ; true' >>"$R/Makefile.quality"
rc=0; out="$(drift "$R")" || rc=$?
[ "$rc" = 1 ] && drift_line "$out" Makefile.quality \
  && ok "an edited Makefile.quality fails the drift gate" || bad "an edited Makefile.quality fails the drift gate" "rc=$rc $out"
R="$(repo)"; stamp_quiet "$R"; cp "$KIT/ts/quality.npm.yml" "$R/.github/workflows/quality.yml"
rc=0; out="$(drift "$R")" || rc=$?
[ "$rc" = 1 ] && drift_line "$out" quality.yml \
  && ok "a TS workflow in a go repo fails the drift gate" || bad "a TS workflow in a go repo fails the drift gate" "rc=$rc $out"

# --- go/Makefile.quality: targets and recipes ---------------------------------------------------
for line in 'validate: format-check lint vuln test-unit' 'validate-fast: format-check lint ratchet test-unit' 'FUZZTIME ?= 10s'; do
  grep -qxF "$line" "$DIR/Makefile.quality" && ok "Makefile.quality has: $line" || bad "Makefile.quality has: $line" "missing"
done
out="$(cd "$M" && make --no-print-directory -n test-unit 2>&1)"
[ "$out" = "go test -race -shuffle=on ./..." ] && ok "test-unit runs go test -race -shuffle=on ./..." || bad "test-unit runs go test -race -shuffle=on ./..." "$out"
out="$(cd "$M" && make --no-print-directory -n vuln 2>&1)"
grep -qF "golang.org/x/vuln/cmd/govulncheck@v$VULN" <<<"$out" \
  && ok "vuln runs govulncheck@v$VULN through the module system" || bad "vuln runs govulncheck@v$VULN through the module system" "$out"
rc=0; out="$(cd "$M" && make --no-print-directory -s ratchet 2>&1)" || rc=$?
[ "$rc" = 0 ] && [ "$out" = "ratchet: no burn-down entries" ] \
  && ok "make ratchet passes an empty burn-down" || bad "make ratchet passes an empty burn-down" "rc=$rc $out"

# lint refuses any golangci-lint but the pin, before it runs anything. The stub logs every argv.
mkdir -p "$TMP/stub"
cat >"$TMP/stub/golangci-lint" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$STUB_LOG"
[ "${1:-}" = --version ] && printf '%s\n' "$STUB_VERSION"
exit 0
EOF
chmod +x "$TMP/stub/golangci-lint"
lint_with() { # lint_with VERSION-LINE: run make lint in $M against the stub; sets rc, out, log
  log="$(mktemp -p "$TMP")"; rc=0
  out="$(cd "$M" && STUB_LOG="$log" STUB_VERSION="$1" PATH="$TMP/stub:$PATH" make --no-print-directory lint 2>&1)" || rc=$?
}
lint_with "golangci-lint has version 9.9.9 built with go1.24.0 from deadbeef on 2025-01-01T00:00:00Z"
[ "$rc" != 0 ] && grep -qF "$PIN" <<<"$out" && ! grep -q '^run\b' "$log" \
  && ok "lint refuses golangci-lint 9.9.9 without running it" || bad "lint refuses golangci-lint 9.9.9 without running it" "rc=$rc out=$out argv=$(cat "$log")"
lint_with "golangci-lint has version ${PIN}0 built with go1.24.0 from deadbeef on 2025-01-01T00:00:00Z"
[ "$rc" != 0 ] && ! grep -q '^run\b' "$log" \
  && ok "lint refuses golangci-lint ${PIN}0 (the pin is not a prefix match)" || bad "lint refuses golangci-lint ${PIN}0 (the pin is not a prefix match)" "rc=$rc argv=$(cat "$log")"
lint_with "golangci-lint has version v$PIN built with go1.24.0 from (unknown, mod sum: \"h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\") on (unknown)"
[ "$rc" = 0 ] && grep -qx 'run ./...' "$log" \
  && ok "lint runs a go-installed v$PIN" || bad "lint runs a go-installed v$PIN" "rc=$rc out=$out argv=$(cat "$log")"

# --- go available ----------------------------------------------------------------------------
if ! command -v go >/dev/null 2>&1; then
  echo "SKIP go profile cases that run go (no go on PATH)"
  [ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
  exit 0
fi

# fuzz runs every Fuzz target for FUZZTIME. fuzz_target REPO PKG NAME BODY writes PKG/PKG_test.go.
fuzz_target() {
  mkdir -p "$1/$2"; printf 'package %s\n' "$2" >"$1/$2/$2.go"
  cat >"$1/$2/$2_test.go" <<EOF
package $2

import (
	"os"
	"path/filepath"
	"testing"
)

func $3(f *testing.F) {
	f.Fuzz(func(t *testing.T, _ []byte) {
		$4
		if err := os.WriteFile(filepath.Join(os.Getenv("FUZZ_MARK"), "$3"), nil, 0o600); err != nil {
			t.Fatal(err)
		}
	})
}
EOF
}
F="$(repo example.com/fz)"; stamp_quiet "$F"
fuzz_target "$F" a FuzzA ""; fuzz_target "$F" b FuzzB ""
mark="$(mktemp -d -p "$TMP")"
rc=0; out="$(cd "$F" && FUZZ_MARK="$mark" make --no-print-directory fuzz FUZZTIME=1x 2>&1)" || rc=$?
[ "$rc" = 0 ] && [ -e "$mark/FuzzA" ] && [ -e "$mark/FuzzB" ] \
  && ok "make fuzz runs every Fuzz target" || bad "make fuzz runs every Fuzz target" "rc=$rc marks=$(ls "$mark") $out"
fuzz_target "$F" c FuzzC 't.Fatal("FuzzC always fails")'
rc=0; out="$(cd "$F" && FUZZ_MARK="$mark" make --no-print-directory fuzz FUZZTIME=1x 2>&1)" || rc=$?
[ "$rc" != 0 ] && ok "make fuzz fails when a target fails" || bad "make fuzz fails when a target fails" "rc=$rc $out"
rc=0; out="$(cd "$M" && make --no-print-directory fuzz FUZZTIME=1x 2>&1)" || rc=$?
[ "$rc" = 0 ] && ok "make fuzz passes a repo with no Fuzz target" || bad "make fuzz passes a repo with no Fuzz target" "rc=$rc $out"

# --- go and the pinned golangci-lint available -------------------------------------------------
GL="${GOLANGCI_LINT_BIN:-$(command -v golangci-lint 2>/dev/null || true)}"
if [ -z "$GL" ] || ! case "$("$GL" --version 2>&1 || true)" in *"golangci-lint has version $PIN "* | *"golangci-lint has version v$PIN "*) true ;; *) false ;; esac; then
  echo "SKIP go profile cases that run golangci-lint (set GOLANGCI_LINT_BIN to golangci-lint $PIN, or put it on PATH)"
  [ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
  exit 0
fi
GLPATH="$(CDPATH= cd "$(dirname "$GL")" && pwd):$PATH"

# depguard REPO: the repo-relative file of every depguard issue, one per line ("!" when the run failed).
depguard() {
  local j; j="$(mktemp -p "$TMP")"
  (cd "$1" && "$GL" run --issues-exit-code=0 --output.json.path="$j" ./... >/dev/null 2>&1) || { echo "!"; return 0; }
  python3 - "$j" "$1" <<'PY'
import json, os, sys
for i in json.load(open(sys.argv[1])).get("Issues") or []:
    if i["FromLinter"] == "depguard":
        print(os.path.relpath(os.path.join(sys.argv[2], i["Pos"]["Filename"]), sys.argv[2]))
PY
}
pkg() { # pkg REPO NAME [IMPORT]: package NAME, importing IMPORT when given
  mkdir -p "$1/$2"
  if [ -n "${3:-}" ]; then
    printf '// Package %s uses b.\npackage %s\n\nimport "example.com/m/b"\n\n// Value returns b'"'"'s value.\nfunc Value() int { return b.Value() }\n' "$2" "$2" >"$1/$2/$2.go"
  else
    printf '// Package %s is a dependency.\npackage %s\n\n// Value returns one.\nfunc Value() int { return 1 }\n' "$2" "$2" >"$1/$2/$2.go"
  fi
}
D="$(repo example.com/m)"; pkg "$D" b; pkg "$D" a example.com/m/b; stamp_quiet "$D"
hits="$(depguard "$D")"
grep -qx 'a/a.go' <<<"$hits" && ok "the skeleton denies a non-stdlib import" || bad "the skeleton denies a non-stdlib import" "depguard: [$hits]"
contract "$D" '{"systems": {"all": {"files": ["$all"], "allow": ["$gostd", "example.com/m/b"]}}, "modules": {}}'; stamp_quiet "$D"
hits="$(depguard "$D")"
[ -z "$hits" ] && ok "a system allow entry lifts the denial" || bad "a system allow entry lifts the denial" "depguard: [$hits]"
contract "$D" '{"systems": {"all": {"files": ["$all"], "allow": ["$gostd"]}}, "modules": {"example.com/m/b": "sibling package standing in for a dependency"}}'; stamp_quiet "$D"
hits="$(depguard "$D")"
[ -z "$hits" ] && ok "a contract module lifts the denial" || bad "a contract module lifts the denial" "depguard: [$hits]"
pkg "$D" bother
mkdir -p "$D/b/sub"
printf 'package sub\n\nfunc Value() int { return 1 }\n' >"$D/b/sub/sub.go"
mkdir -p "$D/prefix" "$D/nested"
printf 'package prefix\nimport "example.com/m/bother"\nvar _ = bother.Value\n' >"$D/prefix/prefix.go"
printf 'package nested\nimport "example.com/m/b/sub"\nvar _ = sub.Value\n' >"$D/nested/nested.go"
hits="$(depguard "$D")"
grep -qx 'prefix/prefix.go' <<<"$hits" && ! grep -qx 'nested/nested.go' <<<"$hits" && ! grep -qx 'a/a.go' <<<"$hits" \
  && ok "a module allows its root and subpackages but not a sibling prefix" || bad "a module allows its root and subpackages but not a sibling prefix" "depguard: [$hits]"
pkg "$D" c example.com/m/b
contract "$D" '{"systems": {"alpha": {"files": ["**/a/*.go"], "allow": ["$gostd", "example.com/m/b"]}, "gamma": {"files": ["**/c/*.go"], "allow": ["$gostd"]}}, "modules": {}}'; stamp_quiet "$D"
hits="$(depguard "$D")"
grep -qx 'c/c.go' <<<"$hits" && ! grep -qx 'a/a.go' <<<"$hits" \
  && ok "each system is its own depguard rule" || bad "each system is its own depguard rule" "depguard: [$hits]"

# make validate passes the minimal package, and fails once it calls exec.Command.
rc=0; out="$(cd "$M" && PATH="$GLPATH" make --no-print-directory validate 2>&1)" || rc=$?
[ "$rc" = 0 ] && ok "make validate passes the minimal package" || bad "make validate passes the minimal package" "rc=$rc $out"
cat >>"$M/minimal.go" <<'EOF'

// Truth builds a command that runs true.
func Truth() *exec.Cmd {
	return exec.Command("true")
}
EOF
sed -i 's/^package minimal$/package minimal\n\nimport "os\/exec"/' "$M/minimal.go"
rc=0; out="$(cd "$M" && PATH="$GLPATH" make --no-print-directory validate 2>&1)" || rc=$?
[ "$rc" != 0 ] && ok "make validate refuses exec.Command" || bad "make validate refuses exec.Command" "rc=$rc $out"

# format-check detects, format fixes.
P="$(repo example.com/f)"; stamp_quiet "$P"
printf '// Package f is formatted by make format.\npackage f\n\n// F prints a line.\nfunc F() {\n\n\tprintln()\n}\n' >"$P/f.go"
printf 'package f\n\nimport (\n\t"strings"\n\t"fmt"\n\t"os"\n)\n\n// G prints g.\nfunc G() { fmt.Println(strings.ToUpper("g")) }\n' >"$P/g.go"
cp "$P/f.go" "$TMP/f.go"; cp "$P/g.go" "$TMP/g.go"
rc=0; out="$(cd "$P" && PATH="$GLPATH" make --no-print-directory format-check 2>&1)" || rc=$?
[ "$rc" != 0 ] && cmp -s "$P/f.go" "$TMP/f.go" && cmp -s "$P/g.go" "$TMP/g.go" \
  && ok "format-check refuses unformatted files and leaves them alone" || bad "format-check refuses unformatted files and leaves them alone" "rc=$rc $out"
rc=0; (cd "$P" && PATH="$GLPATH" make --no-print-directory format >/dev/null 2>&1) || rc=$?
python3 - "$P/f.go" "$P/g.go" "$rc" <<'PY' && ok "format applies gofumpt and goimports" || bad "format applies gofumpt and goimports" "rc=$rc $(cat "$P/f.go" "$P/g.go")"
import sys
f, g = (open(p).read() for p in sys.argv[1:3])
assert sys.argv[3] == "0", sys.argv[3]
assert "func F() {\n\n" not in f, f
assert g.index('"fmt"') < g.index('"strings"'), g
assert '"os"' not in g, g
PY
rc=0; out="$(cd "$P" && PATH="$GLPATH" make --no-print-directory format-check 2>&1)" || rc=$?
[ "$rc" = 0 ] && ok "format-check passes after make format" || bad "format-check passes after make format" "rc=$rc $out"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
