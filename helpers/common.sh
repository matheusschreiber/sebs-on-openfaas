#!/bin/bash
# Sourced by run.sh, local.sh and helpers/verify.sh (after setting SCRIPT_DIR to the repository root):
# the benchmark table, the options both scripts share, and the .env loading.

# ---------------------------------------------------------------- benchmarks

# name on the command line -> "id|SeBS identifier|path under serverless-benchmarks/benchmarks|storage"
# storage: none, object or nosql. The OpenFaaS stack is benchmarks/sebs-<id>/stack.yaml.
declare -A BENCHMARKS=(
    [sleep]="010-sleep|010.sleep|000.microbenchmarks/010.sleep|none"
    [jit-kernel]="090-jit-kernel|090.jit-kernel|000.microbenchmarks/090.jit-kernel|object"
    [dynamic-html]="110-dynamic-html|110.dynamic-html|100.webapps/110.dynamic-html|none"
    [uploader]="120-uploader|120.uploader|100.webapps/120.uploader|object"
    [crud-api]="130-crud-api|130.crud-api|100.webapps/130.crud-api|nosql"
    [thumbnailer]="210-thumbnailer|210.thumbnailer|200.multimedia/210.thumbnailer|object"
    [video-processing]="220-video-processing|220.video-processing|200.multimedia/220.video-processing|object"
    [compression]="311-compression|311.compression|300.utilities/311.compression|object"
    [image-recognition]="411-image-recognition|411.image-recognition|400.inference/411.image-recognition|object"
    [graph-pagerank]="501-graph-pagerank|501.graph-pagerank|500.scientific/501.graph-pagerank|none"
    [graph-mst]="502-graph-mst|502.graph-mst|500.scientific/502.graph-mst|none"
    [graph-bfs]="503-graph-bfs|503.graph-bfs|500.scientific/503.graph-bfs|none"
    [dna-visualisation]="504-dna-visualisation|504.dna-visualisation|500.scientific/504.dna-visualisation|object"
)

benchmark_names() {
    printf '%s\n' "${!BENCHMARKS[@]}" | sort | tr '\n' ' '
}

# benchmark_info NAME: sets BENCH_ID, BENCH_NAME, BENCH_DIR, BENCH_STORAGE, PREFIX (function
# name prefix) and the paths in the benchmark's folder, benchmarks/sebs-<id>/:
#   STACK_FILE  stack.yaml     INPUT_FILE  input.json (verify.sh)    ENV_LOG  env.log (verify.sh)
#   OUT_DIR     outputs/ (run.sh)          LOG_DIR     logs/ (script output, see progress.sh)
benchmark_info() {
    local entry="${BENCHMARKS[$1]:-}"
    if [[ -z "$entry" ]]; then
        printf 'ERROR: unknown benchmark "%s". Known: %s\n' "$1" "$(benchmark_names)" >&2
        exit 1
    fi
    IFS='|' read -r BENCH_ID BENCH_NAME BENCH_DIR BENCH_STORAGE <<< "$entry"
    PREFIX="sebs-${BENCH_ID}"
    BENCH_FOLDER="$SCRIPT_DIR/benchmarks/${PREFIX}"
    STACK_FILE="$BENCH_FOLDER/stack.yaml"
    INPUT_FILE="$BENCH_FOLDER/input.json"
    ENV_LOG="$BENCH_FOLDER/env.log"
    OUT_DIR="$BENCH_FOLDER/outputs"
    LOG_DIR="$BENCH_FOLDER/logs"
    if [[ ! -f "$STACK_FILE" ]]; then
        printf 'ERROR: OpenFaaS stack file not found: %s\n' "$STACK_FILE" >&2
        exit 1
    fi
}

# ---------------------------------------------------------------- shared options

COMMON_USAGE='  --gateway URL            OpenFaaS gateway, e.g. http://host:8080 (default: GATEWAY_URL in .env)
  --ssh-target USER@HOST   SSH login on the faasd machine (default: SSH_TARGET in .env)
  --ssh-port PORT          SSH port (default: SSH_PORT in .env)
  --ssh-key FILE           SSH private key (default: SSH_KEY_FILE in .env)'

CLI_GATEWAY_URL=""
CLI_SSH_TARGET=""
CLI_SSH_PORT=""
CLI_SSH_KEY_FILE=""

# need_value OPTION ARGC VALUE: fail unless OPTION was given a non-empty value.
need_value() {
    if [[ "$2" -lt 2 || -z "$3" ]]; then
        printf 'ERROR: %s needs a value\n' "$1" >&2
        exit 2
    fi
}

# common_option "$@": if $1 is a shared option, store it and set SHIFT_BY to the number of
# arguments it used; otherwise SHIFT_BY=0. Every option also accepts --option=value.
common_option() {
    SHIFT_BY=0
    case "$1" in
        -g|--gateway)   need_value "$1" $# "${2:-}"; CLI_GATEWAY_URL="$2"; SHIFT_BY=2 ;;
        --gateway=*)    CLI_GATEWAY_URL="${1#*=}"; SHIFT_BY=1 ;;
        --ssh-target)   need_value "$1" $# "${2:-}"; CLI_SSH_TARGET="$2"; SHIFT_BY=2 ;;
        --ssh-target=*) CLI_SSH_TARGET="${1#*=}"; SHIFT_BY=1 ;;
        --ssh-port)     need_value "$1" $# "${2:-}"; CLI_SSH_PORT="$2"; SHIFT_BY=2 ;;
        --ssh-port=*)   CLI_SSH_PORT="${1#*=}"; SHIFT_BY=1 ;;
        --ssh-key)      need_value "$1" $# "${2:-}"; CLI_SSH_KEY_FILE="$2"; SHIFT_BY=2 ;;
        --ssh-key=*)    CLI_SSH_KEY_FILE="${1#*=}"; SHIFT_BY=1 ;;
    esac
}

# ---------------------------------------------------------------- environment

# load_env [local]: read .env, let the command-line options win over it, check the result,
# and activate the SeBS Python environment. Sets VM_SSH ("-p PORT -i KEY USER@HOST", for
# run.py --vm-ssh) when an SSH target is known. With "local" (local.sh), the gateway and SSH
# settings are not used.
load_env() {
    local env_file="$SCRIPT_DIR/.env"
    if [[ ! -f "$env_file" ]]; then
        printf 'ERROR: %s is missing. Copy .env.example to .env and configure it.\n' "$env_file" >&2
        exit 1
    fi
    local shell_sebs_dir="${SEBS_DIR:-}"
    set -a
    source "$env_file"
    set +a
    [[ -n "$shell_sebs_dir" ]] && SEBS_DIR="$shell_sebs_dir"   # SEBS_DIR from the shell wins
    SEBS_DIR="${SEBS_DIR:-$SCRIPT_DIR/../serverless-benchmarks}"
    if [[ "${1:-}" == local ]]; then
        VM_SSH=""
    else
        load_target
    fi
    export SEBS_DIR

    if [[ ! -d "$SEBS_DIR/benchmarks" ]]; then
        printf 'ERROR: SeBS repository not found at SEBS_DIR=%s\n' "$SEBS_DIR" >&2
        exit 1
    fi
    if [[ "${VIRTUAL_ENV:-}" != "$SEBS_DIR/python-venv" ]]; then
        source "$SEBS_DIR/python-venv/bin/activate"
    fi
}

# load_target: the gateway and SSH settings (part of load_env).
load_target() {
    [[ -n "$CLI_GATEWAY_URL" ]] && GATEWAY_URL="$CLI_GATEWAY_URL"
    [[ -n "$CLI_SSH_TARGET" ]] && SSH_TARGET="$CLI_SSH_TARGET"
    [[ -n "$CLI_SSH_PORT" ]] && SSH_PORT="$CLI_SSH_PORT"
    [[ -n "$CLI_SSH_KEY_FILE" ]] && SSH_KEY_FILE="$CLI_SSH_KEY_FILE"

    if [[ -z "${GATEWAY_URL:-}" ]]; then
        printf 'ERROR: no gateway: pass --gateway URL or set GATEWAY_URL in .env\n' >&2
        exit 1
    fi
    # A bare host or host:port means plain HTTP (faasd serves no HTTPS).
    [[ "$GATEWAY_URL" != *://* ]] && GATEWAY_URL="http://$GATEWAY_URL"
    GATEWAY_URL="${GATEWAY_URL%/}"
    SSH_PORT="${SSH_PORT:-22}"
    if [[ ! "$SSH_PORT" =~ ^[0-9]+$ ]]; then
        printf 'ERROR: the SSH port must be a number, got "%s"\n' "$SSH_PORT" >&2
        exit 2
    fi
    if [[ -n "${SSH_KEY_FILE:-}" ]]; then
        SSH_KEY_FILE="${SSH_KEY_FILE/#\~/$HOME}"
        if [[ ! -f "$SSH_KEY_FILE" ]]; then
            printf 'ERROR: SSH key file not found: %s\n' "$SSH_KEY_FILE" >&2
            exit 1
        fi
    fi
    VM_SSH=""
    if [[ -n "${SSH_TARGET:-}" ]]; then
        printf -v VM_SSH -- '-p %q' "$SSH_PORT"
        [[ -n "${SSH_KEY_FILE:-}" ]] && printf -v VM_SSH -- '%s -i %q' "$VM_SSH" "$SSH_KEY_FILE"
        printf -v VM_SSH -- '%s %q' "$VM_SSH" "$SSH_TARGET"
    fi
    export GATEWAY_URL SSH_TARGET SSH_PORT SSH_KEY_FILE
}

# print_target: one line with the machine the script talks to (log and terminal).
print_target() {
    local line
    printf -v line 'Benchmark: %s | gateway: %s | SSH: %s port %s key %s' "$BENCH_NAME" "$GATEWAY_URL" \
        "${SSH_TARGET:-<unset>}" "$SSH_PORT" "${SSH_KEY_FILE:-<unset>}"
    printf '%s\n' "$line"
    [[ -n "${SEBS_PROGRESS_FD:-}" ]] && printf '%s\n' "$line" >&"$SEBS_PROGRESS_FD"
    return 0
}
