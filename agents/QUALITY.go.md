<!-- quality-kit:begin -->
## Quality gates (quality-kit — stamped, do not edit this section by hand)

Validation contract (`make`, per this repo's `.quality-kit.json` runner; the go
profile stamps no CI workflow, so the drift check and these targets are enforced
where the repo wires them — pre-commit, and `bin/check-drift.sh` in its own CI):

- `make validate` — full gate: `format-check` (gofumpt and goimports list nothing)
  → `lint` (golangci-lint with every linter on, `--config .golangci.yml`) → `vuln`
  (govulncheck) → `test-unit` (`go test -race -shuffle=on -p $(GO_TEST_P) ./...`, default `GO_TEST_P=4`).
- `make validate-fast` (repair loop) — `format-check` → `lint` → `ratchet` →
  `test-unit`. `ratchet` is a no-op: the go profile keeps no burn-down ledger. Full
  `validate` stays the gate of record (it adds `vuln`). Run after EVERY
  implementation attempt and before reporting done. Never assume a hook already ran
  it: the Codex turn-end gate is a user-level hook that is off until the user has
  installed and approved it and trusted this project in their own Codex config, and
  it is skipped silently until then. Pre-commit still runs it. If you cannot paste
  the output, you have not run it.
- `make format` fixes what `format-check` lists. `make fuzz` runs each `Fuzz`
  target for `FUZZTIME` (default 30s); it is not part of `validate`.

Rules (the drift check enforces these in any repo that wires it into its CI):

- Never edit stamped files: `.golangci.yml` (generated), `Makefile.quality`, the
  root `Makefile` (the kit's one include line: other build steps go in a script or
  a second makefile run with `make -f`), and `.quality/` except the repo-owned
  `.quality/go-contract.json`. Change the kit at github.com/Myceliq/quality-kit
  and re-stamp instead.
- Every golangci-lint linter is on, bar three deprecated duplicates (`exhaustruct`,
  `wsl`, `gomodguard`) whose successors (`exhaustruct_v5`, `wsl_v5`,
  `gomodguard_v2`) are on. `_test.go` files skip `funlen`, `wsl_v5` and
  `exhaustruct_v5`, so a test needs no split, padding or `//nolint` for those
  three; every other linter still checks test files. The only exception mechanism is a
  `//nolint:<linter> // <reason>`, never a config edit. Put it on the offending
  line: on a declaration (a `func`, `type` or `var`) golangci-lint applies it to
  the whole declaration. Each one is counted: a genuinely needed one = bump
  `.quality/suppression-baseline.json` in the same PR and justify it in the PR body. There are no burn-down, `permanent`
  or `ignoreOverrides` entries on this profile, and the drift check refuses them.
- Import boundaries live in `.quality/go-contract.json` (`module`, `systems` with
  `may_import`, `modules` with a reason each). An allowed module does not cover a
  separate module under its path (`.../service/s3` beside `.../aws-sdk-go-v2`): list
  that one too. A module required under this module's own path is refused. `.golangci.yml` is generated from the contract, the kit and
  `go.mod`'s requirements: change the contract or `go.mod`, then re-stamp, never
  the YAML.
- Bound every read: `io.ReadAll(io.LimitReader(r, n))` on one line, or `io.CopyN`;
  a bare `io.ReadAll` fails lint. Use `exec.CommandContext`, not `exec.Command`;
  no `fmt.Print*`, `print` or `println`.
- `go.mod` carries `go <major.minor>` (or `<major.minor>.<patch>`) below the pin
  plus `toolchain go<pin>`, no `godebug` or `ignore` directive, and is the only
  `go.mod` (no nested one, no `go.work`). The root makefile is exactly `Makefile`.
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
