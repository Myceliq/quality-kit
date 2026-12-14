#!/usr/bin/env bash
# What: go/pins.json's shape, that the kit's CI and the stamped go/Makefile.quality use exactly
#       those pins through the Go module system, and, with go on PATH, that a pinned checksum is
#       the one upstream serves.
# Where: quality-kit/go.
# Why:  a pin is only a pin if every place that fetches the tool reads it. CI installing another
#       golangci-lint than the Makefile demands would run the go suites against a linter no
#       stamped repo uses, and a checksum nobody verified is a guess written down as a fact.
#       The shape and CI checks need neither go nor golangci-lint, so they never skip.
set -euo pipefail
DIR="$(CDPATH= cd "$(dirname "$0")" && pwd)"
KIT="$(CDPATH= cd "$DIR/.." && pwd)"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# check PINS WORKFLOW MAKEFILE: one "<area>|<problem>" line per problem; nothing when all hold.
check() {
  python3 - "$@" <<'PY'
import json, re, sys
pins_p, wf_p, mk_p = sys.argv[1:4]
try:
    pins = json.load(open(pins_p))
except ValueError as e:
    print(f"pins|go/pins.json is not valid JSON ({e})")
    sys.exit()
if not isinstance(pins, dict) or set(pins) != {"go", "golangci-lint", "govulncheck"}:
    print(f"pins|go/pins.json must hold exactly go, golangci-lint and govulncheck (got {sorted(pins) if isinstance(pins, dict) else pins!r})")
    pins = pins if isinstance(pins, dict) else {}
go = pins.get("go")
if not isinstance(go, str) or not re.fullmatch(r"1\.(2[3-9]|[3-9][0-9])(\.[0-9]+)?", go):
    print(f"go|go must be a Go version of 1.23 or newer (got {go!r})")
SUM = r"h1:[A-Za-z0-9+/]{43}="
for tool, vre in (("golangci-lint", r"2\.[0-9]+\.[0-9]+"), ("govulncheck", r"[0-9]+\.[0-9]+\.[0-9]+")):
    t = pins.get(tool)
    if not isinstance(t, dict) or set(t) != {"version", "sum"}:
        print(f"{tool}|{tool} must be an object with exactly version and sum (got {t!r})")
        continue
    if not isinstance(t["version"], str) or not re.fullmatch(vre, t["version"]):
        print(f"{tool}|{tool}.version must match {vre} (got {t['version']!r})")
    if t["sum"] is not None and not (isinstance(t["sum"], str) and re.fullmatch(SUM, t["sum"])):
        print(f"{tool}|{tool}.sum must be null (not yet pinned) or a go.sum h1: hash (got {t['sum']!r})")
gl = (pins.get("golangci-lint") or {}).get("version") if isinstance(pins.get("golangci-lint"), dict) else None
gv = (pins.get("govulncheck") or {}).get("version") if isinstance(pins.get("govulncheck"), dict) else None
wf, mk = open(wf_p).read(), open(mk_p).read()
install = f"go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v{gl}"
if install not in wf:
    print(f"ci|tests.yml does not run `{install}`")
if not re.search(r'GOLANGCI_LINT_BIN=\S*.*>>\s*"?\$GITHUB_ENV', wf):
    print("ci|tests.yml does not export GOLANGCI_LINT_BIN to $GITHUB_ENV")
for n, line in enumerate(wf.splitlines(), 1):
    if "uses:" in line and not re.search(r"uses:\s*[^\s@]+@[0-9a-f]{40}(\s|$)", line):
        print(f"ci|tests.yml:{n} references an action by something other than a 40-character commit sha: {line.strip()}")
for name, text in (("tests.yml", wf), ("go/Makefile.quality", mk)):
    for var in ("GONOSUMDB", "GONOSUMCHECK", "GOINSECURE", "GOSUMDB"):
        if var in text:
            print(f"ci|{name} mentions {var} — the Go checksum database must stay on")
if f"\nGOLANGCI_LINT_VERSION := {gl}\n" not in mk:
    print(f"makefile|go/Makefile.quality does not pin GOLANGCI_LINT_VERSION := {gl}")
if f"\nGOVULNCHECK_VERSION := {gv}\n" not in mk:
    print(f"makefile|go/Makefile.quality does not pin GOVULNCHECK_VERSION := {gv}")
PY
}

PINS="$DIR/pins.json" WF="$KIT/.github/workflows/tests.yml" MK="$DIR/Makefile.quality"
out="$(check "$PINS" "$WF" "$MK")"
LABEL="go/pins.json has its shape, and CI and Makefile.quality install exactly those pins"
if [ -z "$out" ]; then ok "$LABEL"; else
  while IFS='|' read -r area detail; do bad "$LABEL" "$area: $detail"; done <<<"$out"
fi

# Negative arms, each on copies (never the real files): the check must name what was broken.
# arm NAME WANT EDIT: copy the three files, run EDIT (python, given the copies' paths), and
# expect a problem line matching WANT.
arm() {
  local name="$1" want="$2" w
  w="$(mktemp -d -p "$TMP")"
  cp "$PINS" "$w/pins.json"; cp "$WF" "$w/tests.yml"; cp "$MK" "$w/Makefile.quality"
  python3 -c "$3" "$w/pins.json" "$w/tests.yml" "$w/Makefile.quality"
  grep -qE "$want" <<<"$(check "$w/pins.json" "$w/tests.yml" "$w/Makefile.quality")" \
    && ok "arm: $name is caught" || bad "arm: $name is caught" "no problem matching /$want/"
}
EDIT_PINS='import json,sys
p=json.load(open(sys.argv[1]))
'
arm "a Go floor below 1.23" '^go\|' "$EDIT_PINS"'p["go"]="1.22"; json.dump(p,open(sys.argv[1],"w"))'
arm "an extra pins key" '^pins\|' "$EDIT_PINS"'p["ruff"]="0.15.2"; json.dump(p,open(sys.argv[1],"w"))'
arm "a placeholder checksum" '^golangci-lint\|golangci-lint\.sum' "$EDIT_PINS"'p["golangci-lint"]["sum"]="h1:placeholder"; json.dump(p,open(sys.argv[1],"w"))'
arm "a golangci-lint v1 version" '^golangci-lint\|golangci-lint\.version' "$EDIT_PINS"'p["golangci-lint"]["version"]="1.64.8"; json.dump(p,open(sys.argv[1],"w"))'
arm "a pin CI does not install" '^ci\|tests.yml does not run' "$EDIT_PINS"'p["golangci-lint"]["version"]="2.99.0"; json.dump(p,open(sys.argv[1],"w"))'
arm "a pin Makefile.quality does not use" '^makefile\|.*GOVULNCHECK_VERSION' "$EDIT_PINS"'p["govulncheck"]["version"]="9.9.9"; json.dump(p,open(sys.argv[1],"w"))'
arm "an action referenced by tag" '^ci\|tests.yml:[0-9]+ references an action' \
  'import sys; p=sys.argv[2]; open(p,"a").write("      - uses: actions/setup-go@v5\n")'
arm "GOLANGCI_LINT_BIN not exported" '^ci\|.*GOLANGCI_LINT_BIN' \
  'import sys; p=sys.argv[2]; s=open(p).read(); open(p,"w").write(s.replace("GOLANGCI_LINT_BIN=","GOLANGCI_LINT_PATH="))'
arm "a checksum-database opt-out in the Makefile" '^ci\|go/Makefile.quality mentions GOSUMDB' \
  'import sys; p=sys.argv[3]; open(p,"a").write("export GOSUMDB=off\n")'

# A pinned checksum is the one upstream serves. null means "not yet pinned" and is said aloud.
while read -r tool module; do
  read -r ver sum < <(python3 -c 'import json,sys; t=json.load(open(sys.argv[1]))[sys.argv[2]]; print(t["version"], t["sum"] or "-")' "$PINS" "$tool")
  if [ "$sum" = - ]; then
    echo "SKIP $tool checksum not pinned (go/pins.json sum is null; a networked follow-up fills it from go mod download -json $module@v$ver)"
  elif ! command -v go >/dev/null 2>&1; then
    echo "SKIP $tool checksum check (no go on PATH)"
  else
    got="$(cd "$TMP" && go mod download -json "$module@v$ver" </dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("Sum",""))')" || got="(go mod download failed)"
    [ "$got" = "$sum" ] && ok "$tool $module@v$ver checksum matches upstream" \
      || bad "$tool checksum" "go/pins.json pins $sum, go mod download -json $module@v$ver reports $got"
  fi
done <<'TOOLS'
golangci-lint github.com/golangci/golangci-lint/v2
govulncheck golang.org/x/vuln
TOOLS

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
