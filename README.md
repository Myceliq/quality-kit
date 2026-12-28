# quality-kit

Fleet validation standard. Stamp it into a repo with
`bin/stamp.sh <repo> --profile <nextjs|vite|node|python|go>`; the repo's CI runs
`bin/check-drift.sh` against this kit at the repo's pinned version tag
(`quality-kit-v<VERSION>`), then runs the repo's own `validate`.

This repo is **public** for one reason: a stamped repo's CI checks it out by
tag, and a workflow's built-in `GITHUB_TOKEN` cannot check out a *private*
repo other than its own. While the kit lived inside the private `cockpit`
repo, every stamped repo needed its own hand-minted fine-grained PAT — manual
browser work per repo, with no API to automate it, and that was the binding
constraint on fleet-wide adoption. Public removes it. Nothing here is secret:
it is lint configs, shell scripts and a stamper.

Design spec lives in the private cockpit repo
(`docs/specs/2026-07-17-quality-platform-design.md`).

## The global pre-commit gate

`hooks/git-pre-commit` is the per-commit Codex review gate. Unlike everything
under `ts/` and `py/`, it is **not** stamped into repos — it is installed once
per machine as the global hook (`git config --global core.hooksPath`), so
changing it here does not move any repo's pinned version.

The kit requires **Bash 4.4+** (`mapfile -d`, `declare -A`); scripts that need
it refuse with an actionable message on an older Bash rather than a raw
syntax error — macOS ships 3.2 as `/bin/bash`, so `brew install bash` first.

Its verdict parsing lives in `codex_verdict()`, deliberately split out and
reachable via `REVIEW_HOOK_LIB_ONLY=1` so it can be tested directly. **Findings
are matched before any approval signal**. Most verdict cases in
`hooks/git-pre-commit.test.sh` are commits that really did pass while the hook
printed success; the ones marked "made-up" there are faults found by reading
the code. Read the comments there before widening a regex — two of them
document gaps that are deliberate, where the obvious "fix" reopens a hole.

### The staged-integrity preflight

`bin/staged-integrity.sh` runs inside the hook's deterministic block, in a
stamped repo, immediately **before** that repo's `validate:fast` and therefore
before any model call. The profiles validate *language code* — Pyright, Ruff,
tsc, a SLOC budget — and none of them sees a repository-shape defect. Five checks, using Git and Python 3 (for the burn-down ledger comparison):

| check | what it refuses |
|---|---|
| `git diff --cached --check` | leftover conflict markers, and whitespace errors under the repo's own `core.whitespace` / `.gitattributes` rules |
| blob size | a newly staged blob over the ceiling. Only new *content* counts: deletions carry no blob, a `chmod` or `git mv` re-lists the same object, and a large file already in `HEAD` and untouched never appears in the staged diff at all |
| case fold | two tracked paths that differ only in case, which become one file on a macOS or Windows checkout |
| symlinks | a symlink whose target is not in the commit — staged, or left broken because the commit deletes or renames what it points at, including emptying a directory it points at — and a symlink flattened into a regular file (index mode `120000` → `100644`) |
| burn-down ledger | a raised or newly added `ruleOverrides.burnDown` count, unless the same change raises the kit version or the ledger was never seeded (no `burnDownSeeded` marker and no prior counts) |

It reads the **index** — `git ls-files`, `git diff --cached`, `git cat-file` —
and never the working tree: the gate certifies what the commit will *contain*,
and the two diverge the moment anything is staged with `git add -p` or edited
after `git add`. All Git output is NUL-delimited, so paths with spaces,
newlines, glob characters or a leading dash are handled rather than split.

The size ceiling is **2 MiB** (`2097152` bytes), well clear of the largest
lockfiles and committed fixtures in the fleet and well under anything a binary
or a vendored archive reaches. Override it per repo or per commit with
`QK_MAX_STAGED_BLOB_BYTES=<bytes>`; a malformed value falls back to the default
with a notice rather than aborting, because a global hook that dies on a typo is
a fleet-wide commit freeze.

Three deliberate limits. The case fold is ASCII (`LC_ALL=C tolower`) over the
whole path, so it catches the pair that actually loses data but not a `src/` vs
`Src/` directory-case difference. Symlink targets that are absolute or climb
above the repo root are left alone — they are not the index's business. And a
link that was **already** broken when it was committed is not re-judged on every
later commit: doing that would leave the repo unable to commit anything without
`--no-verify`, and a gate people switch off is worse than the defect.

The kit is installed by copying, so the hook looks for the script in its sibling
`bin/` and then beside itself. In **neither** place the commit still proceeds by
default — one uncopied file must not freeze every commit on a box — but the skip
is reported the same machine-readable way an ungated review is:

    [staged-integrity] PREFLIGHT_SKIPPED reason=preflight_missing

and one row lands in the same `gate-skips.log`, same five columns, under a third
class: `install_failure`. It is deliberately **not** a `GATE_SKIPPED` reason.
Every reason that emitter takes means *this commit was not reviewed* — it says so
on the way past — and here the reviewer runs normally, so filing it there would
put "never reviewed" rows in the log for commits that were, and counting those
rows is the whole point of the log. One schema to census, its own class so
neither existing query picks it up by accident.

`REVIEW_HOOK_REQUIRE_GATE=1`, or `"requireGate": true` in `.quality-kit.json`,
refuses such a commit — before `validate:fast` and before the reviewer. A
preflight that is not installed is not a blip: it recurs on every commit until
someone copies the file, the same shape as `sandbox_init` and the opposite of an
unreviewable diff.

### When the review does not run

Every path that reaches a commit without a completed review now prints
`[codex-hook] GATE_SKIPPED reason=<reason>` and appends one tab-separated line to
`${XDG_STATE_HOME:-~/.local/state}/quality-kit/gate-skips.log`
(timestamp, reason, repo, branch, class). Before this, a skip was one
human-readable sentence in the commit output, so nothing downstream could tell
*reviewed and clean* from *never ran* — and in an agent-driven repo nobody reads
the sentence.

Reasons are classified into three kinds, because they want different answers.
The class is the log's fifth column, so this table is what a census over it reads:

| class | reasons | what it means |
|---|---|---|
| `provider_failure` | `codex_unavailable`, `usage_limit`, `sandbox_init`, `timeout`, `empty_output`, `error` | the review was **unavailable**. Retrying later works. |
| `structural` | `oversize_diff`, `oversize_plan_diff`, `plan_doc_advisory` | the diff is **not reviewable in this form**. No retry rescues it. |
| `install_failure` | `preflight_missing` | a **deterministic** gate is not installed. Written by `PREFLIGHT_SKIPPED`, not `GATE_SKIPPED` — the review itself ran. |

`usage_limit` and `sandbox_init` are separate reasons on purpose: neither is
transient. Usage exhaustion persists until the quota resets and a sandbox that
cannot initialise recurs on every commit until the environment is fixed, so in
both cases the gate is *reliably* absent while continuing to look installed.
Folded into a generic error, they needed a human to notice rather than a count.

**The default still permits the commit.** To refuse one instead, set
`REVIEW_HOOK_REQUIRE_GATE=1`, or put `"requireGate": true` in
`.quality-kit.json` so the setting travels with the repo and survives a fresh
clone or a CI runner that never sourced anyone's profile. An explicit
environment variable wins over the stamped value, so a deliberate one-off
remains possible.

Strict mode refuses an **outage**, not an unreviewable diff: of the review-skip
classes, only `provider_failure` blocks. Structural skips are still logged, but
blocking them would leave a strict repo unable to land an oversized diff or a
plan doc at all, and no retry or alternative reviewer would change the answer.

`install_failure` blocks under strict mode too, by the same reasoning rather than
as an exception to it: a preflight that is not installed recurs on every commit
until someone copies the file — `sandbox_init`'s shape, the opposite of a diff no
retry can rescue. It is a separate class because the *review* still ran, so it
must never be counted as an unreviewed commit.

Knobs are read as `REVIEW_HOOK_<NAME>` first and `CODEX_HOOK_<NAME>` second
(`LIB_ONLY`, `MAX_DIFF_BYTES`, `MODEL`, `REASONING_EFFORT`, `REQUIRE_GATE`,
`TIMEOUT_SECONDS`), with a one-line notice when the legacy name is what supplied
the value. The names match the multi-provider fork of this hook so a stamped
fleet migrates once rather than twice; the old names keep working until every
call site has moved.

`hooks/hooks-doctor.sh <workspace-root>` answers the question nothing else on a
box can: *is the gate actually live here?* A repo-local `core.hooksPath`
silently overrides the global one, and git skips a hooks directory with no
`pre-commit` without any error at all — so an ungated repo looks exactly like a
gated one. It reports `OK` / `STALE` / `GATE-OFF` / `ORPHAN` per repo and exits
non-zero if any live repo is ungated.

## What the turn-end gate validates (`.quality/stop-validate.sh`)

The `Stop` hook runs the repo's `validate:fast` (`make validate-fast` for a
`make` runner) when the working tree has a non-docs change, and blocks the turn
on a red result. The tree it validates is the one the session stands in, taken
from the `cwd` field of the hook payload, so a session in a linked worktree is
judged on its own tree and not on whatever is dirty in the primary checkout.

It validates **only the project it is stamped into**: that project's primary
checkout and its linked worktrees. A tree counts as the project's when its
`git rev-parse --git-common-dir`, resolved to a physical absolute path, equals
that of the directory the script itself is installed in. When the session
stands anywhere else — another repository, another clone of this one, a
submodule — the hook exits 0 and runs nothing. A payload with no usable `cwd`
falls back to the hook process's own cwd, under the same rule.

A tree is validated once per change while it is green. After each green run the hook
records a fingerprint of the tree it validated (HEAD, the porcelain status, and
the content of every path that status lists) in that tree's own git dir, and a
later turn on an unchanged tree exits 0 without starting the runner. A red run records
nothing, so a red tree is validated again on every turn end (until the one-round
`stop_hook_active` release). When the
fingerprint cannot be computed, the gate runs as before. At most one turn-end
validate runs per project at a time: a hook that finds another one holding the
project's lock (`flock` on `quality-kit-validate.lock` in the git common dir)
does not wait for it: it exits 2 on the busy lock, telling the agent to run
validate:fast itself because this tree went unvalidated, and records nothing.
Like a red run, it is released after one blocked round (`stop_hook_active`).
The run itself is bounded: `QK_STOP_BUDGET` seconds from the hook's start
(default 105, at most 110; with the kill's 2 s grace that stays under the Stop
hook's 120 s timeout). A run still going at the deadline gets TERM, then KILL for
its whole process group after at most 2 s, and the hook **blocks the turn**
(exit 2), saying the tree went unvalidated. A Stop hook the runtime kills at its
timeout would end the turn unvalidated instead (kit#174). Like a red run, an
overrun is released after one blocked round. TERM, INT or HUP to the hook's
process group ends the run the same way (#208). Sent to the hook's shell alone, it does not
reach the run, which then keeps the project lock and ends at the deadline.

## The Codex turn-end gate (`hooks/codex-stop.sh`)

The kit stamps **no Codex hooks into a repo**. Codex launches a hook with the
turn's working directory and gives it nothing that names the project its
`hooks.json` was loaded from, so a hook stamped into a project cannot name that
project's own script. The Codex side of the turn-end gate is therefore one
**user-level** hook, installed once per machine like the global pre-commit gate.
(Probed on `codex-cli 0.162.1`; source read at `openai/codex` tag
`rust-v0.162.1`.)

At turn end `hooks/codex-stop.sh` reads the `cwd` field of the hook payload,
finds the checkout holding it, and runs that checkout's
`.quality/stop-validate.sh` **only when Codex itself treats that checkout as a
trusted project**. Anything else exits 0 and runs nothing.

### Install (once per machine)

1. Keep a checkout of the kit at a stable path, outside any project. Python
   3.11+ must be `python3` on the PATH Codex runs hooks with (the hook reads
   `config.toml` with `tomllib`).
2. Add a `Stop` entry naming the script by absolute path to
   `$CODEX_HOME/hooks.json` (`$CODEX_HOME` defaults to `~/.codex`), merging it
   into the hooks already there:

       {
         "hooks": {
           "Stop": [
             {
               "matcher": "",
               "hooks": [
                 { "type": "command", "command": "bash /abs/path/to/quality-kit/hooks/codex-stop.sh", "timeout": 120 }
               ]
             }
           ]
         }
       }

3. **Approve the hook once.** A hook Codex has not seen before does not run
   until it is approved in the TUI's hooks browser, which records its hash
   under `[hooks.state]` in `config.toml`. Until then it is skipped
   *silently*: no warning on the run, nothing in the transcript. Changing the
   command string changes the hash and needs a fresh approval; updating the
   script behind the same path does not.

The kit never reads or writes `$CODEX_HOME/hooks.json` for you and never writes
`config.toml`. Installing the hook and granting trust are the operator's call,
on their own machine. Confirm the gate is live rather than assuming: end a turn
in a trusted, stamped repo with a failing `validate:fast` and a non-docs change,
and check the turn is blocked.

### Which repositories it runs in

The same ones whose project config Codex would load, resolved the same way:

- The checkout is the nearest ancestor of the payload's `cwd` that holds a
  `.git` entry. A repository nested inside another is its own checkout.
- Its trust is the first `[projects."<path>"]` entry with a `trust_level` in
  `$CODEX_HOME/config.toml`, looking up the checkout's canonical path, then its
  path as spelled, then the same two for its main checkout when it is a linked
  worktree. Only `trust_level = "trusted"` runs the gate; an explicit
  `"untrusted"` on a worktree wins over a trusted main checkout.
- A linked worktree counts as its main checkout's only when the registration
  under `<main>/.git/worktrees/<name>/` points back at that worktree and the
  main checkout owns the git directory. The hook runs no `git` command to
  decide this and reads nothing from the checkout's own git config.
- Trust is keyed by path, so a second *clone* of a repo needs its own entry.

It is deliberately narrower than Codex in three cases, each of which leaves the
gate off: trust that exists only in a `-c` override or a managed/system config
layer, a non-default `project_root_markers`, and a trust entry on a
subdirectory of a checkout.

The checkout must also carry both `.quality/stop-validate.sh` and
`.quality-kit.json`. The script that runs is the checkout's own copy, with its
exit status and stderr passed through.

### Upgrading a repo stamped before 0.5.9

Earlier kits stamped `.codex/hooks.json` with a `Stop` and a `PostToolUse`
entry. Re-stamping removes that file (the previous stamp's manifest lists it; a
hooks file the repo added itself is left alone), and `check-drift.sh` reports a
`.codex/hooks.json` that still runs `.quality/stop-validate.sh` or
`.quality/format-changed-adapter.sh`. The `PostToolUse`
formatter entry is gone without a replacement: Codex's `apply_patch` payload
carries no file path, so that hook never formatted anything. Any approval
recorded for the old project hooks under `[hooks.state]` is now unused.

## .quality-kit.json (written into each stamped repo)

    {
      "version": "0.2.0", "profile": "nextjs", "runner": "npm", "pendingFlags": [],
      "ruleOverrides": {
        "burnDown":  { "func-style": 143 },
        "permanent": { "import/no-default-export": { "level": "off", "why": "Next.js pages require default exports" } }
      },
      "ignoreOverrides": ["src/generated/**"],
      "ignoreOverridesWhy": { "src/generated/**": "codegen output, regenerated on every build" },
      "locBudget": { "budget": 5000, "paths": ["src/**", "scripts/*.sh"] }
    }

- `version` — kit pin; CI checks out tag `quality-kit-v<version>`.
- `profile` — which kit shape is stamped. `runner` — `npm` or `make`.
- `pendingFlags` — tsconfig strict flags a repo may temporarily override to
  `false` while burning down errors (sanctioned staging; drift-visible).
- `requireGate` — optional. `true` refuses any commit whose pre-commit review
  did not run (see *When the review does not run*). Lives here rather than only
  in the environment so it survives a fresh clone; an explicit
  `REVIEW_HOOK_REQUIRE_GATE` still overrides it.
- `ruleOverrides.burnDown` — `rule → allowed violation count`, generated on
  first stamp by `bin/baseline-rules.sh`. Applied at `warn` on TS profiles
  (visible, non-blocking); `extend-ignore`d on python, since ruff has no warn
  severity. `check-drift.sh --ratchet` re-counts every CI run: counts may only
  shrink, and an entry that reaches zero must be removed. A burn-down count may
  only go down: the pre-commit hook refuses a raised or new count, unless the
  kit version increases or the ledger has never been seeded. `stamp.sh` sets
  `ruleOverrides.burnDownSeeded: true` on any non-empty ledger (a legacy ledger counts as
  seeded with or without it, and emptying one must leave the marker behind); after that,
  an emptied ledger cannot be refilled at the same version and the marker cannot be removed.
- `ruleOverrides.permanent` — `rule → {level, why}`, never generated. `level` is
  `off` or `warn` (python: `off` only). A non-empty `why` is enforced.
- `ruleOverrides.drift` — optional, never generated: `drift rule id → {level, why}`
  for the drift-gate rules below (see *Drift rules — test parallelism and
  secrets in argv*).
- `ignoreOverrides` — repo-specific ignore globs appended to the fleet preset's.
- `ignoreOverridesWhy` — `glob → why`, one non-empty reason for every
  `ignoreOverrides` glob, enforced. An ignore silences every rule on its path
  and drops the path from the burn-down count, so it is held to at least the
  bar of a single `permanent` rule-off. A reason for a glob that is no longer
  in `ignoreOverrides` is refused too — remove it with the glob. A separate map
  rather than objects in `ignoreOverrides`, so the list stays the plain glob
  list the ruff render and the oxlint configs read.
- `locBudget` — optional. `bin/loc-budget.sh <repo>` fails when tracked source
  under `paths` (git pathspecs) exceeds `budget`, counting language-aware SLOC
  (blank lines, comments, and Python docstrings are free). `LOC_PATHS` /
  `LOC_BUDGET` env vars override this block; the block is the repo-committed
  default. Neither source configured is a loud refusal, not a
  default-everything sweep — sweeping the whole tree would silently count
  vendored/generated code. Not wired into stamped CI in v1; run it as an
  explicit CI step or locally.
- `unitSelection.mergeGroup` — optional, TS profiles. `"select"` (the default
  when absent) selects the unit tests of merge-queue runs the way pull requests'
  are: by `unitSelection.selector` when one is set, else by
  `vitest run --changed <base>`; `"full"` runs the full unit suite on every merge-queue run.
  Pull requests always select. Any other value, or a file that cannot be read
  as one of these (not JSON, not an object, `unitSelection` not an object),
  fails closed to the full suite on merge-queue runs.
- `unitSelection.selector` — optional, opt-in, never generated, TS profiles. The
  repo-relative path of a script of the repo's own that picks the unit tests on
  pull requests and merge-queue runs, in place of `vitest run --changed`. With
  none set, nothing changes. `bin/unit-selector.sh` calls it from the repo's
  checkout as
  `node <base tree>/<selector> --suite unit --base <sha> --head <sha>`:
  - The base tree is the **base commit's** whole tree with its own packages,
    installed from its own lockfile, so a change cannot rewrite the script that
    picks its tests, and the selector may import its neighbours and packages. The
    pull request that adds a selector therefore runs the full suite. The extra
    install costs about what the job's own does. It runs no install scripts: a
    selector that needs what one builds fails, and the full suite runs.
  - It prints `all`, `none`, or one test file per line. `none` is the only answer
    that runs no unit tests. Vitest matches a path as a substring, not as a
    pattern: `src/[id]/a.test.ts` is safe, and a longer path that contains a
    printed one runs too.
  - The full suite runs, and the step summary says why, when it prints nothing,
    prints anything else, exits non-zero or takes over 120 s; when it does not
    exist at the base commit, or that commit's packages do not install; when
    Vitest collects none of the files; when the
    change touches `.quality-kit.json`, a `package.json`, a lockfile, the package
    manager's own settings, or a `tsconfig*.json`, `vitest.config.*` or
    `vite.config.*` at any depth; and on merge-queue runs unless
    `unitSelection.mergeGroup` is `"select"` or absent. Every other file that
    `--changed` cannot follow (data, fixtures, snapshots) is the selector's to
    place.
  - The selected files run through `npm run test:unit`, with npm's environment and
    hooks. A failing selected run is reported as it is, never replaced by a rerun.
  - A helper process the selector leaves running is ended before the tests start,
    unless it cleared the environment it was given.
  - It has the job's read-only token as `GH_TOKEN`, in a step of its own; the
    tests' step does not get that variable.
- `deferValidate` — optional, opt-in, never generated, TS profiles. A list of
  event names, of which `"pull_request"` and `"push"` have an effect, e.g.
  `["pull_request", "push"]`. On a listed event the `Quality` workflow skips its
  `Kit self-test` and `Validate` steps and runs a step named
  `Validate deferred to the merge queue` instead, when the merge queue covers the
  change. Each event has its own condition:
  - `pull_request`: a merge queue is active on the pull request's base branch
    AND the base is `main`, the branch whose pushes this workflow also runs on.
    The queue is read live from the rules API with the job's token. This assumes
    the change will merge through the queue, whose run validates it. A pull
    request that later bypasses the queue is validated by its push run (below),
    and the push trigger covers only `main`, so a pull request into any other
    branch never defers: bypassing the queue there would land it with no
    `Quality` run at all.
  - `push`: this exact commit already carries merge-queue runs of the `Quality`
    workflow, at least one, every one completed with conclusion success. That is
    evidence the queue validated the commit, since a merge-queue run never
    defers. A commit that reached the branch without the queue (a ruleset bypass
    actor pushing or merging directly) has no such run and runs `Validate`.

  Absent (the default), empty, or any value that is not a list changes nothing.
  It fails closed to running `Validate`: a `.quality-kit.json` that is not a JSON
  object, an API read that is refused, fails or cannot be parsed, a base other
  than `main`, a base with no `merge_queue` rule, and a pushed commit with no
  merge-queue run, or any
  run not completed/success, all mean no deferral, and such a run runs both the
  kit self-test and `Validate`. The drift gate, install and burn-down ratchet
  still run on every event. The kit self-test is most of a deferred run's time and
  its result changes only when the kit pin or the runner image changes; on a
  deferred run the drift gate and ratchet run without that run's self-test
  vouching for them, and the merge queue's run, which never defers, is what proves
  the kit's gates work on this runner, on every change before it merges. Use it
  when the queue's run makes the pull-request and push runs repeat work.
  Deferring `push` removes the only CI run of the full unit suite: pull requests
  and merge-queue runs select tests, with `--changed` or with the repo's own
  selector (which may answer that none are needed), unless
  `unitSelection.mergeGroup` is `"full"`. A repo that lists `push` should
  therefore set `unitSelection.mergeGroup` to `"full"`, which makes the queue's
  run the full-suite run, unless it accepts selected tests as its only CI run.
  The kit does not enforce this.
  The stamped TS workflow's `quality` job grants `actions: read` (read-only,
  beside `contents: read`) for the push check, so a repo gains that permission on
  re-stamp whether or not it opts in: the drift gate byte-compares the stamped
  workflow with the kit's template, so it cannot depend on `.quality-kit.json`.
- `testQuarantine` — optional, never generated:
  `{"command": "<shell>", "entries": [{"test": "<classname>::<name>", "expires": "YYYY-MM-DD", "reason": "..."}]}`.
  The static drift pass enforces the shape: a non-empty `command`, a real
  calendar date for every `expires`, a non-empty `reason`, one entry per test.
  Unknown keys are refused: anything but `command`/`entries` on the block, or
  `test`/`expires`/`reason` on an entry. The bound is date-only — run-count
  bounds (`runs`, `maxRuns`, `runCount`) are not supported, because the check
  runs once per invocation, keeps no state and cannot count runs.
  `check-drift.sh <repo> --quarantine` runs `command` through bash from the repo
  root with `QUALITY_KIT_JUNIT` set to a fresh path, and reads the JUnit XML it
  writes there (`<failure>`/`<error>` = failing, `<skipped>` = skipped). A
  failing test with a live entry reports `quarantined-skip` — neither a pass
  nor a failure. It refuses: a failing test with no live entry; an entry whose
  `expires` is before today (UTC); a stale entry whose test passed, was
  skipped, or is absent from the report; and a run it cannot read (no report,
  unparseable XML, zero testcases, or a non-zero exit with no failing
  testcase). A malformed block is refused without running `command`. Not wired
  into stamped CI; run it as an explicit CI step.

Rule ids use **config form**, not diagnostic form: core eslint rules are bare
(`func-style`), everything else is `plugin/rule` (`unicorn/filename-case`).
`bin/baseline-rules.sh` normalizes oxlint's `plugin(rule)` diagnostics for you.

Everything except `version` / `profile` / `runner` is repo-owned and survives a
re-stamp byte-exact.

## Where the stamped job runs

The stamped `quality.yml` runs on `ubuntu-latest` unless the Actions variable
`HEAVY_RUNNER` (the repository's own, or one inherited from the organisation) is
`pool`; then it runs on self-hosted runners labelled `self-hosted` and `sf-heavy`.
The workflow compares the variable and never uses its value as a runner name, so
unset or any other value means `ubuntu-latest`. A public repository and a pull
request from a fork always run on `ubuntu-latest`, whatever the variable says: the
job runs the change's own code, which must not reach your own machine.

The expression reads `github.event.repository.private`. Real payloads of all three
triggers (`pull_request`, `push`, `merge_group`) carry it, and so do those of
`schedule`, which the workflow does not use; the ones read were public repositories'
(2026-12). An event without the field runs on `ubuntu-latest`.

Before it installs anything, the job needs these on the runner: `bash`, `git`,
`python3` (standard library only), `gh` (read only when `deferValidate` lists the
event), the usual GNU coreutils, `grep`, `sed` and `awk` (mawk is enough), and for the pnpm
variant a `node` with `corepack`. `setup-node` brings the Node the repo's own steps
run on. Nothing uses `sudo`, `apt` or Docker; what the repo's own `validate` needs is
the repo's to check.

## Rule overrides — how they are enforced

- **Static** (`check-drift.sh <repo>`, toolchain-free, runs before install):
  schema — shapes, a non-empty `why` for every `permanent` rule and every
  `ignoreOverrides` glob, no rule in both sections, valid levels, positive
  integer counts.
- **Ratchet** (`check-drift.sh <repo> --ratchet`, runs after install): the real
  counting pass, wired into the stamped `quality.yml` as a post-install step.
- **Fail-closed on unknown rule keys.** The static check validates shape, not
  whether a rule id exists. A typo'd or removed-in-upgrade rule in `burnDown` /
  `permanent` is a hard oxlint config-parse error (`Rule '...' not found`,
  exit 1) at lint time — not a silent no-op. (Verified for oxlint/TS profiles;
  a typo'd ruff code may behave differently — not verified.) One named
  exception: `react/react-compiler`, which oxlint removed in 1.79. The nextjs
  and vite configs drop it from both ledgers so a ledger seeded before 1.95
  still loads. A `burnDown` entry for it is still reported by the ratchet
  ("burn-down complete … remove the entry"). A `permanent` entry for it is
  dropped silently, so remove it by hand when you re-vendor.

## SQL checks (first slice: the checker, not yet stamped)

`bin/sql-check.sh` checks Postgres / Supabase migrations. It is **not wired into
`stamp.sh`, `check-drift.sh` or a stamped CI workflow yet**; run it by hand until
that lands. SQL is an add-on to a repo's one profile (a `.sql` file lives inside a
nextjs, vite, node, python or go repo), not a sixth profile.

    SQUAWK_BIN=<squawk 2.74.0> bin/sql-check.sh --changed origin/main
    SQUAWK_BIN=<squawk 2.74.0> bin/sql-check.sh path/to/001_x.sql ...

- **Only changed files.** `--changed BASE` lints SQL added or modified since `BASE`
  (committed, staged, unstaged or untracked). Applied migrations are immutable, and
  the legacy corpus would land its findings all at once.
- **Fails closed.** No squawk, or any version but the one in `sql/pins.json`, refuses
  (exit 78). squawk ships weekly and adds default-on rules between releases.
- **squawk**, configured by `sql/squawk.toml`: migration safety (unsafe locks, table
  rewrites, drops, renames, `timestamp` over `timestamptz`). `assume_in_transaction`
  is on, because the Supabase CLI runs each migration file in its own transaction.
  Off, with the reason beside each in the file: the two timeout rules (one hit per
  file; set them on the DB role), the concurrent-index rules (under a per-file
  transaction each index needs a file of its own, so that is a per-repo choice for
  large hot tables), `prefer-bigint-*`, `require-enum-value-ordering`,
  `ban-drop-function`, `ban-drop-constraint`.
- **Four rules squawk cannot see**, run by the script itself over the changed files:

  | rule | flags |
  |---|---|
  | `quality-kit/sql-rls-enabled` | `create table` in `public` whose last RLS statement in the checked files (read in the order given) is not `enable row level security` |
  | `quality-kit/sql-policy-initplan` | `auth.uid()`, `auth.jwt()` or `auth.role()` in a policy not wrapped as `(select auth.uid())` |
  | `quality-kit/sql-definer-search-path` | `security definer` function with no `set search_path` |
  | `quality-kit/sql-grant-public` | `grant ... to anon` or `to public`, also inside `alter default privileges` |

  Comments (nested ones too), dollar-quoted function bodies and strings (`E'..'` with its backslash escapes too) are blanked first, so a
  keyword inside a body or a policy name never counts. A quoted identifier that is a plain lowercase
  word (`"public"."notes"`, `to "anon"`) is read as the unquoted name; any other (`"Notes"`,
  `"order-items"`, `"Anon"`) keeps its exact identity, as in Postgres, so it is neither a keyword nor
  `anon`. An `E'..'` string that a following string or comment could continue (Postgres joins them across a newline and reads the next segment with escapes too) is reported as `quality-kit/sql-unsupported-lexical` rather than modelled. A `/*` that is never closed is reported as `quality-kit/sql-unterminated-comment` (Postgres rejects such a file, so it is a broken file or a misread string; the statements it swallowed must not read as checked). A finding is waived by
  `-- sql-allow: <rule> <reason>` on its line or the line above; the reason is required.
  `sql-rls-enabled` reads only the checked files, so a table whose RLS is enabled in a
  later migration needs the waiver.
- **Left out on purpose:** sqlfluff (on a real 198-file Supabase corpus 95% of its
  3,300 findings were layout and capitalisation, and most of the rest were
  keyword-as-identifier false positives; its fixer also strips quotes from
  identifiers), and the database-backed lanes (`supabase db advisors`,
  `supabase db lint`, pgTAP) that need a migrated database.

## Drift rules — test parallelism and secrets in argv

`check-drift.sh` enforces four rules of its own. Each finding is a `DRIFT:`
line that starts with the rule id. An unbounded test run sizes its worker pool
from the machine's CPU count, so the default cap is **2 workers**.

- `quality-kit/vitest-max-workers` (TS profiles). The Vitest config that Vitest
  loads must bound its workers. That config is the first `vitest.config.*` in
  the repo root (`.ts`, `.mts`, `.cts`, `.js`, `.mjs`, `.cjs`, in that order),
  or the first `vite.config.*` when there is none. Its exported `test: { … }`
  block must set `maxWorkers: 2` (or `1`) as a literal, or
  `fileParallelism: false`. The following all fail: no config, a percentage,
  any other number, a computed value, a commented-out key, and the Vitest 3
  `poolOptions.*.maxThreads` / `maxForks` form. The kit stamps no Vitest config,
  so a stamped repo needs one:

      export default { test: { maxWorkers: 2 } };

  When the `test` settings cannot be read statically (a shorthand `test`,
  `test: someIdentifier`, or `export default config`), the gate prints a
  `note:` line and does not fail on this rule.
- `quality-kit/vitest-script-workers` (TS profiles). A `package.json` script
  that passes `--maxWorkers` / `--max-workers` with any value but `1` or `2`
  fails. There is one line per script, and it names the script.
  `--no-file-parallelism` passes.
- `quality-kit/pytest-xdist-workers` (python profile). pytest-xdist's `-n` /
  `--numprocesses` set to `auto`, `logical` or a number above 2 fails. The gate
  reads it from `addopts` in the pytest section of `pyproject.toml`,
  `pytest.ini`, `tox.ini` and `setup.cfg`, and from `pytest` command lines in
  the root `Makefile`, a backslash-continued recipe read as one line. Use `-n 2` or lower.
- `quality-kit/no-secret-argv` (every profile). `--token`, `--password` or
  `--api-key` with a value fails. The gate looks in `package.json` scripts
  (TypeScript profiles only), the root `Makefile` (backslash-continued lines
  read as one) and the hook commands in `.claude/settings.json` and
  `.codex/hooks.json`. Pass the secret through an environment variable instead.
  The line names the location, never the value. `--password-stdin` and
  `--token-file` pass.

A repo that has a real reason to diverge declares it in `.quality-kit.json`:

    "ruleOverrides": {
      "burnDown": {}, "permanent": {},
      "drift": { "quality-kit/vitest-max-workers": { "level": "warn", "why": "dedicated CI runner" } }
    }

- `level` `warn` prints each finding as a `warn:` line that does not fail the
  gate. `level` `off` silences the rule.
- `why` is required and must not be blank.
- A malformed entry is a `DRIFT:` line naming `ruleOverrides.drift[<id>]`, and
  it suppresses nothing. Malformed means a non-object `drift` or entry, another
  level, a missing `why`, or an id that is not one of the four.
- The oxlint configs and the ruff render ignore `drift`, so these ids never
  reach a linter. A re-stamp keeps the key.

## React rules — `ts/react-rules/`

Reference data, not code the kit runs. `ts/react-rules/` holds Vercel's React
best-practices rules (`best-practices/`), its composition-pattern rules
(`composition/`) and the web interface guidelines
(`web-interface-guidelines.md`), vendored as pinned upstream bytes that are
never edited here.

- **`SOURCE.json`** pins each source's repository, commit, licence (and licence
  file), and the sha256 of every vendored rule file, `_`-prefixed scaffolding
  included (the licence files are named but not hashed).
- **`coverage.json`** says what enforces each rule: one row per rule file
  (keyed by its filename stem; the guidelines file is the single row
  `web-interface-guidelines`), with `by` set to `oxlint` (an oxlint rule the
  `nextjs` profile resolves at error catches the rule's incorrect example, named
  in `rule`), `custom` or `review` (needs judgment), plus `static_export` (`n/a`
  only for rules that cannot occur in a Next `output: "export"` build) and a
  `why`.
- A **`custom`** row names, in `rule`, a quality-kit lint rule that the `nextjs` profile runs at error:
  `quality-kit/<id>`, from the oxlint JS plugin
  `ts/oxlint-react-rules.mjs`, which a nextjs stamp writes beside
  `oxlint.config.ts` as `oxlint-react-rules.mjs` (byte-owned and drift-checked
  like the config). A rule gets one only when it is decidable from one file and
  its vendored examples prove it; anything else is `review`.
- The plugin also carries **`quality-kit/no-use-effect`**, which backs no row:
  the `nextjs` profile runs it at error on every `useEffect` or
  `useLayoutEffect` call outside a directory named `effects/`, aliased imports
  and `import * as` namespaces included, and so is any name that some binding or
  assignment in the file may make one of them (`const R = React`,
  `const e = isBrowser ? useLayoutEffect : useEffect`), except where the value
  passes through a call, an object literal or an array. A direct
  `Name.key = value` is followed. A file outside
  `effects/` that exports one of the two, or the whole of `react`, is reported
  too, since the files importing it cannot be. `react19-no-forwardref` reports
  an export of the whole of `react` as well, also under `effects/`. The message
  of `no-use-effect` names the
  alternatives (compute during render, move the code to the event handler,
  fetch in a server component or route). A real subscription to an external
  system goes in `effects/` as a named hook. The exemption is anchored at the
  repo root, where `stamp.sh` writes the plugin: only an `effects/` segment
  below that root counts, so a checkout that itself sits under a directory
  named `effects` is still checked, and the result does not depend on the
  directory oxlint runs from. `rerender-move-effect-to-event`
  stays `review`: the rule catches that row's incorrect example, but a `custom`
  row's rule must be named after the row. `ts/no-use-effect.test.sh` proves the
  rule and its `effects/` exemption.
- **`ts/react-rules.test.sh`** fails when a vendored rule file has no row or a
  row names no file, when any byte differs from `SOURCE.json`, or when a row's
  values are invalid; with `OXLINT_BIN` set to the pinned oxlint it also checks
  every `oxlint` and `custom` row's rule is at error for
  `ts/oxlint.config.nextjs.ts` (oxlint's own `--print-config`, and for the
  plugin rules, which `--print-config` omits, the severity oxlint reports for
  them).
- **`ts/react-rules-fuzz.py`** lints random programs with a released plugin and with this
  checkout's, and fails when a report is lost. Run it by hand after changing how the plugin
  resolves names; CI has no tags to read the released plugin from.
- **`ts/react-rules.test.sh`** also lints each custom rule's vendored incorrect and correct examples:
  every incorrect example must fail with that rule and every correct one pass.

**Bumping to a new upstream commit** is an edit of `SOURCE.json` and
`coverage.json`: replace the files with the new commit's bytes, update that
source's `commit` and every changed sha256 in `SOURCE.json`, then add, drop or
reclassify rows in `coverage.json` until `ts/react-rules.test.sh` passes with
the pinned toolchain. Never edit a vendored file to make it pass.

## Stamping a repo — known gotchas

Hit during the mentzer-method pilot (Wave 1). Check these before opening the
stamp PR — most of them BLOCK a green stamp.

- **The kit stamps npm and pnpm, one per repo, and refuses everything else.**
  The stamped workflow hardcodes an install command and a `setup-node` cache key,
  and `check-drift.sh` verifies the `next` floor from *that manager's* lockfile,
  failing closed without one — so the manager has to be decided before anything
  is written. `bin/detect-manager.sh` decides it, and both `stamp.sh` and
  `check-drift.sh` call it, so the writer and the gate cannot disagree. The
  lockfile is the signal that matters (it is what CI installs); a declared
  `packageManager` only ever *adds* a signal, for a repo whose first lockfile is
  not committed yet. Two signals is ambiguous and is refused (`exit 78` from the
  stamper, a `DRIFT` line from the gate) rather than resolved — delete the
  lockfile for the manager the repo does not install. `yarn` and `bun` are
  deliberately out of scope and refused by name, never treated as npm — and so is
  a `packageManager` naming anything else at all (`deno@2.1.4`, or a mistyped,
  empty or non-string value): it becomes an `unsupported:<name>` signal and is
  refused under that name rather than read as silence. The prefix is what stops a
  near-miss like `pnpm!@9.0.0` — which corepack cannot resolve — from being
  cleaned up into the supported `pnpm`. **No evidence and evidence of the wrong manager are different cases.**
  A repo with no lockfile and no declaration still stamps as npm, since stamping
  before the first install reconcile is a normal flow; a repo that *declares* a
  manager the kit does not serve can never produce a green stamp.
- **A pnpm repo has to pin its pnpm when it is still on the old lockfile — and
  the stamper enforces it.** `quality.pnpm.yml` runs `corepack enable pnpm`, and
  corepack takes the version from `packageManager` when the repo declares one and
  otherwise resolves `latest`. pnpm ≥ 9 **refuses** a `lockfileVersion: '6.0'`
  lockfile outright (`ERR_PNPM_LOCKFILE_BREAKING_CHANGE` — measured, pnpm 11.9.0
  against a lockfile written by pnpm 8.15.9), so a repo still on the pnpm 8 format
  must declare an **exact** pnpm 8 version — `"packageManager": "pnpm@8.15.9"` —
  or CI resolves a pnpm that cannot read its own lockfile. Exact, not a range:
  corepack rejects `pnpm@8.x` with `Invalid package manager specification in
  package.json (pnpm@8.x); expected a semver version` (measured, corepack 0.35.0),
  which would swap one red CI for another. The `+sha512.…` integrity suffix
  `corepack use` writes is accepted, and checked for a real algorithm and that
  algorithm's exact digest length — corepack verifies the download against it, so
  a truncated or mistyped one is one more guaranteed-red install. Copy it from
  `corepack use pnpm@<version>` rather than typing it.
  This was documented from the start and documentation is not a gate, so
  `stamp.sh` now **refuses** (`exit 78`, before writing anything) a pnpm repo
  whose committed files already make the install impossible, and names the
  remedy. Scope, precisely: it checks the two things a stamp can check offline —
  that the declaration is a spec corepack can parse, and that the pnpm it selects
  owns the lockfile's generation. It does not prove the install *succeeds*: a
  version that does not exist in the registry, or a well-formed but wrong
  integrity digest, needs the tarball, and `stamp.sh` never leaves the box. Those
  two fail loudly on the first CI run; the ones checked here failed silently, by
  producing a green stamp. Both
  directions, both measured: a `6.0` lockfile without an exact pnpm 8
  declaration, and an exact pnpm 8 declaration against a `9.0` lockfile (pnpm 8
  refuses that one just as hard). A generation the kit does not know — it knows 6
  and 9 — is refused rather than guessed at, the same stance the drift gate takes
  on an unrecognised schema. The alternative is a stamp that prints "stamped" and
  hands back CI that cannot install, which is the whole of #7.
  The drift gate reads both generations; the workflow can only run one.
  Writing the `packageManager` field for the repo is still
  [#7](https://github.com/Myceliq/quality-kit/issues/7) part 4.
- **pnpm workspaces are not supported yet.** The floor check reads the ROOT
  importer, so a workspace that declares `next` in a package rather than at the
  root fails closed with "pins no next version". That is
  [#7](https://github.com/Myceliq/quality-kit/issues/7) part 5, which also moves
  where `package.json` and the test glob live.
- **Stamping does not gate Codex turns.** The Codex turn-end gate is a
  user-level hook, off until it is installed and approved once per machine, and
  skipped silently until then. See "The Codex turn-end gate" above.
- **`.claude/` gitignored.** The stamp writes `.claude/settings.json` (Stop +
  PostToolUse hooks); a repo that ignores all of `/.claude/` never commits it,
  so the drift gate fails (`… lost or altered the kit … hook`). Carve it out —
  `/.claude/*` then `!/.claude/settings.json` — and commit the file.
- **Regenerated lock vs strict `npm ci`.** Adding the kit devDeps + regenerating
  `package-lock.json` can surface a pre-existing peer conflict the old lock had
  absorbed (mentzer: `openapi-typescript` ✗ `typescript@7`). `npm install` is
  lenient; CI's `npm ci` is strict → ERESOLVE. Reconcile via npm `overrides` or
  a compatible bump (respect the repo's `.npmrc`); confirm a clean `npm ci`
  before the PR.
- **First stamp commit can't pass the local hook.** Once `.quality-kit.json`
  exists, the global pre-commit runs `validate:fast`, which can't be green
  pre-burn-down. Commit the initial stamp from a context without the kit hook
  (or via `git commit-tree`). This is the one bootstrap exception — never
  `--no-verify` on the burn-down work itself.
- **nextjs profile floors `next` at 16.3.1, and the drift gate enforces it.**
  Anything older **segfaults** in `next build` under `CI=1` against the pinned
  `typescript@7` (measured: 16.2.4 → exit 139/134, deterministic; 16.3.1 → exit 0
  and it type-checks with TS7). Both halves of the failure are invisible: a local
  build sees TS7 as missing, quietly `npm install`s its own TypeScript and goes
  green, while the CI log ends at `Command "npm run build" exited with 1` naming
  neither TypeScript nor a signal. Fix with `npm install next@latest` (`pnpm add
  next@latest`) and commit the lockfile. The gate reads the LOCKFILE, not the
  `package.json` range — `package-lock.json` on npm, `pnpm-lock.yaml` on pnpm
  (`lockfileVersion` 6 and 9, and it fails closed on any other schema rather than
  guessing). The install command installs the lock, so a conforming `^16.3.1`
  over a stale lock still
  ships the segfault. Do **not** reach for `typescript: { ignoreBuildErrors: true }`:
  on a current Next it suppresses a check that works.
- **The ts profiles floor Node at 22.12.0, and the drift gate enforces it.**
  The pinned toolchain sets that floor: oxlint/oxfmt/Vite (and all their platform
  bindings) declare `^20.19.0 || >=22.12.0`, and `ultracite` pulls `commander@15`
  at a flat `>=22.12.0` with **no Node 20 branch** — so the intersection is
  22.12.0, roughly two majors above what Next alone asks for. On Node 20.9–20.18
  `npm run validate` dies on the *runtime* before it reads any code, and with
  `engine-strict` the install itself fails; neither failure names Node. The
  stamped `quality.yml` runs Node 24, so **CI never sees this** — only a developer
  or a delegate on an older Node does. `stamp.sh` writes
  `engines: { "node": ">=22.12.0" }` into `package.json`, and the gate fails the
  repo if the declared range admits anything older. Note `^20.19.0 || >=22.12.0`
  copied off oxlint does **not** satisfy it: `||` is OR, so that range still
  admits Node 20.19. A *stricter* floor (`>=24`) is yours to keep — a re-stamp
  never lowers one. The range parser is deliberately narrow (`>=`, `^`, `~`,
  `=`, exact, x-ranges, combined with spaces and `||`); anything else —
  hyphen ranges, `v`-prefixes, prereleases, build metadata, a strict `>`, two
  lower bounds in one branch — is **refused, not guessed at**, with a message
  naming what to write instead. A range whose bounds admit no Node at all
  (`>=22.12.0 <22.12.0`) is reported as unsatisfiable.
- **A tool pin is a floor too: a re-stamp never downgrades a `devDependencies`
  version.** `stamp.sh` writes `ts/pins.json` into `package.json` and never
  touches the lockfile, so lowering a version would leave the two out of sync
  and `npm ci` would refuse the tree. A repo on a HIGHER exact version than the
  kit's pin keeps it (#80: booking-platform's `vitest` bump for an advisory);
  a lower or missing one, or anything that is not an exact version (a range, a
  tag), is set to the pin. After a stamp that raises a pin, refresh the lockfile.
- **`validate:fast` lints with `--quiet`; `validate` (CI) does not.** The
  warning list of a mature repo is hundreds of KB per run (booking-platform
  measured 412 KB against 476 B quiet, #564) and drowns the repair loop.
  `--quiet` hides warning-severity diagnostics only: an error still exits
  non-zero, so the gate is unchanged. Full `validate` keeps printing warnings.
- **The ts `validate:fast` format-checks and lints only the changed TS/JS files.**
  It runs `format:check` and `lint --quiet` through `.quality/run-changed.sh`
  (stamped from `bin/run-changed.sh`), which passes the changed TS/JS files to one
  `npm run <script> -- … <file…>` call and skips it when there are none. Both
  calls also pass `--no-error-on-unmatched-pattern`, so a change whose changed TS/JS
  files are all ignored by the tool (oxlint's own config, or a generated `*.gen.ts`
  for oxfmt) is not refused because no file is left to check (#164, #167). A listed file
  that is missing once the tool has passed does fail the call. Changed
  means the pre-commit hook's staged list when it hands one over (`QK_STAGED_FILES`),
  otherwise staged, unstaged and untracked files against `HEAD`; a list that cannot
  be computed falls back to the whole repo, never to "nothing changed". It no longer
  runs the burn-down ratchet either, so the type-aware lint runs once, on the changed
  files (#154). Full `validate` and CI's `check-drift.sh --ratchet` stay the gate of
  record for anything that selection misses, burn-down counts included: a count is
  repo-wide, so a re-count over changed files would under-report. The python
  `validate-fast` still runs `make ratchet`.
- **`validate:fast` fails on a clean tree only when vitest collected nothing.**
  `vitest run --changed` with no ref selects uncommitted changes, so on a clean
  tree it reports `No test files found` and exits 0; the script turns that into
  a failure. It reads vitest's own report, never `git status` alone: a repo
  whose vitest config resolves changed files against a base ref
  (`experimental.vcsProvider`) has tests to run after a commit, and they run.
  With uncommitted changes, zero collected tests still passes (a docs-only edit).
- **`validate:fast` bounds Vitest to 2 workers (`--maxWorkers=2`), never raising a
  lower configured limit.** The focused run is the one agents repeat, so an
  unbounded pool sized from the CPU count multiplies across parallel sessions.
  Vitest merges a CLI `--maxWorkers` over the config, so the script first asks
  the project's own Vitest what `maxWorkers` it resolves to (`resolveConfig` from
  `vitest/node`, which also folds in `VITEST_MAX_WORKERS`, a percentage and
  `fileParallelism: false`) and omits the flag when that is 1. A probe that
  cannot run, or takes over 30 s, falls back to the flag and says so in one line
  on stderr; otherwise the script says nothing about it. A config with
  `test.projects` never gets the flag, so its own limits stand: the flag reaches
  only projects that do not extend the root, and Vitest refuses to run two
  projects of one group with different limits. There is no `--minWorkers`: Vitest
  4 (the kit's pin) rejects it as an unknown option and exits before running a test.
- **Nothing may be committed under `.quality-kit-src/`, in any profile.** In the
  TypeScript profiles the stamped `quality.yml` checks the kit out there and the
  stamped lint and format configs ignore it, so a committed file would be checked
  by neither. The drift gate refuses it; the untracked CI checkout is fine.
- **A stamped ts or python repo must have at least one test file, and the drift
  gate enforces it.** (The go profile is exempt: `go test ./...` passes on a
  module with no test file.) `test:unit` is in the canonical `validate` chain,
  and both runners treat an empty collection as a failure — `vitest run` exits 1, `pytest` exits 5 and
  `make` propagates it — so a repo stamped with no tests is **red on day one**,
  for a reason its own build log explains badly. The gate matches the runner's
  real collection rules — including each runner's own exclusions, plus every
  dotted directory so the kit's in-repo `.quality-kit-src` checkout is never
  counted. On the ts profiles that is vitest's default include
  `**/*.{test,spec}.?(c|m)[jt]s?(x)` **and** a *bound* suite declaration inside
  it: a matching file that declares none is collected and then fails with `No
  test suite found in file`, which is the same red. Bound matters — vitest's
  `globals` default is **false**, so `it` / `test` / `describe` / `suite` /
  `bench` must be imported from `vitest` (named, aliased, or as a namespace)
  unless your vitest config sets `test.globals: true`; a bare `it(...)` with no
  import throws `it is not defined` at run time. On python it is pytest's default
  `test_*.py` / `*_test.py` **and** a real item inside it — a top-level `test*`
  function, or a `test*` method on a top-level `Test*` class or any
  `unittest.TestCase` subclass — checked against the file's AST rather than by
  grep. pytest imports a matching module and still exits 5 if it declares no
  item, so neither a helper named `test_helpers.py`, nor `class TestHelpers:
  pass`, nor a `test_x` method on a plain non-`Test*` class satisfies the gate.
  Fix it by writing a test — `src/smoke.test.ts` or `tests/test_smoke.py`. A
  repo that configures its runner's collection away from the defaults (a
  `test.include` in a vitest config, `python_files` / `testpaths` in a pytest
  config) gets an explicit hand-off instead: the gate cannot evaluate those
  rules before install, says so on stderr, and leaves the guarantee to the
  repo's own `validate` run. Do **not** reach for `vitest run --passWithNoTests`:
  it turns the repo green by deleting the requirement rather than meeting it,
  and would go on silently absorbing a later misconfiguration that stops
  collecting the tests you do have.
- **codex may false-flag the TS7 pin.** The pre-commit heuristic flags
  `typescript@7.0.2` as "outside the lint peer range". Benign —
  `oxlint-tsgolint` is the TS-Go-native linter, built for TS7.
- **`.github/**` edits trip protected-path.** On repos under the F1 ruleset the
  stamp PR (and every strict-flag burn-down PR) needs a one-time owner override.
- **Blast radius is large on mature repos.** Expect big counts (mentzer: ~1.6k
  tsc, ~9.9k oxlint). Stage the 3 high-blast tsconfig flags via `pendingFlags`
  and burn down incrementally — do NOT fix everything before the first green
  merge.
- **First stamp needs the toolchain installed to seed the burn-down.** Generation
  runs the repo's real linter. Stamping before `npm ci` (or without ruff on PATH)
  leaves `ruleOverrides.burnDown` empty and prints the follow-up command — the
  stamp still succeeds, but CI will be red until you re-run
  `quality-kit/bin/stamp.sh <repo> --profile <profile>` and commit the result.
  Do not run `baseline-rules.sh` by hand and copy its numbers in: that single
  pass records discovery counts, not the recount `check-drift.sh --ratchet`
  measures, so it seeds a ledger the ratchet rejects on day one. Re-stamping
  re-seeds because the burn-down is empty until then. Do not edit `ruff.toml`
  directly either: that file is rendered from the burn-down, and the drift gate
  compares it against a fresh render.
- **The first `.quality-kit.json` diff is large, and that is correct.** A mature
  repo seeds one burn-down entry per failing rule (mentzer: ~85 rules / ~2.5k
  violations). Reviewers should read it as an inventory of accepted debt, not as
  weakening — every entry is counted, ratcheted, and must reach zero. Do not trim
  it by hand to look smaller; a count lower than reality fails the ratchet on the
  very next CI run.

## The go profile

`bin/stamp.sh <repo> --profile go` stamps a Go module. The runner is `make`: the
kit's `Makefile.quality`, a root `Makefile` that is also the kit's, a generated
`.golangci.yml`, and a repo-owned `.quality/go-contract.json`. Like the python
profile it stamps no CI workflow (see *python-profile CI gap*). The drift check
(`bin/check-drift.sh`) runs only where the repo wires it into its own CI, the same
as the python profile; nothing runs it for you. Of the protections below, only
`make lint`'s `--config .golangci.yml` holds without that wiring.

**Every linter is on.** `.golangci.yml` is golangci-lint v2 with `default: all`
and govet `enable-all` bar `fieldalignment`, a memory-layout lint whose fix
reorders struct fields without touching positional literals, so it breaks them or
swaps same-typed values (#223). Exactly three linters are disabled, by operator ruling:
`exhaustruct`, `wsl` and `gomodguard`, each deprecated and each superseded by a
successor (`exhaustruct_v5`, `wsl_v5`, `gomodguard_v2`) that is on. Complexity and
length limits stay at each linter's own default; the kit sets no number.
`_test.go` files skip three of them: `funlen`, `wsl_v5` and `exhaustruct_v5`,
which make test tables and test functions pad out. Every other linter still reads
test files. The `funlen-test`, `wsl_v5-test` and `exhaustruct_v5-test` fixtures
prove each exclusion: the linter reports `incorrect.go` and stays silent on the
same code in the fixture's `excluded_test.go`.

**Banned calls (forbidigo).** `fmt.Print*`, `print` and `println`;
`exec.Command` (use `exec.CommandContext`); and `io.ReadAll` / `ioutil.ReadAll`,
which have no size bound. The bounded read is `io.ReadAll(io.LimitReader(r, n))`
written on one line as the whole right-hand side or return value (an exclusion
rule in the config lets exactly that shape through; forbidigo itself sees only
the callee), or `io.CopyN` into a `bytes.Buffer`. noctx also reports
`exec.Command`; the config drops that duplicate, so an exception names forbidigo
alone. The `forbidigo-exec` and `forbidigo-readall` fixtures prove both rules.

**An exception is one comment:** `//nolint:<linter> // <reason>`. nolintlint
requires the linter name and the reason, so a bare or blanket `//nolint` fails.
golangci-lint applies it to its line, or, on a declaration line (a `func`,
`type` or `var`), to that whole declaration, as the design allows; keep it on the
offending line.
Go has no burn-down, `permanent` or `ignoreOverrides` entries, and `ratchet` is a
no-op; `check-drift.sh` reports DRIFT if `.quality-kit.json` carries any.

**The contract, `.quality/go-contract.json`.** Repo-owned: stamped once from the
kit's skeleton (with `module` taken from `go.mod`) and never overwritten.

    {
      "module": "example.com/app",
      "systems": { "internal/store": { "may_import": ["internal/clock"] } },
      "modules": { "golang.org/x/sys": "why this external module is allowed" }
    }

- `module` is the module path. `systems` maps a directory under the `go.mod`
  directory to the packages it may import, beyond the standard library, its own
  packages and `modules`. `modules` lists each allowed external module with the
  reason. A `modules` key that is the module, contains it or sits inside it is
  refused (it would switch every system boundary off).
- Every system must name a directory that exists; the drift check reports a
  misspelled one, which would otherwise guard nothing.
- Code under no system may import the whole module, the standard library and
  `modules`. Every rule is a depguard rule.
- An allowed module covers its packages, not a separate module under its path:
  a module `go.mod` requires inside a listed one's path (`.../service/s3` beside
  `github.com/aws/aws-sdk-go-v2`) is denied in every rule until it has its own
  `modules` entry. A `go.mod` that requires a module inside this module's own path
  (`example.com/app/sdk`) is refused: the rules cannot tell its packages from the
  module's own. So the generated file depends on `go.mod` too: re-stamp after
  `go get`.
- At most 256 systems, 256 modules and 256 `may_import` entries per system, paths
  of at most 512 bytes, and at most 16 MiB of generated rules: the rules repeat the
  module list and the denied modules for every system.
- golangci-lint v2 has no config includes, so `.golangci.yml` is **generated**
  from the kit's base plus the contract (`bin/go-config.py`). Never edit it. The
  drift check regenerates it and compares byte for byte; a hand edit, or a
  contract changed without a re-stamp, is DRIFT. Change the contract, then
  re-stamp.

**The `go.mod` shape.** `stamp.sh` refuses, and the drift check reports, a
`go.mod` without both of these:

    go 1.27
    toolchain go1.27.5

The `toolchain` line is the **minimum** Go, not an exact pin: with
`GOTOOLCHAIN=auto` (the default) the go command may use a newer one. The kit's
tools are pinned in `go/PINS`; the line records the version they were built for.
A `godebug` directive in `go.mod` is refused, since it can bring back old runtime
behaviour, and so is an `ignore` directive (Go 1.25+), which drops directories
from `./...` and so from `make lint`, `test-unit` and `vuln`. The `go` line is the
pin's major.minor (or `<major.minor>.<patch>`) and must be below the pin. The
two cannot be equal: Go drops a `toolchain` line equal to the `go` line, so
`go mod tidy` removes it and every go command then fails with "updates to go.mod
needed". Fix a module with `go mod edit -go=1.27 -toolchain=go1.27.5`. The
repo must have exactly one `go.mod`, at the root, and no `go.work`: a nested
module takes its tree outside `make lint`, `test-unit` and `vuln`, and the drift
check reports one. It walks the working tree, not git's listing, so an ignored,
untracked `go.mod` is found too; like `./...`, it skips `testdata` and
directories starting with `.` or `_`, and nothing else (`node_modules` included). `go.mod` must be a regular file: a symlink
is refused unread, since go quotes a line it cannot parse. The kit reads `go.mod` with the go command itself
(`go mod edit -json`), never with a parser of its own, so **go must be on PATH**
wherever `stamp.sh` and `check-drift.sh` run for this profile: with no go, the
stamp refuses (exit 78) and the drift check reports DRIFT, "go is not on PATH".

**The root makefile is exactly `Makefile`.** make runs `GNUmakefile`, else
`makefile`, else `Makefile`, and on a case-insensitive volume a lowercase
`makefile` is the same file as `Makefile`. Rather than emulate that search, the
profile asks for one spelling: if the repo root holds any entry that is
`makefile` or `GNUmakefile` in any case and is not exactly `Makefile`, the stamp
refuses (exit 78) and the drift check reports DRIFT ("rename or remove <entry>").
Only the root's children are looked at, so a checkout directory named `makefile`
is fine.

**The root `Makefile` is the kit's:** one line, `include Makefile.quality`. A
repo's own rule there could define its own `validate`, wrap the include in a
conditional that never holds, or override `lint` after it, and `make validate`
would then pass without the kit's recipes. So the stamp refuses an existing
`Makefile` that is not the kit's (exit 78; `--force` replaces it) unless the manifest shows an
earlier kit stamped it unchanged, and refuses a symlinked one always. The drift
check refuses a symlink too and compares the file byte for byte. Put other build
steps in a script or a second makefile run with `make -f <file>`.

**Targets** (`Makefile.quality`):

- `format` runs gofumpt then goimports. `format-check` fails, listing the files.
- `lint` runs golangci-lint with `--config .golangci.yml`. `vuln` runs govulncheck.
- `test-unit` runs `go test -race -shuffle=on -p $(GO_TEST_P) ./...`; `GO_TEST_P` defaults to 4 and can be overridden
  with one positive decimal integer with no leading zero. Any other value stops make before a
  recipe runs, since it could reach `go test` as extra flags (`4 -run=^_` runs no test).
- `fuzz` runs each `Fuzz` target for `FUZZTIME` (default 30s), one at a time. A
  module with no fuzz target passes.
- `validate` is `format-check lint vuln test-unit`; `validate-fast` swaps `vuln`
  for the no-op `ratchet`.

The pinned tools (Go, golangci-lint, gofumpt, goimports, govulncheck) are in
`go/PINS`, each with its checksum: the Go and golangci-lint tarballs by sha256,
the go-installed tools' modules by their go.sum hash. `ci/install-go-tools.sh`
checks each download against it. The kit's `make validate` and its CI both
install through it, and the kit's go suites FAIL on a missing or different tool
unless `KIT_SELFTEST_NO_TOOLCHAIN=1` (a stamped repo's Kit self-test) opts out.

`bin/selftest.sh` runs up to four suites at a time, and no more than there are
CPUs; `KIT_SELFTEST_JOBS` overrides the number, and `1` runs them one after
another. A suite that runs the real golangci-lint carries the line
`# selftest-lane: golangci-lint`: those suites run one at a time, because a
linter uses every CPU. In a suite without the line, golangci-lint cannot take
its lock and always exits 3, so a case that expects a lint failure must check
the finding, not only the exit status. Each suite has its own `TMPDIR`, so a
golangci-lint running elsewhere on the machine does not fail one here.

The installer's cache, `quality-kit-go-tools` under `$XDG_CACHE_HOME` (default
`$HOME/.cache`), is **single-user by design**, and the installer checks that
instead of assuming it: it creates each directory on the way with mode 0700 and
refuses any that is a symlink, is not the current user's, or is writable by its
group or others. Each entry is keyed by the sha256 of `go/PINS` and the
installer, filled once in a staging directory, and published by a rename that
never replaces an entry. On every use each tool binary is checked against the
sha256 recorded when it was installed; a mismatch is an error naming the entry,
never a silent reinstall.

The PostToolUse hook formats changed `.go` files with gofumpt and
goimports when both are on PATH, and skips quietly when they are not.

**The line budget (`bin/loc-budget.sh`).** In the go profile, Go code is counted
by Go's rules: blank lines, `//` lines and `/* */` blocks are free, raw-string
lines count. The script asks `go list` which files use cgo, and every comment
line of those counts, since a cgo preamble is C source; go missing or `go list`
failing fails the budget closed. A repo that has not adopted the go profile is
not budgeted by Go rules: its `.go` files count as pure Go, cgo or not, and need
no go.

**Known limit.** golangci-lint prefers a `.golangci.json`, `.toml` or `.yaml` over
`.golangci.yml`. The drift check reports one at the repo root, and `make lint` is
immune (`--config .golangci.yml`). A `.golangci.*` in a **subdirectory** is not
reported: it affects a bare `golangci-lint run` started in that directory, but
not `make lint` and not a run from the root.

Other limits the kit does not close:

- A `//go:debug` line, or a `//go:build goX.Y` constraint on a file, can bring
  back an older Go's semantics for that file.
- golangci-lint skips a file with a `// Code generated ... DO NOT EDIT.` header
  (tracked in #187), so generated code is not linted.
- A file behind a custom `//go:build` tag is not compiled, so it is not linted
  or tested by `make lint` and `make test-unit`.

## Releasing

Bump `VERSION` and merge; CI tags it. `.github/workflows/release.yml` runs
`bin/release-tag.sh` on every push to main and, when `quality-kit-v<VERSION>`
doesn't already exist on the remote, pushes an annotated tag on the commit
that last changed `VERSION` (`git log -1 -- VERSION`), not the merge commit
that triggered the run. It never moves an existing tag — a version already tagged is a no-op,
and a malformed `VERSION` fails the workflow instead of tagging nothing.
Repos upgrade by re-running stamp.sh (new PR).

**The tag is the release.** A version that is merged but never tagged looks
shipped and is not: stamped repos resolve `quality-kit-v<version>` and their
CI fails at checkout. This has already happened twice (v0.3.0, v0.5.4) — the
second time is why tagging is CI's job now, not a step a human remembers to
run. Before telling anyone a version exists, confirm
`git rev-list -n1 quality-kit-v<version>`.

## python-profile CI gap (v1)

Repos stamped with `--profile python` get **no stamped CI workflow** in v1 —
the drift gate + validate CI for python lands with Wave 3. Until then, python
enforcement is local-only: pre-commit `validate-fast` + the companion
post-run gate + the stamped local tooling. This is a deliberate, documented
gap, not an oversight.
