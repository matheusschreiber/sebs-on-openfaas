# PyPy JIT study of SeBS benchmarks on OpenFaaS

This repository runs Python benchmarks from
[SeBS (Serverless Benchmark Suite)](https://sebs.readthedocs.io/en/latest/) as OpenFaaS
functions on faasd, and studies the behaviour of the PyPy JIT compiler across FaaS
invocations: warm-up, speed-up over PyPy without JIT, compilation events (loops, bridges,
aborts) and what the optimiser did to the traces.

Each benchmark is deployed twice from the same code, as `sebs-<id>-pypy-jit` and
`sebs-<id>-pypy-nojit` (PyPy started with `--jit off`). The SeBS repository (external) is
the source of the benchmark code, dependencies, input generators and storage tooling; the
scripts here build, deploy and invoke the functions themselves.

## Workflow

One command per benchmark, on faasd or on this machine:

```bash
bash run.sh dynamic-html        # functions on faasd
bash local.sh dynamic-html      # functions as local PyPy processes (no faasd, VM or SSH)
```

Both first run `helpers/verify.sh`, which makes the benchmark ready and does only what is
needed: it starts the storage if the benchmark uses it and it is not running, builds and
deploys the functions if their code, stack or gateway changed, creates the input if it is
missing, then validates the output and records the environment. Then they run the JIT study.

Options of both: `--iterations N`, `--repeats N`, `--max-failures N` (the study) and
`--new-input`. `run.sh` also takes `--rebuild`, `--skip-build` and the connection options
`--gateway URL`, `--ssh-target USER@HOST`, `--ssh-port PORT`, `--ssh-key FILE`; `local.sh`
takes `--pypy PATH`. Options on the command line win over the values in `.env`; `--help` lists
the benchmarks. The terminal shows only the stage banners (nested ones as `1/12 › 3/5`),
progress bars and warnings; the full output goes to the benchmark's `logs/` folder. Set
`VERBOSE=1` to see everything on the terminal instead.

### `helpers/verify.sh <benchmark>` (called by run.sh and local.sh)

1. **Storage** (object/NoSQL benchmarks only): reuses the SeBS storage described by
   `$SEBS_DIR/storage.json` if it answers, otherwise starts it, and writes its address and
   credentials into the benchmark's `stack.yaml`.
2. **Functions**: stages the code (see [Build context](#build-context)) and builds and deploys
   both functions with `faas-cli up` only if the staged files, the stack (including the storage
   settings) or the gateway differ from the last deploy (recorded in
   `benchmarks/sebs-<id>/.deploy-key`), or if a function is not deployed. `--rebuild` always
   deploys; `--skip-build` never does and only checks that both functions are deployed.
   With `--local` (local.sh): the PyPy virtual environment instead (see below).
3. **Input**: `helpers/make_input.py` calls the benchmark's own `input.py` and writes
   `benchmarks/sebs-<id>/input.json` (uploading input files to the object storage when needed),
   if it is missing, if the storage was just started, or with `--new-input`.
4. **Validation**: 3 calls to each function; the first output is checked with the
   benchmark's `validate_output()`, so JIT on and off are known to compute the right result.
5. **Environment**: `benchmarks/sebs-<id>/env.log` records the client machine, the faasd
   machine (over SSH), the faas-cli version, the images and their Python, and the commits
   (`env-local.log` with `--local`: this machine, PyPy and the installed packages).

It can be run on its own, e.g. `bash helpers/verify.sh dynamic-html` to check a deployment.
`bash helpers/shutdown.sh` stops the storage.

### `run.sh <benchmark>`

Every pass starts in a freshly deployed container, and each iteration is one HTTP request:

| Pass | Function | Instrumentation | Purpose |
|---|---|---|---|
| timing, `--repeats` times | `-pypy-jit` | light hooks | timings, JIT events and counters |
| timing, `--repeats` times | `-pypy-nojit` | light hooks | baseline without JIT |
| detailed, once | `-pypy-jit` | operations hook + PYPYLOG | trace contents, optimiser effect |

The timing runs alternate (odd runs JIT on first, even runs JIT off first) so that a slow
drift of the machine does not favour one variant. A failed call stops the study unless
`--max-failures N` allows it. `--iterations N` sets the calls per pass. The defaults (5000
calls, 5 repeats, 0 failures) can be changed in `.env` with `JIT_ITERATIONS`, `JIT_REPEATS`
and `JIT_MAX_FAILURES`. At the end the functions are redeployed without instrumentation.

Results go to `benchmarks/sebs-<id>/outputs/`, **which is emptied at the start of every run**
(copy it elsewhere to keep a run):

```text
benchmarks/sebs-<id>/outputs/
  raw/             one JSON line per call, as returned by helpers/run.py
  run-N/pypy-jit/  run-N/pypy-nojit/  pypy-detailed/   the same data in the layout of
                   local-benchmarks (timings.jsonl, jit_events.jsonl, jit_stats.json, jit.log)
  plots/           figures 01-08 and summary.txt
  env.log          copy of benchmarks/sebs-<id>/env.log
  input.json       the input used
```

### `local.sh <benchmark>`

The same JIT study as `run.sh` (same passes, options, exports and figures, from the shared
`helpers/jit_study.sh`), with the functions on this machine instead of faasd. Each function is
a local PyPy process serving the same staged code over HTTP, behind a local gateway
(`helpers/local_faas.py`), and each pass starts a new process, as `run.sh` starts a new
container. `-pypy-nojit` runs with `pypy --jit off`. Before the study it runs
`helpers/verify.sh --local`, which instead of building images stages the code in
`.staging/local/` and creates a PyPy virtual environment with the benchmark's requirements in
`.local-venv/sebs-<id>/`, reused as long as PyPy and the requirements stay the same.

- PyPy comes from `--pypy PATH`, else `$PYPY`, else `pypy3`; `.env` only needs `SEBS_DIR`.
  On Ubuntu: `sudo apt-get install pypy3 pypy3-venv pypy3-dev libjpeg-dev zlib1g-dev`. Packages
  that have no wheel for the local PyPy are compiled: the bindings minio needs (headers in
  `pypy3-dev`) and the `pillow==10.3.0` that SeBS pins for 210, 220 and 411 (needs `libjpeg-dev`
  and `zlib1g-dev`; the install passes `-Wno-error=incompatible-pointer-types` so GCC 14+ accepts
  its C code). Version caps for PyPy go in `helpers/local-constraints.txt`.
- Results go to `benchmarks/sebs-<id>/outputs-local/` (same layout as `outputs/`, emptied at
  every run; its `env.log` describes this machine), so local and faasd results never mix.
- Differences from faasd: the local PyPy version (possibly another Python version than the
  images), no container limits, and a plain Python HTTP server in front of the handler instead
  of the template's Flask/waitress server. The function times (measured inside the handler)
  are comparable; the client latency is not.

The figures (drawn by `helpers/plotting.py`):

- **01** time per iteration with JIT on and off, with the JIT events of each iteration;
- **02** speed-up over JIT off and cumulative time saved (break-even), per run and median;
- **03** share of each iteration spent tracing and generating machine code;
- **04** JIT decisions over time (loops, entry bridges, bridges, aborts) and when they settle;
- **05** aborted traces: reason, where the trace started, which function made it too long;
- **06** Python functions that ended up in compiled traces;
- **07** optimiser effect (operations and guards before/after optimisation);
- **08** how often compiled loops and bridges were entered.

## Repository layout

```text
run.sh               JIT study of one benchmark on faasd
local.sh             the same JIT study with the functions as local PyPy processes
benchmarks/sebs-<id>/    everything about one benchmark:
  stack.yaml         its two OpenFaaS functions
  input.json         input, written by helpers/verify.sh
  env.log            environment, written by helpers/verify.sh (env-local.log: --local)
  .deploy-key        what was last deployed to faasd (ignored by git)
  outputs/           JIT study results, written by run.sh (emptied at every run)
  outputs-local/     JIT study results, written by local.sh (emptied at every run)
  logs/              full output of the scripts (ignored by git)
  (other files)      copied into the function image, e.g. 220's ffmpeg binary
base_files/
  base_handler.py    OpenFaaS handler wrapping the SeBS function (staged as handler.py)
  base_jit_trace.py  PyPy JIT hooks, enabled by SEBS_JIT_TRACE (staged as jit_trace.py)
  base_storage.py    SeBS object-storage wrapper (staged as storage.py when imported)
  base_nosql.py      SeBS NoSQL wrapper (staged as nosql.py when imported)
helpers/
  verify.sh          makes a benchmark ready (called by run.sh and local.sh)
  shutdown.sh        stops the SeBS storage
  common.sh          benchmark table, shared options, .env loading
  prepare.sh         storage, build context, input, validation, local venv (verify.sh, local.sh)
  jit_study.sh       the JIT study passes, export and plots (run.sh, local.sh)
  progress.sh        stage banners and logging
  local_faas.py      local stand-in for faasd and faas-cli (local.sh)
  make_input.py      input generation through the benchmark's input.py
  run.py             HTTP client: calls, cold starts, JIT mode, validation
  jit_export.py      raw results -> local-benchmarks layout
  plotting.py        figures and summary (copy of local-benchmarks/plotting.py)
template/            OpenFaaS templates (python3-http-flex is used)
reports/             written analyses of past runs
```

### Build context

`helpers/verify.sh` stages each benchmark in `.staging/sebs-<id>/` before `faas-cli up`, in this
order (later steps override earlier ones):

1. the static resources of the SeBS benchmark (what its `init.sh` copies, e.g. templates);
2. the files in `benchmarks/sebs-<id>/`, except `stack.yaml`, `input.json`, `env.log`,
   `outputs/`, `outputs-local/` and `logs/`;
3. `base_files/base_handler.py` as `handler.py` and `base_files/base_jit_trace.py` as
   `jit_trace.py`;
4. the SeBS `function.py`, unchanged, and the storage wrappers it imports;
5. `requirements.txt`, chosen as SeBS does (`requirements.txt.<python version>` if present),
   plus the storage client packages.

The staged copy of `stack.yaml` points `handler:` at that folder. `local.sh` stages the same
way in `.staging/local/sebs-<id>/`, with the requirements chosen for the local PyPy's Python
version. `.staging/` and `.local-venv/` are ignored by git.

## Prerequisites

- A faasd host whose gateway (port 8080, plain HTTP) is reachable from the machine running
  the scripts, ideally from a machine close to it: the JIT study makes tens of thousands of
  calls, and over a long-distance link the network outages and round-trip time dominate.
- `faas-cli`, authenticated against the gateway; for building, Docker and a registry account
  the faasd host can pull from (the `image:` names in the stack files).
- A SeBS checkout with its Python environment in `$SEBS_DIR/python-venv` (the scripts
  activate it) and the `benchmarks-data` files the benchmark needs.
- Python packages `requests`, `numpy`, `pandas`, `matplotlib` and, for storage benchmarks,
  `minio`.
- `.env`, copied from `.env.example`:

  ```bash
  cp -n .env.example .env
  ```

  | Variable | Meaning |
  |---|---|
  | `SEBS_DIR` | path of the SeBS checkout |
  | `GATEWAY_URL` | OpenFaaS gateway, e.g. `http://127.0.0.1:8080` |
  | `SSH_TARGET`, `SSH_PORT`, `SSH_KEY_FILE` | SSH to the faasd machine, used only for `env.log` and for diagnostics after failed calls |
  | `JIT_ITERATIONS`, `JIT_REPEATS`, `JIT_MAX_FAILURES` | optional defaults of `run.sh` |

The gateway in the `stack.yaml` files is not used by the scripts: every `faas-cli` call gets
`--gateway` explicitly.

### Setting up the faasd host

```bash
git clone https://github.com/openfaas/faasd --depth=1
cd faasd
sudo systemctl stop containerd
./hack/install.sh
sudo systemctl status faasd
```

Read the generated password on the faasd host and log in from the machine running the
scripts:

```bash
sudo cat /var/lib/faasd/secrets/basic-auth-password            # on the faasd host
faas-cli login --password-stdin --gateway http://<host>:8080    # paste it
docker login                                                    # to push the images
```

### Storage

SeBS storage (S3-compatible object storage and a NoSQL service) runs in Docker on the
machine running `run.sh`/`local.sh` (through `helpers/verify.sh`), which start it when a benchmark needs it. The functions reach
it at the **external** address in `storage.json`, so that address must be reachable from the
faasd host; do not expose the storage ports publicly. `storage.json` and the stack files of
storage benchmarks contain credentials: review them before publishing. Stop the storage with
`bash helpers/shutdown.sh`. See the SeBS
[storage documentation](https://sebs.readthedocs.io/en/latest/storage.html).