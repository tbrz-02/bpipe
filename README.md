# bpipe

A small, fast, strict NDJSON stream processor written in [Blood](https://github.com/anomalyco/blood).
`bpipe` reads newline-delimited JSON with a fixed four-key schema, keeps every amount as exact
integer minor units (no binary float anywhere), and answers summary, filter and group-by questions
in a single streaming pass over stdin or a file.

- **Exact money math** — amounts are parsed lexically into `i64` minor units; `0.1 + 0.2` can never
  drift because floats never exist in the pipeline.
- **Constant memory** — both input lanes (fd 0 and `--input`) share one bounded 64 KiB chunk reader;
  peak RSS stays ~2 MB whether the input is 1 KB or 1 GiB.
- **Fails loudly and precisely** — one JSON error record on stderr and a documented exit code for
  every failure class, or an opt-in dead-letter file that quarantines bad rows and keeps going.
- **Verifiable** — a sealed cross-language oracle (`tests/ref_oracle.py`) and 91 parity cases pin the
  behaviour; `verify.sh` fails the build if any gate regresses.

## Architecture

```text
stdin / --input <path>
        |
        v
[ main.blood — thin effect shell ]
  CLI flag parsing & strict grammar (exit 2)
  ONE bounded 64 KiB chunk reader drives both lanes
     stdin: Stdio.read_in   |   file: Fs.open + Bytes.read_from_fd (POSIX read(2))
  1 MiB + 1 line cap (exit 5), nothing is ever slurped whole — RSS stays ~2 MB
  CRLF strip, UTF-8 check (exit 4), EPIPE/SIGPIPE clean exit (exit 0)
  effects: Stdio, Fs (only for --input), Env (argv), Process (SIGPIPE guard), os.Libc (read(2))
        |
        v
[ src/schema.blood — pure schema + lexical parser ]   ZERO effects
  strict 4-key object: id, category, amount, ok (key names remappable)
  lexical amount -> exact i64 minor units (no binary float anywhere)
        |
        v
[ src/core.blood — pure predicate + accumulators ]    ZERO effects
  eq/ne/gt/lt/gte/lte, checked i64 addition, bounded group-by rollup, canonical JSON writers
        |
        v
stdout: canonical JSON rows / summary / rollup lines    stderr: one JSON error record
```

`src/schema.blood` and `src/core.blood` declare no host services at all — they are unit-testable
pure functions. `main.blood` is the only place that touches I/O.

## Requirements

- [Blood](https://github.com/anomalyco/blood/releases) `0.0.28` (upstream pre-alpha, pin the version)
- Clang 16+ (Blood compiles through LLVM)

## Build

```bash
blood build --opt=3 -o bin/bpipe
blood check && blood lint && blood test      # static analysis + 33 unit tests
```

## Usage

```text
bpipe --mode <summary|filter|rollup> [options]
```

| Flag | Meaning |
|---|---|
| `--mode summary` | One line: `{"rows":N,"sum_minor":I,"ok_count":N,"bad_count":N}` |
| `--mode filter` | Emit matching rows, immediately, as `{"id":..,"category":..,"amount_minor":..,"ok":..}` |
| `--mode rollup` | Per-group totals, streamed in ascending group-key order |
| `--field <id\|category\|amount\|ok>` | Filter field (logical names, never remapped) |
| `--op <eq\|ne\|gt\|lt\|gte\|lte>` | Comparison operator (default `eq`) |
| `--value <v>` | Filter value; amounts are fixed-point decimals |
| `--input <path>` | Read a file instead of stdin (`-` means stdin) |
| `--key-id --key-category --key-amount --key-ok` | Rename the four input JSON keys |
| `--on-error <fail\|quarantine>` | Abort on a bad row (default) or divert it |
| `--dead-letter <path>` | Required with `--on-error quarantine`; receives one JSON line per bad row |
| `--group-by <category\|ok>` | Rollup grouping key (default `category`) |

```bash
# summary over stdin
printf '%s\n' '{"id":"1","category":"ops","amount":0.10,"ok":true}' \
              '{"id":"2","category":"dev","amount":-3.05,"ok":false}' \
  | bpipe --mode summary
# {"rows":2,"sum_minor":-295,"ok_count":1,"bad_count":1}

# filter: numeric range, explicit operator
bpipe --mode filter --field amount --op gte --value 0 --input rows.ndjson

# rollup by category (ascending byte order)
bpipe --mode rollup --group-by category --input rows.ndjson

# tolerate bad rows: divert them instead of aborting
bpipe --mode summary --on-error quarantine --dead-letter bad.ndjson --input rows.ndjson
# {"rows":3,"sum_minor":905,"ok_count":2,"bad_count":1,"quarantined_count":2}

# remapped input keys (upstream schema with different names)
bpipe --mode summary --key-id uid --key-category kind --key-amount cents --key-ok flag --input rows.ndjson
```

### Exit codes

| Code | Meaning |
|---|---|
| `0` | Success (includes SIGPIPE / closed pipe) |
| `2` | `INVALID_USAGE` — bad flags, bad operator/value pairing, empty or duplicate mapped keys |
| `3` | `IO_ERROR` / `EMPTY_INPUT` — unreadable or directory `--input`, unwritable `--dead-letter`, 0-byte input |
| `4` | `MALFORMED_JSON` / `INVALID_UTF8` — per-row failures (quarantinable) |
| `5` | `LINE_TOO_LONG`, `INTEGER_OVERFLOW`, `CARDINALITY_OVERFLOW` — hard limits, always fatal |

Hard limits never negotiate: a line over 1 MiB, an `i64` sum overflow, or a 65,537th distinct
rollup group aborts the run even under `--on-error quarantine`.

`--on-error fail` (the default) produces exactly the same bytes as a naive strict reader — the
`quarantined_count` field only appears when quarantine mode is on.

## Verifying

```bash
bash verify.sh                 # Gates 1-5; run it from the repo checkout, not from /tmp
sha256sum -c .oracle.sha256    # sealed oracle digests
bash tests/smoke_v3.sh         # fast CLI smoke test against bin/bpipe (0.05 s)
```

| Gate | What it proves |
|---|---|
| 1 | Oracle integrity — `tests/ref_oracle.py`, `tests/run_suite.sh`, `verify.sh` match the seal |
| 2 | Static & effect purity — `blood check`, `blood lint`, zero-effect scan of `src/`, shell scans |
| 3 | Cross-language parity — 91 cases through `tests/ref_oracle.py` in an isolated mount |
| 4 | Self-idempotency — two identical runs hash the same |
| 5 | Memory & latency — 10,000-row summary under the 64 MiB RSS budget |

The sealed files are the contract: they are never edited to make a change pass.

## Performance

`scripts/bench_100mb.sh` generates a deterministic 100 MiB NDJSON stream (1,662,976 rows), asserts
that all five commands consumed every row and agreed on exact minor-unit totals, and enforces a
hard < 5 MiB peak-RSS gate on both `bpipe` lanes. Measured on one Linux x86-64 machine with a
`--opt=3 --lto=full --pgo` release build (your own `--opt=3` build will land in the same region):

| Command | Avg time | Throughput | Peak RSS |
|---|---|---|---|
| `bpipe --mode summary --input` | 0.280 s | 375.8 MB/s | 1.99 MB |
| `bpipe --mode summary <` (stdin) | 0.272 s | 387.2 MB/s | 1.85 MB |
| `jq -c -n` (streaming) | 12.06 s | 8.7 MB/s | 3.29 MB |
| `jaq -c -n` (streaming) | 23.64 s | 4.5 MB/s | 101 MB |
| `python3 tests/ref_oracle.py` | 19.07 s | 5.5 MB/s | 111 MB |

Numbers are a single-machine data point, not a claim about your hardware; `jq`/`jaq` run a
mathematically equivalent `reduce inputs` program, so the comparison is apples to apples.

## Repository layout

```text
package.blood          package manifest (entry: bpipe.main)
main.blood             effect shell: CLI grammar, streaming lanes, dead-letter, exit codes
src/schema.blood       pure strict-4-key parser and lexical fixed-point amount parser
src/core.blood         pure predicates, checked accumulators, bounded rollup, JSON writers
tests/ref_oracle.py    independent stdlib-only reference implementation (the sealed truth)
tests/run_suite.sh     91-case cross-language parity suite
tests/smoke_v3.sh      sub-second CLI smoke test
verify.sh              Gates 1-5
scripts/bench_100mb.sh deterministic 100 MiB head-to-head with a correctness + RSS gate
SYSTEM_DESIGN.md       design contract: decisions D1-D8, error model, gates
```

## Security

- Blood `0.0.28` is upstream pre-alpha and its crypto/TLS layers are unaudited; `bpipe` uses neither.
  Its entire attack surface is stdio, one optional file path, argv, and one optional output path.
- No secrets or credentials are needed at runtime, and none are in this repository.
- Every input byte is treated as hostile: bounded reads, a strict schema, no `eval`, no shell-outs,
  no network.
- The only FFI surface is the POSIX `read(2)`/`write(2)` binding the standard library exposes for
  file I/O; the pure modules that make all decisions compile with zero host effects.

## License

MIT — see [LICENSE](LICENSE). Copyright (c) 2026 tbrz.02.
