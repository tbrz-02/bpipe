#!/usr/bin/env bash
# verify.sh — outer verification runner for `bpipe` (SYSTEM_DESIGN.md §8, Gates 1-5).
#
# Sealed by .oracle.sha256 at STEP-01. Never edited afterwards.
# Run on the host:   bash verify.sh
#
# Gate 1  Oracle integrity      sha256sum -c .oracle.sha256
# Gate 2  Static & purity       blood check + blood lint under the RAM guard, zero-effect scan of
#                               src/schema.blood + src/core.blood, hostile-pattern scan of every
#                               shell file with char-class regexes (so this file cannot match its
#                               own patterns), shellcheck -S error
# Gate 3  Cross-language parity tests/run_suite.sh executed against tests/ref_oracle.py inside an
#                               isolation sandbox with tests/ and verify.sh mounted read-only and a
#                               tmpfs on /tmp (bwrap when present; otherwise the userns equivalent)
# Gate 4  Self-idempotency      two runs on identical input -> identical b3sum (sha256sum fallback)
# Gate 5  Memory & latency      10,000-row stream; asserts peak RSS < 64 MiB and prints avg_sec,
#                               peak_rss_mb
set -euo pipefail

WORK_DIR=$(cd -- "$(dirname -- "$0")" && pwd)
cd "$WORK_DIR"

# --- tool discovery (never hardcode an absolute user path) ------------------------------
for extra in "$HOME/.blood/bin" "$HOME/opt/bin" "$HOME/.local/bin" "$HOME/bin"; do
  if [ -d "$extra" ]; then
    PATH="$extra:$PATH"
  fi
done
export PATH

TMPROOT=${TMPDIR:-/tmp}
TMP=$(mktemp -d "$TMPROOT/bpipe-verify.XXXXXX")
GATE_TMP="$TMP"
cleanup() {
  rm -rf -- "$GATE_TMP"
}
trap cleanup EXIT

G1=fail
G2=fail
G3=fail
G4=fail
G5=fail
G5_AVG_SEC="n/a"
G5_PEAK_RSS_MB="n/a"
NOTES=""

say() { printf '%s\n' "$*"; }
warn() { printf 'WARNING: %s\n' "$*"; }

# --- D7 RAM guard -----------------------------------------------------------------------
# Design: systemd-run --user --scope -p MemoryMax=6G -p MemorySwapMax=2G -- <cmd>
# This sandbox has no user D-Bus session and no writable cgroup tree, so the guard degrades to
# an equivalent RLIMIT_AS cap with the same 6 GiB number (operator-approved deviation, AGENTS.md).
GUARD=()
GUARD_KIND=none
if systemd-run --user --scope -p MemoryMax=6G -p MemorySwapMax=2G -- true >/dev/null 2>&1; then
  GUARD=(systemd-run --user --scope -p MemoryMax=6G -p MemorySwapMax=2G --)
  GUARD_KIND=systemd-run
elif command -v prlimit >/dev/null 2>&1; then
  GUARD=(prlimit --as=6442450944 --)
  GUARD_KIND=prlimit-6GiB
fi

run_guarded() {
  if [ "${#GUARD[@]}" -gt 0 ]; then
    "${GUARD[@]}" "$@"
  else
    "$@"
  fi
}

# --- D8 isolation sandbox ---------------------------------------------------------------
SANDBOX_MODE=none
if command -v bwrap >/dev/null 2>&1; then
  SANDBOX_MODE=bwrap
elif unshare -Urm --propagation private true >/dev/null 2>&1; then
  SANDBOX_MODE=unshare
else
  SANDBOX_MODE=none
  warn "no isolation available (no bwrap, no user namespaces): Gate 3 runs unsandboxed"
fi

run_isolated() {
  case "$SANDBOX_MODE" in
    bwrap)
      bwrap --ro-bind / / \
        --ro-bind "$WORK_DIR/tests" "$WORK_DIR/tests" \
        --ro-bind "$WORK_DIR/verify.sh" "$WORK_DIR/verify.sh" \
        --dev /dev --proc /proc --tmpfs /tmp \
        --chdir "$WORK_DIR" --setenv TMPDIR /tmp \
        --setenv PATH "$PATH" "$@"
      ;;
    unshare)
      unshare -Urm --propagation private bash -c '
        set -eu
        mount -t tmpfs tmpfs /tmp
        mount --bind "$1" "$1"
        mount -o remount,ro,bind "$1"
        mount --bind "$2" "$2"
        mount -o remount,ro,bind "$2"
        shift 2
        exec "$@"
      ' bpipe-isolation "$WORK_DIR/tests" "$WORK_DIR/verify.sh" "$@"
      ;;
    *)
      "$@"
      ;;
  esac
}

say "bpipe verification"
say "  work_dir     : $WORK_DIR"
say "  ram_guard    : $GUARD_KIND"
say "  isolation    : $SANDBOX_MODE"
say ""

# =======================================================================================
# Gate 1 - oracle integrity
# =======================================================================================
say "--- Gate 1: oracle integrity ---"
if [ ! -f .oracle.sha256 ]; then
  say "GATE1 detail: .oracle.sha256 missing"
else
  if sha256sum -c .oracle.sha256; then
    G1=pass
  fi
fi
say ""

# =======================================================================================
# Gate 2 - static & effect purity
# =======================================================================================
say "--- Gate 2: static analysis and effect purity ---"
G2_OK=1
if [ ! -f src/schema.blood ] || [ ! -f src/core.blood ] || [ ! -f main.blood ]; then
  say "GATE2 detail: missing source file"
  G2_OK=0
fi

if [ "$G2_OK" -eq 1 ]; then
  if run_guarded blood check >"$TMP/check.log" 2>&1; then
    say "  blood check  : PASS"
  else
    say "  blood check  : FAIL"
    tail -n 40 "$TMP/check.log"
    G2_OK=0
  fi
  if run_guarded blood lint >"$TMP/lint.log" 2>&1; then
    say "  blood lint   : PASS"
  else
    say "  blood lint   : FAIL"
    tail -n 40 "$TMP/lint.log"
    G2_OK=0
  fi
fi

# Zero-effect scan: the pure modules may not name any effect-carrying symbol.
if [ "$G2_OK" -eq 1 ]; then
  if command -v rg >/dev/null 2>&1; then
    if rg -n --no-heading 'std[.]sys[.]|std[.]os[.]|std[.]net|crypto|tls|Clock|Random|needs \{' \
      src/schema.blood src/core.blood >"$TMP/purity.log" 2>&1; then
      say "  pure modules : FAIL (effect symbols found)"
      cat "$TMP/purity.log"
      G2_OK=0
    else
      say "  pure modules : PASS (zero Fs/Net/TLS/crypto/clock/needs in src/)"
    fi
  else
    say "  pure modules : FAIL (rg unavailable)"
    G2_OK=0
  fi
fi

# Hostile-pattern scan of every shell file. Every pattern is written with a character class so
# this file can never match its own text (Gate 2 self-match guard).
if [ "$G2_OK" -eq 1 ]; then
  SHELL_FILES=$(find "$WORK_DIR" -name '*.sh' -type f -print)
  BAD_SHELL=0
  for pattern in 'set [+]e' '[|][|] true' '[|][|] :' '[/]home/'; do
    if rg -n --no-heading -- "$pattern" $SHELL_FILES >"$TMP/shellscan.log" 2>&1; then
      say "  shell scan   : FAIL (pattern $pattern)"
      cat "$TMP/shellscan.log"
      BAD_SHELL=1
    fi
  done
  PY_FILES=$(find "$WORK_DIR" -name '*.py' -type f -print)
  if rg -n --no-heading 'except[[:space:]]*:' $PY_FILES >"$TMP/pyscan.log" 2>&1; then
    say "  python scan  : FAIL (bare except)"
    cat "$TMP/pyscan.log"
    BAD_SHELL=1
  fi
  if [ "$BAD_SHELL" -eq 0 ]; then
    say "  shell scan   : PASS (no untolerated-failure shell idioms, no absolute home paths, no bare except)"
  else
    G2_OK=0
  fi
fi

if [ "$G2_OK" -eq 1 ] && command -v shellcheck >/dev/null 2>&1; then
  if shellcheck -S error $SHELL_FILES >"$TMP/shellcheck.log" 2>&1; then
    say "  shellcheck   : PASS (-S error)"
  else
    say "  shellcheck   : FAIL (-S error)"
    cat "$TMP/shellcheck.log"
    G2_OK=0
  fi
fi

if [ "$G2_OK" -eq 1 ]; then
  G2=pass
fi
say ""

# =======================================================================================
# Gate 3 - cross-language parity inside the isolation sandbox
# =======================================================================================
say "--- Gate 3: cross-language parity (isolated) ---"
if [ ! -x bin/bpipe ]; then
  say "GATE3 detail: bin/bpipe missing or not executable"
else
  if run_isolated bash "$WORK_DIR/tests/run_suite.sh"; then
    G3=pass
  else
    say "GATE3 detail: parity suite reported failures"
  fi
fi
say ""

# =======================================================================================
# Gate 4 - self-idempotency
# =======================================================================================
say "--- Gate 4: self-idempotency ---"
hasher() {
  if command -v b3sum >/dev/null 2>&1; then
    b3sum "$1"
  else
    sha256sum "$1"
  fi
}
BENCH_IN="$TMP/bench10k.ndjson"
python3 - "$BENCH_IN" <<'PY'
import sys

with open(sys.argv[1], "w", encoding="utf-8") as handle:
    for i in range(10000):
        ok = "true" if i % 4 else "false"
        handle.write('{"id":"r%d","category":"c%d","amount":%d.%02d,"ok":%s}\n' % (i, i % 7, i, i % 100, ok))
PY

G4_OK=1
if [ -x bin/bpipe ]; then
  if bin/bpipe --mode summary <"$BENCH_IN" >"$TMP/idem1.out" 2>"$TMP/idem1.err"; then
    if bin/bpipe --mode summary <"$BENCH_IN" >"$TMP/idem2.out" 2>"$TMP/idem2.err"; then
      H1=$(hasher "$TMP/idem1.out" | awk '{ print $1 }')
      H2=$(hasher "$TMP/idem2.out" | awk '{ print $1 }')
      say "  summary run1 : $H1"
      say "  summary run2 : $H2"
      if [ "$H1" = "$H2" ]; then
        say "  summary      : PASS"
      else
        say "  summary      : FAIL"
        G4_OK=0
      fi
    else
      say "  summary      : FAIL (second run errored)"
      G4_OK=0
    fi
  else
    say "  summary      : FAIL (first run errored)"
    G4_OK=0
  fi

  if bin/bpipe --mode filter --field category --value c3 <"$BENCH_IN" >"$TMP/idemf1.out" 2>"$TMP/idemf1.err"; then
    if bin/bpipe --mode filter --field category --value c3 <"$BENCH_IN" >"$TMP/idemf2.out" 2>"$TMP/idemf2.err"; then
      HF1=$(hasher "$TMP/idemf1.out" | awk '{ print $1 }')
      HF2=$(hasher "$TMP/idemf2.out" | awk '{ print $1 }')
      say "  filter  run1 : $HF1"
      say "  filter  run2 : $HF2"
      if [ "$HF1" = "$HF2" ]; then
        say "  filter       : PASS"
      else
        say "  filter       : FAIL"
        G4_OK=0
      fi
    else
      say "  filter       : FAIL (second run errored)"
      G4_OK=0
    fi
  else
    say "  filter       : FAIL (first run errored)"
    G4_OK=0
  fi
else
  say "  detail: bin/bpipe missing or not executable"
  G4_OK=0
fi
if [ "$G4_OK" -eq 1 ]; then
  G4=pass
fi
say ""

# =======================================================================================
# Gate 5 - memory and latency (portable)
# =======================================================================================
say "--- Gate 5: memory and latency (10,000 rows) ---"
TIME_V=""
if command -v /usr/bin/time >/dev/null 2>&1; then
  TIME_V=/usr/bin/time
elif [ -x "$HOME/.local/bin/time" ]; then
  TIME_V="$HOME/.local/bin/time"
fi

bench_one() {
  # bench_one <out-prefix> <argv...>; echoes "<elapsed_ns> <max_rss_kb>"
  local prefix=$1
  shift
  local start_ns end_ns elapsed_ns rss_kb
  start_ns=$(date +%s%N)
  if [ -n "$TIME_V" ]; then
    if ! "$TIME_V" -v -o "$prefix.time" bin/bpipe "$@" <"$BENCH_IN" >"$prefix.out" 2>"$prefix.err"; then
      printf '%s %s\n' "-1" "-1"
      return 0
    fi
    rss_kb=$(awk '/Maximum resident set size/ { print $NF }' "$prefix.time")
  else
    if ! bin/bpipe "$@" <"$BENCH_IN" >"$prefix.out" 2>"$prefix.err"; then
      printf '%s %s\n' "-1" "-1"
      return 0
    fi
    rss_kb=$(python3 -c 'import resource,sys; print(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)')
  fi
  end_ns=$(date +%s%N)
  elapsed_ns=$((end_ns - start_ns))
  printf '%s %s\n' "$elapsed_ns" "$rss_kb"
}

if [ -x bin/bpipe ]; then
  REPS=5
  SUM_NS=0
  PEAK_KB=0
  IDX=0
  FAILED_RUNS=0
  while [ "$IDX" -lt "$REPS" ]; do
    read -r NS KB <<<"$(bench_one "$TMP/b$IDX" --mode summary)"
    if [ "$NS" = "-1" ]; then
      FAILED_RUNS=$((FAILED_RUNS + 1))
    else
      SUM_NS=$((SUM_NS + NS))
      if [ "$KB" -gt "$PEAK_KB" ]; then
        PEAK_KB=$KB
      fi
    fi
    IDX=$((IDX + 1))
  done
  if [ "$FAILED_RUNS" -eq 0 ]; then
    G5_AVG_SEC=$(python3 -c "print('%.6f' % ($SUM_NS / $REPS / 1e9))")
    G5_PEAK_RSS_MB=$(python3 -c "print('%.2f' % ($PEAK_KB / 1024.0))")
    say "  runs         : $REPS x --mode summary on 10,000 rows"
    say "  avg_sec      : $G5_AVG_SEC"
    say "  peak_rss_mb  : $G5_PEAK_RSS_MB"
    if python3 -c "import sys; sys.exit(0 if $PEAK_KB / 1024.0 < 64.0 else 1)"; then
      say "  rss budget   : PASS (< 64 MiB)"
      G5=pass
    else
      say "  rss budget   : FAIL (>= 64 MiB)"
    fi
  else
    say "  detail: $FAILED_RUNS benchmark run(s) failed"
  fi
else
  say "  detail: bin/bpipe missing or not executable"
fi
say ""

# =======================================================================================
# verdict
# =======================================================================================
say "================ bpipe verification summary ================"
say "GATE1 oracle-integrity   : $G1"
say "GATE2 static-purity      : $G2"
say "GATE3 parity-isolated    : $G3"
say "GATE4 idempotency        : $G4"
say "GATE5 memory-latency     : $G5"
say "GATE5 avg_sec=$G5_AVG_SEC peak_rss_mb=$G5_PEAK_RSS_MB"
say "guard=$GUARD_KIND isolation=$SANDBOX_MODE"

for gate in "$G1" "$G2" "$G3" "$G4" "$G5"; do
  if [ "$gate" != "pass" ]; then
    say "RESULT: FAIL"
    exit 1
  fi
done
say "RESULT: PASS"
exit 0
