#!/bin/bash
# Prepares and checks one benchmark, so that run.sh can do the JIT study:
#
#   1. storage    object/NoSQL benchmarks only: reuse the running SeBS storage (or start it)
#                 and write its address and credentials into the benchmark's stack.yaml
#   2. deploy     build and deploy <prefix>-pypy-jit and -pypy-nojit (faas-cli up);
#                 with --skip-build, only check that both are deployed
#   3. input      benchmarks/sebs-<id>/input.json, from the benchmark's own input.py (make_input.py)
#   4. validate   3 calls to each function, the first output checked with the benchmark's
#                 validate_output()
#   5. env.log    benchmarks/sebs-<id>/env.log: client, faasd machine, images, versions
#
# Usage: bash verify.sh dynamic-html   (see --help)
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/helpers/common.sh"

usage() {
    cat <<EOF
Usage: $0 [options] <benchmark>

Options:
  --skip-build             do not build/deploy; only check that both functions are deployed
$COMMON_USAGE
  -h, --help               show this help

Benchmarks: $(benchmark_names)
EOF
}

SKIP_BUILD=0
positional=()
while (($#)); do
    common_option "$@"
    if ((SHIFT_BY)); then shift "$SHIFT_BY"; continue; fi
    case "$1" in
        --skip-build) SKIP_BUILD=1; shift ;;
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
load_env
source "$SCRIPT_DIR/helpers/progress.sh"
start_logging verify
print_target

if ! command -v faas-cli >/dev/null 2>&1; then
    printf 'ERROR: faas-cli is not installed or not on PATH.\n' >&2
    exit 127
fi
source "$SCRIPT_DIR/helpers/prepare.sh"
STEPS=5

stage 1 "$STEPS" "Storage ($BENCH_STORAGE)"
prepare_storage

if ((SKIP_BUILD)); then
    stage 2 "$STEPS" "Checking that ${PREFIX}-pypy-jit/-nojit are deployed"
    for f in "${FUNCTIONS[@]}"; do
        if ! faas-cli describe "$f" --gateway "$GATEWAY_URL"; then
            printf 'ERROR: %s is not deployed on %s; run without --skip-build.\n' "$f" "$GATEWAY_URL" >&2
            exit 1
        fi
    done
else
    stage 2 "$STEPS" "Building and deploying ${PREFIX}-pypy-jit/-nojit (faas-cli up)"
    stage_build_context
    faas-cli up -f "$STAGED_STACK" --gateway "$GATEWAY_URL"
fi

stage 3 "$STEPS" "Creating the input (${INPUT_FILE#"$SCRIPT_DIR"/})"
create_input

stage 4 "$STEPS" "Validating the output (3 calls to each function)"
validate_functions

# ================================================================ 5. environment

stage 5 "$STEPS" "Recording the environment (${ENV_LOG#"$SCRIPT_DIR"/})"
# Nothing here may stop the script: each probe reports its own failure.
{
    echo "== date (UTC)"; date -u
    echo "== benchmark"; echo "$BENCH_NAME ($BENCH_DIR), $STORAGE_DESCRIPTION"
    echo "== gateway"; echo "$GATEWAY_URL"
    echo "== faas-cli"; faas-cli version --gateway "$GATEWAY_URL" 2>&1 || echo "WARN: faas-cli version failed"
    echo "== client machine (this one)"
    uname -a; nproc; free -h 2>/dev/null || true
    echo "== faasd machine"
    if [[ -n "${SSH_TARGET:-}" ]]; then
        # shellcheck disable=SC2086  # VM_SSH holds several ssh arguments
        ssh -o BatchMode=yes -o ConnectTimeout=10 $VM_SSH \
            'uname -a; nproc; free -h; lscpu | head -15; faasd version 2>/dev/null || sudo -n faasd version 2>/dev/null || echo "(faasd version needs sudo)"' 2>&1 \
            || echo "WARN: could not reach the faasd machine over SSH ($SSH_TARGET)"
    else
        echo "(no SSH target set)"
    fi
    echo "== functions (from ${STACK_FILE#"$SCRIPT_DIR"/})"
    grep -E '^[[:space:]]*(lang|image|BASE_IMAGE|PYTHON_BIN|PYTHON_FLAGS|memory):' "$STACK_FILE" | sed 's/^[[:space:]]*/  /'
    echo "== python in the function images"
    for image in $(sed -nE 's/^[[:space:]]*image:[[:space:]]*"?([^"[:space:]]+).*/\1/p' "$STACK_FILE"); do
        printf '%s: ' "$image"
        if command -v docker >/dev/null 2>&1 && docker image inspect "$image" >/dev/null 2>&1; then
            docker run --rm "$image" python3 -VV 2>&1 | tr '\n' ' '; echo
        else
            echo "(image not available locally)"
        fi
    done
    echo "== SeBS commit"; git -C "$SEBS_DIR" rev-parse HEAD 2>&1 || true
    echo "== sebs-on-openfaas commit"; git -C "$SCRIPT_DIR" rev-parse HEAD 2>&1 || true
} > "$ENV_LOG"
cat "$ENV_LOG"

echo "===== $BENCH_NAME verified: run  bash run.sh ${positional[0]}  ====="
if [[ -n "${SEBS_PROGRESS_FD:-}" ]]; then
    printf '\n%s verified. Next: bash run.sh %s\n' "$BENCH_NAME" "${positional[0]}" >&"$SEBS_PROGRESS_FD"
fi
