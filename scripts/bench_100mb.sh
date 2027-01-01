#!/usr/bin/env bash
# scripts/bench_100mb.sh -- deterministic ~100 MiB NDJSON head-to-head for bpipe.
#
# Decision 2 of the streaming rework:
#   * jq and jaq run STRICTLY streaming: `-n` + `reduce inputs`, never `-s`/`--slurp`
#     (the script hard-fails if a slurp flag ever appears in either invocation).
#   * five commands on the exact same file:
#       ./bin/bpipe --mode summary --input "$BENCH_FILE"
#       ./bin/bpipe --mode summary < "$BENCH_FILE"
#       jaq  (streaming)
#       jq   (streaming)
#       python3 tests/ref_oracle.py --mode summary --input "$BENCH_FILE"
#   * hard assertions: every tool must agree exactly on {rows, sum_minor, ok_count, bad_count},
#     and BOTH bpipe lanes must stay under 5.0 MiB peak RSS on the 100 MiB file.
#
# All generated data lives in $TMPDIR (mktemp -d) and is removed by a trap; nothing is written
# inside the repository and nothing over 1 MiB is ever committed.
#
# Overridable environment: TARGET_MIB (default 100), RUNS (3), WARMUP (1), RSS_BUDGET_MIB (5.0),
# BPIPE_BIN.

set -euo pipefail
export LC_ALL=C
export PYTHONDONTWRITEBYTECODE=1

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" >/dev/null && pwd)
WORK_DIR=$(cd -- "${SCRIPT_DIR}/.." >/dev/null && pwd)
BPIPE=${BPIPE_BIN:-${WORK_DIR}/bin/bpipe}
ORACLE=${WORK_DIR}/tests/ref_oracle.py
TARGET_MIB=${TARGET_MIB:-100}
RUNS=${RUNS:-3}
WARMUP=${WARMUP:-1}
RSS_BUDGET_MIB=${RSS_BUDGET_MIB:-5.0}

BASE_TMP=${TMPDIR:-/tmp}
DATA_DIR=$(mktemp -d "${BASE_TMP%/}/bpipe-bench.XXXXXXXX")
cleanup() { rm -rf -- "${DATA_DIR}"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

die() { printf 'bench: ERROR: %s\n' "$*" >&2; exit 1; }
require() { command -v "$1" >/dev/null 2>&1 || die "required tool not found: $1"; }

[ -x "${BPIPE}" ] || die "executable not found: ${BPIPE} (build a release binary first)"
[ -f "${ORACLE}" ] || die "reference oracle not found: ${ORACLE}"
require python3
require jq
require jaq
require hyperfine

# Peak RSS must come from a tiny C launcher: Python's posix_spawn/vfork shares the parent's
# address space until exec, so RUSAGE_CHILDREN.ru_maxrss would inherit the interpreter's pages
# (~8 MB) and every tool would look identical. GNU `time -f %M` forks from a 27 KB binary and
# reports the exec'd tool's own high-water mark.
GNU_TIME=""
CAND=$(type -P time 2>/dev/null) || CAND=""
if [ -n "${CAND}" ] && [ -x "${CAND}" ] && "${CAND}" -v true >/dev/null 2>&1; then
    GNU_TIME=${CAND}
fi
[ -n "${GNU_TIME}" ] || die "GNU time not found (install the 'time' package; Python rusage inflates peak RSS)"

DATA=${DATA_DIR}/bench.ndjson
PROG=${DATA_DIR}/summary.jq

printf '== bpipe 100 MiB head-to-head (5 commands, streaming) ==\n'
printf 'repository : %s\n' "${WORK_DIR}"
printf 'binary     : %s\n' "${BPIPE}"
printf 'scratch    : %s\n' "${DATA_DIR}"
printf 'runs       : warmup=%s measured=%s\n\n' "${WARMUP}" "${RUNS}"

# --- 1. deterministic data -------------------------------------------------
# xorshift64 stream seeded with a fixed constant: same bytes and same row count on every machine,
# every run. Exactly the 4-key schema, no whitespace inside objects.
GEN=$(python3 - "${DATA}" "${TARGET_MIB}" <<'PY'
import sys

path = sys.argv[1]
target = int(sys.argv[2]) * 1024 * 1024
CATEGORIES = ("alpha", "beta", "gamma", "delta", "epsilon")
MASK = (1 << 64) - 1
state = 0x202612310BADF00D


def step():
    global state
    state ^= (state << 13) & MASK
    state ^= state >> 7
    state ^= (state << 17) & MASK
    return state


rows = 0
written = 0
with open(path, "w", encoding="utf-8", newline="") as fh:
    chunk = []
    while written < target:
        rows += 1
        cents = (step() % 1000001) - 500000
        sign = "-" if cents < 0 else ""
        magnitude = abs(cents)
        amount = "%s%d.%02d" % (sign, magnitude // 100, magnitude % 100)
        ok = "true" if step() & 1 else "false"
        category = CATEGORIES[step() % 5]
        chunk.append('{"id":"%d","category":"%s","amount":%s,"ok":%s}\n' % (rows, category, amount, ok))
        if len(chunk) >= 8192:
            block = "".join(chunk)
            fh.write(block)
            written += len(block.encode())
            chunk = []
    if chunk:
        block = "".join(chunk)
        fh.write(block)
        written += len(block.encode())
print(written, rows)
PY
)
read -r DATA_BYTES DATA_ROWS <<<"${GEN}"
[ -n "${DATA_BYTES}" ] || die "data generation produced no size"
[ -n "${DATA_ROWS}" ] || die "data generation produced no row count"
[ -s "${DATA}" ] || die "data file is empty: ${DATA}"
printf 'data       : %s\n' "${DATA}"
printf 'bytes      : %s\n' "${DATA_BYTES}"
printf 'rows       : %s\n' "${DATA_ROWS}"
printf 'mib        : %s\n\n' "$(python3 -c 'import sys; print("%.2f" % (int(sys.argv[1]) / 1048576.0))' "${DATA_BYTES}")"

# --- 2. streaming jq/jaq program (no slurp, constant memory) ---------------
# `reduce inputs` consumes the file one document at a time; `-n` supplies the empty input and
# `-f` supplies this program. Integer minor units are computed lexically from the printed
# number, never by float multiplication, so the totals must equal bpipe's exact i64 accumulation.
cat >"${PROG}" <<'JQ'
def u: if startswith("0") then (ltrimstr("0") | if . == "" then "0" else . end) else . end;
def minor:
  tostring
  | (if startswith("-") then -1 else 1 end) as $s
  | (if startswith("-") then ltrimstr("-") else . end) as $t
  | ($t | split(".")) as $p
  | (($p[0] | u | tonumber) * 100
     + (if ($p | length) > 1 then (($p[1] | if length == 1 then (. + "0") else . end) | u | tonumber) else 0 end)) as $v
  | $s * $v;
reduce inputs as $r ({rows: 0, sum_minor: 0, ok_count: 0, bad_count: 0};
  {rows: (.rows + 1),
   sum_minor: (.sum_minor + ($r.amount | minor)),
   ok_count: (if $r.ok then (.ok_count + 1) else .ok_count end),
   bad_count: (if $r.ok then .bad_count else (.bad_count + 1) end)})
JQ

# --- 3. commands -----------------------------------------------------------
BPIPE_IN_CMD=("${BPIPE}" --mode summary --input "${DATA}")
BPIPE_STDIN_CMD=("${BPIPE}" --mode summary)
JAQ_CMD=(jaq -c -n -f "${PROG}" "${DATA}")
JQ_CMD=(jq -c -n -f "${PROG}" "${DATA}")
PY_CMD=(python3 "${ORACLE}" --mode summary --input "${DATA}")

# Decision 2.1: no slurp anywhere. A `-s`/`--slurp` token in either invocation is a hard error.
for token in "${JAQ_CMD[@]}" "${JQ_CMD[@]}"; do
    case ${token} in
        -s | --slurp) die "slurp flag found in a streaming invocation: ${token}" ;;
    esac
done

# --- 4. correctness gate ---------------------------------------------------
printf '== correctness gate (full stream, exact totals) ==\n'
"${BPIPE_IN_CMD[@]}" >"${DATA_DIR}/out_bpipe-input.json"
"${BPIPE_STDIN_CMD[@]}" <"${DATA}" >"${DATA_DIR}/out_bpipe-stdin.json"
jaq -c -n -f "${PROG}" "${DATA}" >"${DATA_DIR}/out_jaq.json"
jq -c -n -f "${PROG}" "${DATA}" >"${DATA_DIR}/out_jq.json"
"${PY_CMD[@]}" >"${DATA_DIR}/out_python3.json"

python3 - "${DATA_DIR}" "${DATA_ROWS}" <<'PY'
import json
import sys

data_dir, expected_rows = sys.argv[1], int(sys.argv[2])
labels = ("bpipe-input", "bpipe-stdin", "jaq", "jq", "python3")
fields = ("rows", "sum_minor", "ok_count", "bad_count")
docs = {}
for label in labels:
    with open("%s/out_%s.json" % (data_dir, label), encoding="utf-8") as fh:
        docs[label] = json.loads(fh.read().strip())
reference = docs["python3"]
failures = 0
for label in labels:
    doc = docs[label]
    problems = []
    for field in fields:
        if field not in doc:
            problems.append("missing %s" % field)
        elif int(doc[field]) != int(reference[field]):
            problems.append("%s=%s != oracle %s" % (field, doc[field], reference[field]))
    if int(doc.get("rows", -1)) != expected_rows:
        problems.append("rows=%s != generated %d" % (doc.get("rows"), expected_rows))
    if problems:
        failures += 1
        print("  FAIL  %-12s %s" % (label, "; ".join(problems)))
    else:
        print("  PASS  %-12s rows=%s sum_minor=%s ok_count=%s bad_count=%s"
              % (label, doc["rows"], doc["sum_minor"], doc["ok_count"], doc["bad_count"]))
print()
if failures:
    print("correctness gate: FAIL (%d command(s) disagreed with the oracle)" % failures)
    sys.exit(1)
print("correctness gate: PASS (all 5 commands consumed %d rows and agreed exactly)" % expected_rows)
PY

# --- 5. wall clock ---------------------------------------------------------
printf '\n== wall clock (hyperfine) ==\n'
HF_JSON=${DATA_DIR}/hyperfine.json
TO_STRING() { printf '%q ' "$@"; }
hyperfine --warmup "${WARMUP}" --runs "${RUNS}" \
  --export-json "${HF_JSON}" \
  "$(TO_STRING "${BPIPE_IN_CMD[@]}")> /dev/null" \
  "$(TO_STRING "${BPIPE_STDIN_CMD[@]}")< ${DATA} > /dev/null" \
  "$(TO_STRING "${JAQ_CMD[@]}")> /dev/null" \
  "$(TO_STRING "${JQ_CMD[@]}")> /dev/null" \
  "$(TO_STRING "${PY_CMD[@]}")> /dev/null" 2>&1 | sed 's/^/  /'

# --- 6. peak RSS -----------------------------------------------------------
# GNU `time -f %M` around each command: one child per measurement, no shell in between for the
# four argument-only commands, and a plain `< file` redirection for the stdin lane.
printf '\n== peak RSS (GNU time -f %%M, kB) ==\n'
peak_rss_kb() {
    local label=$1
    shift
    "${GNU_TIME}" -f '%M' -o "${DATA_DIR}/rss_${label}.txt" -- "$@" >/dev/null
    tr -d '\n' <"${DATA_DIR}/rss_${label}.txt"
}
RSS_BPIPE_IN=$(peak_rss_kb bpipe-input "${BPIPE_IN_CMD[@]}")
RSS_BPIPE_STDIN=$(peak_rss_kb bpipe-stdin "${BPIPE_STDIN_CMD[@]}" <"${DATA}")
RSS_JAQ=$(peak_rss_kb jaq "${JAQ_CMD[@]}")
RSS_JQ=$(peak_rss_kb jq "${JQ_CMD[@]}")
RSS_PY=$(peak_rss_kb python3 "${PY_CMD[@]}")
for pair in "bpipe --input:${RSS_BPIPE_IN}" "bpipe stdin:${RSS_BPIPE_STDIN}" \
            "jaq:${RSS_JAQ}" "jq:${RSS_JQ}" "python3:${RSS_PY}"; do
    printf '  %-14s : %s kB\n' "${pair%%:*}" "${pair##*:}"
done

# --- 7. report + hard gates ------------------------------------------------
printf '\n== results ==\n'
python3 - "${HF_JSON}" "${DATA_BYTES}" "${DATA_DIR}" "${DATA_ROWS}" "${RSS_BUDGET_MIB}" <<'PY'
import json
import sys

hf_json, data_bytes, data_dir = sys.argv[1], int(sys.argv[2]), sys.argv[3]
expected_rows, rss_budget = int(sys.argv[4]), float(sys.argv[5])
labels = ("bpipe-input", "bpipe-stdin", "jaq", "jq", "python3")
with open(hf_json, encoding="utf-8") as fh:
    results = json.load(fh)["results"]
by_label = {label: results[i] for i, label in enumerate(labels)}
file_mb = data_bytes / 1_000_000.0
print("file_mb = %.2f (decimal MB), rows = %d, rss budget = %.1f MiB (bpipe lanes)"
      % (file_mb, expected_rows, rss_budget))
print()
for label in labels:
    entry = by_label[label]
    times = ", ".join("%.4f" % t for t in entry["times"])
    print("raw %-12s runs=[%s] mean=%.6fs median=%.6fs min=%.6fs max=%.6fs"
          % (label, times, entry["mean"], entry["median"], entry["min"], entry["max"]))
print()
rss = {}
for label in labels:
    with open("%s/rss_%s.txt" % (data_dir, label), encoding="utf-8") as fh:
        rss[label] = int(fh.read().strip())
py_avg = by_label["python3"]["mean"]
print("| Tool | Avg Time (s) | Throughput (MB/s) | Peak RSS (MB) | Speedup vs Python | Correctness |")
print("|" + "---|" * 6)
for label in labels:
    avg = by_label[label]["mean"]
    speedup = py_avg / avg if avg > 0 else 0.0
    shown = {"bpipe-input": "bpipe --input", "bpipe-stdin": "bpipe stdin",
             "jaq": "jaq (streaming)", "jq": "jq (streaming)",
             "python3": "python3 oracle"}[label]
    print("| %s | %.4f | %.2f | %.2f | %.2fx | PASS (%d rows, exact) |"
          % (shown, avg, file_mb / avg if avg > 0 else 0.0, rss[label] / 1024.0,
             speedup, expected_rows))
print()
budget_kb = int(rss_budget * 1024)
failures = []
for label in ("bpipe-input", "bpipe-stdin"):
    if rss[label] > budget_kb:
        failures.append("%s peak RSS %.2f MB > %.1f MiB budget"
                        % (label, rss[label] / 1024.0, rss_budget))
if failures:
    for line in failures:
        print("RSS gate: FAIL -- %s" % line)
    sys.exit(1)
print("RSS gate: PASS -- bpipe --input %.2f MB and bpipe stdin %.2f MB are both under %.1f MiB"
      % (rss["bpipe-input"] / 1024.0, rss["bpipe-stdin"] / 1024.0, rss_budget))
print("baseline speedup reference: python3 = 1.00x by definition")
PY

printf '\nbench: OK\n'
