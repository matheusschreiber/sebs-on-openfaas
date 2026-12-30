#!/bin/bash
# Makes one benchmark ready for the JIT study, doing only what is needed. run.sh and local.sh
# call it first; it can also be run alone.
#
#   1. storage    object/NoSQL benchmarks only: reuse the running SeBS storage, or start it,
#                 and write its address and credentials into the benchmark's stack.yaml
#   2. functions  faasd: build and deploy <prefix>-pypy-jit/-nojit (faas-cli up) only if the
#                 staged code, the stack (with the storage settings) or the gateway changed
#                 since the last deploy, or a function is not deployed (--rebuild: always;
#                 --skip-build: never, only check that both are deployed)
#                 --local: the staged code and the PyPy venv for local.sh
#   3. input      benchmarks/sebs-<id>/input.json from the benchmark's input.py, if missing or
#                 if the storage was just started (--new-input: always)
#   4. validate   3 calls to each function, the first output checked with the benchmark's
#                 validate_output() (--local: through a temporary local gateway)
#   5. env.log    benchmarks/sebs-<id>/env.log (--local: env-local.log)
#
# Usage: bash helpers/verify.sh [--local] dynamic-html   (see --help)
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"   # the repository root
source "$SCRIPT_DIR/helpers/common.sh"

usage() {
    cat <<USAGE
Usage: $0 [options] <benchmark>

Options:
  --rebuild                build and deploy even if nothing changed
  --skip-build             never build/deploy; only check that both functions are deployed
  --new-input              create the input again even if it exists
  --local                  prepare for local.sh (no faasd): PyPy venv instead of the images
  --pypy PATH              with --local: PyPy interpreter (default: \$PYPY, else pypy3)
$COMMON_USAGE
  -h, --help               show this help

Benchmarks: $(benchmark_names)
USAGE
}

BUILD=auto
NEW_INPUT=0
LOCAL=0
PYPY_BIN="${PYPY:-pypy3}"
positional=()
while (($#)); do
    common_option "$@"
    if ((SHIFT_BY)); then shift "$SHIFT_BY"; continue; fi
    case "$1" in
        --rebuild)    BUILD=always; shift ;;
        --skip-build) BUILD=never; shift ;;
        --new-input)  NEW_INPUT=1; shift ;;
        --local)      LOCAL=1; shift ;;
        --pypy)       need_value "$1" $# "${2:-}"; PYPY_BIN="$2"; shift 2 ;;
        --pypy=*)     PYPY_BIN="${1#*=}"; shift ;;
        -h|--help)    usage; exit 0 ;;
        -*)           printf 'ERROR: unknown option %s\n' "$1" >&2; usage >&2; exit 2 ;;
        *)            positional+=("$1"); shift ;;
    esac
done
if ((${#positional[@]} != 1)); then
    usage >&2
    exit 2
fi

cd "$SCRIPT_DIR"   # faas-cli resolves ./template and the handler paths from here
benchmark_info "${positional[0]}"
if ((LOCAL)); then load_env local; else load_env; fi
source "$SCRIPT_DIR/helpers/prepare.sh"
source "$SCRIPT_DIR/helpers/progress.sh"
start_logging verify          # (inside run.sh/local.sh: their log)
STEPS=5

if ((LOCAL)); then
    local_pypy_init
    printf 'Preparing %s for local.sh: %s\n' "$BENCH_NAME" "$("$PYPY_PATH" -VV 2>&1 | tr '\n' ' ')"
else
    print_target
    if ! command -v faas-cli >/dev/null 2>&1; then
        printf 'ERROR: faas-cli is not installed or not on PATH.\n' >&2
        exit 127
    fi
fi

stage 1 "$STEPS" "Storage ($BENCH_STORAGE)"
prepare_storage

if ((LOCAL)); then
    stage 2 "$STEPS" "Staging the code and the PyPy environment"
    local_pypy_env
else
    stage 2 "$STEPS" "Functions ${PREFIX}-pypy-jit/-nojit on $GATEWAY_URL"
    deployed=1
    for f in "${FUNCTIONS[@]}"; do
        if ! faas-cli describe "$f" --gateway "$GATEWAY_URL" >/dev/null 2>&1; then
            echo "$f is not deployed on $GATEWAY_URL."
            deployed=0
        fi
    done
    if [[ "$BUILD" == never ]]; then
        if ((!deployed)); then
            printf 'ERROR: the functions are not deployed and --skip-build was given.\n' >&2
            exit 1
        fi
        echo "Both functions are deployed (--skip-build: not checking for changes)."
    else
        stage_build_context
        key="$(deploy_key)"
        key_file="$BENCH_FOLDER/.deploy-key"
        if [[ "$BUILD" == auto && $deployed == 1 && "$(cat "$key_file" 2>/dev/null)" == "$key" ]]; then
            echo "Deployed functions are up to date (same code, stack and gateway as the last deploy)."
        else
            echo "Building and deploying (faas-cli up)..."
            rm -f "$key_file"
            faas-cli up -f "$STAGED_STACK" --gateway "$GATEWAY_URL"
            printf '%s\n' "$key" > "$key_file"
        fi
    fi
fi

stage 3 "$STEPS" "Input (${INPUT_FILE#"$SCRIPT_DIR"/})"
ensure_input

stage 4 "$STEPS" "Validating the output (3 calls to each function)"
if ((LOCAL)); then
    trap 'status=$?; stop_local_gateway; finish_logging "$status"' EXIT
    start_local_gateway
    validate_functions
    stop_local_gateway
else
    validate_functions
fi

if ((LOCAL)); then
    stage 5 "$STEPS" "Recording the environment (benchmarks/${PREFIX}/env-local.log)"
    write_env_log "$BENCH_FOLDER/env-local.log" local
else
    stage 5 "$STEPS" "Recording the environment (${ENV_LOG#"$SCRIPT_DIR"/})"
    write_env_log "$ENV_LOG"
fi
echo "===== $BENCH_NAME is ready ====="
