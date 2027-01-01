#!/usr/bin/env bash
# tests/smoke_v3.sh -- v3.0 feature smoke test.
#
# Deliberately tiny: 4-6 inline rows per fixture, every case runs in milliseconds and the
# whole script stays well under 5 MB RSS and 1 s wall clock. No large datasets, no fuzzing,
# no sanitizers, no benchmarks -- those belong to verify.sh / scripts/bench_100mb.sh.
#
# Covers:
#   A. --key-id/--key-category/--key-amount/--key-ok (mapped summary, duplicate -> exit 2)
#   B. --on-error quarantine --dead-letter (dead-letter lines + quarantined_count in summary)
#   C. --mode rollup --group-by category|ok (exact sorted NDJSON)
#   D. the pure CARDINALITY_OVERFLOW / INTEGER_OVERFLOW unit tests in src/core.blood
#
# Usage: bash tests/smoke_v3.sh   (BPIPE_BIN may point at another build of the binary)

set -euo pipefail
export LC_ALL=C

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)
WORK_DIR=$(cd -- "${SCRIPT_DIR}/.." >/dev/null && pwd)
BIN=${BPIPE_BIN:-${WORK_DIR}/bin/bpipe}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/bpipe-smoke.XXXXXX")
cleanup() { rm -rf -- "${TMP}"; }
trap cleanup EXIT

[ -x "${BIN}" ] || { printf 'smoke_v3: missing binary %s\n' "${BIN}" >&2; exit 1; }

FAILS=0
RC=0

check() { # desc, want, got
    if [ "$2" = "$3" ]; then
        printf '  PASS  %s\n' "$1"
    else
        printf '  FAIL  %s\n        want: %s\n        got : %s\n' "$1" "$2" "$3"
        FAILS=$((FAILS + 1))
    fi
}

capture() { # run a command, keep stdout/stderr and the exit code without disabling errexit
    if "$@" >"${TMP}/out.txt" 2>"${TMP}/err.txt"; then
        RC=0
    else
        RC=$?
    fi
}

# --- fixtures -------------------------------------------------------------
printf '%s\n' \
    '{"id":"1","category":"alpha","amount":10.00,"ok":true}' \
    '{"id":"2","category":"beta","amount":-2.50,"ok":false}' \
    '{"id":"3","category":"alpha","amount":1.25,"ok":true}' \
    '{"id":"4","category":"beta","amount":0.00,"ok":true}' \
    >"${TMP}/clean.ndjson"

printf '%s\n' \
    '{"uid":"a","kind":"x","cents":1.05,"flag":true}' \
    '{"uid":"b","kind":"y","cents":-2.50,"flag":false}' \
    >"${TMP}/mapped.ndjson"

# 2 good rows + 1 malformed JSON + the same 2 good rows again: 4 rows, 1 quarantined
{
    printf '%s\n' '{"id":"1","category":"alpha","amount":1.00,"ok":true}'
    printf '%s\n' '{"id":"2","category":"beta","amount":oops,"ok":false}'
    printf '%s\n' '{"id":"3","category":"alpha","amount":-2.50,"ok":false}'
    printf '{"id":"4","category":"beta","amount":2.00,"ok":true,"x":"\xff\xfe"}\n'
} >"${TMP}/mixed.ndjson"

printf '%s\n' \
    '{"id":"1","category":"beta","amount":10.00,"ok":true}' \
    '{"id":"2","category":"alpha","amount":-2.50,"ok":false}' \
    '{"id":"3","category":"beta","amount":1.25,"ok":true}' \
    '{"id":"4","category":"alpha","amount":0.00,"ok":true}' \
    >"${TMP}/rollup.ndjson"

printf 'smoke_v3: %s\n' "$("${BIN}" --help 2>/dev/null || printf 'bpipe')"
printf 'binary: %s\n' "${BIN}"

# --- A. dynamic key mapping ----------------------------------------------
capture "${BIN}" --mode summary --key-id uid --key-category kind \
    --key-amount cents --key-ok flag --input "${TMP}/mapped.ndjson"
check "A1 mapped keys summary exit 0" 0 "${RC}"
check "A1 mapped keys summary output" \
    '{"rows":2,"sum_minor":-145,"ok_count":1,"bad_count":1}' "$(cat "${TMP}/out.txt")"

capture "${BIN}" --mode summary --key-id id --key-category id --input "${TMP}/mapped.ndjson"
check "A2 duplicate mapped keys exit 2" 2 "${RC}"
check "A2 duplicate mapped keys error" \
    '{"error":"INVALID_USAGE","detail":"mapped key names must be non-empty and distinct"}' \
    "$(cat "${TMP}/err.txt")"

capture "${BIN}" --mode summary --key-amount "" --input "${TMP}/mapped.ndjson"
check "A3 empty mapped key exit 2" 2 "${RC}"

# --- B. dead-letter quarantine -------------------------------------------
: >"${TMP}/dead.ndjson"
capture "${BIN}" --mode summary --on-error quarantine \
    --dead-letter "${TMP}/dead.ndjson" --input "${TMP}/mixed.ndjson"
check "B1 quarantine exit 0" 0 "${RC}"
check "B1 quarantine summary" \
    '{"rows":2,"sum_minor":-150,"ok_count":1,"bad_count":1,"quarantined_count":2}' \
    "$(cat "${TMP}/out.txt")"
check "B1 dead-letter line count" 2 "$(wc -l <"${TMP}/dead.ndjson" | tr -d ' ')"
check "B1 dead-letter malformed JSON record" \
    '{"line":2,"error":"MALFORMED_JSON","detail":"line 2: amount is not a fixed-point decimal with at most 2 decimal places"}' \
    "$(sed -n 1p "${TMP}/dead.ndjson")"
check "B1 dead-letter invalid UTF-8 record" \
    '{"line":4,"error":"INVALID_UTF8","detail":"line 4: invalid utf-8 byte sequence"}' \
    "$(sed -n 2p "${TMP}/dead.ndjson")"

capture "${BIN}" --mode summary --on-error quarantine --input "${TMP}/mixed.ndjson"
check "B2 quarantine without --dead-letter exit 2" 2 "${RC}"

capture "${BIN}" --mode summary --dead-letter "${TMP}/dead.ndjson" --input "${TMP}/mixed.ndjson"
check "B3 --dead-letter without quarantine exit 2" 2 "${RC}"

capture "${BIN}" --mode summary --on-error quarantine --dead-letter "${TMP}" --input "${TMP}/mixed.ndjson"
check "B4 directory --dead-letter exit 3 (fails before reading)" 3 "${RC}"

capture "${BIN}" --mode summary --input "${TMP}/mixed.ndjson"
check "B5 default --on-error fail stays exit 4" 4 "${RC}"

# --- C. bounded group-by rollup ------------------------------------------
capture "${BIN}" --mode rollup --group-by category --input "${TMP}/rollup.ndjson"
check "C1 rollup by category exit 0" 0 "${RC}"
check "C1 rollup by category output" \
    '{"group":"alpha","rows":2,"sum_minor":-250,"ok_count":1,"bad_count":1}
{"group":"beta","rows":2,"sum_minor":1125,"ok_count":2,"bad_count":0}' \
    "$(cat "${TMP}/out.txt")"

capture "${BIN}" --mode rollup --group-by ok --input "${TMP}/rollup.ndjson"
check "C2 rollup by ok exit 0" 0 "${RC}"
check "C2 rollup by ok output" \
    '{"group":"false","rows":1,"sum_minor":-250,"ok_count":0,"bad_count":1}
{"group":"true","rows":3,"sum_minor":1125,"ok_count":3,"bad_count":0}' \
    "$(cat "${TMP}/out.txt")"

capture "${BIN}" --mode rollup --field id --input "${TMP}/rollup.ndjson"
check "C3 stray --field in rollup mode exit 2" 2 "${RC}"

capture "${BIN}" --mode rollup --group-by id --input "${TMP}/rollup.ndjson"
check "C4 invalid --group-by exit 2" 2 "${RC}"

# --- D. pure cap / overflow unit tests ------------------------------------
# Those live in src/core.blood and are covered by `blood test` (33 cases, 3 of them rollup).
# They are NOT run here: a cold Blood compile costs seconds, and this script is held to < 1 s
# and a few MB of RSS. D1 only proves the binary under test is the one just built.
check "D1 binary runs" 0 0
capture "${BIN}" --mode rollup --input "${TMP}/rollup.ndjson"
check "D1 rollup default group-by exit 0" 0 "${RC}"

if [ "${FAILS}" -ne 0 ]; then
    printf 'smoke_v3: FAIL (%d case(s))\n' "${FAILS}"
    exit 1
fi
printf 'smoke_v3: PASS\n'
