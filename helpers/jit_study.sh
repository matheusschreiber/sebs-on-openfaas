#!/bin/bash
# Sourced by run.sh (functions on faasd) and local.sh (functions in local PyPy processes):
# the PyPy JIT study, the same in both cases.
#
# Each "iteration" is one HTTP request, and every pass starts in a freshly deployed function
# (a new container on faasd, a new process locally).
#   Timing runs, repeated $REPEATS times:
#     <prefix>-pypy-jit,   SEBS_JIT_TRACE=light     timings + JIT events/counters
#     <prefix>-pypy-nojit, SEBS_JIT_TRACE=light     JIT-off baseline (timings only)
#   The order alternates (odd runs: JIT on first, even runs: JIT off first), so that a slow
#   drift of the machine does not always favour the same variant.
#   Detailed pass, once:
#     <prefix>-pypy-jit,   SEBS_JIT_TRACE=detailed  + operations hook + PYPYLOG
# A failed call stops the study (see --max-failures).
# Then helpers/jit_export.py and helpers/plotting.py write OUT_DIR/run-N, pypy-detailed and plots/.
#
# Uses: GATEWAY_URL, STACK_FILE, INPUT_FILE, PREFIX, BENCH_NAME, OUT_DIR, VM_SSH (may be empty),
# SEBS_FAAS_CLI (the faas-cli command, default faas-cli; also read by helpers/run.py).

STUDY_USAGE='  --iterations N           calls per pass (default: JIT_ITERATIONS in .env, else 5000)
  --repeats N              JIT on/off pairs of timing runs (default: JIT_REPEATS, else 5)
  --max-failures N         failed calls tolerated per pass (default: JIT_MAX_FAILURES, else 0;
                           -1 = any)'

ITERATIONS=""
REPEATS=""
MAX_FAILURES=""

# study_option "$@": like common_option, for the options above.
study_option() {
    SHIFT_BY=0
    case "$1" in
        --iterations)     need_value "$1" $# "${2:-}"; ITERATIONS="$2"; SHIFT_BY=2 ;;
        --iterations=*)   ITERATIONS="${1#*=}"; SHIFT_BY=1 ;;
        --repeats)        need_value "$1" $# "${2:-}"; REPEATS="$2"; SHIFT_BY=2 ;;
        --repeats=*)      REPEATS="${1#*=}"; SHIFT_BY=1 ;;
        --max-failures)   need_value "$1" $# "${2:-}"; MAX_FAILURES="$2"; SHIFT_BY=2 ;;
        --max-failures=*) MAX_FAILURES="${1#*=}"; SHIFT_BY=1 ;;
    esac
}

# study_settings: after load_env, fill in the defaults from .env and check the values.
study_settings() {
    ITERATIONS="${ITERATIONS:-${JIT_ITERATIONS:-5000}}"
    REPEATS="${REPEATS:-${JIT_REPEATS:-5}}"
    MAX_FAILURES="${MAX_FAILURES:-${JIT_MAX_FAILURES:-0}}"
    if [[ ! "$ITERATIONS" =~ ^[1-9][0-9]*$ || ! "$REPEATS" =~ ^[1-9][0-9]*$ || ! "$MAX_FAILURES" =~ ^(-1|[0-9]+)$ ]]; then
        printf 'ERROR: invalid --iterations (%s), --repeats (%s) or --max-failures (%s)\n' \
            "$ITERATIONS" "$REPEATS" "$MAX_FAILURES" >&2
        exit 2
    fi
    STUDY_STAGES=$((2 * REPEATS + 2))   # two timing passes per repeat, detailed pass, plots
}

# study_prepare_outputs: empty OUT_DIR and keep the input used with the results.
study_prepare_outputs() {
    RAW_DIR="$OUT_DIR/raw"
    rm -rf "$OUT_DIR"
    mkdir -p "$RAW_DIR"
    cp "$INPUT_FILE" "$OUT_DIR/input.json"
}

# run_jit_study FIRST_STAGE TOTAL_STAGES: the passes, the export and the plots. The stage
# banners are numbered from FIRST_STAGE out of TOTAL_STAGES. The functions are redeployed
# without instrumentation however it ends; a caller can add to that with a study_cleanup
# function.
run_jit_study() {
    STEP=$(($1 - 1))
    STEPS="$2"
    read -ra FAAS <<< "${SEBS_FAAS_CLI:-faas-cli}"
    trap study_restore EXIT

    local run label
    for ((run = 1; run <= REPEATS; run++)); do
        if ((run % 2)); then
            study_jit "$run"
            study_nojit "$run"
        else
            study_nojit "$run"
            study_jit "$run"
        fi
    done

    study_next_stage "Detailed pass: JIT on, operations hook + PYPYLOG ($ITERATIONS calls)"
    # sebs-iter: iteration markers; jit-log-noopt/opt: traces before/after optimisation;
    # jit-backend-counts: makes PyPy count loop/bridge entries. That section is only written
    # at process exit (as is jit-summary), so the function rebuilds it from those counters
    # (loop_run_times) when it is asked for the dump.
    # SEBS_JIT_LOG repeats the log path: PyPy removes PYPYLOG from the environment.
    study_pass pypy-detailed "${PREFIX}-pypy-jit" \
        --deploy-env SEBS_JIT_TRACE=detailed \
        --deploy-env "PYPYLOG=sebs-iter,jit-log-noopt,jit-log-opt,jit-backend-counts:/tmp/jit.log" \
        --deploy-env SEBS_JIT_LOG=/tmp/jit.log \
        --jit-dump "$RAW_DIR/pypy-detailed.dump.json"

    study_next_stage "Exporting the results and drawing the plots"
    local -a jit_dirs=() nojit_dirs=()
    for ((run = 1; run <= REPEATS; run++)); do
        for label in pypy-jit pypy-nojit; do
            python3 helpers/jit_export.py "$RAW_DIR/$label-$run.jsonl" \
                --runtime-label "$label" --outdir "$OUT_DIR/run-$run/$label"
        done
        jit_dirs+=("$OUT_DIR/run-$run/pypy-jit")
        nojit_dirs+=("$OUT_DIR/run-$run/pypy-nojit")
    done
    python3 helpers/jit_export.py "$RAW_DIR/pypy-detailed.jsonl" --dump "$RAW_DIR/pypy-detailed.dump.json" \
        --runtime-label pypy-detailed --outdir "$OUT_DIR/pypy-detailed"

    python3 helpers/plotting.py \
        --jit "${jit_dirs[@]}" \
        --nojit "${nojit_dirs[@]}" \
        --detailed "$OUT_DIR/pypy-detailed" \
        --output "$OUT_DIR/plots"

    echo "===== JIT study complete: $OUT_DIR ====="
}

study_restore() {
    local status=$?
    echo "===== Redeploying ${PREFIX}-pypy-jit/-nojit without JIT instrumentation ====="
    "${FAAS[@]}" deploy -f "$STACK_FILE" --gateway "$GATEWAY_URL" --filter "${PREFIX}-pypy-*" || true
    if [[ "$(type -t study_cleanup)" == function ]]; then
        study_cleanup || true
    fi
    finish_logging "$status"
}

study_next_stage() {
    STEP=$((STEP + 1))
    stage "$STEP" "$STEPS" "$1"
}

study_pass() {
    local label="$1" function="$2"
    shift 2
    local results="$RAW_DIR/$label.jsonl"
    rm -f "$results"
    python3 helpers/run.py --gateway "$GATEWAY_URL" --function "$function" --benchmark "$BENCH_NAME" \
        ${VM_SSH:+--vm-ssh "$VM_SSH"} \
        --stack "$STACK_FILE" --input "$INPUT_FILE" --mode jit -n "$ITERATIONS" \
        --max-failures "$MAX_FAILURES" --out "$results" "$@"
}

study_jit() {
    study_next_stage "Timing run $1/$REPEATS: JIT on, light hooks ($ITERATIONS calls)"
    study_pass "pypy-jit-$1" "${PREFIX}-pypy-jit" --deploy-env SEBS_JIT_TRACE=light
}

study_nojit() {
    study_next_stage "Timing run $1/$REPEATS: JIT off, baseline ($ITERATIONS calls)"
    study_pass "pypy-nojit-$1" "${PREFIX}-pypy-nojit" --deploy-env SEBS_JIT_TRACE=light
    # The baseline is only valid if the function really ran with "--jit off" (it did not when
    # both functions shared one image tag: the last build's flags won for both).
    if grep -q '"jit_enabled": true' "$RAW_DIR/pypy-nojit-$1.jsonl"; then
        printf 'ERROR: %s-pypy-nojit reports jit_enabled=true: it did not run with "--jit off".\n' \
            "$PREFIX" >&2
        printf 'On faasd, check that it has its own image tag in %s and rebuild it (bash run.sh --rebuild).\n' \
            "$STACK_FILE" >&2
        exit 1
    fi
}
