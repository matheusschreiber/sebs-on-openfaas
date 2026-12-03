#!/bin/bash
set -euo pipefail

VALID_STORAGE="none object nosql all"

# Python version (MAJOR.MINOR) the functions of a stack.yaml are built with:
# taken from the BASE_IMAGE build arg tag (e.g. pypy:3.12-slim-bookworm -> 3.12),
# else the PYTHON_VERSION build arg, else the python3-http-flex template default.
stack_python_version() {
    local stack_file="$1"
    local template_dockerfile="$SCRIPT_DIR/template/python3-http-flex/Dockerfile"
    local versions
    versions="$(
        {
            sed -nE 's/^[[:space:]]*BASE_IMAGE:[[:space:]]*"?[^:"[:space:]]+:([0-9]+\.[0-9]+).*/\1/p' "$stack_file"
            sed -nE 's/^[[:space:]]*PYTHON_VERSION:[[:space:]]*"?([0-9]+\.[0-9]+).*/\1/p' "$stack_file"
        } | sort -u
    )"
    if [[ -z "$versions" ]]; then
        versions="$(sed -nE 's/^ARG PYTHON_VERSION=([0-9]+\.[0-9]+).*/\1/p' "$template_dockerfile" | head -n1)"
    fi
    if [[ -z "$versions" ]]; then
        printf 'ERROR: cannot determine the Python version for %s\n' "$stack_file" >&2
        exit 1
    fi
    if [[ "$(wc -l <<< "$versions")" -ne 1 ]]; then
        printf 'ERROR: functions in %s use different Python versions (%s); they share one build folder\n' \
            "$stack_file" "$(tr '\n' ' ' <<< "$versions")" >&2
        exit 1
    fi
    printf '%s\n' "$versions"
}

run_comparison() {
    local benchmark_id="$1"
    local benchmark_name="$2"
    local benchmark_dir="$3"
    local storage="$4"
    local prefix="sebs-${benchmark_id}"

    if [[ ! " $VALID_STORAGE " == *" $storage "* ]]; then
        printf 'ERROR: invalid storage "%s" for %s (use one of: %s)\n' "$storage" "$benchmark_name" "$VALID_STORAGE" >&2
        exit 1
    fi

    SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
    cd "$SCRIPT_DIR"   # faas-cli resolves ./template and handler paths from the cwd

    # Locate the SeBS repository (same default as local-benchmarks/run_experiment.sh,
    # overridable through SEBS_DIR in .env or the environment).
    if [[ -z "${SEBS_DIR:-}" && -f "$SCRIPT_DIR/.env" ]]; then
        set -a; source "$SCRIPT_DIR/.env"; set +a
    fi
    local sebs_dir="${SEBS_DIR:-$SCRIPT_DIR/../serverless-benchmarks}"
    local function_py="$sebs_dir/benchmarks/${benchmark_dir}/python/function.py"
    if [[ ! -f "$function_py" ]]; then
        printf 'ERROR: SeBS function.py not found: %s\n' "$function_py" >&2
        exit 1
    fi

    local handler_dir="$SCRIPT_DIR/sebs-${benchmark_id}"
    STACK_FILE="$handler_dir/stack.yaml"
    if [[ ! -f "$STACK_FILE" ]]; then
        printf 'ERROR: OpenFaaS stack file not found: %s\n' "$STACK_FILE" >&2
        exit 1
    fi

    local base_handler="$SCRIPT_DIR/base_handler.py"
    local base_jit_trace="$SCRIPT_DIR/base_jit_trace.py"
    local f
    for f in "$base_handler" "$base_jit_trace"; do
        if [[ ! -f "$f" ]]; then
            printf 'ERROR: shared OpenFaaS wrapper file not found: %s\n' "$f" >&2
            exit 1
        fi
    done

    # Stage the build context, in this order (later steps override earlier ones):
    #   1. static resources shipped with the SeBS benchmark (what its init.sh copies)
    #   2. OpenFaaS-specific files from sebs-<id>/ (requirements.txt, ffmpeg binary, ...)
    #   3. the shared wrapper base_handler.py as handler.py (the module the template imports)
    #      and its JIT instrumentation base_jit_trace.py as jit_trace.py
    #   4. the unmodified SeBS function.py and the storage/nosql wrappers it imports
    local stage_root="$SCRIPT_DIR/.staging"
    local stage_dir="$stage_root/sebs-${benchmark_id}"
    local sebs_bench_dir="$sebs_dir/benchmarks/${benchmark_dir}"
    rm -rf "$stage_dir"
    mkdir -p "$stage_dir"

    # 1a. Everything next to function.py in SeBS's python/ folder except code and
    #     build scripts (e.g. 110's templates/, 411's imagenet_class_index.json).
    local entry name
    for entry in "$sebs_bench_dir/python/"*; do
        name="$(basename -- "$entry")"
        case "$name" in
            function.py|init.sh|package.sh|requirements.txt*|__pycache__) continue ;;
        esac
        cp -a "$entry" "$stage_dir/"
    done
    # 1b. Benchmark-level resources/ folder (e.g. 220's watermark.png, copied by its init.sh).
    if [[ -d "$sebs_bench_dir/resources" ]]; then
        cp -a "$sebs_bench_dir/resources" "$stage_dir/"
    fi

    # 2. Local OpenFaaS-specific files.
    cp -a "$handler_dir/." "$stage_dir/"
    find "$stage_dir" -name __pycache__ -type d -prune -exec rm -rf {} +
    cp "$base_handler" "$stage_dir/handler.py"
    cp "$base_jit_trace" "$stage_dir/jit_trace.py"
    cp "$function_py" "$stage_dir/function.py"

    # Shared SeBS storage wrappers, added only when function.py imports them
    # (e.g. `from . import storage`), staged under the module name it expects.
    local module
    local -a used_modules=()
    for module in storage nosql; do
        if grep -Eq "^[[:space:]]*from[[:space:]]+\.[[:space:]]+import[[:space:]]+([^#]*[ ,])?${module}([ ,]|$)" "$function_py"; then
            if [[ ! -f "$SCRIPT_DIR/base_${module}.py" ]]; then
                printf 'ERROR: %s imports %s but base_%s.py is missing\n' "$function_py" "$module" "$module" >&2
                exit 1
            fi
            cp "$SCRIPT_DIR/base_${module}.py" "$stage_dir/${module}.py"
            used_modules+=("$module")
        fi
    done

    # requirements.txt from SeBS (overrides any local copy), chosen like SeBS does in
    # sebs/benchmark.py:add_deployment_package_python: requirements.txt.<pyver> if it
    # exists, else requirements.txt, else empty; then the client packages of the
    # storage/nosql modules from configs/systems.json (openwhisk wrappers = ours).
    local py_version
    py_version="$(stack_python_version "$STACK_FILE")"
    local req_src="$sebs_bench_dir/python/requirements.txt"
    if [[ -f "$req_src.$py_version" ]]; then
        req_src="$req_src.$py_version"
    fi
    if [[ -f "$req_src" ]]; then
        cp "$req_src" "$stage_dir/requirements.txt"
    else
        : > "$stage_dir/requirements.txt"
    fi
    if ((${#used_modules[@]})); then
        python3 - "$sebs_dir/configs/systems.json" "${used_modules[@]}" >> "$stage_dir/requirements.txt" <<'PY'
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
        "${req_src#"$sebs_dir"/}" "${used_modules[*]:-none}"

    # Point the stack at the staged folder instead of sebs-<id>/.
    local staged_stack="$stage_root/sebs-${benchmark_id}.yaml"
    sed -E "s|^([[:space:]]*handler:[[:space:]]*)\./sebs-${benchmark_id}/?[[:space:]]*$|\1./.staging/sebs-${benchmark_id}|" \
        "$STACK_FILE" > "$staged_stack"
    rm -f "$stage_dir/stack.yaml"

    faas-cli up -f "$staged_stack"

    bash "$SCRIPT_DIR/run_benchmark.sh" \
        --function "${prefix}-pypy-jit" \
        --benchmark "${benchmark_name}" \
        --benchmark-dir "${benchmark_dir}" \
        --storage "${storage}"

    bash "$SCRIPT_DIR/run_benchmark.sh" \
        --function "${prefix}-pypy-nojit" \
        --benchmark "${benchmark_name}" \
        --benchmark-dir "${benchmark_dir}" \
        --storage "${storage}"

    python3 compare.py \
        --run "PyPy (JIT)" "$SCRIPT_DIR/input-output/io-${prefix}-pypy-jit/results.jsonl" \
        --run "PyPy (no JIT)" "$SCRIPT_DIR/input-output/io-${prefix}-pypy-nojit/results.jsonl" \
        --outdir "$SCRIPT_DIR/input-output/comparison-${benchmark_id}"

    if [[ "${JIT_STUDY:-1}" != "0" ]]; then
        bash "$SCRIPT_DIR/run_jit_study.sh" \
            --prefix "${prefix}" \
            --benchmark "${benchmark_name}" \
            --input "$SCRIPT_DIR/input-output/io-${prefix}-pypy-jit/input.json"
    fi
}

if [[ $# -ne 1 ]]; then
    echo "Usage: $0 <benchmark>"
    exit 1
fi

case "$1" in
    sleep)
        run_comparison \
            "010-sleep" \
            "010.sleep" \
            "000.microbenchmarks/010.sleep" \
            "none"
        ;;

    jit-kernel)
        run_comparison \
            "090-jit-kernel" \
            "090.jit-kernel" \
            "000.microbenchmarks/090.jit-kernel" \
            "object"
        ;;

    dynamic-html)
        run_comparison \
            "110-dynamic-html" \
            "110.dynamic-html" \
            "100.webapps/110.dynamic-html" \
            "none"
        ;;

    uploader)
        run_comparison \
            "120-uploader" \
            "120.uploader" \
            "100.webapps/120.uploader" \
            "object"
        ;;

    crud-api)
        run_comparison \
            "130-crud-api" \
            "130.crud-api" \
            "100.webapps/130.crud-api" \
            "nosql"
        ;;

    thumbnailer)
        run_comparison \
            "210-thumbnailer" \
            "210.thumbnailer" \
            "200.multimedia/210.thumbnailer" \
            "object"
        ;;

    video-processing)
        run_comparison \
            "220-video-processing" \
            "220.video-processing" \
            "200.multimedia/220.video-processing" \
            "object"
        ;;

    compression)
        run_comparison \
            "311-compression" \
            "311.compression" \
            "300.utilities/311.compression" \
            "object"
        ;;

    image-recognition)
        run_comparison \
            "411-image-recognition" \
            "411.image-recognition" \
            "400.inference/411.image-recognition" \
            "object"
        ;;

    graph-pagerank)
        run_comparison \
            "501-graph-pagerank" \
            "501.graph-pagerank" \
            "500.scientific/501.graph-pagerank" \
            "none"
        ;;

    graph-mst)
        run_comparison \
            "502-graph-mst" \
            "502.graph-mst" \
            "500.scientific/502.graph-mst" \
            "none"
        ;;

    graph-bfs)
        run_comparison \
            "503-graph-bfs" \
            "503.graph-bfs" \
            "500.scientific/503.graph-bfs" \
            "none"
        ;;

    dna-visualisation)
        run_comparison \
            "504-dna-visualisation" \
            "504.dna-visualisation" \
            "500.scientific/504.dna-visualisation" \
            "object"
        ;;

    *)
        echo "Unknown benchmark: $1"
        exit 1
        ;;
esac