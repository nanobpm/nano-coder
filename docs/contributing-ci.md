---
title: "Contributing: CI"
description: "Which CI test legs run on a pull request, the ci:macos label, and docs-only PRs."
order: 31
section: "Reference"
---

# Contributing: CI

CI (`.github/workflows/ci.yml`) runs `scripts/ci.sh`: the `lint` job and one
`test (<os>)` job per platform the release builds on (`ubuntu-24.04`,
`macos-15`, `macos-15-intel`, `ubuntu-22.04`, `ubuntu-22.04-arm`). Every
`test (<os>)` check is required to merge into `main`.

macOS runners are scarce and shared across the organisation, so a small `plan`
job decides which legs really run:

| Event | ubuntu legs | macOS legs |
|---|---|---|
| Push to `main` | run | run |
| Pull request | run | stub, unless the PR has the `ci:macos` label |
| Pull request with the `ci:macos` label | run | run |
| Pull request touching native process code | run | run |
| Docs-only pull request | stub | stub |

A **stub** is a one-step job on an ubuntu runner that reports `test (<os>)` as
successful without testing, so the required checks are always reported and no
Mac runner is used. `lint` (which includes the docs link check) runs on every
pull request.

- **`ci:macos` label.** Add it to a PR that touches platform-specific code
  (process spawning, the sandbox, terminal handling, paths) to run the real
  macOS legs before merge. Adding the label reruns CI. Every push to `main`
  runs the full matrix anyway. The release workflow does not wait for `main`'s
  CI to pass: it runs its own `dub test` and smoke test on every platform it
  builds for, so a macOS break that slips past a PR fails the release build.
- **Native process code.** A PR that changes `source/nano/safeio.d`,
  `source/nano/bgproc.d`, `source/nano/bgproc_test.d` or
  `source/nano/procreap.d` runs the real macOS legs without the label: their
  macOS branches (such as zombie detection through `proc_pidinfo`) and the
  real-process tests that cover them only run natively on a Mac.
- **Docs-only PRs.** A PR whose files are all under `docs/` or are Markdown
  files outside `source/`, `testdata/`, `eval/`, `parity/`, `tla/`, `npm/` and
  `dev/` runs no test leg. The generated reference pages (`docs/cli.md`,
  `docs/commands.md`, `docs/tools.md`, `docs/configuration.md`) do not count
  as docs-only: `ci.sh test` checks them against the binary.

The rules live in `scripts/ci-plan.sh`; `scripts/test-ci-plan.sh` (part of
`ci.sh lint`) tests them.

## Benchmark: bash memory sampling overhead

The foreground bash command-tree RSS sampler (`bash_memory_sample_ms`) has an
opt-in benchmark in `source/nano/tools/bash.d`. It runs short and 2 s commands
with 1 to 200 processes, with sampling at 500 ms and off, and writes a Markdown
table of median wall time, the command tree's CPU and the sampler's scan elapsed time (wall time spent in scans, not
sampler CPU time):

```sh
DFLAGS="-O3 -unittest -boundscheck=on" NANO_TEST_BUDGET_SCALE=20 \
  NANO_TEST_ONLY=nano.tools.bash NANO_BENCH_BASH_SAMPLE=$PWD/bench.md dub test -b release
```

`DFLAGS` gives an optimized test build (`-b release` alone drops the unit
tests) and the budget scale lets the module run past its 1 s limit (about 40 s).
