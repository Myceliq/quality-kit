#!/usr/bin/env bash
# What: each fixture pair in go/rule-fixtures/<linter>[-<case>]/ proves its rule:
#       golangci-lint with the generated config reports exactly <linter> on incorrect.go
#       and nothing on correct.go. The linter is the dir name up to its first "-"
#       (forbidigo-readall -> forbidigo, govet-fieldalignment -> govet). Every rule the
#       config sets beyond a linter's defaults (CONFIGURED below) must have its fixture dir.
# Where: quality-kit/go.
# Why:  a configured rule only gates what golangci-lint actually reports for it. Under
#       `default: all`, an incorrect example that trips a second linter proves nothing
#       about the first, and a missing half proves nothing at all.
#       Each half is linted as its own module (go.mod written here, `go <GO_VERSION>`)
#       holding that half plus any other files in the fixture dir (support packages),
#       which must lint clean too. The config is bin/go-config.py's output for
#       rule-fixtures/contract.json; a fixture's `place` file puts its halves in a subdir.
# Usage: bash go/golangci-rules.test.sh     (GOLANGCI_BIN overrides the binary)
# Exit:  0 all PASS (or SKIP: no golangci-lint), 1 any FAIL, 2 golangci-lint is not the pin
#        or was not found.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=go/PINS
. "$DIR/PINS"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

# need_pin BIN — exit 2 unless BIN is the pinned golangci-lint: another version can
# change what a linter reports, so its PASS would prove nothing about the pin.
need_pin() {
  local v
  v="$("$1" --version 2>&1 || true)"
  case "$v" in
    "golangci-lint has version $GOLANGCI_VERSION "*) ;;
    *) echo "FAIL golangci-lint is the pinned $GOLANGCI_VERSION: $1 reports '$v'"; exit 2 ;;
  esac
}

if [ -n "${GOLANGCI_BIN:-}" ]; then GL="$GOLANGCI_BIN"
elif command -v golangci-lint >/dev/null 2>&1; then GL=golangci-lint
else
  echo "SKIP golangci-lint rule fixtures (set GOLANGCI_BIN to golangci-lint $GOLANGCI_VERSION)"
  exit 0
fi
# Absolute, once, before any cd: lint runs the binary from inside each fixture module.
GL="$(command -v "$GL")" || { echo "FAIL golangci-lint is runnable: ${GOLANGCI_BIN:-golangci-lint} not found"; exit 2; }
case "$GL" in /*) ;; *) GL="$PWD/$GL" ;; esac
need_pin "$GL"
ok "golangci-lint is the pinned $GOLANGCI_VERSION"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export GOTOOLCHAIN=local # a Go older than the pin fails loudly here instead of downloading one

FX="$DIR/rule-fixtures"
CFG="$TMP/golangci.yml"
# The generated config, as a stamped repo gets it: the base plus depguard rules from the contract.
python3 -I "$DIR/../bin/go-config.py" "$DIR/.." "$FX" "$FX/contract.json" >"$CFG"
MODULE="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["module"])' "$FX/contract.json")"

# lint W — "<linter>|<file>:<line>: <text>" per issue golangci-lint reports on the module in
# W, or one "error|..." line when golangci-lint itself fails.
lint() {
  local rc=0
  (cd "$1" && "$GL" run --config "$CFG" --output.json.path stdout --show-stats=false \
    --issues-exit-code 0 --max-issues-per-linter 0 --max-same-issues 0 --uniq-by-line=false \
    ./... >"$1.json" 2>"$1.err") || rc=$?
  if [ "$rc" != 0 ]; then
    echo "error|golangci-lint exited $rc: $(grep -v 'level=warning' "$1.err" | tail -5 | tr '\n' ' ')"
    return 0
  fi
  # $(...) callers run without set -e: a parse failure must read as an error, never as no issues.
  python3 -I - "$1.json" 2>/dev/null <<'PY' || echo "error|cannot parse golangci-lint JSON for $(basename "$1")"
import json, os, sys
for i in json.load(open(sys.argv[1])).get("Issues") or []:
    p = i["Pos"]
    text = " ".join(i["Text"].split())  # typecheck texts span lines; one issue per line
    print(f'{i["FromLinter"]}|{os.path.basename(p["Filename"])}:{p["Line"]}: {text}')
PY
}

# check_dir D — one problem per line for fixture dir D; prints nothing when its pair holds.
# Each half runs in its own mktemp dir: check_dir runs inside $(...), so no counter advances.
check_dir() {
  local d="$1" linter half w dest issues raised want what
  linter="$(basename "$d")"; linter="${linter%%-*}"
  for half in incorrect correct; do
    if [ ! -f "$d/$half.go" ]; then echo "missing $half.go"; continue; fi
    w="$(mktemp -d -p "$TMP")"
    cp -R "$d/." "$w/"
    rm -f "$w/incorrect.go" "$w/correct.go" "$w/go.mod" "$w/go.sum"
    # An optional `place` file names the module-relative dir the half lives in (a depguard
    # system's directory); else the module root.
    dest="$w"; [ -f "$d/place" ] && dest="$w/$(head -n 1 "$d/place")"
    mkdir -p "$dest"
    cp "$d/$half.go" "$dest/"
    printf 'module %s\n\ngo %s\n' "$MODULE" "$GO_VERSION" >"$w/go.mod"
    issues="$(lint "$w")"
    raised="$(cut -d'|' -f1 <<<"$issues" | sed '/^$/d' | sort -u | tr '\n' ' ')"
    raised="[${raised% }]"
    if [ "$half" = incorrect ]; then want="[$linter]"; else want="[]"; fi
    [ "$raised" = "$want" ] && continue
    what="$(cut -s -d'|' -f2- <<<"$issues" | paste -sd';' -)"
    if [ "$half" = incorrect ]; then echo "incorrect.go raised $raised, want exactly $want${what:+: $what}"
    else echo "correct.go raised $raised, want nothing${what:+: $what}"; fi
  done
}

# The rules the config sets beyond a linter's defaults, each needing its fixture dir: every
# linter with a settings block, forbidigo once per forbid pattern, and govet as fieldalignment
# (the enable-all analyzer behind hand-ordered structs). funlen, gocognit, cyclop, nestif and
# dupl run at their defaults, so they are not here. nolintlint has one entry per setting.
# A settings block for a linter missing from this list, or a forbid pattern without its
# forbidigo-* entry, fails the run; so does any exclusion (linters.exclusions or a top-level
# issues: block), since one would switch a rule off without a fixture noticing.
CONFIGURED=(depguard forbidigo-print forbidigo-readall govet-fieldalignment nolintlint nolintlint-specific)

# cross_check CFG FX — "<name>|<why>" per CONFIGURED entry with no fixture dir in FX, per
# settings block or forbid pattern in CFG that CONFIGURED does not account for, and per
# exclusion block. CFG is read as block-style YAML by indentation (the stdlib has no YAML
# parser); flow style under linters.settings is reported rather than misread.
cross_check() {
  python3 -I - "$1" "$2" "${CONFIGURED[@]}" 2>/dev/null <<'PY' || echo "error|cannot read linters.settings of $1"
import os, re, sys
cfg, fx, want = sys.argv[1], sys.argv[2], sys.argv[3:]
# A mapping key, plain or quoted, then ":" and the end of the line or a value.
KEY = re.compile(r"""(?:"([^"]*)"|'([^']*)'|([^\s'"#][^:#]*?))\s*:(?:\s+(.*))?$""")
SETTINGS, FORBID = ["linters", "settings"], ["linters", "settings", "forbidigo", "forbid"]
stack, blocks, patterns, seen, scalar, out = [], set(), 0, False, None, []
for raw in open(cfg):
    line = raw.rstrip("\n")
    body = line.lstrip(" ")
    ind = len(line) - len(body)
    if scalar is not None:  # inside a | or > block scalar: its lines are text, not keys
        if not body or ind > scalar:
            continue
        scalar = None
    if not body or body.startswith("#"):
        continue
    if body == "-" or body.startswith("- "):  # a list item: count it, then read what follows "- "
        while stack and stack[-1][0] > ind:
            stack.pop()
        if [k for _, k in stack] == FORBID:
            patterns += 1
        body = body[1:].lstrip(" ")
        ind = len(line) - len(body)
        if not body or body.startswith("#"):
            continue
    m = KEY.match(body)
    if not m:
        continue  # a scalar list item
    while stack and stack[-1][0] >= ind:
        stack.pop()
    stack.append((ind, next(g for g in m.groups()[:3] if g is not None)))
    path, value = [k for _, k in stack], (m.group(4) or "").strip()
    if path == SETTINGS:
        seen = True
    if path[:2] == SETTINGS and len(path) == 3:
        blocks.add(path[2])
    # Flow style where it would hide a settings block or a forbid pattern (depguard's lists may be flow).
    if (path[:2] == SETTINGS and len(path) <= 3 or path == FORBID) and value[:1] in ("{", "["):
        out.append(f"{'.'.join(path)}|is flow style, which this check does not read; write it as block YAML")
    if path in (["linters", "exclusions"], ["issues"]):
        out.append(f"{'.'.join(path)}|is an exclusion block; the strict profile ships none")
    if re.match(r"[|>][-+0-9]*(\s+#.*)?$", value):
        scalar = ind
if not seen:
    sys.exit(1)
for o in out:
    print(o)
for w in want:
    if not os.path.isdir(os.path.join(fx, w)):
        print(f"{w}|configured but has no fixture dir go/rule-fixtures/{w}")
for b in sorted(blocks - {w.split("-")[0] for w in want}):
    print(f"{b}|has a settings block but is not in CONFIGURED")
n = sum(w.startswith("forbidigo-") for w in want)
if patterns != n:
    print(f"forbidigo|{patterns} forbid patterns but {n} forbidigo-* entries in CONFIGURED")
PY
}

for d in "$FX"/*/; do
  [ -d "$d" ] || continue # an empty rule-fixtures/: the cross-check below fails it
  d="${d%/}" name="$(basename "$d")"
  out="$(check_dir "$d")"
  if [ -z "$out" ]; then ok "$name"; else
    while IFS= read -r l; do bad "$name" "$l"; done <<<"$out"
  fi
done

LABEL="every rule configured beyond defaults has a fixture dir"
out="$(cross_check "$CFG" "$FX")"
if [ -z "$out" ]; then ok "$LABEL"; else
  while IFS='|' read -r c detail; do bad "$LABEL" "$c: $detail"; done <<<"$out"
fi

# Self-checks, on throwaway fixture dirs under $TMP (never go/rule-fixtures/).
A="$TMP/arms"
mkdir -p "$A/forbidigo-ok" "$A/forbidigo-two" "$A/forbidigo-half"
cat >"$A/forbidigo-ok/incorrect.go" <<'GO'
// Package fx is a self-check fixture of the rule runner.
package fx

import (
	"fmt"
	"io"
)

// Read reads r whole.
func Read(r io.Reader) ([]byte, error) {
	b, err := io.ReadAll(r)
	if err != nil {
		return nil, fmt.Errorf("read: %w", err)
	}

	return b, nil
}
GO
cat >"$A/forbidigo-ok/correct.go" <<'GO'
// Package fx is a self-check fixture of the rule runner.
package fx

// Name names the fixture.
const Name = "fx"
GO
cp "$A/forbidigo-ok/correct.go" "$A/forbidigo-two/"
cat >"$A/forbidigo-two/incorrect.go" <<'GO'
// Package fx is a self-check fixture of the rule runner.
package fx

import "io"

// Read reads r whole; the unwrapped error trips wrapcheck as well as forbidigo.
func Read(r io.Reader) ([]byte, error) {
	return io.ReadAll(r)
}
GO
cp "$A/forbidigo-ok/incorrect.go" "$A/forbidigo-half/"

# The armed control: a sound pair passes, so the FAIL arms below are not vacuous.
got="$(check_dir "$A/forbidigo-ok")"
[ -z "$got" ] && ok "arm: a pair that holds passes" || bad "arm: a pair that holds passes" "${got//$'\n'/ }"

got="$(check_dir "$A/forbidigo-two")"
grep -q '^incorrect.go raised \[forbidigo wrapcheck\], want exactly \[forbidigo\]' <<<"$got" \
  && ok "arm: an incorrect.go tripping two linters fails" \
  || bad "arm: an incorrect.go tripping two linters fails" "check reported: ${got//$'\n'/ }"

got="$(check_dir "$A/forbidigo-half")"
grep -qx 'missing correct.go' <<<"$got" \
  && ok "arm: a fixture dir missing correct.go fails" \
  || bad "arm: a fixture dir missing correct.go fails" "check reported: ${got//$'\n'/ }"

printf '#!/bin/sh\necho "golangci-lint has version 2.0.0 built with go1.24.0 from 0000000 on 2025-03-17T00:00:00Z"\n' >"$TMP/stub-golangci"
chmod +x "$TMP/stub-golangci"
rc=0; out="$(need_pin "$TMP/stub-golangci" 2>&1)" || rc=$?
[ "$rc" = 2 ] && grep -q "^FAIL golangci-lint is the pinned $GOLANGCI_VERSION: .* reports 'golangci-lint has version 2.0.0 " <<<"$out" \
  && ok "arm: a golangci-lint other than the pin exits 2" \
  || bad "arm: a golangci-lint other than the pin exits 2" "exit $rc: ${out//$'\n'/ }"

# A golangci-lint that reports the pin but prints invalid JSON must fail a correct.go, never pass it.
printf '#!/bin/sh\nif [ "$1" = --version ]; then echo "golangci-lint has version %s built with go0 from 0 on 0"; else echo "{not json"; fi\n' \
  "$GOLANGCI_VERSION" >"$TMP/stub-badjson"
chmod +x "$TMP/stub-badjson"
got="$(GL="$TMP/stub-badjson" check_dir "$A/forbidigo-ok")"
grep -q '^correct.go raised \[error\], want nothing: cannot parse golangci-lint JSON for ' <<<"$got" \
  && ok "arm: unparseable golangci-lint JSON fails a correct.go" \
  || bad "arm: unparseable golangci-lint JSON fails a correct.go" "check reported: ${got//$'\n'/ }"

# The cross-check, on copies of the config and fixtures: each way a rule could go unproved
# must be named.
# after LINE TEXT — stdin with TEXT (may span lines) after each line equal to LINE. POSIX awk;
# ENVIRON rather than -v, so a backslash in TEXT stays literal.
after() { L="$1" T="$2" awk '{ print } $0 == ENVIRON["L"] { print ENVIRON["T"] }'; }
# xarm LABEL ERE CFG [FX] — the arm passes when cross_check reports a line matching ERE.
xarm() {
  grep -qE "$2" <<<"$(cross_check "$3" "${4:-$FX}")" && ok "arm: $1" || bad "arm: $1" "not reported"
}
C="$TMP/cfg-arm.yml" NOPAT='^forbidigo\|3 forbid patterns but 2 forbidigo-\* entries'
cp -R "$FX" "$TMP/fx-arm"; rm -r "$TMP/fx-arm/nolintlint"
xarm "a configured rule with no fixture dir fails" '^nolintlint\|configured but has no fixture dir' "$CFG" "$TMP/fx-arm"
after '  settings:' $'    funlen:\n      lines: 40' <"$CFG" >"$C"
xarm "a settings block missing from CONFIGURED fails" '^funlen\|has a settings block but is not in CONFIGURED' "$C"
after '  settings:' $'    "funlen":\n      lines: 40' <"$CFG" >"$C"
xarm "a quoted settings key missing from CONFIGURED fails" '^funlen\|has a settings block but is not in CONFIGURED' "$C"
after '      forbid:' '        - pattern: ^os\.Exit$' <"$CFG" >"$C"
xarm "a forbid pattern with no forbidigo-* entry fails" "$NOPAT" "$C"
after '      forbid:' '        - ^os\.Exit$' <"$CFG" >"$C"
xarm "a bare-string forbid pattern with no forbidigo-* entry fails" "$NOPAT" "$C"
after '      forbid:' $'        - msg: no exits\n          pattern: ^os\\.Exit$' <"$CFG" >"$C"
xarm "a msg-first forbid pattern with no forbidigo-* entry fails" "$NOPAT" "$C"
after '  settings:' '    funlen: {lines: 40}' <"$CFG" >"$C"
xarm "a flow-style settings block fails" '^linters\.settings\.funlen\|is flow style' "$C"
after 'linters:' $'  exclusions:\n    presets: [comments]' <"$CFG" >"$C"
xarm "a linters.exclusions block fails" '^linters\.exclusions\|is an exclusion block' "$C"
{ cat "$CFG"; printf 'issues:\n  max-same-issues: 0\n'; } >"$C"
xarm "a top-level issues block fails" '^issues\|is an exclusion block' "$C"
# formatters: is the generated config's last top-level key, so this lands under it.
{ cat "$CFG"; printf '  settings:\n    gofumpt:\n      extra-rules: true\n'; } >"$C"
got="$(cross_check "$C" "$FX")"
[ -z "$got" ] && ok "arm: a formatters.settings block is not read as a linter's" \
  || bad "arm: a formatters.settings block is not read as a linter's" "check reported: ${got//$'\n'/ }"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
