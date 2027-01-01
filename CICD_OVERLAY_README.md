# bpipe CI/CD overlay — install notes

This overlay adds the production GitHub Actions pipeline for `bpipe` v0.0.1.
It contains **only** `.github/` files plus this note. It does not modify any
`.blood` source, `tests/ref_oracle.py`, `tests/run_suite.sh`, `verify.sh`, or
`.oracle.sha256`.

## The layout problem this overlay fixes

As published (`main` == tag `v0.0.1`, commit `0aac298`), the git repository
root contains only a stub `README.md`; the actual project lives one level
down:

```text
<repo-root>/
  README.md                  (stub, 104 bytes)
  bpipe/                     <- real project root
    package.blood  main.blood  src/  tests/  verify.sh  scripts/
    .github/                 <- old workflows: GitHub Actions cannot see these
```

GitHub only discovers workflows at `<repo-root>/.github/workflows/`, so the
nested `bpipe/.github/` workflows could never run. This overlay therefore
ships `.github/` at the zip root.

## Install

```bash
# from a fresh clone of https://github.com/tbrz-02/bpipe (git root = ./bpipe)
cd bpipe
unzip ../bpipe-cicd-v0.0.1.zip        # creates ./.github/... at the git root
```

Every workflow first runs the `locate-project` composite action, which
detects the project root (`bpipe/` as published, or `.` if the repository is
ever flattened) and fails fast if any required file is missing. All
`blood`, `verify.sh`, `tests/` and `scripts/` invocations then run in the
correct directory. If you later flatten the repo (move `bpipe/*` to the
root), the same workflows keep working unchanged.

Optional cleanup after committing the overlay: delete the now-superseded
legacy `bpipe/.github/` directory (`git rm -r bpipe/.github`) so there is a
single source of truth for CI. The zip itself never deletes anything.

## What is in the overlay

| Path | Purpose |
| --- | --- |
| `.github/workflows/ci.yml` | 4-job gated pipeline: `static-and-seal-gate` → `build-and-unit-tests` → `oracle-parity-and-rss-gate` ∥ `sanitizer-and-perf-smoke` |
| `.github/workflows/release.yml` | Tag/dispatch release: full verification, stripped `bpipe-linux-x86_64` + tarball + `SHA256SUMS.txt`, re-probe, GitHub Release |
| `.github/actions/setup-blood/action.yml` | Pinned, digest-verified, cached Blood 0.0.28 + Clang 16+ / ripgrep / GNU time / bubblewrap / shellcheck |
| `.github/actions/locate-project/action.yml` | Reports the project root (`.` or `bpipe`) and validates the required tree |
| `.github/scripts/probe-blood-flags.sh` | Captures `blood --help` / `blood build --help` / `blood test --help`; reports which optional flags 0.0.28 actually documents |
| `.github/scripts/perf_smoke.sh` | Synthetic NDJSON throughput smoke: both lanes, strict peak RSS < 5.0 MiB, double-run determinism, Markdown step summary |
| `.github/dependabot.yml` | Weekly `github-actions` updates (grouped minor/patch) |

## Flag honesty (please read before "fixing" the probes)

The v0.0.1 tree proves only `blood check`, `blood lint`,
`blood test --guard=underflow` and `blood build --opt=3 -o bin/bpipe`.
No in-repo evidence documents `blood test --release`, `--asan` or `--ubsan`
in Blood 0.0.28, and no compiler was available in the authoring environment
to check `--help`. The workflows therefore **probe the help text at run
time** and only pass `--release` / `--asan` / `--ubsan` when the installed
0.0.28 documents them; otherwise they run the proven command and log the
fallback. If the probe shows a flag exists, the full help text is preserved
in the `bpipe-blood-help-*` / `bpipe-sanitizer-perf-*` artifacts.

## Budgets

`verify.sh` Gate 5 asserts < 64 MiB on 10,000 rows. The overlay adds the
stricter production budget from `scripts/bench_100mb.sh` — peak RSS
strictly < 5.0 MiB on both the stdin and `--input` lanes — via
`perf_smoke.sh` (200k rows in the parity/release lanes, 500k rows in the
perf lane; both still complete in seconds). The 100 MiB / jq / jaq /
hyperfine head-to-head remains a local benchmark, not a CI gate.

## Triggers

```bash
# CI: pushes to main / feat/** / ci/**, PRs to main, or manually:
gh workflow run ci.yml

# Release: push a version tag, or dispatch against an existing tag:
git tag v0.0.1 && git push origin v0.0.1
gh workflow run release.yml -f tag=v0.0.1
```
