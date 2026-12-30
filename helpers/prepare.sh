#!/bin/bash
# Sourced by helpers/verify.sh and local.sh (after helpers/common.sh, benchmark_info and load_env):
# the steps that prepare a benchmark, whether its functions run on faasd or locally.
#
#   prepare_storage       SeBS storage for object/NoSQL benchmarks, started only if it does not
#                         answer; sets INPUT_ARGS, STORAGE_DESCRIPTION and STORAGE_STARTED
#   stage_build_context   the function's code in $STAGE_ROOT/<prefix>; sets STAGED_DIR, STAGED_STACK
#   deploy_key            fingerprint of the staged code, stack and gateway (redeploy if it changes)
#   ensure_input          INPUT_FILE from the benchmark's input.py, if missing (or storage restarted)
#   validate_functions    3 calls to each function, first output checked by validate_output()
#   local_pypy_env        local.sh: staged code + PyPy venv with the requirements; sets VENV
#   start_local_gateway   local.sh: helpers/local_faas.py on a free port; sets GATEWAY_URL
#   write_env_log FILE    the environment (faasd or local) of the run

SEBS_BENCH_DIR="$SEBS_DIR/benchmarks/$BENCH_DIR"
FUNCTION_PY="$SEBS_BENCH_DIR/python/function.py"
FUNCTIONS=("${PREFIX}-pypy-jit" "${PREFIX}-pypy-nojit")
if [[ ! -f "$FUNCTION_PY" ]]; then
    printf 'ERROR: SeBS function.py not found: %s\n' "$FUNCTION_PY" >&2
    exit 1
fi

# ---------------------------------------------------------------- storage

# Reuses the running SeBS storage (or starts it) and writes its address and credentials into
# the benchmark's stack.yaml. Nothing to do for benchmarks without storage.
prepare_storage() {
    INPUT_ARGS=(--size test)
    STORAGE_DESCRIPTION="storage: none"
    STORAGE_STARTED=0
    if [[ "$BENCH_STORAGE" == none ]]; then
        echo "$BENCH_NAME uses no storage."
        return 0
    fi
    local storage_json="$SEBS_DIR/storage.json" object_port nosql_port
    # Reuse the storage if storage.json describes services that answer, else start them.
    if [[ -f "$storage_json" ]] \
        && read -r object_port nosql_port < <(python3 - "$storage_json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
obj = data["object"][data["object"]["type"]]
nosql = data["nosql"][data["nosql"]["type"]]
assert obj["access_key"] and obj["secret_key"]
print(obj["mapped_port"], nosql["mapped_port"])
PY
        ) \
        && curl --fail --silent --show-error --max-time 3 "http://127.0.0.1:$object_port/health" >/dev/null \
        && curl --fail --silent --show-error --max-time 3 "http://127.0.0.1:$nosql_port/" >/dev/null; then
        echo "Reusing the running object and NoSQL storage from $storage_json"
    else
        echo "Starting the object and NoSQL storage (SeBS)..."
        (cd "$SEBS_DIR" && python3 -m sebs.cli storage start all configs/storage.json --output-json storage.json)
        STORAGE_STARTED=1
    fi
    # Host-side endpoints (127.0.0.1:<mapped port>) are for make_input.py; the external
    # addresses are what the functions use.
    local access_key secret_key storage_addr storage_local nosql_addr nosql_local
    read -r access_key secret_key storage_addr storage_local nosql_addr nosql_local < <(python3 - "$storage_json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
c = data["object"]; c = c[c["type"]]
n = data["nosql"]; n = n[n["type"]]
print(c["access_key"], c["secret_key"], c.get("external_address") or c["address"],
      "127.0.0.1:%s" % c["mapped_port"], n.get("external_address") or n["address"],
      "127.0.0.1:%s" % n["mapped_port"])
PY
    )
    sed -i -E \
        -e "s|^([[:space:]]*MINIO_STORAGE_ACCESS_KEY:[[:space:]]*).*|\1\"$access_key\"|" \
        -e "s|^([[:space:]]*MINIO_STORAGE_SECRET_KEY:[[:space:]]*).*|\1\"$secret_key\"|" \
        -e "s|^([[:space:]]*MINIO_STORAGE_CONNECTION_URL:[[:space:]]*).*|\1\"$storage_addr\"|" \
        -e "s|^([[:space:]]*NOSQL_STORAGE_ENDPOINT:[[:space:]]*).*|\1\"$nosql_addr\"|" \
        "$STACK_FILE"
    echo "Storage settings written to ${STACK_FILE#"$SCRIPT_DIR"/}"
    case "$BENCH_STORAGE" in
        object)
            INPUT_ARGS+=(--endpoint "$storage_local" --access-key "$access_key" --secret-key "$secret_key")
            STORAGE_DESCRIPTION="storage: object at $storage_addr"
            ;;
        nosql)
            INPUT_ARGS+=(--nosql-endpoint "$nosql_local")
            STORAGE_DESCRIPTION="storage: NoSQL at $nosql_addr"
            ;;
    esac
    if [[ "$storage_addr" == 127.* || "$storage_addr" == localhost* ]]; then
        echo "WARNING: the functions reach the storage at $storage_addr, which only works if they run on this machine."
    fi
}

# ---------------------------------------------------------------- build context

# Python version (MAJOR.MINOR) the functions of the stack are built with: taken from the
# BASE_IMAGE build arg tag (e.g. pypy:3.12-slim-bookworm -> 3.12), else the PYTHON_VERSION
# build arg, else the python3-http-flex template default.
stack_python_version() {
    local versions
    versions="$(
        {
            sed -nE 's/^[[:space:]]*BASE_IMAGE:[[:space:]]*"?[^:"[:space:]]+:([0-9]+\.[0-9]+).*/\1/p' "$STACK_FILE"
            sed -nE 's/^[[:space:]]*PYTHON_VERSION:[[:space:]]*"?([0-9]+\.[0-9]+).*/\1/p' "$STACK_FILE"
        } | sort -u
    )"
    if [[ -z "$versions" ]]; then
        versions="$(sed -nE 's/^ARG PYTHON_VERSION=([0-9]+\.[0-9]+).*/\1/p' \
            "$SCRIPT_DIR/template/python3-http-flex/Dockerfile" | head -n1)"
    fi
    if [[ -z "$versions" ]]; then
        printf 'ERROR: cannot determine the Python version for %s\n' "$STACK_FILE" >&2
        exit 1
    fi
    if [[ "$(wc -l <<< "$versions")" -ne 1 ]]; then
        printf 'ERROR: functions in %s use different Python versions (%s); they share one build folder\n' \
            "$STACK_FILE" "$(tr '\n' ' ' <<< "$versions")" >&2
        exit 1
    fi
    printf '%s\n' "$versions"
}

# Stage the function's code in $STAGE_ROOT/<prefix> (default .staging/), in this order (later
# steps override earlier ones):
#   1. static resources shipped with the SeBS benchmark (what its init.sh copies)
#   2. OpenFaaS-specific files from benchmarks/<prefix>/ (e.g. the ffmpeg binary)
#   3. base_files/base_handler.py as handler.py (the module the template imports) and
#      base_files/base_jit_trace.py as jit_trace.py
#   4. the SeBS function.py and the storage/nosql wrappers it imports
#   5. requirements.txt, chosen as SeBS does for Python $STAGE_PY_VERSION (default: the
#      version of the stack's images)
# STAGED_STACK is a copy of stack.yaml whose handler: points at the staged folder.
stage_build_context() {
    local stage_root="${STAGE_ROOT:-$SCRIPT_DIR/.staging}"
    STAGED_DIR="$stage_root/$PREFIX"
    local stage_dir="$STAGED_DIR"
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir"

    # 1a. Everything next to function.py except code and build scripts
    #     (e.g. 110's templates/, 411's imagenet_class_index.json).
    local entry name
    for entry in "$SEBS_BENCH_DIR/python/"*; do
        name="$(basename -- "$entry")"
        case "$name" in
            function.py|init.sh|package.sh|requirements.txt*|__pycache__) continue ;;
        esac
        cp -a "$entry" "$stage_dir/"
    done
    # 1b. Benchmark-level resources/ folder (e.g. 220's watermark.png, copied by its init.sh).
    if [[ -d "$SEBS_BENCH_DIR/resources" ]]; then
        cp -a "$SEBS_BENCH_DIR/resources" "$stage_dir/"
    fi

    # 2.-4. (not the files the scripts keep in the benchmark folder: stack, input,
    #       environment, outputs and logs)
    cp -a "$BENCH_FOLDER/." "$stage_dir/"
    rm -rf "$stage_dir/stack.yaml" "$stage_dir/input.json" "$stage_dir/env.log" \
        "$stage_dir/env-local.log" "$stage_dir/.deploy-key" \
        "$stage_dir/outputs" "$stage_dir/outputs-local" "$stage_dir/logs"
    find "$stage_dir" -name __pycache__ -type d -prune -exec rm -rf {} +
    cp "$SCRIPT_DIR/base_files/base_handler.py" "$stage_dir/handler.py"
    cp "$SCRIPT_DIR/base_files/base_jit_trace.py" "$stage_dir/jit_trace.py"
    cp "$FUNCTION_PY" "$stage_dir/function.py"
    # Storage wrappers, only when function.py imports them (e.g. `from . import storage`).
    local module
    local -a used_modules=()
    for module in storage nosql; do
        if grep -Eq "^[[:space:]]*from[[:space:]]+\.[[:space:]]+import[[:space:]]+([^#]*[ ,])?${module}([ ,]|$)" "$FUNCTION_PY"; then
            cp "$SCRIPT_DIR/base_files/base_${module}.py" "$stage_dir/${module}.py"
            used_modules+=("$module")
        fi
    done

    # 5. As in SeBS (sebs/benchmark.py:add_deployment_package_python): requirements.txt.<pyver>
    #    if it exists, else requirements.txt, else empty; then the client packages of the
    #    storage/nosql modules from configs/systems.json (openwhisk wrappers = ours).
    local py_version req_src
    py_version="${STAGE_PY_VERSION:-$(stack_python_version)}"
    req_src="$SEBS_BENCH_DIR/python/requirements.txt"
    if [[ -f "$req_src.$py_version" ]]; then
        req_src="$req_src.$py_version"
    fi
    if [[ -f "$req_src" ]]; then
        cp "$req_src" "$stage_dir/requirements.txt"
    else
        : > "$stage_dir/requirements.txt"
    fi
    if ((${#used_modules[@]})); then
        python3 - "$SEBS_DIR/configs/systems.json" "${used_modules[@]}" >> "$stage_dir/requirements.txt" <<'PY'
import json, sys
deployment = json.load(open(sys.argv[1]))["openwhisk"]["languages"]["python"]["deployment"]
packages = list(deployment.get("packages", []))
for module in sys.argv[2:]:
    packages.extend(deployment.get("module_packages", {}).get(module, []))
if packages:
    print("\n" + "\n".join(packages))
PY
    fi
    printf 'Python %s -> %s (+ modules: %s)\n' "$py_version" \
        "${req_src#"$SEBS_DIR"/}" "${used_modules[*]:-none}"

    STAGED_STACK="$stage_root/$PREFIX.yaml"
    sed -E "s|^([[:space:]]*handler:[[:space:]]*)\./benchmarks/${PREFIX}/?[[:space:]]*$|\1./${stage_dir#"$SCRIPT_DIR"/}|" \
        "$STACK_FILE" > "$STAGED_STACK"
}

# deploy_key: fingerprint of what a deployment is made of (staged files, staged stack with the
# storage settings, gateway). The last deployed one is kept in benchmarks/sebs-<id>/.deploy-key.
deploy_key() {
    {
        (cd "$STAGED_DIR" && find . -type f ! -path '*/__pycache__/*' -print0 | sort -z | xargs -0 sha256sum)
        sed -E '/^[[:space:]]*gateway:/d' "$STAGED_STACK"
        echo "$GATEWAY_URL"
    } | sha256sum | cut -d' ' -f1
}

# ---------------------------------------------------------------- input

# ensure_input: create INPUT_FILE from the benchmark's input.py when it is missing, when the
# storage was just started (its uploaded files are gone) or when NEW_INPUT=1.
ensure_input() {
    if [[ -f "$INPUT_FILE" && "${STORAGE_STARTED:-0}" != 1 && "${NEW_INPUT:-0}" != 1 ]]; then
        echo "Reusing ${INPUT_FILE#"$SCRIPT_DIR"/} (--new-input to create it again)"
    else
        python3 helpers/make_input.py "$SEBS_BENCH_DIR" \
            --data-dir "$SEBS_DIR/benchmarks-data/$BENCH_DIR" \
            --out "$INPUT_FILE" \
            "${INPUT_ARGS[@]}"
    fi
    cat "$INPUT_FILE"
}

# ---------------------------------------------------------------- validation

# 3 calls to each function at $GATEWAY_URL; the first output is checked with the benchmark's
# own validate_output(). Exits on any failure.
validate_functions() {
    local results f output
    results="$(mktemp)"
    for f in "${FUNCTIONS[@]}"; do
        echo "--- $f"
        : > "$results"
        if ! output=$(python3 helpers/run.py --gateway "$GATEWAY_URL" --function "$f" \
                --benchmark "$BENCH_NAME" ${VM_SSH:+--vm-ssh "$VM_SSH"} --mode warm -n 3 \
                --stack "$STACK_FILE" --input "$INPUT_FILE" \
                --data-dir "$SEBS_DIR/benchmarks-data/$BENCH_DIR" \
                --input-module "$SEBS_BENCH_DIR/input.py" \
                --out "$results" 2>&1); then
            printf '%s\n' "$output"
            rm -f "$results"
            printf 'ERROR: the validation calls to %s failed.\n' "$f" >&2
            exit 1
        fi
        printf '%s\n' "$output"
        if [[ "$output" != *"validate_output: OK"* ]]; then
            rm -f "$results"
            printf 'ERROR: output validation failed for %s.\n' "$f" >&2
            exit 1
        fi
        if [[ -n "${SEBS_PROGRESS_FD:-}" ]]; then
            printf '  %s: validate_output OK\n' "$f" >&"$SEBS_PROGRESS_FD"
        fi
    done
    rm -f "$results"
}

# ---------------------------------------------------------------- local functions (local.sh)

# local_pypy_init: PYPY_PATH and PYPY_VERSION from PYPY_BIN (--pypy, $PYPY or pypy3).
local_pypy_init() {
    if ! PYPY_PATH="$(command -v "${PYPY_BIN:-pypy3}")"; then
        printf 'ERROR: PyPy not found (%s): install it or pass --pypy PATH.\n' "${PYPY_BIN:-pypy3}" >&2
        exit 1
    fi
    PYPY_VERSION="$("$PYPY_PATH" -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
    VENV="$SCRIPT_DIR/.local-venv/$PREFIX"
    LOCAL_STAGING="$SCRIPT_DIR/.staging/local"
}

# local_pypy_env: stage the code in .staging/local/<prefix> (requirements for the local PyPy's
# Python version) and make the PyPy venv .local-venv/<prefix>, reused while PyPy, the
# requirements and helpers/local-constraints.txt stay the same.
local_pypy_env() {
    local_pypy_init
    if [[ "$PYPY_VERSION" != "$(stack_python_version)" ]]; then
        echo "NOTE: local PyPy implements Python $PYPY_VERSION, the images Python $(stack_python_version)."
    fi
    STAGE_ROOT="$LOCAL_STAGING" STAGE_PY_VERSION="$PYPY_VERSION" stage_build_context
    local constraints="$SCRIPT_DIR/helpers/local-constraints.txt" key
    key="$("$PYPY_PATH" -VV 2>&1 | cat - "$STAGED_DIR/requirements.txt" "$constraints" | sha256sum | cut -d' ' -f1)"
    if [[ -x "$VENV/bin/python" && "$(cat "$VENV/.sebs-key" 2>/dev/null)" == "$key" ]]; then
        echo "Reusing $VENV (same PyPy and requirements)"
        return 0
    fi
    echo "Creating $VENV"
    rm -rf "$VENV"
    "$PYPY_PATH" -m venv "$VENV"
    # The versions SeBS pins often have no wheel for the local PyPy, so pip compiles them.
    # GCC 14+ makes incompatible pointer types an error, which older C extensions (e.g.
    # Pillow 10.3.0, pinned by 210/220) still contain: keep it a warning, as older GCCs did.
    if grep -q '[^[:space:]]' "$STAGED_DIR/requirements.txt"; then
        if ! CFLAGS="${CFLAGS:-} -Wno-error=incompatible-pointer-types" \
                "$VENV/bin/python" -m pip install --disable-pip-version-check \
                -r "$STAGED_DIR/requirements.txt" -c "$constraints"; then
            rm -rf "$VENV"
            printf 'ERROR: could not install the requirements of %s in the PyPy environment.\n' "$BENCH_NAME" >&2
            printf 'Packages without a wheel for this PyPy are compiled, which needs a C compiler, the PyPy headers\n' >&2
            printf 'and the libraries they wrap. Ubuntu: sudo apt-get install pypy3-dev libjpeg-dev zlib1g-dev\n' >&2
            printf '(Pillow, for 210/220). Look above for the missing header or library. Version caps for PyPy\n' >&2
            printf 'go in %s.\n' "${constraints#"$SCRIPT_DIR"/}" >&2
            exit 1
        fi
    fi
    printf '%s\n' "$key" > "$VENV/.sebs-key"
}

# start_local_gateway: the local stand-in for faasd (helpers/local_faas.py) on a free port,
# with the faas-cli stand-in that helpers/run.py and jit_study.sh call. Sets GATEWAY_URL and
# GATEWAY_PID; stop it with stop_local_gateway.
start_local_gateway() {
    export SEBS_LOCAL_STATE="$LOCAL_STAGING/state-$PREFIX"
    rm -rf "$SEBS_LOCAL_STATE"
    mkdir -p "$SEBS_LOCAL_STATE"
    export SEBS_FAAS_CLI="python3 $SCRIPT_DIR/helpers/local_faas.py cli"
    local port
    port="$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')"
    GATEWAY_URL="http://127.0.0.1:$port"
    VM_SSH=""
    python3 helpers/local_faas.py gateway --port "$port" --state "$SEBS_LOCAL_STATE" \
        --staging "$LOCAL_STAGING" --python "$VENV/bin/python" --stack "$STACK_FILE" &
    GATEWAY_PID=$!
    for _ in $(seq 100); do
        if (exec 9<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null; then break; fi
        sleep 0.1
    done
    echo "Local gateway: $GATEWAY_URL (function output in ${SEBS_LOCAL_STATE#"$SCRIPT_DIR"/}/<function>.log)"
}

stop_local_gateway() {
    if [[ -n "${GATEWAY_PID:-}" ]]; then
        kill "$GATEWAY_PID" 2>/dev/null || true
        wait "$GATEWAY_PID" 2>/dev/null || true
        GATEWAY_PID=""
    fi
}

# ---------------------------------------------------------------- environment record

# write_env_log FILE [local]: what the results depend on. Nothing here may stop the script:
# each probe reports its own failure.
write_env_log() {
    local image
    {
        echo "== date (UTC)"; date -u
        echo "== benchmark"; echo "$BENCH_NAME ($BENCH_DIR), $STORAGE_DESCRIPTION"
        if [[ "${2:-}" == local ]]; then
            echo "== mode"; echo "local: functions as PyPy processes behind helpers/local_faas.py (no faasd)"
            echo "== machine"
            uname -a; nproc; free -h 2>/dev/null || true; lscpu 2>/dev/null | head -15 || true
            echo "== PyPy ($VENV)"; "$VENV/bin/python" -VV 2>&1
            echo "== packages"; "$VENV/bin/python" -m pip freeze --disable-pip-version-check 2>&1 || true
        else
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
        fi
        echo "== SeBS commit"; git -C "$SEBS_DIR" rev-parse HEAD 2>&1 || true
        echo "== sebs-on-openfaas commit"; git -C "$SCRIPT_DIR" rev-parse HEAD 2>&1 || true
    } > "$1"
    cat "$1"
}
