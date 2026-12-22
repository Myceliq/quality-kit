#!/usr/bin/env bash
# What: every job of every workflow the kit stamps takes its runner from the one mapping expression.
# Where: quality-kit/bin; reads the workflow templates (ts/quality.*.yml), which stamp.sh copies.
# Why:  a repository moves this job to self-hosted runners by setting HEAVY_RUNNER to `pool`. A bare
#       runner name ignores that; passing the variable through would let its value name any runner.
set -euo pipefail
ROOT="$(CDPATH= cd "$(dirname "$0")/.." && pwd)"
fail=0
ok()  { echo "PASS $1"; }
bad() { echo "FAIL $1: $2"; fail=1; }
TMP="$(mktemp -d)"
trap 'rm -r "$TMP"' EXIT
MAPPING="\${{ vars.HEAVY_RUNNER == 'pool' && github.event.repository.private == true && (!github.event.pull_request || github.event.pull_request.head.repo.full_name == github.repository) && fromJSON('[\"self-hosted\",\"sf-heavy\"]') || 'ubuntu-latest' }}"

violations() { # violations <workflow>: one line per job whose runner is not exactly the mapping
  python3 - "$1" "$MAPPING" <<'PY'
import re, sys
text, mapping = open(sys.argv[1]).read(), sys.argv[2]
lines = [l for l in text.split("\n") if l.strip() and not l.lstrip().startswith("#")]
if lines.count("jobs:") != 1:
    sys.exit("no single top-level jobs: block")
jobs, name = {}, None
for l in lines[lines.index("jobs:") + 1:]:
    if not l.startswith(" "):
        break
    if re.match(r"  \S", l):
        name = l.strip()
        jobs[name] = []
    elif name and re.match(r"    \S", l):
        jobs[name].append(l.strip())
if not jobs:
    print("no jobs found")
for name, keys in jobs.items():
    runners = [k for k in keys if re.match(r"""["']?(runs-on|uses)\b""", k)]
    if runners != ["runs-on: " + mapping]:
        print(f"{name} {runners}")
PY
}

# What: where <workflow>'s first job runs. <context>: HEAVY_RUNNER's value, private (true|false), event,
#       and the pull request's head repository (`-`: no such field).
# Why:  the expression is what keeps a fork's code off a self-hosted machine, so the shipped text is
#       evaluated: `&&` and `||` return their operands in GitHub and in Python alike.
runs_where() { # runs_where <workflow> <variable> <private> <event> <head repo>
  python3 - "$@" <<'PY'
import json, re, sys
path, variable, private, event, head = sys.argv[1:]
e = re.search(r"^    runs-on: \$\{\{ (.+) \}\}$", open(path).read(), re.M)[1]
for name, value in {
    "vars.HEAVY_RUNNER": variable, "github.event.repository.private": private == "true",
    "!github.event.pull_request ": not event.startswith("pull_request"), "github.event.pull_request.head.repo.full_name": None if head == "-" else head,
    "github.repository": "o/r", "== true": None,
}.items():
    e = e.replace(name, "is True" if name == "== true" else repr(value))
e = e.replace("&&", " and ").replace("||", " or ").replace("fromJSON", "loads")
# eval input: this checkout's own template and the literals below, never outside data.
print(json.dumps(eval(e, {"__builtins__": {}, "loads": json.loads})))
PY
}

# Every workflow file outside the kit's own .github is one a repository is stamped with.
templates=()
while IFS= read -r f; do templates+=("$f"); done < <(cd "$ROOT" && grep -rlE '^jobs:' \
  --include='*.yml' --include='*.yaml' --exclude-dir=.git --exclude-dir=.github --exclude-dir=node_modules . | sort)
case " ${templates[*]} " in
  *" ./ts/quality.npm.yml ./ts/quality.pnpm.yml "*) ok "both stamped workflow templates are found" ;;
  *) bad "both stamped workflow templates are found" "[${templates[*]}]" ;;
esac

for t in "${templates[@]}"; do
  out="$(violations "$ROOT/$t" 2>&1)" || out="unreadable: $out"
  [ -z "$out" ] && ok "$t: every job runs where the mapping puts it" \
    || bad "$t: every job runs where the mapping puts it" "$out"

  while read -r want variable private event head; do
    [ "$variable" != unset ] || variable=""
    got="$(runs_where "$ROOT/$t" "$variable" "$private" "$event" "$head" 2>&1)" || got="unreadable: $got"
    case "$got" in
      '["self-hosted", "sf-heavy"]') got=pool ;;
      '"ubuntu-latest"') got=hosted ;;
    esac
    what="$t: HEAVY_RUNNER=[$variable] private=$private $event from $head runs on $want"
    [ "$got" = "$want" ] && ok "$what" || bad "$what" "$got"
  done <<'CASES'
pool pool true pull_request o/r
pool pool true push -
pool pool true merge_group -
hosted unset true pull_request o/r
hosted hosted true push -
hosted self-hosted true merge_group -
hosted pool false pull_request o/r
hosted pool false push -
hosted pool true pull_request fork/r
hosted pool true pull_request -
hosted pool true pull_request_target fork/r
CASES

  # Armed: the same check refuses each other way of naming a runner.
  while IFS='|' read -r what runner; do
    R="$runner" awk '/^    runs-on: / { print "    runs-on: " ENVIRON["R"]; next } { print }' "$ROOT/$t" > "$TMP/m.yml"
    [[ "$(violations "$TMP/m.yml" 2>&1)" == "quality: "* ]] && ok "$t: $what is refused" \
      || bad "$t: $what is refused" "accepted"
  done <<'CASES'
a bare hosted runner|ubuntu-latest
a bare self-hosted runner|[self-hosted, sf-heavy]
the variable passed through as the runner|${{ vars.HEAVY_RUNNER }}
the mapping without its public and fork guards|${{ vars.HEAVY_RUNNER == 'pool' && fromJSON('["self-hosted","sf-heavy"]') || 'ubuntu-latest' }}
CASES
  { cat "$ROOT/$t"; printf '\n  second:\n    runs-on: ubuntu-latest\n    steps:\n      - run: "true"\n'; } > "$TMP/m.yml"
  [[ "$(violations "$TMP/m.yml" 2>&1)" == "second: "* ]] && ok "$t: a second job on a bare runner is refused" \
    || bad "$t: a second job on a bare runner is refused" "accepted"
done

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
