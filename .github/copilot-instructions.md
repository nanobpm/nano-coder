# Review guide for nano-coder

This is the one review guide for this repo. Copilot and every nano-workforce reviewer read it.
The coding standard is AGENTS.md; the reasons behind it are in REVIEW.md.

## What failure means here — always Important
- Memory or work that grows per turn or per tool call without a byte cap (a session runs for days).
- A sandbox, permission or path guard that fails open, or a command that outlives nano-coder.
- Lost or corrupted session data: the session log, compaction or resume dropping or rewriting history.
- Unsafe code: an `@trusted`/`@system` scope outside `source/nano/safeio.d`, a thread or shared state that bypasses `safeio.spawn`/`Locked`/`Chan`, or a swallowed `Throwable`/`Error`.
- A broken public contract: CLI flags, commands, keys, config, tool schemas, ACP or output changed without docs in `docs/`.
- Tests that wait on real time instead of `nano.clock`, or that can fail intermittently.

## How to report a finding
- Every behaviour claim needs `file:line` evidence and a concrete failing input or scenario.
- If the bug is one instance of a pattern, say so and name the pattern, so the whole class gets fixed.
- Start a style or naming comment with `Nit:`.

## Skip — CI already enforces these
- `scripts/ci.sh all`: safer-d-check (budgets and project rules P001-P006), dscanner, both builds typechecked, `dub test` with per-module time limits, the release build and smoke checks.
- Docs links, docs reference drift, release notes, parity manifest, CI plan and npm launcher syntax checks.
- The Conventional Commit PR title (commitlint).
- Generated files (the `<!-- BEGIN GENERATED -->` blocks in `docs/`, from `scripts/gen-reference.sh`), build output (`.dub/`, `nano-coder`) and lockfiles.

## Nits
- Style and naming are nits: at most 5 per review, and only on the first review of a PR.
- Nits beyond that cap are declined with a pointer to this guide.

## Re-review
- Review only the delta since your last review.
- Don't re-raise a point already resolved, or declined with a rationale.
