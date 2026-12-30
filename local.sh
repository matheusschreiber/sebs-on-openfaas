#!/bin/bash
# The JIT study of run.sh with the functions on this machine: no faasd, VM or SSH.
# Each function is a local PyPy process serving the same staged code over HTTP, behind a
# local gateway (helpers/local_faas.py); every pass starts a new process, as run.sh starts a
# new container. -pypy-nojit runs with "pypy --jit off".
#   1. helpers/verify.sh --local: starts the storage and creates the input when needed, stages
#      the code, makes the PyPy venv with the benchmark's requirements (.local-venv/<prefix>,
#      reused while nothing changes), validates the output and records env-local.log
#   2. the study (helpers/jit_study.sh), exactly as in run.sh
#
# Results: benchmarks/sebs-<id>/outputs-local/, same layout as outputs/ (env.log describes this
# machine). That folder is emptied at the start of every run.
#
# Usage: bash local.sh dynamic-html   (see --help)
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers/common.sh"
source "$SCRIPT_DIR/helpers/jit_study.sh"

usage() {
    cat <<USAGE
Usage: $0 [options] <benchmark>

Options:
$STUDY_USAGE
  --new-input              create the input again even if it exists
  --pypy PATH              PyPy interpreter for the functions (default: \$PYPY, else pypy3)
  -h, --help               show this help

Benchmarks: $(benchmark_names)
USAGE
}

PYPY_BIN="${PYPY:-pypy3}"
VERIFY_FLAGS=()
positional=()
while (($#)); do
    study_option "$@"
    if ((SHIFT_BY)); then shift "$SHIFT_BY"; continue; fi
    case "$1" in
        --new-input) VERIFY_FLAGS+=("$1"); shift ;;
        --pypy)      need_value "$1" $# "${2:-}"; PYPY_BIN="$2"; shift 2 ;;
        --pypy=*)    PYPY_BIN="${1#*=}"; shift ;;
        -h|--help)   usage; exit 0 ;;
        -*)          printf 'ERROR: unknown option %s\n' "$1" >&2; usage >&2; exit 2 ;;
        *)           positional+=("$1"); shift ;;
    esac
done
if ((${#positional[@]} != 1)); then
    usage >&2
    exit 2
fi

cd "$SCRIPT_DIR"
benchmark_info "${positional[0]}"
load_env local
study_settings
OUT_DIR="$BENCH_FOLDER/outputs-local"
source "$SCRIPT_DIR/helpers/prepare.sh"
source "$SCRIPT_DIR/helpers/progress.sh"
start_logging local
local_pypy_init
line="Benchmark: $BENCH_NAME | local functions: $("$PYPY_PATH" -VV 2>&1 | tr '\n' ' ')"
printf '%s\n' "$line"
if [[ -n "${SEBS_PROGRESS_FD:-}" ]]; then printf '%s\n' "$line" >&"$SEBS_PROGRESS_FD"; fi
TOTAL=$((1 + STUDY_STAGES))

stage 1 "$TOTAL" "Preparing the benchmark (helpers/verify.sh --local)"
SEBS_STAGE_PREFIX="$STAGE_CONTEXT" bash "$SCRIPT_DIR/helpers/verify.sh" --local --pypy "$PYPY_PATH" \
    "${VERIFY_FLAGS[@]}" "${positional[0]}"

study_cleanup() { stop_local_gateway; }
trap 'status=$?; study_cleanup; finish_logging "$status"' EXIT
start_local_gateway
study_prepare_outputs
cp "$BENCH_FOLDER/env-local.log" "$OUT_DIR/env.log"
run_jit_study 2 "$TOTAL"
