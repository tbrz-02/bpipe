#!/usr/bin/env bash
# probe-blood-flags.sh -- capture the Blood 0.0.28 CLI surface from its own
# help text and report which optional flags it documents.
#
# Why this exists: the bpipe v0.0.1 tree proves only these compiler
# invocations in-repo:
#   blood check
#   blood lint
#   blood test --guard=underflow
#   blood build --opt=3 -o bin/bpipe
# Whether `blood test --release`, `--asan` or `--ubsan` exist in 0.0.28 is
# NOT documented anywhere in the repository, and this overlay must not
# invent flags. Workflows therefore probe `blood --help`,
# `blood build --help` and `blood test --help` at run time, log the full
# help text as an artifact, and only pass a probed flag when the help text
# literally documents it.
#
# Outputs (appended to $GITHUB_OUTPUT when set, printed as KEY=VALUE):
#   has_release  has_guard  has_opt  has_asan  has_ubsan
#   has_sanitize has_lto    has_pgo  has_fuzz
#
# Note: this file is covered by verify.sh Gate 2 (hostile-pattern scan of
# every .sh file in the project). It deliberately contains none of the
# untolerated shell idioms that Gate 2 scans for.
set -euo pipefail
export LC_ALL=C

OUT_DIR=${PROBE_OUT_DIR:-${RUNNER_TEMP:-/tmp}/blood-help}
mkdir -p "$OUT_DIR"

capture() {
    local name=$1
    shift
    if "$@" >"$OUT_DIR/$name.txt" 2>&1; then
        echo "probe: $name captured"
    else
        echo "probe: WARNING $name exited non-zero (help text preserved in artifact)"
    fi
}

capture blood-help blood --help
capture blood-build-help blood build --help
capture blood-test-help blood test --help

ALL_HELP="$OUT_DIR/all-help.txt"
cat "$OUT_DIR/blood-help.txt" "$OUT_DIR/blood-build-help.txt" "$OUT_DIR/blood-test-help.txt" >"$ALL_HELP"

bool_for() {
    # bool_for <literal-token>: prints true when the token appears in any help text.
    local token=$1
    if grep -Fq -- "$token" "$ALL_HELP"; then
        printf 'true'
    else
        printf 'false'
    fi
}

bool_for_test_help() {
    # bool_for_test_help <literal-token>: same, restricted to `blood test --help`.
    local token=$1
    if grep -Fq -- "$token" "$OUT_DIR/blood-test-help.txt"; then
        printf 'true'
    else
        printf 'false'
    fi
}

HAS_RELEASE=$(bool_for_test_help '--release')
HAS_GUARD=$(bool_for_test_help '--guard')
HAS_OPT=$(bool_for_test_help '--opt')
HAS_ASAN=$(bool_for '--asan')
HAS_UBSAN=$(bool_for '--ubsan')
HAS_FUZZ=$(bool_for_test_help '--fuzz')
if grep -Fq -- '--sanitize' "$ALL_HELP" || grep -Fq -- '-fsanitize' "$ALL_HELP"; then
    HAS_SANITIZE=true
else
    HAS_SANITIZE=false
fi
if grep -Fq -- '--lto' "$OUT_DIR/blood-build-help.txt"; then
    HAS_LTO=true
else
    HAS_LTO=false
fi
if grep -Fq -- '--pgo' "$OUT_DIR/blood-build-help.txt"; then
    HAS_PGO=true
else
    HAS_PGO=false
fi

# The --opt flag is used by `blood build`, so probe it there as well as in test help.
if [ "$HAS_OPT" = "false" ]; then
    HAS_OPT=$(bool_for '--opt')
fi

for pair in \
    "has_release=$HAS_RELEASE" \
    "has_guard=$HAS_GUARD" \
    "has_opt=$HAS_OPT" \
    "has_asan=$HAS_ASAN" \
    "has_ubsan=$HAS_UBSAN" \
    "has_sanitize=$HAS_SANITIZE" \
    "has_lto=$HAS_LTO" \
    "has_pgo=$HAS_PGO" \
    "has_fuzz=$HAS_FUZZ"; do
    echo "$pair"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
        echo "$pair" >>"$GITHUB_OUTPUT"
    fi
done

echo "probe: full help text saved under $OUT_DIR (upload it as an artifact)"

{
    echo "### Blood 0.0.28 CLI probe (from help text, not assumed)"
    echo ""
    echo "| Flag | Documented in help |"
    echo "| --- | --- |"
    echo "| \`blood test --release\` | $HAS_RELEASE |"
    echo "| \`blood test --guard\` | $HAS_GUARD |"
    echo "| \`--opt\` | $HAS_OPT |"
    echo "| \`--asan\` | $HAS_ASAN |"
    echo "| \`--ubsan\` | $HAS_UBSAN |"
    echo "| \`--sanitize\` / \`-fsanitize\` | $HAS_SANITIZE |"
    echo "| \`blood build --lto\` | $HAS_LTO |"
    echo "| \`blood build --pgo\` | $HAS_PGO |"
    echo "| \`blood test --fuzz\` | $HAS_FUZZ |"
    echo ""
    echo "Unprobed flags are never passed: a workflow step using a flag checks"
    echo "the matching row above first and records any fallback in its log."
} >>"${GITHUB_STEP_SUMMARY:-$OUT_DIR/summary.md}"
