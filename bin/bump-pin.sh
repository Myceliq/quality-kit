#!/usr/bin/env bash
# What: open a pin-bump PR in a consumer repo when its pinned kit version is
#       behind the latest quality-kit-v* release (a re-stamp by default, or a
#       QUALITY_KIT_SHA/QUALITY_KIT_VERSION rewrite with --py-pin).
# Where: quality-kit/bin; called by the drift checker (#deploy-drift task 3)
#        so a kit upgrade doesn't depend on someone remembering to re-stamp
#        every fleet repo by hand.
# Why:   exit codes are a contract the caller branches on: 0 = a bump PR is
#        open (just created, or already there), 3 = the consumer is already
#        current, 64 = usage, anything else = failure. It never force-pushes
#        and never touches a branch it didn't just create, so a caller that
#        calls this on a timer can't clobber someone's in-flight bump.
#
# Two pin shapes. Default: the consumer's .quality-kit.json, re-stamped with
# stamp.sh. `--py-pin <path>`: a consumer that runs the kit itself, pinning it
# in source as QUALITY_KIT_SHA = "<sha>" / QUALITY_KIT_VERSION = "<X.Y.Z>" lines
# in <path>. That consumer is not stamped; both constants are rewritten to the
# tag's commit and VERSION, and only after the real kit at that commit has
# proven it stamps (see "py-pin: prove the pin resolves" below); any kit files it
# vendors as test fixtures are refreshed with them. Either way the PR opens as a
# draft.
set -euo pipefail
KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() { echo "usage: bump-pin.sh [--py-pin <path>] <owner/repo>" >&2; exit 64; }
PY_PIN=""
if [ "${1:-}" = --py-pin ]; then
  [ $# -ge 2 ] || usage
  PY_PIN="$2"; shift 2
  # A repo-relative path only: it goes into an API URL and a path under the
  # clone, so no leading '/', no '..', nothing outside a plain path alphabet.
  [[ "$PY_PIN" =~ ^[A-Za-z0-9_.][A-Za-z0-9_./-]*$ && "$PY_PIN" != *..* ]] || usage
fi
CONSUMER="${1:-}"
[ $# -eq 1 ] && [[ "$CONSUMER" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] || usage

# The kit's own remote — resolved from this checkout, never a hardcoded path,
# so the script works from any clone of quality-kit (and a test's fixture).
# KIT_REMOTE is overridable: a caller (this script's own test) can point it at
# a local fixture remote instead of depending on THIS checkout's own 'origin'
# being configured, which is not guaranteed in every environment this runs in
# (e.g. an offline validation checkout with no remote at all).
KIT_REMOTE="${KIT_REMOTE:-$(git -C "$KIT" remote get-url origin)}"

# --- latest quality-kit-v* tag, semver-highest -------------------------------
# `git ls-remote` reads the remote directly (global-constraints: origin, never
# a local branch) so a checkout with stale/unfetched tags can't under-report.
# `sort -V` (coreutils version sort) already handles dotted-decimal ordering
# correctly (0.5.9 < 0.5.10 < 0.9.0), so there's no reason to hand-roll the
# comparison release-tag.sh doesn't do either — that script only validates
# VERSION's shape, it never compares two tags.
LATEST_TAG="$(git ls-remote --tags "$KIT_REMOTE" 2>/dev/null \
  | awk '{print $2}' \
  | sed -n 's#^refs/tags/\(quality-kit-v[0-9][0-9.]*\)$#\1#p' \
  | sort -V | tail -1)"
[ -n "$LATEST_TAG" ] || { echo "bump-pin: no quality-kit-v* tags found at $KIT_REMOTE" >&2; exit 1; }
LATEST_VERSION="${LATEST_TAG#quality-kit-v}"

# --- consumer's current pin, read from its default branch on GitHub ---------
if [ -n "$PY_PIN" ]; then
  PY_SRC="$(gh api "repos/$CONSUMER/contents/$PY_PIN" --jq '.content' | base64 -d)"
  PIN_VERSION="$(python3 -c '
import re, sys
m = re.findall(r"^QUALITY_KIT_VERSION\s*=\s*\"([^\"]*)\"", sys.stdin.read(), re.M)
print(m[0] if len(m) == 1 else "")' <<<"$PY_SRC")"
  [ -n "$PIN_VERSION" ] \
    || { echo "bump-pin: $CONSUMER's $PY_PIN has no single QUALITY_KIT_VERSION line" >&2; exit 1; }
else
  PIN_JSON="$(gh api "repos/$CONSUMER/contents/.quality-kit.json" --jq '.content' | base64 -d)"
  PIN_VERSION="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("version",""))' <<<"$PIN_JSON")"
  PIN_PROFILE="$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("profile",""))' <<<"$PIN_JSON")"
  [ -n "$PIN_VERSION" ] && [ -n "$PIN_PROFILE" ] \
    || { echo "bump-pin: $CONSUMER's .quality-kit.json has no version/profile" >&2; exit 1; }
fi

# >=, not ==: a pin already AHEAD of what this run resolved as "latest" (a
# tag deleted after the consumer bumped, or a momentarily stale remote) must
# read as current too — an exact-equality check would "bump" that consumer
# backward to an older tag, which is the opposite of this script's job.
HIGHER_VERSION="$(printf '%s\n%s\n' "$PIN_VERSION" "$LATEST_VERSION" | sort -V | tail -1)"
if [ "$HIGHER_VERSION" = "$PIN_VERSION" ]; then
  echo "bump-pin: $CONSUMER is already at $PIN_VERSION (latest resolved: $LATEST_VERSION)"
  exit 3
fi

BRANCH="quality-kit/bump-$LATEST_VERSION"

# An open PR on that branch means the bump is already in flight — done, and
# without cloning anything (the drift checker calls this often; the common
# case after the first run of a given version must be cheap and side-effect
# free).
OPEN_PRS="$(gh pr list --repo "$CONSUMER" --head "$BRANCH" --state open --json number --jq 'length')" \
  || { echo "bump-pin: gh pr list failed for $CONSUMER" >&2; exit 1; }
if [ "$OPEN_PRS" != 0 ]; then
  echo "bump-pin: open PR already exists for $BRANCH on $CONSUMER"
  exit 0
fi

# The branch existing WITHOUT an open PR means someone closed the PR, or is
# mid-push on it by hand — either way it's not this run's to touch. Refuse
# rather than push (which would need --force to win a diverged history, and
# this script never force-pushes).
if gh api "repos/$CONSUMER/branches/$BRANCH" >/dev/null 2>&1; then
  echo "bump-pin: branch $BRANCH exists on $CONSUMER with no open PR — refusing to touch it" >&2
  exit 1
fi

WORK="$(mktemp -d)"
KITSRC="$(mktemp -d)"
cleanup() { rm -r "$WORK" "$KITSRC"; }
trap cleanup EXIT

# The kit at the tag, in its own temp dir — never the operator's checkout,
# never this script's own $KIT (which may be ahead of what was tagged).
git clone --quiet --depth 1 --branch "$LATEST_TAG" "$KIT_REMOTE" "$KITSRC"

# --- py-pin: prove the pin resolves before writing it -------------------------
# A py-pin consumer refuses to run the kit unless its checkout is exactly
# QUALITY_KIT_SHA and its VERSION file reads QUALITY_KIT_VERSION, then runs
# stamp.sh from it. Its own tests use a fake kit, so nothing there proves a
# bumped pin is a real, stampable kit: prove it here, on the real kit at the
# tag, or open nothing. Every profile stamp.sh serves (its usage line), into a
# throwaway repo each.
if [ -n "$PY_PIN" ]; then
  KIT_SHA="$(git -C "$KITSRC" rev-parse HEAD)"
  KIT_VERSION="$(cat "$KITSRC/VERSION")"
  [ "$KIT_VERSION" = "$LATEST_VERSION" ] \
    || { echo "bump-pin: $LATEST_TAG's VERSION reads $KIT_VERSION, not $LATEST_VERSION — not pinning it" >&2; exit 1; }
  for profile in nextjs vite node python; do
    git init -q "$WORK/stamp-$profile"
    bash "$KITSRC/bin/stamp.sh" "$WORK/stamp-$profile" --profile "$profile" >/dev/null \
      || { echo "bump-pin: $LATEST_TAG ($KIT_SHA) fails to stamp profile $profile — not pinning it" >&2; exit 1; }
  done
fi

CONSUMER_DIR="$WORK/repo"
INSTALLED=0  # set when the seed step below installs the consumer's deps
gh repo clone "$CONSUMER" "$CONSUMER_DIR"

if [ -n "$PY_PIN" ]; then
  # Exactly one line per constant, or refuse: a second match is a shape this
  # script does not understand, and rewriting either one could miss the live pin.
  # The consumer's tree is untrusted: a symlinked path (or component) could aim
  # the write at a host file, so the resolved target must stay inside the clone.
  python3 - "$CONSUMER_DIR" "$PY_PIN" "$KIT_SHA" "$LATEST_VERSION" <<'PY'
import os, re, sys
root, rel, sha, version = sys.argv[1:]
root = os.path.realpath(root)
path = os.path.join(root, rel)
if os.path.realpath(path) != path or not os.path.isfile(path):
    sys.exit(f"bump-pin: {rel} is not a regular file inside the consumer (symlink or missing)")
src = open(path, encoding="utf-8").read()
for name, value in (("QUALITY_KIT_SHA", sha), ("QUALITY_KIT_VERSION", version)):
    src, n = re.subn(rf'^({name}\s*=\s*)"[^"]*"', lambda m: f'{m[1]}"{value}"', src, flags=re.M)
    if n != 1:
        sys.exit(f"bump-pin: {path} has {n} {name} lines, need exactly 1")
open(path, "w", encoding="utf-8").write(src)
PY
  # --- py-pin: refresh the consumer's vendored kit fixtures ------------------
  # A consumer carrying tests/fixtures/quality-kit/PROVENANCE.txt tests against
  # kit files it vendored there; a bump that left them behind would pin one kit
  # and test another. Copy them byte-for-byte from the kit at $KIT_SHA (react-rules
  # replaced wholesale with only the review-only rules a static export applies)
  # and point PROVENANCE.txt's three kit-sha lines at $KIT_SHA. Every check runs
  # before anything is written: a selected rule without exactly one body, a
  # PROVENANCE.txt of another shape, or a destination resolving through a symlink
  # (the untrusted-tree rule of the pin rewrite above) refuses the bump.
  PROVENANCE="$CONSUMER_DIR/tests/fixtures/quality-kit/PROVENANCE.txt"
  if [ -e "$PROVENANCE" ] || [ -L "$PROVENANCE" ]; then
    python3 - "$CONSUMER_DIR" "$KITSRC" "$KIT_SHA" <<'PY'
import json, os, re, shutil, sys
root, kit, sha = sys.argv[1:]
root = os.path.realpath(root)
fix = os.path.join(root, "tests", "fixtures", "quality-kit")
prov = os.path.join(fix, "PROVENANCE.txt")
copies = {  # consumer path under fix <- kit path
    "pins.json": "ts/pins.json",
    "nextjs/oxlint.config.ts": "ts/oxlint.config.nextjs.ts",
    "nextjs/oxlint-react-rules.mjs": "ts/oxlint-react-rules.mjs",
    "nextjs/oxfmt.config.ts": "ts/oxfmt.config.ts",
}
rules = ["coverage.json", "LICENSE.agent-skills", "LICENSE.web-interface-guidelines"]
kit_rules = os.path.join(kit, "ts", "react-rules")
for key, entry in json.load(open(os.path.join(kit_rules, "coverage.json"))).items():
    if entry.get("by") != "review" or entry.get("static_export") != "applies":
        continue
    bodies = [p for p in (f"best-practices/{key}.md", f"composition/{key}.md", f"{key}.md")
              if os.path.isfile(os.path.join(kit_rules, p))]
    if len(bodies) != 1:
        sys.exit(f"bump-pin: the kit's react-rules key {key} has {len(bodies)} rule bodies, need exactly 1; not refreshing the fixtures")
    rules.append(bodies[0])
copies.update({f"react-rules/{p}": f"ts/react-rules/{p}" for p in rules})
missing = [s for s in copies.values() if not os.path.isfile(os.path.join(kit, s))]
if missing:
    sys.exit(f"bump-pin: the kit at {sha} lacks {' '.join(missing)}; not refreshing the fixtures")
for rel in ["", "PROVENANCE.txt", "nextjs", "react-rules", *copies]:
    path = os.path.join(fix, rel) if rel else fix
    if os.path.realpath(path) != path:
        sys.exit(f"bump-pin: {os.path.relpath(path, root)} resolves through a symlink; not writing the fixtures")
if not os.path.isfile(prov):
    sys.exit("bump-pin: tests/fixtures/quality-kit/PROVENANCE.txt is not a regular file")
# Bytes, not text: every other byte (line endings, trailing newline) stays as it was.
hex40 = re.compile(rb"(?<![0-9a-f])[0-9a-f]{40}(?![0-9a-f])")
lines, n = open(prov, "rb").read().splitlines(keepends=True), 0
for i, line in enumerate(lines):
    if (b"sha:" in line or b"kit-commit" in line) and hex40.search(line):
        lines[i], n = hex40.sub(sha.encode(), line), n + 1
if n != 3:
    sys.exit(f"bump-pin: tests/fixtures/quality-kit/PROVENANCE.txt has {n} kit-sha lines, need exactly 3")
if os.path.lexists(os.path.join(fix, "react-rules")):
    shutil.rmtree(os.path.join(fix, "react-rules"))
for dst, src in copies.items():
    os.makedirs(os.path.dirname(os.path.join(fix, dst)), exist_ok=True)
    shutil.copyfile(os.path.join(kit, src), os.path.join(fix, dst))
open(prov, "wb").write(b"".join(lines))
PY
  fi
  BODY="Bumps the quality-kit pin from $PIN_VERSION to $LATEST_VERSION: QUALITY_KIT_SHA $KIT_SHA ($LATEST_TAG). The kit at that commit stamped every profile before this PR opened."
else
  bash "$KITSRC/bin/stamp.sh" "$CONSUMER_DIR" --profile "$PIN_PROFILE"
  BODY="Bumps the quality-kit pin from $PIN_VERSION to $LATEST_VERSION."

  # --- seed the burn-down for findings that would block the bump commit -----
  # stamp.sh seeds the ledger only while it is empty, so a consumer that already
  # has one never gets entries for rules a newer kit ships at `error` (the kit's
  # own quality-kit/* rules). Their pre-existing hits then fail the consumer's
  # own pre-commit validate:fast, the commit below is refused, and no PR opens
  # (booking-platform, #98). So add each error-severity rule the ledger lacks,
  # at the count the ratchet will take with it ledgered (two passes, as in
  # stamp.sh: a ledgered TS rule lints at warn, so warning-exempt scopes drop
  # out), dropping any that recount measures at 0 (the ratchet's "complete").
  # Existing entries are never touched: absorbing new violations of a ledgered
  # rule is exactly what the ratchet forbids. Can't count (a failed install, or
  # baseline-rules.sh exiting non-zero) → leave the ledger alone; then, if the
  # re-stamped oxlint.config.ts sets a quality-kit/* rule at "error" that neither
  # burnDown nor permanent ledgers, stop (exit 1) naming them: the consumer's own
  # hook would refuse the commit on their hits anyway. Otherwise say so and bump.
  # $KIT, not $KITSRC: --errors is this checkout's flag; an older tag lacks it.
  # ponytail: TS profiles only. Python's ledger is rendered into ruff.toml,
  # which the manifest hashes, so seeding it here would need stamp.sh's render
  # and re-hash; there, ledger the rule and re-stamp by hand.
  if [ "$PIN_PROFILE" != python ]; then
    # seed_burn <rules> [<recount>]: add <rules> the ledger lacks, at the
    # recount's number when given (dropping any it counts 0); prints what it added.
    seed_burn() { python3 - "$CONSUMER_DIR/.quality-kit.json" "$@" <<'PY'
import json, sys
path, add = sys.argv[1], json.loads(sys.argv[2])
if len(sys.argv) > 3:
    recount = json.loads(sys.argv[3])
    add = {r: recount[r] for r in add if recount.get(r, 0) > 0}
d = json.load(open(path))
burn = d.setdefault("ruleOverrides", {}).setdefault("burnDown", {})
new = {r: n for r, n in sorted(add.items()) if r not in burn}
if new:
    burn.update(new)
    open(path, "w").write(json.dumps(d, indent=2) + "\n")
print(json.dumps(new))
PY
    }
    # A fresh clone has no node_modules, so baseline-rules.sh can't find oxlint
    # and exits 3 — the step never seeded in real use, and the commit hook then
    # installed the deps itself and failed on the unseeded errors. Install with
    # the consumer's own manager first (stamp.sh already refused anything else),
    # --ignore-scripts as the box's pre-commit hook does: no lifecycle scripts
    # from the consumer's tree run here. A failed install (its stderr passed
    # through) is the seed step's failure; no lockfile → no install, and
    # baseline-rules.sh's exit 3 is.
    SEED_FAIL=""
    if [ ! -d "$CONSUMER_DIR/node_modules" ]; then
      INSTALLED=1
      case "$(bash "$KIT/bin/detect-manager.sh" "$CONSUMER_DIR")" in
        npm)  (cd "$CONSUMER_DIR" && npm ci --ignore-scripts --no-audit --no-fund) >&2 || SEED_FAIL="npm ci exit $?" ;;
        pnpm) (cd "$CONSUMER_DIR" && pnpm install --frozen-lockfile --ignore-scripts) >&2 || SEED_FAIL="pnpm install exit $?" ;;
      esac
    fi
    if [ -z "$SEED_FAIL" ]; then
      BR_RC=0
      ERRS="$(bash "$KIT/bin/baseline-rules.sh" "$CONSUMER_DIR" --errors)" || BR_RC=$?
      if [ "$BR_RC" = 0 ]; then
        cp "$CONSUMER_DIR/.quality-kit.json" "$WORK/quality-kit.json.pre-seed"
        NEW="$(seed_burn "$ERRS")"
        if [ "$NEW" != "{}" ]; then
          RECOUNT="$(bash "$KIT/bin/baseline-rules.sh" "$CONSUMER_DIR")" || BR_RC=$?
          # back to the pre-seed ledger: the discovery counts are what the recount replaces
          cp "$WORK/quality-kit.json.pre-seed" "$CONSUMER_DIR/.quality-kit.json"
          if [ "$BR_RC" = 0 ]; then seed_burn "$NEW" "$RECOUNT" >/dev/null; fi
        fi
      fi
      [ "$BR_RC" = 0 ] || SEED_FAIL="baseline-rules.sh exit $BR_RC"
    fi
    if [ -n "$SEED_FAIL" ]; then
      # The stamped config's quality-kit/* rules at "error" that the ledger lacks
      # (warn and non-kit entries never count; no config → none).
      UNLEDGERED="$(python3 - "$CONSUMER_DIR/oxlint.config.ts" "$CONSUMER_DIR/.quality-kit.json" <<'PY'
import json, os, re, sys
cfg, path = sys.argv[1:]
rules = set(re.findall(r'"(quality-kit/[^"]+)"\s*:\s*"error"', open(cfg).read())) if os.path.isfile(cfg) else set()
if rules:
    over = json.load(open(path)).get("ruleOverrides", {})
    rules -= set(over.get("burnDown", {})) | set(over.get("permanent", {}))
print(" ".join(sorted(rules)))
PY
)"
      if [ -n "$UNLEDGERED" ]; then
        echo "bump-pin: cannot seed burn-down ($SEED_FAIL) and the ledger lacks the kit's error-severity rules $UNLEDGERED — not bumping: their hits would fail the consumer's commit hook" >&2
        exit 1
      fi
      echo "bump-pin: not seeding burn-down ($SEED_FAIL) — the ledger already covers the kit's error-severity rules" >&2
    fi
  fi
fi

git -C "$CONSUMER_DIR" checkout -q -b "$BRANCH"
git -C "$CONSUMER_DIR" add -A
# The seed step's install must never ride into the bump commit, even in a
# consumer that doesn't gitignore node_modules. Unstaged after the fact, not
# excluded by pathspec: naming an ignored path in `git add` is an error (exit 1).
# Only when this run installed it: the clone had no node_modules then, so
# nothing tracked is touched, and a consumer's tracked one is left alone.
[ "$INSTALLED" = 0 ] || git -C "$CONSUMER_DIR" rm -r -q --cached --ignore-unmatch -- node_modules
git -C "$CONSUMER_DIR" \
  -c user.name="quality-kit-bot" -c user.email="quality-kit-bot@users.noreply.github.com" \
  commit -q -m "chore(quality-kit): bump pin $PIN_VERSION -> $LATEST_VERSION"
git -C "$CONSUMER_DIR" push -q -u origin "$BRANCH"

# --draft: a consumer's merge sweep may squash-merge any green non-draft PR
# (booking-platform's does), so a ready bump would reach main unreviewed.
# A human marks it ready after reading the bump diff. Both pin shapes.
gh pr create --draft --repo "$CONSUMER" --head "$BRANCH" \
  --title "chore(quality-kit): bump pin to $LATEST_VERSION" \
  --body "$BODY"
echo "bump-pin: opened PR for $CONSUMER $PIN_VERSION -> $LATEST_VERSION"
