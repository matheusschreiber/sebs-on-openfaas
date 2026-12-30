#!/bin/bash
# The JIT study of run.sh with the functions on this machine: no faasd, VM or SSH.
# Each function is a local PyPy process serving the same staged code over HTTP, behind a
# local gateway (helpers/local_faas.py); every pass starts a new process, as run.sh starts a
# new container. -pypy-nojit runs with "pypy --jit off".
#
#   1. storage      object/NoSQL benchmarks only, as in verify.sh
#   2. code         .staging/local/<prefix>, and a PyPy venv with the benchmark's requirements
#                   (.local-venv/<prefix>, reused while the requirements do not change)
#   3. input        benchmarks/sebs-<id>/input.json, as in verify.sh
#   4. validation   3 calls to each function, first output checked with validate_output()
#   5...            the JIT study (helpers/jit_study.sh), exactly as in run.sh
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
  --pypy PATH              PyPy interpreter for the functions (default: \$PYPY, else pypy3)
  -h, --help               show this help

Benchmarks: $(benchmark_names)
USAGE
}

PYPY_BIN="${PYPY:-pypy3}"
positional=()
while (($#)); do
    study_option "$@"
    if ((SHIFT_BY)); then shift "$SHIFT_BY"; continue; fi
    case "$1" in
        --pypy)    need_value "$1" $# "${2:-}"; PYPY_BIN="$2"; shift 2 ;;
        --pypy=*)  PYPY_BIN="${1#*=}"; shift ;;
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
load_env local
study_settings
if ! PYPY_PATH="$(command -v "$PYPY_BIN")"; then
    printf 'ERROR: PyPy not found (%s): install it or pass --pypy PATH.\n' "$PYPY_BIN" >&2
    exit 1
fi
OUT_DIR="$BENCH_FOLDER/outputs-local"
source "$SCRIPT_DIR/helpers/prepare.sh"
source "$SCRIPT_DIR/helpers/progress.sh"
start_logging local

PYPY_VERSION="$("$PYPY_PATH" -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
line="Benchmark: $BENCH_NAME | local functions: $("$PYPY_PATH" -VV 2>&1 | tr '\n' ' ')"
printf '%s\n' "$line"
if [[ -n "${SEBS_PROGRESS_FD:-}" ]]; then printf '%s\n' "$line" >&"$SEBS_PROGRESS_FD"; fi
if [[ "$PYPY_VERSION" != "$(stack_python_version)" ]]; then
    echo "NOTE: local PyPy implements Python $PYPY_VERSION, the images Python $(stack_python_version)."
fi
TOTAL=$((4 + STUDY_STAGES))

# ================================================================ 1. storage

stage 1 "$TOTAL" "Storage ($BENCH_STORAGE)"
prepare_storage

# ================================================================ 2. code + PyPy environment

stage 2 "$TOTAL" "Staging the code and the PyPy environment"
STAGE_ROOT="$SCRIPT_DIR/.staging/local" STAGE_PY_VERSION="$PYPY_VERSION" stage_build_context
VENV="$SCRIPT_DIR/.local-venv/$PREFIX"
VENV_KEY="$("$PYPY_PATH" -VV 2>&1 | cat - "$STAGED_DIR/requirements.txt" | sha256sum | cut -d' ' -f1)"
if [[ ! -x "$VENV/bin/python" || "$(cat "$VENV/.sebs-key" 2>/dev/null)" != "$VENV_KEY" ]]; then
    echo "Creating $VENV"
    rm -rf "$VENV"
    "$PYPY_PATH" -m venv "$VENV"
    if grep -q '[^[:space:]]' "$STAGED_DIR/requirements.txt"; then
        "$VENV/bin/python" -m pip install --disable-pip-version-check -r "$STAGED_DIR/requirements.txt"
    fi
    printf '%s\n' "$VENV_KEY" > "$VENV/.sebs-key"
else
    echo "Reusing $VENV (same PyPy and requirements)"
fi

# The local gateway, and the faas-cli stand-in helpers/run.py and jit_study.sh call.
export SEBS_LOCAL_STATE="$SCRIPT_DIR/.staging/local/state-$PREFIX"
rm -rf "$SEBS_LOCAL_STATE"
mkdir -p "$SEBS_LOCAL_STATE"
export SEBS_FAAS_CLI="python3 $SCRIPT_DIR/helpers/local_faas.py cli"
PORT="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
GATEWAY_URL="http://127.0.0.1:$PORT"
VM_SSH=""
python3 helpers/local_faas.py gateway --port "$PORT" --state "$SEBS_LOCAL_STATE" \
    --staging "$SCRIPT_DIR/.staging/local" --python "$VENV/bin/python" --stack "$STACK_FILE" &
GATEWAY_PID=$!
study_cleanup() {
    kill "$GATEWAY_PID" 2>/dev/null || true
    wait "$GATEWAY_PID" 2>/dev/null || true
}
trap 'status=$?; study_cleanup; finish_logging "$status"' EXIT
for _ in $(seq 100); do
    if (exec 9<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then break; fi
    sleep 0.1
done
echo "Local gateway: $GATEWAY_URL (function output in ${SEBS_LOCAL_STATE#"$SCRIPT_DIR"/}/<function>.log)"

# ================================================================ 3. input

stage 3 "$TOTAL" "Creating the input (${INPUT_FILE#"$SCRIPT_DIR"/})"
create_input

# ================================================================ 4. validation

stage 4 "$TOTAL" "Validating the output (3 calls to each function)"
validate_functions

# ================================================================ 5... JIT study

study_prepare_outputs
{
    echo "== date (UTC)"; date -u
    echo "== benchmark"; echo "$BENCH_NAME ($BENCH_DIR), $STORAGE_DESCRIPTION"
    echo "== mode"; echo "local: functions as PyPy processes behind helpers/local_faas.py (no faasd)"
    echo "== machine"
    uname -a; nproc; free -h 2>/dev/null || true; lscpu 2>/dev/null | head -15 || true
    echo "== PyPy ($VENV)"; "$VENV/bin/python" -VV 2>&1
    echo "== packages"; "$VENV/bin/python" -m pip freeze --disable-pip-version-check 2>&1 || true
    echo "== SeBS commit"; git -C "$SEBS_DIR" rev-parse HEAD 2>&1 || true
    echo "== sebs-on-openfaas commit"; git -C "$SCRIPT_DIR" rev-parse HEAD 2>&1 || true
} > "$OUT_DIR/env.log"
run_jit_study 5 "$TOTAL"
