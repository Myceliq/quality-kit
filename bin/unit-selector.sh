#!/usr/bin/env bash
# What: runs the repo's own unit test selector and says which unit tests this run needs.
# Where: quality-kit/bin, called from the pinned kit checkout by the stamped TS quality.yml,
#        in the repo's checkout, after the install and before Validate.
# Why:  `vitest run --changed` cannot follow a file read at runtime, so Validate runs the full
#       suite for every such change; a repo that can place them names a script in
#       `.quality-kit.json` `unitSelection.selector` (#186).
#
# In:   EVENT_NAME, BASE_SHA, RUNNER_TEMP, GITHUB_OUTPUT, GITHUB_STEP_SUMMARY, and GH_TOKEN for
#       the selector. Out: `mode` (selected, none or all) and, for selected, `list`, a file of
#       NUL-separated paths. With no selector set, or on any other event, it writes nothing and
#       Validate runs as if this script did not exist.
# The selector runs from the BASE commit's tree, so a change cannot rewrite the script that
# picks its tests. Whatever goes wrong selects the full suite and says why.
set -uo pipefail

decide() { # decide <mode> <text for the log and the step summary>
  echo "Unit tests: $2" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
  echo "mode=$1" >> "$GITHUB_OUTPUT"
  exit 0
}
all() { decide all "all - $1"; }

case "${EVENT_NAME:-}" in pull_request | merge_group) ;; *) exit 0 ;; esac

# -I: this directory is the change's own, and python would import a json.py lying in it.
setting="$(python3 -I -c '
import json, re
try:
    unit = json.load(open(".quality-kit.json"))["unitSelection"]
    selector = unit["selector"]
except (KeyError, TypeError):  # no selector set
    raise SystemExit
ok = isinstance(selector, str) and re.fullmatch(r"[\w@.+][\w@.+/-]*", selector) and ".." not in selector.split("/")
print(selector if ok else "/")
print(unit.get("mergeGroup", "select") == "select")
')" || all ".quality-kit.json could not be read"
[ -n "$setting" ] || exit 0
selector="${setting%%$'\n'*}"
[ "$selector" != / ] || all "unitSelection.selector is not a repo-relative path"
[ "$EVENT_NAME" != merge_group ] || [ "${setting##*$'\n'}" = True ] \
  || all "unitSelection.mergeGroup in .quality-kit.json is not \"select\""

# The checkout is depth 1, and a merge base needs both histories.
unshallow=""
[ "$(git rev-parse --is-shallow-repository)" = false ] || unshallow=--unshallow
[ -n "${BASE_SHA:-}" ] && git fetch --quiet --no-tags $unshallow origin "$BASE_SHA" \
  && git merge-base "$BASE_SHA" HEAD >/dev/null || all "no usable base commit"

# Which selector runs, and what reaches every test: Validate's rule for packages and configs holds
# with a selector too.
git diff --quiet --no-renames "$BASE_SHA" HEAD -- .quality-kit.json ':(glob)**/package.json' \
  ':(glob)**/package-lock.json' ':(glob)**/npm-shrinkwrap.json' ':(glob)**/pnpm-lock.yaml' \
  ':(glob)**/pnpm-workspace.yaml' ':(glob)**/.npmrc' ':(glob)**/.pnpmfile.*' \
  ':(glob)**/tsconfig*.json' ':(glob)**/vitest.config.*' ':(glob)**/vite.config.*' \
  || all "the change touches .quality-kit.json, the installed packages or a test or compiler config"

# The whole tree, since a selector imports its neighbours; read-tree and checkout-index leave the
# checkout's own index and worktree list alone. `pwd -P`: node compares its script by real path.
work="$(mktemp -d "$RUNNER_TEMP/unit-selector.XXXXXX")" && work="$(cd "$work" && pwd -P)" \
  && GIT_INDEX_FILE="$work/index" git read-tree "$BASE_SHA" \
  && GIT_INDEX_FILE="$work/index" git checkout-index --all --prefix="$work/base/" \
  || all "the base commit could not be checked out"
[ -f "$work/base/$selector" ] || all "$selector does not exist at the base commit"
# The base's own packages: the checkout's node_modules may hold files an install script made from
# the change's source. Scripts stay off, so a selector that needs what one builds fails, and runs all.
case "$(bash "${BASH_SOURCE[0]%/*}/detect-manager.sh" "$work/base")" in
  npm) install=(npm ci --ignore-scripts --prefer-offline --no-audit --no-fund) ;;
  pnpm) install=(pnpm install --frozen-lockfile --ignore-scripts --prefer-offline) ;;
  *) all "the base commit's package manager is not npm or pnpm alone" ;;
esac
(cd "$work/base" && exec env -u GH_TOKEN timeout -k 5 120 "${install[@]}") > "$work/install" 2>&1 \
  || { tail -n 20 "$work/install"; all "the base commit's packages could not be installed"; }

UNIT_SELECTOR="$work" timeout -k 5 120 node "$work/base/$selector" --suite unit --base "$BASE_SHA" --head "$(git rev-parse HEAD)" > "$work/answer"
rc=$?
# A helper it detached has left its process group but keeps its environment; end it before the tests.
for _ in 1 2 3 4 5; do
  left="$(grep -lzxF "UNIT_SELECTOR=$work" /proc/[0-9]*/environ 2>/dev/null | cut -d/ -f3)"
  [ -n "$left" ] || break
  kill -9 $left 2>/dev/null
  sleep 0.2
done
case "$rc" in
  0) ;;
  124) all "$selector did not answer within 120 s" ;;
  137) all "$selector was killed (still running after the 120 s limit, or out of memory)" ;;
  *) all "$selector exited $rc" ;;
esac

# The paths go on one command line; 100 kB is far below any Linux limit.
verdict="$(python3 -I - "$work/answer" "$work/list" 2> "$work/why" <<'PY'
import os, re, sys
try:
    lines = [l for l in open(sys.argv[1], encoding="utf-8", newline="\n").read().split("\n") if l]
except ValueError:
    sys.exit("its output is not UTF-8")
if not lines:
    sys.exit("it printed nothing")
if lines in (["all"], ["none"]):
    print(lines[0])
    sys.exit()
for l in lines:
    if (not l.isprintable() or l[0] in "-/" or "\\" in l or ".." in l.split("/")
            or re.search(r":\d+$", l) or not os.path.isfile(l)):
        sys.exit(f"it printed {l[:120]!r}, which is not a file of this repo")
if sum(len(l.encode()) + 3 for l in lines) > 100_000:
    sys.exit(f"it printed {len(lines)} paths, too many for one command line")
with open(sys.argv[2], "w", encoding="utf-8") as f:
    f.write("".join(l + "\0" for l in lines))
print(len(lines))
PY
)" || all "$selector: $(tail -n 1 "$work/why")"
case "$verdict" in
  all) all "$selector asked for the full suite; its reason is in this step's log" ;;
  none) decide none "none - $selector found no unit test that this change can affect" ;;
esac
echo "list=$work/list" >> "$GITHUB_OUTPUT"
decide selected "selected - $verdict test file(s), by $selector"
