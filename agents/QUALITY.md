<!-- quality-kit:begin -->
## Quality gates (quality-kit — stamped, do not edit this section by hand)

Validation contract (`npm run` / `make` per this repo's `.quality-kit.json`
runner; CI differs only as noted under `validate`):

- `validate` — full gate: format:check → lint → typecheck → unit tests → repo
  extras → build. CI runs `npm run validate` for events other than pull requests
  and merge-queue runs. For those, it runs the same chain with unit tests narrowed
  to `npm run test:unit -- --changed <base>`, falling back to the full suite when
  the base is unavailable or has no shared history, the diff touches a file the
  selection cannot reliably track, or no tests are selected despite source changes.
  A failing selected run is not retried. A green PR check is not proof the full
  suite passed. A repo whose `.quality-kit.json` `deferValidate` lists
  `pull_request` or `push` skips that event's `validate`, and the kit self-test,
  while its condition holds: for a pull request, an active merge queue on the
  base AND a base of `main`, the branch whose pushes CI also runs on and so the
  fallback if the queue is bypassed; for a push, a passed merge-queue run on that
  exact commit. With both listed, the queue's own run is the only CI `validate`
  for changes that merge through the queue into `main`.
- `validate:fast` (make: `validate-fast`) — repair loop: format:check → lint →
  typecheck → affected tests. On npm it format-checks and lints only the
  changed TS/JS files (`.quality/run-changed.sh`); make adds the burn-down
  ratchet after lint. Full `validate` and CI's `check-drift.sh --ratchet` stay the gate of
  record for what that misses, burn-down counts included. Run after EVERY implementation attempt and
  before reporting done. Never assume a hook already ran it: the Codex
  turn-end gate is a user-level hook that is off until the user has installed
  and approved it and trusted this project in their own Codex config, and it
  is skipped silently until then. Pre-commit still runs it. If you cannot paste
  the output, you have not run it.

Rules (CI drift gate enforces these — a PR that violates them cannot merge — except
the burn-down no-raise rule below, which the local pre-commit hook enforces):

- Never edit stamped files (`.quality/`, with one exception: the go profile's
  repo-owned `.quality/go-contract.json`; `oxlint.config.ts`, `oxfmt.config.ts`,
  `tsconfig.quality.json`, `.github/workflows/quality.yml`;
  python profile: `ruff.toml`, `pyrightconfig.json`, `Makefile.quality`;
  nextjs profile: `oxlint-react-rules.mjs`;
  go profile: `.golangci.yml`, `Makefile.quality`).
  Change the kit at github.com/Myceliq/quality-kit and re-stamp instead.
- Never add lint/type suppressions — including any oxlint disable /
  disable-line / disable-next-line comment, any TypeScript ts-expect-error or
  ts-ignore pragma, any Python no-qa or type-ignore marker — to get green.
  A genuinely needed one = bump `.quality/suppression-baseline.json` in the
  same PR and justify it in the PR body.
- Never relax tsconfig strict flags. Sanctioned staging lives ONLY in
  `.quality-kit.json` `pendingFlags`.
- Never edit `oxlint.config.ts` / `ruff.toml` to silence a rule. The only
  sanctioned outlet is `.quality-kit.json` `ruleOverrides`, edited in the same
  PR as the code it covers:
  - `burnDown` (`rule → count`) — a temporary, counted allowance. CI re-counts
    every run: the count may only shrink, and when it reaches zero the entry
    must be removed. A burn-down count may only go down: the pre-commit hook
    (`staged-integrity.sh`) refuses a raised or new count, and a kit-version
    increase (or a ledger that was never seeded (no `burnDownSeeded` marker and no prior counts)) is the only exception.
  - `permanent` (`rule → {level, why}`) — a rule that genuinely never fits this
    repo. `level` is `off` or `warn` (python: `off` only — ruff has no warn
    severity). `why` is required and must say what makes the rule wrong here,
    not that it was inconvenient.
  - `ignoreOverrides` — repo-specific ignore globs (generated dirs, vendored
    code), appended to the fleet preset's patterns. Every glob needs a reason
    in `ignoreOverridesWhy` (`glob → why`): an ignore silences every rule on
    the path, so the bar is at least that of a `permanent` entry.
- Go profile: every golangci-lint linter is on. An exception is one
  `//nolint:<linter> // <reason>` on its line, never a config edit; there are no
  burn-down or override entries. `.golangci.yml` is generated from the kit and
  `.quality/go-contract.json` (`module`, `systems` with `may_import`, `modules`
  with a reason each): change the contract and re-stamp, never the YAML. Read
  with `io.CopyN`, not `io.ReadAll`; use `exec.CommandContext`, not
  `exec.Command`; no `fmt.Print*`, `print` or `println`. `go.mod` carries
  `go <major.minor>` (or `<major.minor>.<patch>`) below the pin plus
  `toolchain go<pin>`, and is the only `go.mod`.
- Never delete or skip tests to get green.
- CHORE markers record out-of-footprint cleanup instead of doing it:
  `CHORE(<what is wrong>): <the cheaper shape>`, in that file's own comment syntax. Only in
  a file the change already touches — a marker in an untouched file widens the diff and
  collides across parallel worktrees. CI counts them and prints the count; **it never fails
  on the count**. A ratchet here would make adding a marker break the build, so agents would
  stop marking and the signal would disappear. Findings that need a decision, are blocked on
  someone, or span files are issues, not markers.
- Evidence before claiming progress: paste the tail of the passing validate
  output. If a check doesn't exist yet, say that plainly — don't fake it.
<!-- quality-kit:end -->
