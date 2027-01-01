#!/usr/bin/env bash
# perf_smoke.sh -- fast synthetic NDJSON throughput + peak-RSS smoke check.
#
# Deterministic data is generated in a private scratch directory, then the
# same summary is computed three times:
#   run 1: stdin lane   (timed, peak RSS measured with GNU time)
#   run 2: stdin lane   (determinism: output must be byte-identical to run 1)
#   run 3: --input lane (timed, peak RSS measured; output identical to run 1)
# Hard gates: identical bytes, exact row count, and strict peak RSS below
# RSS_BUDGET_KIB for both lanes (default 5120 KiB = strictly < 5.0 MiB,
# matching the hard budget in scripts/bench_100mb.sh, which is a much
# heavier 100 MiB head-to-head and is intentionally not run in CI).
#
# Environment:
#   BPIPE_BIN        binary under test (default: ./bin/bpipe in the cwd,
#                    which workflows set to the project root)
#   ROWS             synthetic row count (default: 200000)
#   RSS_BUDGET_KIB   strict upper bound in KiB (default: 5120)
#
# A Markdown table is appended to $GITHUB_STEP_SUMMARY when that variable
# is set (GitHub Actions), and always printed to stdout.
#
# Note: this file is covered by verify.sh Gate 2 (hostile-pattern scan of
# every .sh file in the project, plus shellcheck -S error). It therefore
# avoids the untolerated shell idioms Gate 2 scans for; failures are
# handled with explicit branches, never swallowed.
set -euo pipefail
export LC_ALL=C
export PYTHONDONTWRITEBYTECODE=1

BIN=${BPIPE_BIN:-"${PWD}/bin/bpipe"}
ROWS=${ROWS:-200000}
RSS_BUDGET_KIB=${RSS_BUDGET_KIB:-5120}

if [ ! -x "$BIN" ]; then
    printf 'perf_smoke: executable not found: %s\n' "$BIN" >&2
    exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
    printf 'perf_smoke: python3 not found\n' >&2
    exit 1
fi

# GNU time is required for trustworthy peak RSS: its tiny launcher reports
# the exec'd tool's own ru_maxrss. Python rusage after a fork shares the
# parent's pages and inflates every measurement (see bench_100mb.sh).
GNU_TIME=""
CAND=""
if command -v time >/dev/null 2>&1; then
    CAND=$(command -v time)
fi
if [ -n "$CAND" ] && [ -x "$CAND" ] && "$CAND" -v true >/dev/null 2>&1; then
    GNU_TIME=$CAND
else
    printf 'perf_smoke: GNU time not found (install the time package)\n' >&2
    exit 1
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/bpipe-perf-smoke.XXXXXX")
cleanup() {
    rm -rf -- "$TMP"
}
trap cleanup EXIT

DATA="$TMP/perf.ndjson"
printf 'perf_smoke: generating %s deterministic rows\n' "$ROWS"
python3 - "$DATA" "$ROWS" <<'PY'
import sys

path = sys.argv[1]
rows = int(sys.argv[2])
with open(path, "w", encoding="utf-8", newline="") as handle:
    chunk = []
    for i in range(rows):
        ok = "true" if i % 4 else "false"
        chunk.append(
            '{"id":"r%d","category":"c%d","amount":%d.%02d,"ok":%s}\n'
            % (i, i % 7, i, i % 100, ok)
        )
        if len(chunk) >= 8192:
            handle.write("".join(chunk))
            chunk = []
    if chunk:
        handle.write("".join(chunk))
PY

DATA_BYTES=$(wc -c <"$DATA" | tr -d ' ')

START_NS=$(date +%s%N)
"$GNU_TIME" -v -o "$TMP/run1.time" "$BIN" --mode summary <"$DATA" >"$TMP/run1.out" 2>"$TMP/run1.err"
END_NS=$(date +%s%N)
RSS_STDIN=$(awk '/Maximum resident set size/ { print $NF }' "$TMP/run1.time")
ELAPSED_STDIN_NS=$((END_NS - START_NS))

"$BIN" --mode summary <"$DATA" >"$TMP/run2.out" 2>"$TMP/run2.err"

START_NS=$(date +%s%N)
"$GNU_TIME" -v -o "$TMP/run3.time" "$BIN" --mode summary --input "$DATA" >"$TMP/run3.out" 2>"$TMP/run3.err"
END_NS=$(date +%s%N)
RSS_INPUT=$(awk '/Maximum resident set size/ { print $NF }' "$TMP/run3.time")
ELAPSED_INPUT_NS=$((END_NS - START_NS))

# Exact row count from the canonical summary line.
GOT_ROWS=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["rows"])' "$TMP/run1.out")
if [ "$GOT_ROWS" != "$ROWS" ]; then
    printf 'perf_smoke: FAIL row count got=%s want=%s\n' "$GOT_ROWS" "$ROWS" >&2
    exit 1
fi

# Determinism: two stdin runs and the --input lane must agree byte for byte.
if ! cmp -s "$TMP/run1.out" "$TMP/run2.out"; then
    printf 'perf_smoke: FAIL determinism (stdin run1 != run2)\n' >&2
    exit 1
fi
if ! cmp -s "$TMP/run1.out" "$TMP/run3.out"; then
    printf 'perf_smoke: FAIL lane parity (stdin != --input)\n' >&2
    exit 1
fi
HASH1=$(sha256sum "$TMP/run1.out" | awk '{ print $1 }')

# Strict RSS gate: peak must be < budget, not <= budget.
if [ "$RSS_STDIN" -ge "$RSS_BUDGET_KIB" ]; then
    printf 'perf_smoke: FAIL stdin peak RSS %s KiB is not < %s KiB\n' "$RSS_STDIN" "$RSS_BUDGET_KIB" >&2
    exit 1
fi
if [ "$RSS_INPUT" -ge "$RSS_BUDGET_KIB" ]; then
    printf 'perf_smoke: FAIL --input peak RSS %s KiB is not < %s KiB\n' "$RSS_INPUT" "$RSS_BUDGET_KIB" >&2
    exit 1
fi

STDIN_SEC=$(awk -v ns="$ELAPSED_STDIN_NS" 'BEGIN { printf "%.4f", ns / 1000000000.0 }')
INPUT_SEC=$(awk -v ns="$ELAPSED_INPUT_NS" 'BEGIN { printf "%.4f", ns / 1000000000.0 }')
STDIN_RSS_MIB=$(awk -v kb="$RSS_STDIN" 'BEGIN { printf "%.2f", kb / 1024.0 }')
INPUT_RSS_MIB=$(awk -v kb="$RSS_INPUT" 'BEGIN { printf "%.2f", kb / 1024.0 }')
STDIN_MBS=$(awk -v b="$DATA_BYTES" -v s="$STDIN_SEC" 'BEGIN { if (s > 0) printf "%.1f", (b / 1048576.0) / s; else print "n/a" }')
INPUT_MBS=$(awk -v b="$DATA_BYTES" -v s="$INPUT_SEC" 'BEGIN { if (s > 0) printf "%.1f", (b / 1048576.0) / s; else print "n/a" }')
BUDGET_MIB=$(awk -v kb="$RSS_BUDGET_KIB" 'BEGIN { printf "%.1f", kb / 1024.0 }')

SUMMARY_LINE=$(cat "$TMP/run1.out")

TABLE=$(cat <<EOF
### bpipe perf smoke

| Lane | Rows | MiB | Avg sec | MiB/s | Peak RSS (MiB) | RSS gate |
| --- | --- | --- | --- | --- | --- | --- |
| stdin | $ROWS | $DATA_BYTES bytes | $STDIN_SEC | $STDIN_MBS | $STDIN_RSS_MIB | PASS (< $BUDGET_MIB MiB) |
| --input | $ROWS | $DATA_BYTES bytes | $INPUT_SEC | $INPUT_MBS | $INPUT_RSS_MIB | PASS (< $BUDGET_MIB MiB) |

- Determinism: PASS (stdin run1 = run2 = --input, sha256 \`$HASH1\`)
- Summary: \`$SUMMARY_LINE\`
EOF
)

printf '%s\n' "$TABLE"
printf 'perf_smoke: PASS\n'
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$TABLE" >>"$GITHUB_STEP_SUMMARY"
fi
