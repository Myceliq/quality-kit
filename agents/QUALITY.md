<!-- quality-kit:begin -->
## Quality gates (quality-kit — stamped, do not edit by hand)

Validation (`npm run` / `make` per `.quality-kit.json`; see `Myceliq/quality-kit` README for full contract):

- `validate` — full gate (`format:check → lint → typecheck → unit tests → repo extras → build`). PR/merge-queue CI narrows unit tests via `--changed <base>` (falls back to full suite when base/history is missing, files `--changed` cannot track change, or 0 tests match source edits; failing selected runs are not retried; green PR != full suite); `unitSelection.selector` in `.quality-kit.json` replaces that choice with the repo's own script, run from the base commit. `deferValidate` (`pull_request`/`push` in `.quality-kit.json`) skips that event's `validate` and kit self-test only when its condition holds (PR: active merge queue on `main`; push: passed merge-queue run on that exact commit).
- `validate:fast` (`make: validate-fast`) — repair loop (`format:check → lint → typecheck → affected tests`; npm checks only changed TS/JS files via `.quality/run-changed.sh`; make runs burn-down ratchet; full `validate` and `check-drift.sh --ratchet` remain authoritative). Run after every implementation attempt and before reporting done; never assume a hook ran it (user-level Codex Stop hook is opt-in and skipped silently if unconfigured).

Rules (CI drift gate enforces; `staged-integrity.sh` enforces burn-down no-raise):

- Never edit stamped files (`.quality/`, `oxlint.config.ts`, `oxfmt.config.ts`, `tsconfig.quality.json`, `.github/workflows/quality.yml`; python: `ruff.toml`, `pyrightconfig.json`, `Makefile.quality`; nextjs: `oxlint-react-rules.mjs`) — edit `Myceliq/quality-kit` and re-stamp.
- Never add lint/type suppressions (oxlint disable, ts-expect-error, ts-ignore, no-qa, type-ignore, Go nolint) to get green; if genuinely needed, bump `.quality/suppression-baseline.json` in the same PR and justify in the PR body.
- Never relax tsconfig strict flags; stage via `.quality-kit.json` `pendingFlags` only.
- Never edit `oxlint.config.ts`/`ruff.toml` to silence rules; use `.quality-kit.json` `ruleOverrides` in the same PR: `burnDown` (`rule → count`, shrink-only, remove at 0; raises blocked except kit-version bump or unseeded ledger), `permanent` (`rule → {level, why}`; python `off` only; `why` must explain fit), `ignoreOverrides` (every glob needs `ignoreOverridesWhy` `glob → why`).
- Never delete or skip tests to get green.
- Record out-of-footprint cleanup in touched files only with `CHORE(<what is wrong>): <cheaper shape>` (CI counts without failing; decisions/blockers/multi-file findings → GitHub issues).
- Paste the tail of passing `validate` output before claiming progress; state plainly if a check does not exist yet.
<!-- quality-kit:end -->
