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

timeout_violations() { # timeout_violations <workflow>: one line per job without a whole-number timeout-minutes in 1..30
  python3 - "$1" <<'PY'
import re, sys
text = open(sys.argv[1]).read()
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
    timeouts = [k for k in keys if re.match(r"""["']?timeout-minutes["']?\s*:""", k)]
    if len(timeouts) != 1:
        print(f"{name} {timeouts}")
        continue
    m = re.fullmatch(r"timeout-minutes:\s*([1-9][0-9]*)(?:\s+#.*)?", timeouts[0])
    if not m or not (1 <= int(m[1]) <= 30):
        print(f"{name} {timeouts}")
PY
}

# What: where <workflow>'s first job runs when HEAVY_RUNNER is <variable> and the event is <payload>.
# Why:  the expression is what keeps a fork's code off a self-hosted machine, so the shipped text is
#       evaluated, not only pinned. This is a stand-in for GitHub's evaluator, for the operators the
#       expression uses: `&&` and `||` return their operands in GitHub and in Python alike, and a
#       field the payload lacks is null.
runs_where() { # runs_where <workflow> <variable> <payload>
  python3 - "$@" <<'PY'
import json, re, sys
path, variable, payload = sys.argv[1:]
context = {"vars": {"HEAVY_RUNNER": variable}, "github": {"repository": "o/r", "event": json.loads(payload)}}
def look(m):
    value = context
    for key in m[0].split("."):
        value = value.get(key) if isinstance(value, dict) else None
    return repr(value)
e = re.search(r"^    runs-on: \$\{\{ (.+) \}\}$", open(path).read(), re.M)[1]
e = e.replace("&&", " and ").replace("||", " or ").replace("!github", " not github").replace("== true", "is True")
e = re.sub(r"\b(?:vars|github)(?:\.\w+)+", look, e).replace("fromJSON", "loads")
# eval input: this checkout's own template and the payloads below, never outside data.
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

  # The payloads keep the fields of real ones that the expression reads (merge_group, push and
  # pull_request runs of public repositories that log their context, 2026-12): every event carries
  # repository.private as a boolean, and only a pull request's carries pull_request.
  events=" "
  while read -r want variable event payload; do
    events="$events$event "
    [ "$variable" != unset ] || variable=""
    got="$(runs_where "$ROOT/$t" "$variable" "$payload" 2>&1)" || got="unreadable: $got"
    case "$got" in
      '["self-hosted", "sf-heavy"]') got=pool ;;
      '"ubuntu-latest"') got=hosted ;;
    esac
    what="$t: HEAVY_RUNNER=[$variable] $event $payload runs on $want"
    [ "$got" = "$want" ] && ok "$what" || bad "$what" "$got"
  done <<'CASES'
pool pool merge_group {"repository":{"private":true},"merge_group":{}}
pool pool push {"repository":{"private":true}}
pool pool pull_request {"repository":{"private":true},"pull_request":{"head":{"repo":{"full_name":"o/r"}}}}
hosted unset merge_group {"repository":{"private":true},"merge_group":{}}
hosted hosted push {"repository":{"private":true}}
hosted self-hosted pull_request {"repository":{"private":true},"pull_request":{"head":{"repo":{"full_name":"o/r"}}}}
hosted pool merge_group {"repository":{"private":false},"merge_group":{}}
hosted pool push {"repository":{"private":false}}
hosted pool pull_request {"repository":{"private":false},"pull_request":{"head":{"repo":{"full_name":"o/r"}}}}
hosted pool pull_request {"repository":{"private":true},"pull_request":{"head":{"repo":{"full_name":"fork/r"}}}}
hosted pool pull_request {"repository":{"private":true},"pull_request":{"head":{"repo":null}}}
CASES
  # A trigger with no case above is one whose payload nobody checked.
  triggers="$(sed -n '/^on:$/,/^[a-z]*:$/p' "$ROOT/$t" \
    | sed -nE "/^ {0,2}[^ #]/{/^on:\$/d; /^[a-z]*:\$/d; s/^ *//; s/:.*//; s/[\"']//g; p}")"
  unchecked=""
  for e in $triggers; do [[ "$events" == *" $e "* ]] || unchecked="$unchecked $e"; done
  [ -n "$triggers" ] && [ -z "$unchecked" ] && ok "$t: every trigger has a payload case" \
    || bad "$t: every trigger has a payload case" "triggers: [$triggers] unchecked: [$unchecked]"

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

  # Every job carries a bounded timeout-minutes (whole number 1..30), so a hung run cannot hold a
  # runner for GitHub's 6-hour default (#230). Control: dropping the line fails the same check.
  out="$(timeout_violations "$ROOT/$t" 2>&1)" || out="unreadable: $out"
  [ -z "$out" ] && ok "$t: every job has a whole-number timeout-minutes in 1..30" \
    || bad "$t: every job has a whole-number timeout-minutes in 1..30" "$out"

  grep -v '^    timeout-minutes:' "$ROOT/$t" > "$TMP/no-timeout.yml"
  ! cmp -s "$ROOT/$t" "$TMP/no-timeout.yml" \
    && [[ "$(timeout_violations "$TMP/no-timeout.yml" 2>&1)" == "quality: "* ]] \
    && ok "$t: control — a copy without timeout-minutes is refused" \
    || bad "$t: control — a copy without timeout-minutes is refused" "accepted"

  while IFS='|' read -r what val; do
    V="$val" awk '/^    timeout-minutes: / { print "    timeout-minutes: " ENVIRON["V"]; next } { print }' "$ROOT/$t" > "$TMP/bad-timeout.yml"
    [[ "$(timeout_violations "$TMP/bad-timeout.yml" 2>&1)" == "quality: "* ]] \
      && ok "$t: timeout-minutes $what is refused" \
      || bad "$t: timeout-minutes $what is refused" "accepted"
  done <<'CASES'
zero|0
above 30|31
non-integer|20.5
CASES
done

[ "$fail" = 0 ] && echo "ALL PASS" || { echo FAILURES; exit 1; }
