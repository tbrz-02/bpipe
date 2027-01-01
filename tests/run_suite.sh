#!/usr/bin/env bash
# tests/run_suite.sh — cross-language parity + hostile suite for `bpipe`.
#
# Sealed with tests/ref_oracle.py and verify.sh by .oracle.sha256 (STEP-01). Never edited after sealing.
#
# Parity predicate (the exact thing this suite asserts for every case):
#   exit code      : identical
#   stdout         : byte-identical (cmp)
#   stderr         : identical JSON `error` code (the free-form `detail` text is not compared)
# Plus bpipe-only invariants: SIGPIPE exit 0 (case 7) and self-idempotency (case D7).
#
# Everything writable lives under $TMPDIR; tests/ itself is mounted read-only in Gate 3.
set -euo pipefail

HERE=$(cd -- "$(dirname -- "$0")" && pwd)
WORK_DIR=$(cd -- "$HERE/.." && pwd)
ORACLE="$HERE/ref_oracle.py"
BIN=${BPIPE_BIN:-"$WORK_DIR/bin/bpipe"}
LINE_CAP=1048576

BASE_TMP=${TMPDIR:-/tmp}
TMP=$(mktemp -d "$BASE_TMP/bpipe-suite.XXXXXX")
trap 'rm -rf -- "$TMP"' EXIT

TOTAL=0
FAILED=0
FAIL_LOG=""

note() { printf '%s\n' "$*"; }

record() {
  # record <status> <name> <detail>
  local status=$1 name=$2 detail=${3:-}
  TOTAL=$((TOTAL + 1))
  if [ "$status" = "pass" ]; then
    note "  PASS  $name"
  else
    FAILED=$((FAILED + 1))
    FAIL_LOG="${FAIL_LOG}${name}: ${detail}\n"
    note "  FAIL  $name -- $detail"
  fi
}

err_code() {
  # err_code <file>: prints the JSON `error` code, or a marker when stderr is empty/not JSON
  local file=$1
  if [ ! -s "$file" ]; then
    printf '%s' "EMPTY_STDERR"
    return 0
  fi
  python3 - "$file" <<'PY'
import json
import sys

try:
    with open(sys.argv[1], "r", encoding="utf-8", errors="strict") as handle:
        obj = json.load(handle)
except (ValueError, UnicodeDecodeError):
    print("NOT_JSON")
    raise SystemExit(0)
if isinstance(obj, dict) and isinstance(obj.get("error"), str):
    print(obj["error"])
else:
    print("NO_ERROR_FIELD")
PY
}

run_tool() {
  # run_tool <out> <err> <rcfile> <argv...>  (stdin already redirected by the caller)
  local out=$1 err=$2 rcfile=$3
  shift 3
  if "$@" >"$out" 2>"$err"; then
    printf '0' >"$rcfile"
  else
    printf '%s' "$?" >"$rcfile"
  fi
}

# run_pair <name> <stdin-file> <args...>
run_pair() {
  local name=$1 stdin_file=$2
  shift 2
  run_tool "$TMP/o.out" "$TMP/o.err" "$TMP/o.rc" python3 "$ORACLE" "$@" <"$stdin_file"
  run_tool "$TMP/b.out" "$TMP/b.err" "$TMP/b.rc" "$BIN" "$@" <"$stdin_file"
  local orc brc oerr berr
  orc=$(cat "$TMP/o.rc")
  brc=$(cat "$TMP/b.rc")
  oerr=$(err_code "$TMP/o.err")
  berr=$(err_code "$TMP/b.err")
  if [ "$orc" != "$brc" ]; then
    record fail "$name" "exit oracle=$orc bpipe=$brc (stderr oracle=$oerr bpipe=$berr)"
    return 0
  fi
  if ! cmp -s "$TMP/o.out" "$TMP/b.out"; then
    record fail "$name" "stdout differs (bytes oracle=$(wc -c <"$TMP/o.out") bpipe=$(wc -c <"$TMP/b.out"))"
    return 0
  fi
  if [ "$oerr" != "$berr" ]; then
    record fail "$name" "stderr error oracle=$oerr bpipe=$berr"
    return 0
  fi
  record pass "$name"
}

hasher() {
  if command -v b3sum >/dev/null 2>&1; then
    b3sum "$1"
  else
    sha256sum "$1"
  fi
}

# ---------------------------------------------------------------------------------------
# fixtures
# ---------------------------------------------------------------------------------------
FIX="$TMP/fix"
mkdir -p "$FIX"

printf '%s' "" >"$FIX/empty.ndjson"

printf '%s\n' \
  '{"id":"r1","category":"ops","amount":0.10,"ok":true}' \
  '{"id":"r2","category":"ops","amount":-0.20,"ok":false}' \
  '{"id":"r3","category":"dev","amount":12,"ok":true}' \
  '{"id":"r4","category":"dev","amount":-3.05,"ok":false}' \
  '{"id":"r5","category":"ops","amount":0,"ok":true}' >"$FIX/valid.ndjson"

printf '{"id":"a","category":"ops","amount":0.10,"ok":true}\n{"id":"b","category":"ops","amount":0.20,"ok":true}\n' >"$FIX/two.ndjson"

printf '{"id":"r1","category":"ops","amount":0.10,"ok":true}\r\n{"id":"r2","category":"dev","amount":5.5,"ok":false}\r\n' >"$FIX/crlf.ndjson"

printf '{"id":"tail","category":"ops","amount":1.5,"ok":true}' >"$FIX/no_final_newline.ndjson"

printf '{"id":"r1","category":"ops","amount":0.1,"ok":true}\r' >"$FIX/trailing_cr_eof.ndjson"

printf '%s\n' '{"id":"é1","category":"日本語","amount":0.05,"ok":true}' \
  '{"id":"esc\"q","category":"a\\\\b","amount":9.99,"ok":false}' \
  '{"id":"u\u00e9","category":"emoji 🚀","amount":100.5,"ok":true}' >"$FIX/unicode.ndjson"

printf '\xff\xfe{"id":"bad"}\n' >"$FIX/bad_utf8.ndjson"

printf '%s\n' '{"id":"r1","category":"ops","amount":0.10,"ok":true}' '' '{"id":"r3","category":"ops","amount":1,"ok":true}' >"$FIX/blank_line.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":0.10}' >"$FIX/missing_key.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":0.10,"ok":true,"extra":1}' >"$FIX/extra_key.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":0.100,"ok":true}' >"$FIX/three_decimals.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":1e2,"ok":true}' >"$FIX/exponent.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":"0.10","ok":true}' >"$FIX/quoted_amount.ndjson"
printf '%s\n' '{"id":"","category":"ops","amount":0.10,"ok":true}' >"$FIX/empty_id.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":0.10,"ok":1}' >"$FIX/ok_number.ndjson"
printf '%s\n' '{"id":"r1","id":"r2","category":"ops","amount":0.10,"ok":true}' >"$FIX/duplicate_key.ndjson"
printf '%s\n' '[{"id":"r1","category":"ops","amount":0.10,"ok":true}]' >"$FIX/array_line.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":0.10,"ok":true,}' >"$FIX/trailing_comma.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":0.10,"ok":true}x' >"$FIX/trailing_junk.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":00.10,"ok":true}' >"$FIX/leading_zeros.ndjson"
printf '%s\n' '{"id":"r1","category":"ops","amount":-.5,"ok":true}' >"$FIX/bad_dot_lead.ndjson"

python3 -c 'import sys; sys.stdout.write("a" * 1048577)' >"$FIX/too_long_no_nl.ndjson"
python3 -c 'import sys; sys.stdout.write("a" * 1048577 + "\n")' >"$FIX/too_long_with_nl.ndjson"
python3 -c 'import sys; sys.stdout.write("{\"id\":\"a\",\"category\":\"ops\",\"amount\":0.1,\"ok\":true}\n" + "b" * 1048577 + "\n")' >"$FIX/second_line_too_long.ndjson"

printf '%s\n' '{"id":"h1","category":"ops","amount":92233720368547758.07,"ok":true}' \
  '{"id":"h2","category":"ops","amount":0.01,"ok":true}' >"$FIX/overflow.ndjson"

python3 - "$FIX/many.ndjson" <<'PY'
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    for i in range(1000):
        ok = "true" if i % 3 else "false"
        handle.write('{"id":"r%d","category":"c%d","amount":%d.%02d,"ok":%s}\n' % (i, i % 5, i, i % 100, ok))
PY

UNI_DIR="$TMP/ünïcode dir with spaces/файл путь"
mkdir -p "$UNI_DIR"
cp "$FIX/valid.ndjson" "$UNI_DIR/in put.ndjson"

# ---------------------------------------------------------------------------------------
# case 1 — empty input (truth table #1)
# ---------------------------------------------------------------------------------------
note "case 1: empty input -> EMPTY_INPUT exit 3"
run_pair "empty-summary" "$FIX/empty.ndjson" --mode summary
run_pair "empty-filter" "$FIX/empty.ndjson" --mode filter --field category --value ops
printf '%s' "" >"$FIX/zero.ndjson"
run_pair "empty-input-flag-dash" "$FIX/zero.ndjson" --mode summary --input -

# ---------------------------------------------------------------------------------------
# case 2 — malformed JSON / schema drift (truth table #2)
# ---------------------------------------------------------------------------------------
note "case 2: malformed JSON / missing or extra key / >2 decimals / 1e2 / blank line -> exit 4"
for bad in blank_line missing_key extra_key three_decimals exponent quoted_amount empty_id ok_number \
  duplicate_key array_line trailing_comma trailing_junk bad_dot_lead; do
  run_pair "malformed-$bad-summary" "$FIX/$bad.ndjson" --mode summary
  run_pair "malformed-$bad-filter" "$FIX/$bad.ndjson" --mode filter --field category --value ops
done

# ---------------------------------------------------------------------------------------
# case 3 — invalid UTF-8 (truth table #3)
# ---------------------------------------------------------------------------------------
note "case 3: invalid utf-8 -> INVALID_UTF8 exit 4"
run_pair "bad-utf8-summary" "$FIX/bad_utf8.ndjson" --mode summary
run_pair "bad-utf8-filter" "$FIX/bad_utf8.ndjson" --mode filter --field category --value ops

# ---------------------------------------------------------------------------------------
# case 4 — line > 1 MiB (truth table #4)
# ---------------------------------------------------------------------------------------
note "case 4: line > 1048576 bytes -> LINE_TOO_LONG exit 5"
run_pair "line-too-long-no-nl" "$FIX/too_long_no_nl.ndjson" --mode summary
run_pair "line-too-long-with-nl" "$FIX/too_long_with_nl.ndjson" --mode summary
run_pair "line-too-long-second-line" "$FIX/second_line_too_long.ndjson" --mode filter --field category --value ops

# ---------------------------------------------------------------------------------------
# case 5 — checked i64 overflow on sum_minor (truth table #5)
# ---------------------------------------------------------------------------------------
note "case 5: checked i64 overflow -> INTEGER_OVERFLOW exit 5"
run_pair "overflow-summary" "$FIX/overflow.ndjson" --mode summary

# ---------------------------------------------------------------------------------------
# case 6 — CRLF (truth table #6)
# ---------------------------------------------------------------------------------------
note "case 6: CRLF treated exactly like LF -> exit 0"
run_pair "crlf-summary" "$FIX/crlf.ndjson" --mode summary
run_pair "crlf-filter" "$FIX/crlf.ndjson" --mode filter --field category --value dev
run_pair "crlf-trailing-at-eof" "$FIX/trailing_cr_eof.ndjson" --mode summary

# ---------------------------------------------------------------------------------------
# case 8 — missing / unreadable / directory --input (truth table #8)
# ---------------------------------------------------------------------------------------
note "case 8: missing / directory --input -> IO_ERROR exit 3"
run_pair "io-missing-path" "$FIX/empty.ndjson" --mode summary --input "$TMP/definitely absent.ndjson"
run_pair "io-directory-path" "$FIX/empty.ndjson" --mode summary --input "$TMP"
run_pair "io-unicode-space-path" "$FIX/empty.ndjson" --mode summary --input "$UNI_DIR/in put.ndjson"

# ---------------------------------------------------------------------------------------
# valid streams: summary + every operator
# ---------------------------------------------------------------------------------------
note "valid streams: summary aggregation and all predicates"
run_pair "valid-summary" "$FIX/valid.ndjson" --mode summary
run_pair "valid-summary-input-flag" "$FIX/empty.ndjson" --mode summary --input "$UNI_DIR/in put.ndjson"
run_pair "filter-category-eq" "$FIX/valid.ndjson" --mode filter --field category --value ops
run_pair "filter-category-ne" "$FIX/valid.ndjson" --mode filter --field category --op ne --value ops
run_pair "filter-id-eq" "$FIX/valid.ndjson" --mode filter --field id --value r3
run_pair "filter-id-ne" "$FIX/valid.ndjson" --mode filter --field id --op ne --value r3
run_pair "filter-ok-eq-true" "$FIX/valid.ndjson" --mode filter --field ok --value true
run_pair "filter-ok-eq-false" "$FIX/valid.ndjson" --mode filter --field ok --op eq --value false
run_pair "filter-ok-ne" "$FIX/valid.ndjson" --mode filter --field ok --op ne --value true
run_pair "filter-amount-eq" "$FIX/valid.ndjson" --mode filter --field amount --value 0.10
run_pair "filter-amount-eq-2dp" "$FIX/valid.ndjson" --mode filter --field amount --value 0.1
run_pair "filter-amount-ne" "$FIX/valid.ndjson" --mode filter --field amount --op ne --value 0
run_pair "filter-amount-gt" "$FIX/valid.ndjson" --mode filter --field amount --op gt --value 0
run_pair "filter-amount-lt" "$FIX/valid.ndjson" --mode filter --field amount --op lt --value -0.15
run_pair "filter-amount-gte" "$FIX/valid.ndjson" --mode filter --field amount --op gte --value 0.10
run_pair "filter-amount-lte" "$FIX/valid.ndjson" --mode filter --field amount --op lte --value -3.05
run_pair "filter-amount-negative" "$FIX/valid.ndjson" --mode filter --field amount --op lt --value 0
run_pair "filter-amount-big" "$FIX/overflow.ndjson" --mode filter --field amount --op gt --value 0
run_pair "filter-no-match" "$FIX/valid.ndjson" --mode filter --field category --value nothing
run_pair "filter-no-final-newline" "$FIX/no_final_newline.ndjson" --mode summary
run_pair "leading-zeros-amount" "$FIX/leading_zeros.ndjson" --mode summary
run_pair "unicode-content-summary" "$FIX/unicode.ndjson" --mode summary
run_pair "unicode-content-filter" "$FIX/unicode.ndjson" --mode filter --field category --value "日本語"
run_pair "unicode-content-filter-emoji" "$FIX/unicode.ndjson" --mode filter --field category --value "emoji 🚀"
run_pair "unicode-content-filter-escape" "$FIX/unicode.ndjson" --mode filter --field id --value 'esc"q'
run_pair "many-rows-summary" "$FIX/many.ndjson" --mode summary
run_pair "many-rows-filter" "$FIX/many.ndjson" --mode filter --field category --value c3
run_pair "two-rows-summary" "$FIX/two.ndjson" --mode summary

# ---------------------------------------------------------------------------------------
# stray summary flags -> exit 2 (truth table / §4)
# ---------------------------------------------------------------------------------------
note "summary mode rejects stray filter flags -> INVALID_USAGE exit 2"
run_pair "stray-field-in-summary" "$FIX/two.ndjson" --mode summary --field category
run_pair "stray-op-in-summary" "$FIX/two.ndjson" --mode summary --op eq
run_pair "stray-value-in-summary" "$FIX/two.ndjson" --mode summary --value ops
run_pair "stray-value-and-input" "$FIX/two.ndjson" --mode summary --value ops --input -

# ---------------------------------------------------------------------------------------
# CLI grammar refusals -> exit 2
# ---------------------------------------------------------------------------------------
note "CLI grammar refusals -> INVALID_USAGE exit 2"
run_pair "usage-no-mode" "$FIX/two.ndjson"
run_pair "usage-bad-mode" "$FIX/two.ndjson" --mode aggregate
run_pair "usage-unknown-flag" "$FIX/two.ndjson" --mode summary --bogus 1
run_pair "usage-duplicate-flag" "$FIX/two.ndjson" --mode summary --mode summary
run_pair "usage-missing-flag-value" "$FIX/two.ndjson" --mode
run_pair "usage-filter-no-field" "$FIX/two.ndjson" --mode filter --value ops
run_pair "usage-filter-no-value" "$FIX/two.ndjson" --mode filter --field category
run_pair "usage-filter-bad-field" "$FIX/two.ndjson" --mode filter --field name --value ops
run_pair "usage-filter-bad-op" "$FIX/two.ndjson" --mode filter --field id --op approx --value r1
run_pair "usage-filter-gt-on-string" "$FIX/two.ndjson" --mode filter --field category --op gt --value ops
run_pair "usage-filter-lt-on-bool" "$FIX/two.ndjson" --mode filter --field ok --op lt --value true
run_pair "usage-filter-bad-bool" "$FIX/two.ndjson" --mode filter --field ok --value 1
run_pair "usage-filter-exponent-value" "$FIX/two.ndjson" --mode filter --field amount --value 1e2
run_pair "usage-filter-3dp-value" "$FIX/two.ndjson" --mode filter --field amount --value 1.234
run_pair "usage-filter-empty-string-value" "$FIX/two.ndjson" --mode filter --field id --value ""

# ---------------------------------------------------------------------------------------
# case 7 — SIGPIPE (bpipe-only invariant, truth table #7)
# ---------------------------------------------------------------------------------------
note "case 7: SIGPIPE via head -> clean exit 0"
python3 - "$FIX/pipe.ndjson" <<'PY'
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    for i in range(20000):
        handle.write('{"id":"r%d","category":"ops","amount":0.01,"ok":true}\n' % i)
PY
SIG_RC=0
( if "$BIN" --mode filter --field category --value ops <"$FIX/pipe.ndjson" 2>"$TMP/sig.err"; then
    printf '0' >"$TMP/sig.rc"
  else
    printf '%s' "$?" >"$TMP/sig.rc"
  fi ) | head -n 5 >"$TMP/sig.out"
SIG_RC=$(cat "$TMP/sig.rc")
SIG_LINES=$(wc -l <"$TMP/sig.out")
if [ "$SIG_RC" = "0" ] && [ "$SIG_LINES" = "5" ]; then
  record pass "sigpipe-head-clean-exit"
else
  record fail "sigpipe-head-clean-exit" "exit=$SIG_RC lines=$SIG_LINES"
fi

# ---------------------------------------------------------------------------------------
# Gate 4 seed — self-idempotency (two runs must hash identically)
# ---------------------------------------------------------------------------------------
note "idempotency: two runs on identical input produce identical hashes"
if "$BIN" --mode summary <"$FIX/many.ndjson" >"$TMP/idem1.out" 2>"$TMP/idem1.err"; then
  if "$BIN" --mode summary <"$FIX/many.ndjson" >"$TMP/idem2.out" 2>"$TMP/idem2.err"; then
    H1=$(hasher "$TMP/idem1.out" | awk '{ print $1 }')
    H2=$(hasher "$TMP/idem2.out" | awk '{ print $1 }')
    if [ "$H1" = "$H2" ]; then
      record pass "idempotent-summary"
    else
      record fail "idempotent-summary" "hash $H1 != $H2"
    fi
  else
    record fail "idempotent-summary" "second run failed"
  fi
else
  record fail "idempotent-summary" "first run failed"
fi

if "$BIN" --mode filter --field category --value c1 <"$FIX/many.ndjson" >"$TMP/idemf1.out" 2>"$TMP/idemf1.err"; then
  if "$BIN" --mode filter --field category --value c1 <"$FIX/many.ndjson" >"$TMP/idemf2.out" 2>"$TMP/idemf2.err"; then
    H1=$(hasher "$TMP/idemf1.out" | awk '{ print $1 }')
    H2=$(hasher "$TMP/idemf2.out" | awk '{ print $1 }')
    if [ "$H1" = "$H2" ]; then
      record pass "idempotent-filter"
    else
      record fail "idempotent-filter" "hash $H1 != $H2"
    fi
  else
    record fail "idempotent-filter" "second run failed"
  fi
else
  record fail "idempotent-filter" "first run failed"
fi

# ---------------------------------------------------------------------------------------
# summary
# ---------------------------------------------------------------------------------------
note ""
if [ "$FAILED" -eq 0 ]; then
  note "suite: PASS ${TOTAL}/${TOTAL}"
  exit 0
fi
note "suite: FAIL ${FAILED}/${TOTAL} failed"
printf '%b' "$FAIL_LOG"
exit 1
