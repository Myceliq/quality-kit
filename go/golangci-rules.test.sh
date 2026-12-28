#!/usr/bin/env bash
# What: each fixture pair in go/rule-fixtures/<linter>[-<case>]/ proves its rule:
#       golangci-lint with the generated config reports exactly <linter>, and only in
#       incorrect.go itself, on the incorrect half, and nothing on the correct half. The linter is the dir name up to its first "-"
#       (forbidigo-readall -> forbidigo, govet-enable-all -> govet). Every rule the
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
# Exit:  0 all PASS, or a SKIP when golangci-lint or the pinned go is missing and
#        KIT_SELFTEST_NO_TOOLCHAIN is set; 1 any FAIL, a missing tool without that opt-out
#        included (go/toolchain-test.sh); 2 golangci-lint is not the pin.
# selftest-lane: golangci-lint
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=go/PINS
. "$DIR/PINS"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
# shellcheck source=go/toolchain-test.sh
. "$DIR/toolchain-test.sh"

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

# A golangci-lint that is there but not the pin is refused (exit 2) wherever this runs. One that is not
# there at all, or a go that is not the pin (golangci-lint loads packages with it), is go/toolchain-test.sh's
# call: a FAIL, or a SKIP under the explicit KIT_SELFTEST_NO_TOOLCHAIN opt-out.
missing="$(go_missing go)"
if [ -n "${GOLANGCI_BIN:-}" ]; then GL="$GOLANGCI_BIN"
elif command -v golangci-lint >/dev/null 2>&1; then GL=golangci-lint
else GL="" missing="golangci-lint${missing:+ $missing}"
fi
if [ -n "$GL" ]; then
  # Absolute, once, before any cd: lint runs the binary from inside each fixture module.
  GL="$(command -v "$GL")" || { echo "FAIL golangci-lint is runnable: ${GOLANGCI_BIN:-golangci-lint} not found"; exit 2; }
  case "$GL" in /*) ;; *) GL="$PWD/$GL" ;; esac
  need_pin "$GL"
  ok "golangci-lint is the pinned $GOLANGCI_VERSION"
fi
if [ -n "$missing" ]; then
  go_unavailable "golangci-lint rule fixtures" "$missing"
  [ "$fail" = 0 ] && exit 0 || { echo FAILURES; exit 1; }
fi

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export GOTOOLCHAIN=local # a Go older than the pin fails loudly here instead of downloading one

FX="$DIR/rule-fixtures"
CFG="$TMP/golangci.yml"
# The generated config, as a stamped repo gets it: the base plus depguard rules from the contract.
python3 -I "$DIR/../bin/go-config.py" "$DIR/.." "$FX" "$FX/contract.json" >"$CFG"
MODULE="$(python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["module"])' "$FX/contract.json")"

# lint W — "<linter>|<file>|<line>: <text>" per issue golangci-lint reports on the module in W,
# <file> relative to W, or one "error|..." line when golangci-lint itself fails.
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
  python3 -I - "$1.json" "$1" 2>/dev/null <<'PY' || echo "error|cannot parse golangci-lint JSON for $(basename "$1")"
import json, os, sys
for i in json.load(open(sys.argv[1])).get("Issues") or []:
    p = i["Pos"]
    text = " ".join(i["Text"].split())  # typecheck texts span lines; one issue per line
    print(f'{i["FromLinter"]}|{os.path.relpath(os.path.join(sys.argv[2], p["Filename"]), sys.argv[2])}|{p["Line"]}: {text}')
PY
}

# check_dir D — one problem per line for fixture dir D; prints nothing when its pair holds.
# Each half runs in its own mktemp dir: check_dir runs inside $(...), so no counter advances.
check_dir() {
  local d="$1" linter half w dest rel issues raised want what
  linter="$(basename "$d")"; linter="${linter%%-*}"
  for half in incorrect correct; do
    if [ ! -f "$d/$half.go" ]; then echo "missing $half.go"; continue; fi
    w="$(mktemp -d -p "$TMP")"
    cp -R "$d/." "$w/"
    rm -f "$w/incorrect.go" "$w/correct.go" "$w/go.mod" "$w/go.sum"
    # An optional `place` file names the module-relative dir the half lives in (a depguard
    # system's directory); else the module root.
    rel="$half.go"; [ -f "$d/place" ] && rel="$(head -n 1 "$d/place")/$half.go"
    dest="$(dirname "$w/$rel")"
    mkdir -p "$dest"
    cp "$d/$half.go" "$dest/"
    printf 'module %s\n\ngo %s\n' "$MODULE" "$GO_VERSION" >"$w/go.mod"
    issues="$(lint "$w")"
    # each linter with the file it reported in: the right linter in a support file is not a pass
    raised="$(awk -F'|' 'NF { print ($1 == "error") ? "error" : $1 "|" $2 }' <<<"$issues" | sort -u | tr '\n' ' ')"
    raised="[${raised% }]"
    if [ "$half" = incorrect ]; then want="[$linter|$rel]"; else want="[]"; fi
    [ "$raised" = "$want" ] && continue
    what="$(cut -s -d'|' -f2- <<<"$issues" | paste -sd';' -)"
    if [ "$half" = incorrect ]; then echo "incorrect.go raised $raised, want exactly $want${what:+: $what}"
    else echo "correct.go raised $raised, want nothing${what:+: $what}"; fi
  done
}

# The rules the config sets beyond a linter's defaults, each needing its fixture dir: every
# linter with a settings block, forbidigo once per forbid pattern, and govet once for both its
# settings (shadow is reported, so enable-all is on; fieldalignment is not, so its disable holds). funlen, gocognit, cyclop, nestif and
# dupl run at their defaults, so they are not here. nolintlint has one entry per setting.
# A settings block for a linter missing from this list, or a forbid pattern without its
# forbidigo-* entry, fails the run; so does an exclusion rule beyond EXCLUDED's count, any other
# linters.exclusions key, or a top-level issues: block, since one would switch a rule off without
# a fixture noticing.
CONFIGURED=(depguard forbidigo-exec forbidigo-print forbidigo-readall govet-enable-all nolintlint nolintlint-specific)
# The fixtures that prove an exclusion rule (linters.exclusions.rules): one entry per rule, so a rule added
# without a pair that proves what it drops and what it keeps fails the cross-check.
EXCLUDED=(forbidigo-exec forbidigo-readall funlen-test wsl_v5-test exhaustruct_v5-test)

# cross_check CFG FX — "<name>|<why>" per CONFIGURED entry with no fixture dir in FX, per
# settings block or forbid pattern in CFG that CONFIGURED does not account for, and per
# exclusion block. CFG is read as block-style YAML by indentation (the stdlib has no YAML
# parser); flow style under linters.settings is reported rather than misread.
cross_check() {
  python3 -I - "$1" "$2" "${#EXCLUDED[@]}" "${EXCLUDED[@]}" "${CONFIGURED[@]}" 2>/dev/null <<'PY' || echo "error|cannot read linters.settings of $1"
import os, re, sys
cfg, fx, n_excluded = sys.argv[1], sys.argv[2], int(sys.argv[3])
excluded, want = sys.argv[4 : 4 + n_excluded], sys.argv[4 + n_excluded :]
EXCL = ["linters", "exclusions"]
exclusion_rules = 0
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
        # each `- ...` item under linters.exclusions.rules is one rule, counted here (the
        # rules: key itself is a mapping key and is not counted); the arms below pin both ways
        if [k for _, k in stack] == EXCL + ["rules"]:
            exclusion_rules += 1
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
    if path == ["issues"] or (path[:2] == EXCL and len(path) == 3 and path[2] != "rules"):
        out.append(f"{'.'.join(path)}|is an exclusion block; the strict profile ships only fixture-proved linters.exclusions.rules")
    if path == EXCL + ["rules"] and value[:1] in ("{", "["):
        out.append(f"{'.'.join(path)}|is flow style, which this check does not read; write it as block YAML")
    if re.match(r"[|>][-+0-9]*(\s+#.*)?$", value):
        scalar = ind
if not seen:
    sys.exit(1)
for o in out:
    print(o)
for w in want:
    if not os.path.isdir(os.path.join(fx, w)):
        print(f"{w}|configured but has no fixture dir go/rule-fixtures/{w}")
# an EXCLUDED entry only in EXCLUDED would otherwise go unrun without a word: the loop over
# rule-fixtures/ runs only the dirs that are there
for w in excluded:
    if w not in want and not os.path.isdir(os.path.join(fx, w)):
        print(f"{w}|proves an exclusion rule but has no fixture dir go/rule-fixtures/{w}")
for b in sorted(blocks - {w.split("-")[0] for w in want}):
    print(f"{b}|has a settings block but is not in CONFIGURED")
n = sum(w.startswith("forbidigo-") for w in want)
if patterns != n:
    print(f"forbidigo|{patterns} forbid patterns but {n} forbidigo-* entries in CONFIGURED")
if exclusion_rules != n_excluded:
    print(f"linters.exclusions.rules|{exclusion_rules} exclusion rules but {n_excluded} EXCLUDED fixtures")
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
grep -qF 'incorrect.go raised [forbidigo|incorrect.go wrapcheck|incorrect.go], want exactly [forbidigo|incorrect.go]' <<<"$got" \
  && ok "arm: an incorrect.go tripping two linters fails" \
  || bad "arm: an incorrect.go tripping two linters fails" "check reported: ${got//$'\n'/ }"

got="$(check_dir "$A/forbidigo-half")"
grep -qx 'missing correct.go' <<<"$got" \
  && ok "arm: a fixture dir missing correct.go fails" \
  || bad "arm: a fixture dir missing correct.go fails" "check reported: ${got//$'\n'/ }"

# The right linter in a support file, with incorrect.go itself clean, is not a pass.
mkdir -p "$A/forbidigo-elsewhere/sub"
cp "$A/forbidigo-ok/correct.go" "$A/forbidigo-elsewhere/"
cp "$A/forbidigo-ok/correct.go" "$A/forbidigo-elsewhere/incorrect.go"
sed 's/\bfx\b/sub/g' "$A/forbidigo-ok/incorrect.go" >"$A/forbidigo-elsewhere/sub/sub.go"
got="$(check_dir "$A/forbidigo-elsewhere")"
grep -qF 'incorrect.go raised [forbidigo|sub/sub.go], want exactly [forbidigo|incorrect.go]' <<<"$got" \
  && ok "arm: the fixture's linter reported only in a support file fails" \
  || bad "arm: the fixture's linter reported only in a support file fails" "check reported: ${got//$'\n'/ }"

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

# bin/selftest.sh catches a suite that runs golangci-lint outside its lane by making the lock file's
# path a directory. That holds only while the pinned binary locks exactly this path.
mkdir -p "$TMP/locked/golangci-lint.lock"
got="$(TMPDIR="$TMP/locked" lint "$A/forbidigo-ok")"
grep -q '^error|golangci-lint exited 3: .*parallel golangci-lint is running' <<<"$got" \
  && ok "arm: golangci-lint refuses when \$TMPDIR/golangci-lint.lock cannot be taken" \
  || bad "arm: golangci-lint refuses when \$TMPDIR/golangci-lint.lock cannot be taken" "lint reported: ${got//$'\n'/ }"

# The cross-check, on copies of the config and fixtures: each way a rule could go unproved
# must be named.
# after LINE TEXT — stdin with TEXT (may span lines) after each line equal to LINE. POSIX awk;
# ENVIRON rather than -v, so a backslash in TEXT stays literal.
after() { L="$1" T="$2" awk '{ print } $0 == ENVIRON["L"] { print ENVIRON["T"] }'; }
# xarm LABEL ERE CFG [FX] — the arm passes when cross_check reports a line matching ERE.
xarm() {
  grep -qE "$2" <<<"$(cross_check "$3" "${4:-$FX}")" && ok "arm: $1" || bad "arm: $1" "not reported"
}
C="$TMP/cfg-arm.yml" NOPAT='^forbidigo\|4 forbid patterns but 3 forbidigo-\* entries'
cp -R "$FX" "$TMP/fx-arm"; rm -r "$TMP/fx-arm/nolintlint"
xarm "a configured rule with no fixture dir fails" '^nolintlint\|configured but has no fixture dir' "$CFG" "$TMP/fx-arm"
cp -R "$FX" "$TMP/fx-arm-excl"; rm -r "$TMP/fx-arm-excl/funlen-test"
xarm "an exclusion rule's fixture with no dir fails" '^funlen-test\|proves an exclusion rule but has no fixture dir' "$CFG" "$TMP/fx-arm-excl"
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
after '  exclusions:' $'    presets: [comments]' <"$CFG" >"$C"
xarm "a linters.exclusions key other than rules fails" '^linters\.exclusions\.presets\|is an exclusion block' "$C"
after '    rules:' $'      - linters: [forbidigo]\n        path: x\\.go' <"$CFG" >"$C"
xarm "an exclusion rule with no EXCLUDED fixture fails" '^linters\.exclusions\.rules\|6 exclusion rules but 5 EXCLUDED' "$C"
# and one fewer: the noctx rule's two lines dropped, so the shipped config's five items really are counted
awk '/^      - linters: \[noctx\]$/ { skip = 2 } skip > 0 { skip--; next } { print }' "$CFG" >"$C"
xarm "a dropped exclusion rule fails" '^linters\.exclusions\.rules\|4 exclusion rules but 5 EXCLUDED' "$C"
{ cat "$CFG"; printf 'issues:\n  max-same-issues: 0\n'; } >"$C"
xarm "a top-level issues block fails" '^issues\|is an exclusion block' "$C"
# formatters: is the generated config's last top-level key, so this lands under it.
{ cat "$CFG"; printf '  settings:\n    gofumpt:\n      extra-rules: true\n'; } >"$C"
got="$(cross_check "$C" "$FX")"
[ -z "$got" ] && ok "arm: a formatters.settings block is not read as a linter's" \
  || bad "arm: a formatters.settings block is not read as a linter's" "check reported: ${got//$'\n'/ }"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
