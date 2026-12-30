#!/bin/bash
# PyPy JIT study of one benchmark on OpenFaaS (faasd).
#   1. helpers/verify.sh: starts the storage, builds and deploys the functions and creates
#      the input, each only when needed, then validates the output and records env.log
#   2. the study (helpers/jit_study.sh)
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
  --rebuild                build and deploy the functions even if nothing changed
  --skip-build             never build/deploy; only check that both functions are deployed
  --new-input              create the input again even if it exists
$COMMON_USAGE
  -h, --help               show this help

Benchmarks: $(benchmark_names)
USAGE
}

VERIFY_FLAGS=()
positional=()
while (($#)); do
    common_option "$@"
    if ((SHIFT_BY)); then shift "$SHIFT_BY"; continue; fi
    study_option "$@"
    if ((SHIFT_BY)); then shift "$SHIFT_BY"; continue; fi
    case "$1" in
        --rebuild|--skip-build|--new-input) VERIFY_FLAGS+=("$1"); shift ;;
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
source "$SCRIPT_DIR/helpers/progress.sh"
start_logging jit-study
print_target
TOTAL=$((1 + STUDY_STAGES))

stage 1 "$TOTAL" "Preparing the benchmark (helpers/verify.sh)"
VERIFY_ARGS=("${VERIFY_FLAGS[@]}")
if [[ -n "$CLI_GATEWAY_URL" ]]; then VERIFY_ARGS+=(--gateway "$CLI_GATEWAY_URL"); fi
if [[ -n "$CLI_SSH_TARGET" ]]; then VERIFY_ARGS+=(--ssh-target "$CLI_SSH_TARGET"); fi
if [[ -n "$CLI_SSH_PORT" ]]; then VERIFY_ARGS+=(--ssh-port "$CLI_SSH_PORT"); fi
if [[ -n "$CLI_SSH_KEY_FILE" ]]; then VERIFY_ARGS+=(--ssh-key "$CLI_SSH_KEY_FILE"); fi
SEBS_STAGE_PREFIX="$STAGE_CONTEXT" bash "$SCRIPT_DIR/helpers/verify.sh" "${VERIFY_ARGS[@]}" "${positional[0]}"

study_prepare_outputs
cp "$ENV_LOG" "$OUT_DIR/env.log"
run_jit_study 2 "$TOTAL"
