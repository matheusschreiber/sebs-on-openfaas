#!/bin/bash
# Sourced by verify.sh and local.sh (after helpers/common.sh, benchmark_info and load_env):
# the steps that prepare a benchmark, whether its functions run on faasd or locally.
#
#   prepare_storage       SeBS storage for object/NoSQL benchmarks; sets INPUT_ARGS and
#                         STORAGE_DESCRIPTION
#   stage_build_context   the function's code in $STAGE_ROOT/<prefix>; sets STAGED_DIR, STAGED_STACK
#   create_input          INPUT_FILE from the benchmark's input.py
#   validate_functions    3 calls to each function, first output checked by validate_output()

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

# ---------------------------------------------------------------- input

create_input() {
    python3 helpers/make_input.py "$SEBS_BENCH_DIR" \
        --data-dir "$SEBS_DIR/benchmarks-data/$BENCH_DIR" \
        --out "$INPUT_FILE" \
        "${INPUT_ARGS[@]}"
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
