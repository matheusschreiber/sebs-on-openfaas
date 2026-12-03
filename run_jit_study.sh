#!/bin/bash
# PyPy JIT study of one benchmark on OpenFaaS: the same three passes and plots as
# local-benchmarks/run_experiment.sh, but each "iteration" is one HTTP request served
# by a freshly deployed container.
#
#   Pass 1  <prefix>-pypy-jit,   SEBS_JIT_TRACE=light     timings + JIT events/counters
#   Pass 2  <prefix>-pypy-nojit, SEBS_JIT_TRACE=light     JIT-off baseline (timings only)
#   Pass 3  <prefix>-pypy-jit,   SEBS_JIT_TRACE=detailed  + operations hook + PYPYLOG
#
# Then local-benchmarks/plotting.py draws the plots (01..08) and summary.txt.
# The functions must already be built/deployed with the current base_handler.py and
# base_jit_trace.py (run_multiple_benchmarks.sh does that), and the input must exist.
set -euo pipefail

usage() {
    cat <<'EOF'
Usage: run_jit_study.sh --prefix NAME --benchmark NAME --input PATH [--iterations N]

  --prefix NAME     function name prefix, e.g. sebs-110-dynamic-html
                    (functions NAME-pypy-jit and NAME-pypy-nojit in NAME/stack.yaml)
  --benchmark NAME  SeBS benchmark identifier, e.g. 110.dynamic-html
  --input PATH      input.json for the function (e.g. made by run_benchmark.sh)
  --iterations N    calls per pass (default: $JIT_ITERATIONS or 5000, as in local-benchmarks)
EOF
}

PREFIX=""
BENCHMARK=""
INPUT=""
ITERATIONS="${JIT_ITERATIONS:-5000}"
while (($#)); do
    case "$1" in
        --prefix)     PREFIX="${2:?}"; shift 2 ;;
        --benchmark)  BENCHMARK="${2:?}"; shift 2 ;;
        --input)      INPUT="${2:?}"; shift 2 ;;
        --iterations) ITERATIONS="${2:?}"; shift 2 ;;
        -h|--help)    usage; exit 0 ;;
        *) printf 'ERROR: unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
done
if [[ -z "$PREFIX" || -z "$BENCHMARK" || -z "$INPUT" ]]; then
    usage >&2
    exit 2
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"
set -a
source "$SCRIPT_DIR/.env"
set +a
: "${SEBS_DIR:?Set SEBS_DIR in .env}"
: "${GATEWAY_URL:?Set GATEWAY_URL in .env}"
LOCAL_BENCHMARKS_DIR="${LOCAL_BENCHMARKS_DIR:-$SCRIPT_DIR/../local-benchmarks}"
PLOTTING="$LOCAL_BENCHMARKS_DIR/plotting.py"
STACK_FILE="$SCRIPT_DIR/$PREFIX/stack.yaml"

for f in "$STACK_FILE" "$INPUT" "$PLOTTING"; do
    if [[ ! -f "$f" ]]; then
        printf 'ERROR: file not found: %s\n' "$f" >&2
        exit 1
    fi
done
if [[ "${VIRTUAL_ENV:-}" != "$SEBS_DIR/python-venv" ]]; then
    source "$SEBS_DIR/python-venv/bin/activate"
fi

OUT_DIR="$SCRIPT_DIR/input-output/jit-${PREFIX#sebs-}"
RAW_DIR="$OUT_DIR/raw"
rm -rf "$OUT_DIR"
mkdir -p "$RAW_DIR"

# Restore the uninstrumented deployments however the script ends.
restore() {
    echo "===== Redeploying ${PREFIX}-pypy-jit/-nojit without JIT instrumentation ====="
    faas-cli deploy -f "$STACK_FILE" --gateway "$GATEWAY_URL" --filter "${PREFIX}-pypy-*" || true
}
trap restore EXIT

run_pass() {
    local label="$1" function="$2"
    shift 2
    local -a extra=("$@")
    local results="$RAW_DIR/$label.jsonl"
    rm -f "$results"
    python3 run.py --gateway "$GATEWAY_URL" --function "$function" --benchmark "$BENCHMARK" \
        --stack "$STACK_FILE" --input "$INPUT" --mode jit -n "$ITERATIONS" --out "$results" "${extra[@]}"
}

echo "===== JIT pass 1/3: JIT on, light hooks (timings) ====="
run_pass pypy-jit "${PREFIX}-pypy-jit" --deploy-env SEBS_JIT_TRACE=light

echo "===== JIT pass 2/3: JIT off (baseline) ====="
run_pass pypy-nojit "${PREFIX}-pypy-nojit" --deploy-env SEBS_JIT_TRACE=light
# The baseline is only valid if the function really ran with "--jit off" (it did not when
# both functions shared one image tag: the last build's flags won for both).
if grep -q '"jit_enabled": true' "$RAW_DIR/pypy-nojit.jsonl"; then
    printf 'ERROR: %s-pypy-nojit reports jit_enabled=true: its image was not built with "--jit off".\n' \
        "$PREFIX" >&2
    printf 'Check that it has its own image tag in %s and rebuild it.\n' "$STACK_FILE" >&2
    exit 1
fi

echo "===== JIT pass 3/3: JIT on, detailed (operations hook + PYPYLOG) ====="
# sebs-iter: iteration markers; jit-log-noopt/opt: traces before/after optimisation;
# jit-backend-counts: makes PyPy count loop/bridge entries. That section is only written
# at process exit (as is jit-summary), so the function rebuilds it from those counters
# (loop_run_times) when it is asked for the dump.
# SEBS_JIT_LOG repeats the log path: PyPy removes PYPYLOG from the environment.
run_pass pypy-detailed "${PREFIX}-pypy-jit" \
    --deploy-env SEBS_JIT_TRACE=detailed \
    --deploy-env "PYPYLOG=sebs-iter,jit-log-noopt,jit-log-opt,jit-backend-counts:/tmp/jit.log" \
    --deploy-env SEBS_JIT_LOG=/tmp/jit.log \
    --jit-dump "$RAW_DIR/pypy-detailed.dump.json"

for label in pypy-jit pypy-nojit pypy-detailed; do
    dump_args=()
    [[ -f "$RAW_DIR/$label.dump.json" ]] && dump_args=(--dump "$RAW_DIR/$label.dump.json")
    python3 jit_export.py "$RAW_DIR/$label.jsonl" "${dump_args[@]}" \
        --runtime-label "$label" --outdir "$OUT_DIR/$label"
done

echo "===== Generating PyPy JIT plots (local-benchmarks/plotting.py) ====="
python3 "$PLOTTING" \
    --jit "$OUT_DIR/pypy-jit" \
    --nojit "$OUT_DIR/pypy-nojit" \
    --detailed "$OUT_DIR/pypy-detailed" \
    --output "$OUT_DIR/plots"

echo "===== JIT study complete: $OUT_DIR ====="
