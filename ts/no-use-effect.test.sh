#!/usr/bin/env bash
# What: integration test — quality-kit/no-use-effect flags a raw useEffect outside
#       an effects/ directory and leaves the byte-identical file inside one alone,
#       and the shipped nextjs config runs it at error, at warn once burnDown
#       ledgers it. Where: quality-kit/ts.
# Why:  the exemption is a path test, so the only proof is the same bytes linted
#       at both paths; the armed control (the rule off, exit 0) shows the failure
#       is the rule's own, not another diagnostic or a config that failed to load.
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
KITROOT="$(cd "$DIR/.." && pwd)"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }

# Same contract as oxlint-overrides.test.sh: an oxlint whose node_modules also has
# ultracite (the shipped config imports ultracite/oxlint/*); unset skips cleanly.
OXLINT="${OXLINT_BIN:-}"
if [ -z "$OXLINT" ] || ! command -v node >/dev/null 2>&1; then
  echo "SKIP no-use-effect integration (set OXLINT_BIN to an oxlint whose node_modules has ultracite)"
  exit 0
fi
NM="$(cd "$(dirname "$OXLINT")/.." && pwd)"
# Absolute, because every run below happens after a cd and OXLINT_BIN may be relative.
OXLINT="$(cd "$(dirname "$OXLINT")" && pwd)/$(basename "$OXLINT")"

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# The fixture root itself sits under a directory named `effects`: a rule that
# matched the absolute path instead of the path below the lint root would exempt
# both files, and the src/app case below would fail.
W="$T/effects/repo"
mkdir -p "$W/src/app" "$W/src/effects"
ln -s "$NM" "$W/node_modules"
cp "$KITROOT/ts/oxlint-react-rules.mjs" "$W/"
printf 'import { useEffect } from "react";\nexport function C() { useEffect(() => {}, []); return null; }\n' \
  | tee "$W/src/app/c.tsx" >"$W/src/effects/c.tsx"
# The other banned hook, through the React.-qualified callee.
printf 'import * as React from "react";\nexport function L() { React.useLayoutEffect(() => {}, []); return null; }\n' \
  >"$W/src/app/l.tsx"
# An aliased named import, a namespace not called React and a spelled-out default
# import: three diagnostics.
printf 'import { useEffect as useMount } from "react";\nimport * as R from "react";\nimport { default as D } from "react";\nexport function A() { useMount(() => {}, []); R.useEffect(() => {}, []); D.useLayoutEffect(() => {}, []); return null; }\n' \
  >"$W/src/app/a.tsx"

# only LEVEL [DIR TARGET] — run the kit plugin with no-use-effect at LEVEL and no
# other rule, from DIR (default the fixture root) over TARGET (default src); sets
# $out and $rc. "on N file(s)" is oxlint's own summary (explicit default format
# keeps it under agent detection): every file was linted, so a clean
# src/effects/c.tsx is the exemption, not a file that never ran.
only() {
  printf '{"jsPlugins":["./oxlint-react-rules.mjs"],"plugins":[],"categories":{"correctness":"off"},"rules":{"quality-kit/no-use-effect":"%s"}}\n' "$1" >"$W/only.json"
  rc=0; out="$(cd "${2:-$W}" && "$OXLINT" --format default -c "$W/only.json" "${3:-src}" 2>&1)" || rc=$?
}

only error
L="no-use-effect flags src/app/c.tsx and exempts the identical src/effects/c.tsx"
if [ "$rc" != 0 ] && grep -qF "on 4 files" <<<"$out" && grep -qF "src/app/c.tsx" <<<"$out" \
  && grep -qF "quality-kit/no-use-effect" <<<"$out" && [ "$(grep -cF "src/effects/c.tsx" <<<"$out")" = 0 ]; then
  ok "$L"
else
  bad "$L" "rc=$rc ${out//$'\n'/ }"
fi
L="no-use-effect flags React.useLayoutEffect and names that hook"
if grep -qF "src/app/l.tsx" <<<"$out" && grep -qF "useLayoutEffect is off-limits" <<<"$out"; then
  ok "$L"
else
  bad "$L" "rc=$rc ${out//$'\n'/ }"
fi
L="no-use-effect flags an aliased import, a non-React namespace and { default as D }"
# One location line per diagnostic names the file. Matched on the bare path: under
# GitHub Actions oxlint colours it, NO_COLOR or not, so `[` and `:` are not beside it.
n="$(grep -cF "src/app/a.tsx" <<<"$out" || true)"
[ "$n" = 3 ] && ok "$L" || bad "$L" "want 3 diagnostics in src/app/a.tsx, got $n: ${out//$'\n'/ }"

# The exemption is anchored to the plugin's own directory, the repo root, not to
# the directory oxlint runs from: from inside src/effects the file keeps its
# effects/ segment, and from $T, where every path starts effects/repo/, src/app is
# still checked.
only error "$W/src/effects" .
L="run from src/effects, the effects/ file stays exempt"
if [ "$rc" = 0 ] && grep -qF "on 1 file" <<<"$out"; then ok "$L"; else bad "$L" "rc=$rc ${out//$'\n'/ }"; fi
only error "$T" effects/repo/src
L="run from the directory above an effects/ checkout, src/app is still checked"
if [ "$rc" != 0 ] && grep -qF "on 4 files" <<<"$out" && grep -qF "effects/repo/src/app/c.tsx" <<<"$out" \
  && [ "$(grep -cF "src/effects/c.tsx" <<<"$out")" = 0 ]; then
  ok "$L"
else
  bad "$L" "rc=$rc ${out//$'\n'/ }"
fi

# An alias of the imported React is React, however the file spells it (#120 exempted every local
# binding called `React`, so `const React = R` hid the call), and a file that exports a banned hook
# hides it from every file importing it. One file per case, linted with only its rule on.
# want|rule|code, \n for a line break. `flags 2` wants two reports: a burn-down counts them.
N=0
while IFS='|' read -r want rule code; do
  [ -n "$want" ] || continue
  N=$((N + 1))
  printf '%b\n' "$code" >"$W/alias-$N.tsx"
  printf '{"jsPlugins":["./oxlint-react-rules.mjs"],"plugins":[],"categories":{"correctness":"off"},"rules":{"quality-kit/%s":"error"}}\n' "$rule" >"$W/alias.json"
  rc=0; out="$(cd "$W" && "$OXLINT" --format default -c alias.json "alias-$N.tsx" 2>&1)" || rc=$?
  n="$(grep -cF "quality-kit/$rule" <<<"$out" || true)"
  L="$rule $want: $code"
  if ! grep -qF "on 1 file with 1 rules" <<<"$out"; then
    bad "$L" "oxlint did not lint the file with the rule alone (rc=$rc): ${out//$'\n'/ }"
  elif [ "$want:$n:$rc" = flags:1:1 ] || [ "$want:$n:$rc" = "flags 2:2:1" ] || [ "$want:$n:$rc" = allows:0:0 ]; then
    ok "$L"
  else
    bad "$L" "rc=$rc, $n report(s): ${out//$'\n'/ }"
  fi
done <<'CASES'
flags|no-use-effect|import * as R from "react";\nconst React = R;\nReact.useEffect(f);
flags|no-use-effect|import * as React from "react";\nconst R = React;\nR.useEffect(f);
flags|no-use-effect|import * as React from "react";\nconst A = React;\nconst B = A;\nB.useEffect(f);
flags|no-use-effect|import * as React from "react";\nconst R = React as any;\nR.useEffect(f);
flags|no-use-effect|import * as React from "react";\nconst { useEffect: e } = React;\ne(f);
flags|no-use-effect|import * as React from "react";\nconst { ...R } = React;\nR.useEffect(f);
flags|no-use-effect|import * as React from "react";\nfunction C() { const { useEffect: e } = React; e(f); }
flags|no-use-effect|import * as React from "react";\nconst e = React.useEffect;\ne(f);
flags|no-use-effect|import { useEffect } from "react";\nconst e = useEffect;\ne(f);
flags|no-use-effect|import * as R from "react";\nR.default.useEffect(f);
flags|no-use-effect|import * as R from "react";\nR["useEffect"](f);
flags|no-use-effect|const R = require("react");\nR.useEffect(f);
flags|no-use-effect|const R = await import("react");\nR.useEffect(f);
flags|no-use-effect|import * as R from "react";\nconst React = R.useEffect;\nReact(f);
flags|no-use-effect|import * as R from "react";\nfunction C() { var useEffect = client ? R.useEffect : R.useMemo; useEffect(f); var useEffect = R.useMemo; }
flags|no-use-effect|import * as R from "react";\nconst { [key]: useEffect } = R;\nuseEffect(f);
flags|no-use-effect|import * as R from "react";\nfunction C() { const useEffect = R[key]; useEffect(f); }
flags|no-use-effect|import * as R from "react";\n{ var useEffect = client ? R.useLayoutEffect : R.useEffect; }\nfunction C() { useEffect(f); }
flags|no-use-effect|function C({ useEffect }) { useEffect(f); }
flags|no-use-effect|const e = useEffect;\ne(f);
flags|no-use-effect|export default useEffect;
flags|no-use-effect|export const e = useEffect;
flags|no-use-effect|const React = window.React;\nReact.useEffect(f);
flags|no-use-effect|const React = make();\nReact.useEffect(f);
flags|no-use-effect|const React = make().React;\nReact.useEffect(f);
flags|no-use-effect|const React = window.React;\nconst { useEffect: e } = React;\ne(f);
flags|no-use-effect|import * as R from "react";\nconst Hooks = R;\nfunction C(Hooks = R) { Hooks.useEffect(f); }
flags|no-use-effect|import * as R from "react";\nconst Hooks = R;\nfunction C(Hooks) { Hooks.useEffect(f); }
flags|no-use-effect|import * as R from "react";\nfunction C(H = R) { H.useEffect(f); }
flags|no-use-effect|import * as R from "react";\nfunction C() { var e = () => {}; var e = R.useEffect; e(f); }
flags|no-use-effect|import * as R from "react";\nfunction C() { var e = R.useEffect; e(f); var e = R.useMemo; }
flags|no-use-effect|import * as R from "react";\nlet e;\ne = R.useEffect;\ne(f);
flags|no-use-effect|import * as R from "react";\nlet e = null;\n({ useEffect: e } = R);\ne(f);
flags|no-use-effect|import * as R from "react";\nlet H = {};\nH ??= R;\nH.useEffect(f);
flags|no-use-effect|import * as R from "react";\nconst e = client ? R.useMemo : R.useEffect;\ne(f);
flags|no-use-effect|import * as R from "react";\nconst H = other ?? R;\nH.useEffect(f);
flags|no-use-effect|import * as R from "react";\nfunction C({ H = R }) { H.useEffect(f); }
flags|no-use-effect|import * as R from "react";\n(client ? R.useEffect : R.useMemo)(f);
flags|no-use-effect|const b = a;\nconst a = useEffect;\nb(f);
flags|no-use-effect|window.React.useEffect(f);
flags|no-use-effect|import R = require("react");\nR.useEffect(f);
flags|no-use-effect|import * as R from "react";\nconst Hooks = R;\nfunction C() { const Hooks = { useEffect }; Hooks.useEffect(f); }
flags|no-use-effect|const useEffect = wrap();\nuseEffect(f);
flags|no-use-effect|const e = useEffect;\nfunction g() { const useEffect = () => {}; }\ne(f);
flags|no-use-effect|export default useEffect;\nfunction g() { const useEffect = () => {}; }
flags|no-use-effect|function A() { const React = {}; }\nfunction B() { const { useEffect: e } = React; e(f); }
flags|no-use-effect|function A() { const React = {}; }\nfunction B() { const R = React; R.useEffect(f); }
flags|no-use-effect|function A() { const React = {}; }\nfunction B() { React["useEffect"](f); }
flags|no-use-effect|function A() { function React() {} }\nfunction B() { const R = React; R.useEffect(f); }
flags|no-use-effect|var React = React ?? {};\nReact.useEffect(f);
flags|no-use-effect|const React = other;\nReact.useEffect(f);
flags|no-use-effect|function C(props) { const p = props; const React = p; React["useEffect"](f); }
flags|no-use-effect|import R from "react";\nfunction C() { const { useEffect: R } = R; R(f); }
flags|no-use-effect|export { useEffect as e } from "react";
flags|no-use-effect|export { default } from "react";
flags|no-use-effect|export * from "react";
flags|no-use-effect|import { useEffect } from "react";\nexport { useEffect as e };
flags|no-use-effect|import * as React from "react";\nexport const e = React.useEffect;
flags|no-use-effect|import * as React from "react";\nexport const { useEffect: e } = React;
flags|no-use-effect|import { useEffect } from "react";\nexport default useEffect;
flags|react19-no-forwardref|import * as R from "react";\nconst React = R;\nReact.useContext(X);
flags|react19-no-forwardref|import * as React from "react";\nconst { forwardRef: fr } = React;\nfr(C);
flags|react19-no-forwardref|export { forwardRef } from "react";
flags|react19-no-forwardref|import * as R from "react";\nexport { R };
flags|react19-no-forwardref|export * from "react";
flags|no-use-effect|import { useEffect } from "react";\nexport default function React() { React.useEffect(f); }\nReact.useEffect = useEffect;
flags|no-use-effect|import { useEffect } from "react";\nconst H = {};\nH.run = useEffect;\nH.run(f);
flags|no-use-effect|export default function React() { React.useEffect(f); }\nReact.useEffect = make();
flags|rerender-lazy-state-init|import * as R from "react";\nconst React = R;\nReact.useState(make());
flags|rerender-lazy-state-init|import * as React from "react";\nconst { useState: s } = React;\ns(make());
flags 2|no-use-effect|export { useEffect, useLayoutEffect } from "react";
flags 2|no-use-effect|export { useEffect, default } from "react";
flags 2|no-use-effect|import { useEffect, useLayoutEffect } from "react";\nexport { useEffect, useLayoutEffect };
flags 2|react19-no-forwardref|export { forwardRef, useContext } from "react";
flags|no-use-effect|export const useIso = c ? useLayoutEffect : useEffect;
allows|no-use-effect|const React = { useEffect };\nReact.useEffect(f);
allows|no-use-effect|import P from "preact/compat";\nconst React = P;\nReact.useEffect(f);
allows|no-use-effect|const React = require("preact/compat");\nReact.useEffect(f);
allows|no-use-effect|function useEffect() {}\nuseEffect(f);
allows|no-use-effect|export default function useEffect() {}\nuseEffect(f);
allows|no-use-effect|export default function React() { React.useEffect(f); }
allows|no-use-effect|const api = {};\napi.useEffect = make();\napi.useEffect(f);
allows|no-use-effect|import { useEffect } from "react";\nconst H = {};\nH.run = useEffect;\nH.stop(f);
allows|react19-no-forwardref|import { useEffect } from "react";\nexport { useEffect };
allows|no-use-effect|let e = null;\ne = () => {};\ne(f);
allows|no-use-effect|const a = a;\na(f);
allows|no-use-effect|import React from "preact/compat";\nfunction C() { React.useEffect(f); }
allows|no-use-effect|const store = make();\nconst { get: g = store.read } = store;\ng(f);
allows|no-use-effect|function C(api) { api.useEffect(f); }
allows|no-use-effect|function A() { const React = { useEffect() {} }; const R = React; R.useEffect(f); }
allows|no-use-effect|function A() { const React = { useEffect() {} }; const { useEffect: e } = React; e(f); }
allows|no-use-effect|function A() { const React = { useEffect() {} }; React["useEffect"](f); }
allows|no-use-effect|function A() { const useEffect = () => {}; const e = useEffect; e(f); }
allows|no-use-effect|export { useMemo } from "react";\nexport { useEffect } from "./effects/x";
allows|no-use-effect|import { Children } from "react";\nexport const all = Children;\nexport default <div />;
CASES
[ "$N" = 95 ] && ok "every alias case ran" || bad "every alias case ran" "ran $N, want 95"

only off
L="armed control: with no-use-effect off the same run exits 0"
if [ "$rc" = 0 ] && grep -qF "on 4 files" <<<"$out"; then ok "$L"; else bad "$L" "rc=$rc ${out//$'\n'/ }"; fi

# The shipped nextjs config runs the rule at error, and a burnDown entry for it
# downgrades it to warn, as bump-pin.sh's seeding relies on.
cp "$KITROOT/ts/oxlint.config.nextjs.ts" "$W/oxlint.config.ts"
for burn in '{"quality-kit/no-use-effect":1}|warning' '{}|error'; do
  printf '{"version":"0.7.1","profile":"nextjs","runner":"npm","pendingFlags":[],"ruleOverrides":{"burnDown":%s,"permanent":{}},"ignoreOverrides":[]}\n' \
    "${burn%|*}" >"$W/.quality-kit.json"
  out="$(cd "$W" && "$OXLINT" -f json src/app/c.tsx 2>/dev/null || true)"
  sev="$(python3 -c "
import json,sys
d=json.loads(sys.stdin.read() or '{\"diagnostics\":[]}')
print(','.join(sorted({x['severity'] for x in d['diagnostics'] if x['code']=='quality-kit(no-use-effect)'})) or 'none')" <<<"$out")"
  [ "$sev" = "${burn#*|}" ] && ok "nextjs no-use-effect with burnDown ${burn%|*} reports at ${burn#*|}" \
    || bad "nextjs no-use-effect with burnDown ${burn%|*} reports at ${burn#*|}" "severity=$sev"
done

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
