#!/usr/bin/env bash
# What: every linter go/golangci.base.yml configures under linters.settings is proved on its
#       own fixture pair in go/rule-fixtures/<linter>/: the pinned golangci-lint, with the config
#       rendered from the base plus the skeleton contract, reports exactly that linter on
#       incorrect.go and nothing on correct.go.
# Where: quality-kit/go.
# Why:  the base enables every linter, and a configured linter only gates what golangci-lint
#       actually reports for it. A setting that stopped firing, a fixture that trips some other
#       linter, or a setting with no fixture would each claim enforcement nobody checked — the
#       go twin of py/ruff-rules.test.sh. Each fixture file is linted as a package of its own,
#       so the pair may declare the same names and a swapped-in copy still compiles.
set -euo pipefail
DIR="$(CDPATH= cd "$(dirname "$0")" && pwd)"
KIT="$(CDPATH= cd "$DIR/.." && pwd)"
FX="$DIR/rule-fixtures"
BASE="$DIR/golangci.base.yml"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
read -r PIN GO_FLOOR < <(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["golangci-lint"]["version"], p["go"])' "$DIR/pins.json")

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# configured(path): the linter names under linters.settings, read by indentation — the base is
# the kit's own two-space YAML, and the stdlib has no YAML parser.
cat >"$TMP/settings.py" <<'PY'
def configured(path):
    names, section, sub = set(), None, None
    for line in open(path, encoding="utf-8").read().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip(" "))
        if indent == 0:
            section, sub = line.rstrip(), None
        elif indent == 2 and section == "linters:":
            sub = line.strip()
        elif indent == 4 and section == "linters:" and sub == "settings:":
            names.add(line.strip().split(":", 1)[0])
    return names
PY

# --- static: no golangci-lint needed ---------------------------------------------------------
out="$(python3 - "$TMP" "$BASE" "$FX" <<'PY'
import os, sys
sys.path.insert(0, sys.argv[1])
from settings import configured
named = configured(sys.argv[2])
fx = sys.argv[3]
dirs = {d for d in os.listdir(fx) if os.path.isdir(os.path.join(fx, d))}
for want in ("forbidigo", "govet", "nolintlint"):
    if want not in named:
        print(f"{want} is not configured under linters.settings")
if named != dirs:
    print(f"fixture dirs {sorted(dirs)} != linters.settings {sorted(named)}")
for d in sorted(dirs):
    for f in ("correct.go", "incorrect.go"):
        if not os.path.isfile(os.path.join(fx, d, f)):
            print(f"go/rule-fixtures/{d} has no {f}")
PY
)"
LABEL="the base configures forbidigo, govet and nolintlint, and every configured linter has a fixture pair"
if [ -z "$out" ]; then ok "$LABEL"; else while IFS= read -r l; do bad "$LABEL" "$l"; done <<<"$out"; fi

# Nothing is disabled in the base: every linter on, every govet analyzer on, no exclusion
# mechanism but a nolint directive that names its linter and its reason.
out="$(python3 - "$BASE" <<'PY'
import re, sys
lines = open(sys.argv[1], encoding="utf-8").read().splitlines()
if 'version: "2"' not in lines:
    print('no version: "2" line')
for l in lines:
    if re.match(r"^\s*(disable|presets|exclusions):", l):
        print(f"turns something off: {l.strip()}")
# key path -> value, for the plain `key: value` lines, read by two-space indentation
path, vals = [], {}
for l in lines:
    if not l.strip() or l.lstrip().startswith(("#", "-")):
        continue
    depth = (len(l) - len(l.lstrip(" "))) // 2
    key, _, val = l.strip().partition(":")
    path = path[:depth] + [key]
    if val.strip():
        vals[".".join(path)] = val.strip()
for key, want in (("linters.default", "all"), ("linters.settings.govet.enable-all", "true"),
                  ("linters.settings.nolintlint.require-explanation", "true"),
                  ("linters.settings.nolintlint.require-specific", "true")):
    if vals.get(key) != want:
        print(f"{key} is {vals.get(key)!r}, want {want}")
PY
)"
LABEL="the base enables every linter and govet analyzer and disables nothing"
if [ -z "$out" ]; then ok "$LABEL"; else while IFS= read -r l; do bad "$LABEL" "$l"; done <<<"$out"; fi

# --- the pin: recognised only as "has version <pin> " or "has version v<pin> " -----------------
# The v form is what a `go install`ed binary prints. The trailing space is what refuses <pin>0.
pinned() { # pinned BIN: 0 when BIN --version reports the pin
  local v; v="$("$1" --version 2>&1)" || return 1
  case "$v" in
    *"golangci-lint has version $PIN "* | *"golangci-lint has version v$PIN "*) return 0 ;;
  esac
  return 1
}
stub() { # stub NAME VERSION-LINE: an executable that prints VERSION-LINE
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q\n' "$2" >"$TMP/$1"; chmod +x "$TMP/$1"; echo "$TMP/$1"; }
pinned "$(stub gl-installed "golangci-lint has version v$PIN built with go1.24.0 from (unknown, mod sum: \"h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\") on (unknown)")" \
  && ok "arm: a go-installed v$PIN is accepted" || bad "arm: a go-installed v$PIN is accepted" "refused"
pinned "$(stub gl-release "golangci-lint has version $PIN built with go1.24.0 from deadbeef on 2025-01-01T00:00:00Z")" \
  && ok "arm: a release build of $PIN is accepted" || bad "arm: a release build of $PIN is accepted" "refused"
for v in "${PIN}0" "v${PIN}0" "9.9.9"; do
  pinned "$(stub "gl-$v" "golangci-lint has version $v built with go1.24.0 from deadbeef on 2025-01-01T00:00:00Z")" \
    && bad "arm: golangci-lint $v is refused" "accepted" || ok "arm: golangci-lint $v is refused"
done

# --- the real linter ------------------------------------------------------------------------
GL="${GOLANGCI_LINT_BIN:-$(command -v golangci-lint 2>/dev/null || true)}"
if [ -z "$GL" ]; then
  echo "SKIP golangci-lint rule fixtures (set GOLANGCI_LINT_BIN to golangci-lint $PIN, or put it on PATH)"
  [ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
  exit 0
fi
if ! pinned "$GL"; then
  bad "golangci-lint is the pinned $PIN" "$GL reports '$("$GL" --version 2>&1 || true)'"
  echo FAILURES; exit 1
fi
ok "golangci-lint is the pinned $PIN"
if ! command -v go >/dev/null 2>&1; then
  echo "SKIP golangci-lint rule fixtures (golangci-lint loads packages through go, and there is no go on PATH)"
  [ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
  exit 0
fi

# The config every stamped repo starts from: the base plus the stdlib-only skeleton contract.
mkdir -p "$TMP/contract/.quality"
cp "$DIR/go-contract.skeleton.json" "$TMP/contract/.quality/go-contract.json"
CFG="$TMP/golangci.yml"
bash "$KIT/bin/render-golangci.sh" "$TMP/contract" >"$CFG"

# check CONFIG FIXTURES — one "<linter>|<problem>" line per problem with CONFIG over a copy of
# FIXTURES; prints nothing when every configured linter's pair holds. One golangci-lint run over
# a throwaway module holding <linter>/<correct|incorrect>/<file>.go, grouped from its JSON.
check() {
  local w d k rc=0
  w="$(mktemp -d -p "$TMP")"
  mkdir "$w/mod"
  printf 'module example.com/fixtures\n\ngo %s\n' "$GO_FLOOR" >"$w/mod/go.mod"
  cp "$1" "$w/mod/.golangci.yml"
  for d in "$2"/*/; do
    [ -d "$d" ] || continue
    d="${d%/}"
    for k in correct incorrect; do
      [ -f "$d/$k.go" ] || continue
      mkdir -p "$w/mod/${d##*/}/$k"
      cp "$d/$k.go" "$w/mod/${d##*/}/$k/$k.go"
    done
  done
  (cd "$w/mod" && "$GL" run --config .golangci.yml --issues-exit-code=0 --output.json.path="$w/out.json" ./... >"$w/stdout" 2>"$w/err") || rc=$?
  if [ "$rc" != 0 ]; then echo "golangci-lint|exited $rc: $(tail -c 2000 "$w/err" | tr '\n' ' ')"; return 0; fi
  python3 - "$TMP" "$BASE" "$2" "$w/out.json" <<'PY'
import json, os, sys
sys.path.insert(0, sys.argv[1])
from settings import configured
named, fx = configured(sys.argv[2]), sys.argv[3]
dirs = {d for d in os.listdir(fx) if os.path.isdir(os.path.join(fx, d))}
got, stray = {}, []
for i in json.load(open(sys.argv[4])).get("Issues") or []:
    parts = os.path.normpath(i["Pos"]["Filename"]).split(os.sep)
    if len(parts) >= 3 and parts[-2] in ("correct", "incorrect") and parts[-1] == parts[-2] + ".go":
        got.setdefault((parts[-3], parts[-1]), []).append(i)
    else:
        stray.append(i)
for c in sorted(named - dirs):
    print(f"{c}|configured under linters.settings but has no fixture dir go/rule-fixtures/{c}")
for c in sorted(dirs - named):
    print(f"{c}|has fixtures but is not configured under linters.settings")
for c in sorted(dirs):
    for f in ("incorrect.go", "correct.go"):
        if not os.path.isfile(os.path.join(fx, c, f)):
            print(f"{c}|missing {f}")
    bad = sorted({i["FromLinter"] for i in got.get((c, "incorrect.go"), [])})
    if bad != [c]:
        print(f"{c}|incorrect.go raised {bad}, want exactly [{c!r}]")
    good = sorted({i["FromLinter"] for i in got.get((c, "correct.go"), [])})
    if good:
        print(f"{c}|correct.go raised {good}, want nothing")
for i in stray:
    print(f"{i['FromLinter']}|reported outside the fixture files: {i['Pos']['Filename']}: {i['Text']}")
# The two fixtures whose content the profile spells out: forbidigo refuses both calls, each
# naming its replacement, and nolintlint refuses both malformed directives.
texts = lambda c: [i["Text"] for i in got.get((c, "incorrect.go"), []) if i["FromLinter"] == c]
if "forbidigo" in dirs:
    t = texts("forbidigo")
    if len(t) < 2 or not any("exec.CommandContext" in x for x in t) or not any("io.LimitReader" in x for x in t):
        print(f"forbidigo|incorrect.go must raise an issue naming exec.CommandContext and one naming io.LimitReader (got {t})")
if "nolintlint" in dirs and len(texts("nolintlint")) < 2:
    print(f"nolintlint|incorrect.go must raise two nolintlint issues, one per malformed directive (got {texts('nolintlint')})")
PY
}

# Same-named packages must not be mistaken for the standard library, including aliases.
mkdir -p "$TMP/names/exec" "$TMP/names/io" "$TMP/names/caller"
printf 'module example.com/names\n\ngo %s\n' "$GO_FLOOR" >"$TMP/names/go.mod"
printf 'package exec\nfunc Command() {}\n' >"$TMP/names/exec/exec.go"
printf 'package io\nfunc ReadAll() {}\n' >"$TMP/names/io/io.go"
printf 'package caller\nimport ( e "example.com/names/exec"; i "example.com/names/io" )\nfunc Call() { e.Command(); i.ReadAll() }\n' >"$TMP/names/caller/caller.go"
rc=0
(cd "$TMP/names" && "$GL" run --config "$CFG" --enable-only=forbidigo ./... >"$TMP/names.out" 2>&1) || rc=$?
if [ "$rc" = 0 ]; then ok "same-named non-stdlib packages are allowed"; else bad "same-named non-stdlib packages are allowed" "$(cat "$TMP/names.out")"; fi

out="$(check "$CFG" "$FX")"
LABEL="every configured linter fails its incorrect example and passes its correct one"
if [ -z "$out" ]; then ok "$LABEL"; else
  while IFS='|' read -r c detail; do bad "$LABEL" "$c: $detail"; done <<<"$out"
fi

# Negative arms, on copies of the fixtures (never the real files); the check must name what broke.
# (a) a correct example that trips its linter
cp -R "$FX" "$TMP/fx-a"; cp "$TMP/fx-a/forbidigo/incorrect.go" "$TMP/fx-a/forbidigo/correct.go"
grep -q "^forbidigo|correct.go raised \[.*'forbidigo'" <<<"$(check "$CFG" "$TMP/fx-a")" \
  && ok "arm: a flagged correct example is caught" || bad "arm: a flagged correct example is caught" "not reported"
# (b) an incorrect example that also trips a second linter
cp -R "$FX" "$TMP/fx-b"
printf '\n// Extra is a package-level variable, which gochecknoglobals refuses.\nvar Extra int\n' >>"$TMP/fx-b/forbidigo/incorrect.go"
grep -q "^forbidigo|incorrect.go raised .*gochecknoglobals" <<<"$(check "$CFG" "$TMP/fx-b")" \
  && ok "arm: an incorrect example raising a second linter is caught" || bad "arm: an incorrect example raising a second linter is caught" "not reported"
# (c) a configured linter with no fixture dir
cp -R "$FX" "$TMP/fx-c"; rm -r "$TMP/fx-c/forbidigo"
grep -q "^forbidigo|configured under linters.settings but has no fixture dir" <<<"$(check "$CFG" "$TMP/fx-c")" \
  && ok "arm: a configured linter with no fixtures is caught" || bad "arm: a configured linter with no fixtures is caught" "not reported"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
