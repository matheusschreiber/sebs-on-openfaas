#!/bin/bash
# PyPy JIT study of one benchmark on OpenFaaS (see helpers/jit_study.sh for the passes).
# Run verify.sh for the benchmark first: it deploys the functions and writes
# benchmarks/sebs-<id>/input.json and env.log.
#
# Results: benchmarks/sebs-<id>/outputs/ (raw/, run-N/, pypy-detailed/, plots/, env.log, input.json).
# That folder is emptied at the start of every run: copy it elsewhere to keep a run.
# local.sh runs the same study with the functions in local PyPy processes.
#
# Usage: bash run.sh dynamic-html   (see --help)
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers/common.sh"
source "$SCRIPT_DIR/helpers/jit_study.sh"

usage() {
    cat <<USAGE
Usage: $0 [options] <benchmark>

Options:
$STUDY_USAGE
$COMMON_USAGE
  -h, --help               show this help

Benchmarks: $(benchmark_names)
USAGE
}

positional=()
while (($#)); do
    common_option "$@"
    if ((SHIFT_BY)); then shift "$SHIFT_BY"; continue; fi
    study_option "$@"
    if ((SHIFT_BY)); then shift "$SHIFT_BY"; continue; fi
    case "$1" in
        -h|--help) usage; exit 0 ;;
        -*)        printf 'ERROR: unknown option %s\n' "$1" >&2; usage >&2; exit 2 ;;
        *)         positional+=("$1"); shift ;;
    esac
done
if ((${#positional[@]} != 1)); then
    usage >&2
    exit 2
fi

cd "$SCRIPT_DIR"
benchmark_info "${positional[0]}"
load_env
study_settings
if [[ ! -f "$INPUT_FILE" ]]; then
    printf 'ERROR: %s not found: run  bash verify.sh %s  first.\n' "${INPUT_FILE#"$SCRIPT_DIR"/}" "${positional[0]}" >&2
    exit 1
fi

source "$SCRIPT_DIR/helpers/progress.sh"
start_logging jit-study
print_target

study_prepare_outputs
# Keep the environment verify.sh recorded with the results.
if [[ -f "$ENV_LOG" ]]; then
    cp "$ENV_LOG" "$OUT_DIR/env.log"
else
    echo "WARNING: no ${ENV_LOG#"$SCRIPT_DIR"/}; run verify.sh to record the environment."
fi
run_jit_study 1 "$STUDY_STAGES"
