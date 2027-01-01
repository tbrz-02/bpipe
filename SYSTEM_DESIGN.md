# SYSTEM_DESIGN.md — `bpipe` (v2.5-ship, Agent-Readable Final)

status: DESIGNED (pre-implementation baseline locked)
project: bpipe
runtime_language: Blood (`blood 0.0.28 (#de7e0ab5, store vintage #b6a0044a)`)
linker: Clang (`clang version 23.1.7`, `x86_64-pc-linux-gnu`)
sandbox: Bubblewrap (`bubblewrap 0.13.1`)
resource_guard: systemd (`systemd 263`, `MemoryMax=6G`, `MemorySwapMax=2G`)
max_retries: 3
resume_file: .build_state

## 1. Mission & System Boundary

`bpipe` is a local, single-binary, `O(1)`-RAM streaming NDJSON processor written in **Blood** and executed through **OpenCode**.

- **In Scope:** Read raw NDJSON byte streams from `stdin` or `--input <path>`, validate strict 4-key records, perform lexical fixed-point filtering or summary aggregation, and emit canonical UTF-8 JSON with deterministic exit codes.
- **Out of Scope (Explicitly Excluded):** No TLS, no cryptography, no authentication/secrets, no remote SSH/Kaggle/DuckDB pipes, no GUI, no modifications to desktop or shell configs (`~/.config/caelestia/`, KWin, Kitty, Nushell).
- **Evidence State:** Architecture and contracts are locked (`DESIGNED`). No runtime benchmark or binary claim is `TESTED` or `VERIFIED` until `verify.sh` passes on the host.

## 2. Architecture Pattern: Pure Core + Thin Effect Shell

```text
stdin / --input <path>
        │
        ▼
[main.blood — Thin Effect Shell]
  • CLI flag parsing & strict mode validation
  • Bounded fixed-chunk byte reader (64 KiB reads, 1,048,576 + 1 byte line cap)
  • CRLF stripping, UTF-8 check, EPIPE/SIGPIPE clean exit
  • Effects: Stdio only (+ file read only when --input <path> is given)
        │
        ▼
[src/schema.blood — Pure Schema & Lexical Parser]
  • Zero I/O effects (no Fs, no Net, no clock)
  • Strict 4-key object check: id, category, amount, ok
  • Lexical amount parser -> exact i64 minor units (no f64 intermediate)
        │
        ▼
[src/core.blood — Pure Filter & Aggregator]
  • Zero I/O effects (no Fs, no Net, no clock)
  • Predicate matching (eq/ne/gt/lt/gte/lte)
  • Checked i64 addition for sum_minor (overflow -> Exit 5)
        │
        ▼
stdout (canonical JSON) / stderr (single-line JSON error)



3. Locked Pre-Decisions (Do Not Re-Debate)
ID	Decision	Rule	Failure Mode Prevented
D1	Lexical Fixed-Point Numeric Model	Zero f64 intermediate. Parse amount lexically from raw digits matching ^-?[0-9]+(\.[0-9]{1,2})?$ directly into i64 minor units (× 100) -> amount_minor, sum_minor. Negative values allowed. Reject 1e2/1E-2 and >2 decimal places with Exit 4. Use checked i64 addition (INTEGER_OVERFLOW -> Exit 5).	Eliminates float drift (0.10 + 0.20 != 0.30); guarantees exact ref_oracle.py parity and byte-for-byte b3sum idempotency.
D2	Strict 4-Key JSON Schema	Every line object must contain only id, category, amount, ok. Missing keys or extra unknown keys -> Exit 4 (MALFORMED_JSON).	Eliminates silent schema drift and unverified field injection.
D3	Bounded Chunk Reader	Read raw bytes in 64 KiB chunks into a buffer capped at 1,048,576 + 1 bytes (1 MiB + 1). read_line() is strictly forbidden.	Prevents OOM crashes on unbounded streams lacking \n.
D4	bad_count Semantics	bad_count counts valid JSON rows where "ok": false. It never counts malformed JSON.	Removes contradiction between summary counting and fail-fast Exit 4.
D5	Streaming Filter Output	In --mode filter, emit matching rows immediately line-by-line (O(1) RAM). On line N error, rows 1..N-1 may already be on stdout; stop immediately with documented exit code.	Prevents hidden buffering of entire input into RAM.
D6	Line Endings & Blank Lines	Strip single trailing \r (\r\n -> \n). Final line without \n is valid. Blank line (\n\n) is MALFORMED_JSON (Exit 4).	Eliminates Windows vs Unix newline mismatches and silent skipping.
D7	Build-Time RAM Cap	Wrap every blood build and blood test in systemd-run --user --scope -p MemoryMax=6G -p MemorySwapMax=2G -- ....	Prevents pre-alpha compiler RAM spikes from freezing the 20GB host.
D8	Real Oracle Isolation	Mount tests/ and verify.sh read-only via bwrap --ro-bind with --tmpfs /tmp; human operator independently checks sha256sum -c .oracle.sha256.	Replaces ineffective same-user chmod 444 security theater.
D9	Shell Boundary	Interactive operator shell = Nushell. Automation scripts (verify.sh, run_suite.sh) = POSIX bash (#!/usr/bin/env bash).	Prevents Nushell vs Bash syntax bleed in automated gates.
D10	Bounded Retry Kill-Switch	Max 3 consecutive retries per step. On 3rd failure, write exact command, stderr, git diff, and root cause to DIAGNOSTIC_BLOCK.md and stop.	Prevents infinite retry loops and token burn.





4. CLI Grammar Contract
Plaintext
bpipe --mode <summary|filter> [--field <id|category|amount|ok>] [--op <eq|ne|gt|lt|gte|lte>] [--value <val>] [--input <path|->]
--input omitted or -: read raw bytes from stdin.

--mode summary: reject any stray --field, --op, or --value flag -> Exit 2 (INVALID_USAGE).

--mode filter: require --field and --value (--op defaults to eq).

Valid Operators by Field Type:

id, category (non-empty UTF-8 string): eq, ne

ok (true | false): eq, ne

amount (^-?[0-9]+(\.[0-9]{1,2})?$ -> i64 minor units): eq, ne, gt, lt, gte, lte

Invalid flag, missing required option, stray filter flag in summary mode, or invalid operator/value type -> Exit 2, stderr: {"error":"INVALID_USAGE","detail":"..."}.

5. Data Contracts & Canonical JSON Output
Input Record (NDJSON line, UTF-8, <= 1,048,576 bytes):

JSON

Tree

Code
{"id":"r1","category":"ops","amount":0.10,"ok":true}
Filter Output Record (canonical key order, exact amount_minor):

JSON

Tree

Code
{"id":"r1","category":"ops","amount_minor":10,"ok":true}
Summary Output Record (canonical key order, single line):

JSON

Tree

Code
{"rows":3,"sum_minor":25,"ok_count":2,"bad_count":1}
Error Output Record (stderr only, single line):

JSON

Tree

Code
{"error":"<ERROR_CODE>","detail":"<CONCRETE_REASON>"} 





6. Edge-Case Truth Table (8 Mandatory Cases)
#	Case	Runtime Behavior	Stdout	Stderr	Exit
1	Empty input (0 bytes on stdin or --input)	Fail fast on EOF	(empty)	{"error":"EMPTY_INPUT","detail":"0 bytes received"}	3
2	Malformed JSON / missing or extra key / >2 decimals / 1e2 / blank line	Fail fast on line N	(empty in summary; lines 1..N-1 in filter)	{"error":"MALFORMED_JSON","detail":"line N: ..."}	4
3	Invalid UTF-8 bytes	Fail fast on line N before JSON parse	(empty in summary; lines 1..N-1 in filter)	{"error":"INVALID_UTF8","detail":"line N: invalid utf-8 byte sequence"}	4
4	Line > 1 MiB (including no-newline stream)	Bounded chunk reader aborts at byte 1,048,577	(empty in summary)	{"error":"LINE_TOO_LONG","detail":"line N exceeded 1048576 bytes"}	5
5	Checked i64 overflow on sum_minor	Fail fast before wrap	(empty)	{"error":"INTEGER_OVERFLOW","detail":"line N: sum_minor overflow"}	5
6	Windows CRLF (\r\n)	Strip single trailing \r; process identically to \n	Normal valid output	(empty)	0
7	SIGPIPE (bpipe --mode filter | head -n 5)	Catch EPIPE; stop reading and exit cleanly	First N matching lines	(empty)	0
8	Missing / unreadable / directory --input path	Fail fast before reading	(empty)	{"error":"IO_ERROR","detail":"..."}	3


7. Directory Structure


$WORK_DIR/
├── SYSTEM_DESIGN.md            # This document
├── SPEC.md                     # Executable step-by-step build contract
├── package.blood               # Blood package manifest
├── AGENTS.md                   # Blood agent instructions
├── main.blood                  # Thin effect shell + CLI + bounded chunk reader
├── src/
│   ├── schema.blood            # Pure strict 4-key schema + lexical i64 parser
│   └── core.blood              # Pure filter predicate + checked i64 accumulator
├── bin/bpipe                   # Release binary: blood build --opt -o bin/bpipe
├── tests/
│   ├── ref_oracle.py           # Independent stdlib-only reference oracle
│   └── run_suite.sh            # Parity, hostile, unicode /tmp, stray-flag, idempotency
├── verify.sh                   # Outer verification runner (Gates 1-5)
├── .oracle.sha256              # SHA-256 lockfile for tests/ + verify.sh
└── .build_state                # Resume ledger


8. Verification Architecture (5 Gates)
Gate 1 — Oracle Integrity: sha256sum -c .oracle.sha256 (independently verified by human operator outside agent write access).

Gate 2 — Static & Effect Purity (No Self-Match): blood check && blood lint; rg confirms zero Fs/Net/TLS/crypto in src/schema.blood and src/core.blood; scan .sh files with char-class regexes (set [+]e, [|][|] true, [|][|] :, [/]home/) so verify.sh never matches its own patterns.

Gate 3 — Cross-Language Parity (bwrap): Execute tests/run_suite.sh inside bwrap --ro-bind / / --ro-bind "$WORK_DIR/tests" "$WORK_DIR/tests" --ro-bind "$WORK_DIR/verify.sh" "$WORK_DIR/verify.sh" --tmpfs /tmp. Verify 100% match against tests/ref_oracle.py across all 8 truth-table cases, stray summary flags (exit 2), and spaces/unicode filename in /tmp.

Gate 4 — Self-Idempotency: Two runs of bin/bpipe on identical valid input produce identical b3sum (fallback sha256sum) hash.

Gate 5 — Memory & Latency (Portable): Benchmark 10,000-row stream using /usr/bin/time -v if present, else Python stdlib resource.getrusage(resource.RUSAGE_CHILDREN) + time.monotonic() (or blood bench). Assert peak_rss_mb < 64 and print measured avg_sec and peak_rss_mb.

9. Agent Operating Rules (Zero-Guessing Contract)
Condition	Required Action	Forbidden Action
Starting implementation	Run blood guide std and blood build -h once to lock exact v0.0.28 syntax/APIs	Guessing Blood APIs or rewriting in Python/Rust
Building or testing	Run inside systemd-run --user --scope -p MemoryMax=6G -p MemorySwapMax=2G -- ...	Unbounded compiler runs
Any test failure	Fix main.blood or src/*.blood to satisfy sealed oracle	Editing tests/, verify.sh, .oracle.sha256, or suppressing errors
Path handling	Derive from $WORK_DIR and $TMPDIR; quote "$VAR"	Hardcoding /home/...
3rd consecutive failure on a step	Write DIAGNOSTIC_BLOCK.md and stop	Attempting a 4th retry
Feature request involving crypto/TLS/auth/network	Reject as out-of-scope	Shipping unaudited pre-alpha Blood crypto/TLS


