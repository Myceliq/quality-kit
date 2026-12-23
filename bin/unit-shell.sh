#!/usr/bin/env bash
# What: the shell npm runs `test:unit` with when a selector picked the test files.
# Where: quality-kit/bin, given to npm as --script-shell by the stamped TS quality.yml.
# Why:  `npm run test:unit -- <path>` leaves [ and ] unquoted, so a Next.js src/[id]/ would run
#       src/i/. npm calls this as `<shell> -c <script>` with the script's environment set; it adds
#       the paths in $UNIT_LIST (NUL-separated) as arguments of their own. The pre and post hooks
#       come through here too and get none. With UNIT_FILES_ONLY=1 the script's `vitest run` lists
#       the files it would collect and runs none; a script without `vitest run` in it fails then.
set -euo pipefail
(( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) || {
  echo "quality-kit needs bash >= 4.4 (this is $BASH_VERSION); macOS ships 3.2 — brew install bash" >&2
  exit 2
}
unset npm_config_script_shell # an npm inside the script is the script's own affair
[ "${npm_lifecycle_event:-}" = test:unit ] || exec sh "$@"
mapfile -d '' -t files < "$UNIT_LIST"
body="$2"
if [ "${UNIT_FILES_ONLY:-}" = 1 ]; then
  [[ "$body" == *'vitest run'* ]] || exit 1
  body="${body/vitest run/vitest list --filesOnly}"
fi
exec sh -c "$body \"\$@\"" sh "${files[@]}"
