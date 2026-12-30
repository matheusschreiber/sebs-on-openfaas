# PyPy JIT instrumentation for the OpenFaaS wrapper (staged next to handler.py as
# jit_trace.py). Port of the hooks in local-benchmarks/tracing_pypy.py, adapted to a
# long-running server: one HTTP request = one "iteration", and the data collected
# during a request is returned with that request's response (see handler.py).
#
# Enabled only by the SEBS_JIT_TRACE environment variable (set by run.py --mode jit
# through `faas-cli deploy --env`), so normal benchmark runs are not instrumented:
#   SEBS_JIT_TRACE unset / "0"  -> disabled, no hooks (zero overhead)
#   SEBS_JIT_TRACE=light        -> compile/abort hooks + JIT counters (timing pass)
#   SEBS_JIT_TRACE=detailed     -> also the operation list of every compiled trace,
#                                  and the PYPYLOG file can be fetched with dump
#                                  requests (metadata first, then the file in chunks) (set PYPYLOG=...:/tmp/jit.log as well, and
#                                  SEBS_JIT_LOG=/tmp/jit.log: PyPy removes PYPYLOG from
#                                  the environment at startup, so its path is unknown here)
# With the JIT turned off (fprocess contains "--jit off") or on CPython, only the
# iteration counter is reported: pypyjit is not touched (get_stats_snapshot()
# segfaults when the JIT is disabled).
#
# Notes (same as the local study):
#   - hook_overhead_ns is instrumentation overhead, NOT compilation time.
#   - trace aborts and bridges are not deoptimisation counts by themselves.
#   - this module must be imported BEFORE the benchmark's function.py so that JIT
#     activity while importing it is recorded as iteration -1 (setup).
import base64
import gzip
import os
import sys
import threading
import time
from collections import Counter

MODE = os.environ.get("SEBS_JIT_TRACE", "0").strip().lower()
if MODE in ("", "0", "off", "false", "no"):
    MODE = None
HOOK_OPERATIONS = MODE == "detailed"

try:
    import pypyjit
except ImportError:                       # CPython
    pypyjit = None
try:                                      # iteration markers / flushing of the PYPYLOG file
    from __pypy__ import debug_start, debug_print, debug_stop, debug_flush
except ImportError:
    debug_start = debug_print = debug_stop = debug_flush = None

JIT_DISABLED = (
    pypyjit is None
    or "--jit off" in os.environ.get("fprocess", "")
    or os.environ.get("SEBS_JIT_DISABLED", "0") == "1"
)
HOOKS_ACTIVE = MODE is not None and not JIT_DISABLED

_lock = threading.Lock()
_events = []                              # buffered, handed out by collect()
_process_start_ns = time.perf_counter_ns()
_current_iteration = -1                   # -1 = setup, before the first request
_next_iteration = 0
_compile_event_count = 0
_hook_overhead_total_ns = 0


# ------------------------------------------------------------------ helpers

def _stamp():
    now = time.perf_counter_ns()
    return {"timestamp_ns": now, "t_ms": (now - _process_start_ns) / 1e6,
            "iteration": _current_iteration}


def _describe_code(code):
    try:
        return "%s (%s:%d)" % (code.co_name, os.path.basename(code.co_filename), code.co_firstlineno)
    except Exception:
        return None


def _describe_greenkey(greenkey):
    try:
        if isinstance(greenkey, (tuple, list)) and greenkey:
            description = _describe_code(greenkey[0])
            if description:
                return description
    except Exception:
        pass
    return repr(greenkey)[:120]


def _summarise_operations(operations):
    if not operations:
        return {}
    histogram, locations, seen = Counter(), [], set()
    for op in operations:
        if isinstance(op, pypyjit.DebugMergePoint):
            location = _describe_code(getattr(op, "pycode", None)) or getattr(op, "bytecode_name", None)
            if location and str(location) not in seen:
                seen.add(str(location))
                locations.append(str(location))
            continue
        name = getattr(op, "name", None)
        if name:
            histogram[name] += 1
    return {
        "n_ops": sum(histogram.values()),
        "n_guards": sum(v for k, v in histogram.items() if k.startswith("guard_")),
        "op_hist": dict(histogram),
        "code_locations": locations[:50],
    }


def json_safe(value):
    """Nested dicts/tuples -> JSON friendly (non-scalar keys become repr)."""
    if isinstance(value, dict):
        return {k if k is None or isinstance(k, (str, int, float, bool)) else repr(k): json_safe(v)
                for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [json_safe(v) for v in value]
    return value


# ------------------------------------------------------------------ hooks

def _compile_hook(info):
    global _compile_event_count, _hook_overhead_total_ns
    hook_start_ns = time.perf_counter_ns()
    record = {"event": "compile", **_stamp()}
    errors = {}

    def field(key, fn, default=None):
        try:
            return fn()
        except Exception as exc:
            errors[key] = "%s: %s" % (type(exc).__name__, exc)
            return default

    try:
        greenkey = field("greenkey", lambda: getattr(info, "greenkey", None))
        record["compilation_type"] = field("type", lambda: getattr(info, "type", "unknown"), "unknown")
        record["jitdriver"] = field("jitdriver", lambda: getattr(info, "jitdriver_name", None))
        record["loop_no"] = field("loop_no", lambda: getattr(info, "loop_no", None))
        record["bridge_no"] = field("bridge_no", lambda: getattr(info, "bridge_no", None))
        record["code"] = field("code", lambda: _describe_greenkey(greenkey))
        record["greenkey"] = field("greenkey_repr", lambda: repr(greenkey)[:200])
        record["asm_size"] = field("asm_size", lambda: getattr(info, "asmlen", None))
        record["asm_address"] = field("asm_address", lambda: getattr(info, "asmaddr", None))
        if HOOK_OPERATIONS:
            record.update(field("operations",
                                lambda: _summarise_operations(getattr(info, "operations", None)), {}))
    except Exception as exc:
        errors["hook"] = "%s: %s" % (type(exc).__name__, exc)
    finally:
        if errors:
            record["hook_errors"] = errors
        overhead_ns = time.perf_counter_ns() - hook_start_ns
        record["hook_overhead_ns"] = overhead_ns
        with _lock:
            _compile_event_count += 1
            _hook_overhead_total_ns += overhead_ns
            _events.append(record)


def _abort_hook(jitdriver_name, greenkey, reason, oplist):
    try:
        n_ops = len(oplist) if oplist is not None else None
    except Exception:
        n_ops = None
    record = {"event": "trace_abort", **_stamp(), "jitdriver": jitdriver_name,
              "code": _describe_greenkey(greenkey), "greenkey": repr(greenkey)[:200],
              "reason": str(reason), "n_ops": n_ops}
    with _lock:
        _events.append(record)


def _trace_too_long_hook(jitdriver_name, greenkey):
    record = {"event": "trace_too_long", **_stamp(), "jitdriver": jitdriver_name,
              "code": _describe_greenkey(greenkey), "greenkey": repr(greenkey)[:200]}
    with _lock:
        _events.append(record)


def _snapshot(include_loop_run_times=False):
    if not HOOKS_ACTIVE or not hasattr(pypyjit, "get_stats_snapshot"):
        return None
    try:
        snap = pypyjit.get_stats_snapshot()
        out = {"timestamp_ns": time.perf_counter_ns(),
               "counters": dict(snap.counters), "counter_times": dict(snap.counter_times)}
        if include_loop_run_times:
            out["loop_run_times"] = dict(snap.loop_run_times)
        return out
    except Exception as exc:
        return {"timestamp_ns": time.perf_counter_ns(), "error": str(exc)}


if HOOKS_ACTIVE:
    pypyjit.set_compile_hook(_compile_hook, operations=HOOK_OPERATIONS)
    pypyjit.set_abort_hook(_abort_hook)
    if hasattr(pypyjit, "set_trace_too_long_hook"):
        pypyjit.set_trace_too_long_hook(_trace_too_long_hook)

# Taken at the start of the first request, i.e. after function.py was imported and
# before the first call, as in the local study.
_snapshot_before = None


# ------------------------------------------------------------------ per request API

def begin_request():
    """Start a new iteration; returns the state needed by end_request()."""
    global _current_iteration, _next_iteration, _snapshot_before
    if MODE is None:
        return None
    if _next_iteration == 0:
        _snapshot_before = _snapshot(include_loop_run_times=True)
    with _lock:
        _current_iteration = _next_iteration
        _next_iteration += 1
        state = (_current_iteration, _compile_event_count, _hook_overhead_total_ns)
    if debug_start is not None and HOOKS_ACTIVE:
        try:
            debug_start("sebs-iter")
            debug_print("iteration", state[0])
            debug_stop("sebs-iter")
        except Exception:
            pass
    return state


def end_request(state):
    """JIT data of the iteration started by begin_request (call outside the timed region)."""
    if state is None:
        return None
    iteration, compilations_before, overhead_before = state
    snap = _snapshot()
    if snap is not None and "error" in snap:
        snap = None
    with _lock:
        global _events
        events, _events = _events, []
        compilations_after = _compile_event_count
        overhead = _hook_overhead_total_ns - overhead_before
    data = {
        "mode": MODE,
        "jit_enabled": not JIT_DISABLED,
        "iteration": iteration,
        "compilations_before": compilations_before,
        "compilations_after": compilations_after,
        "hook_overhead_ns": overhead,
        "counters": snap["counters"] if snap else None,
        "counter_times": snap["counter_times"] if snap else None,
        "events": events,
    }
    if iteration == 0:                    # process-wide information, sent once
        data["process"] = process_info()
    return json_safe(data)


def process_info():
    return {
        "python": sys.version,
        "pypy_version_info": str(getattr(sys, "pypy_version_info", None)),
        "fprocess": os.environ.get("fprocess"),
        "PYPYLOG": os.environ.get("PYPYLOG"),
        "SEBS_JIT_LOG": os.environ.get("SEBS_JIT_LOG"),
        "hook_operations": HOOK_OPERATIONS,
        "jit_defaults": {} if JIT_DISABLED else dict(getattr(pypyjit, "defaults", {}) or {}),
        "jit_snapshot_before": _snapshot_before,
    }


# ------------------------------------------------------------------ dump request

DUMP_KEY = "__sebs_jit_dump__"


def _backend_counts_section(loop_run_times):
    """PYPYLOG-style jit-backend-counts section built from loop_run_times.

    PyPy only writes that section when the process exits, which never happens
    for a long-running function, so it is synthesised from the same counters."""
    names = {"e": "entry %d", "l": "TargetToken(%d)", "b": "bridge %d"}
    lines = ["[0] {jit-backend-counts"]
    for key, count in sorted(loop_run_times.items(), key=lambda kv: str(kv[0])):
        try:
            kind, number = key
            lines.append((names.get(kind, kind + " %d") % number) + ":%d" % count)
        except Exception:
            continue
    lines.append("[0] jit-backend-counts}")
    return "\n".join(lines) + "\n"


DUMP_CHUNK_MAX = 16 << 20                  # largest log chunk served by one dump request


def _log_path():
    log_spec = os.environ.get("PYPYLOG", "")      # normally already removed by PyPy
    path = os.environ.get("SEBS_JIT_LOG") or (log_spec.rsplit(":", 1)[1] if ":" in log_spec else None)
    return path if path and path != "-" else None


def dump():
    """Final JIT state of this process, without the PYPYLOG file itself.

    The log can grow to hundreds of MB over thousands of iterations, so loading,
    compressing and encoding it in one response gets the container OOM-killed.
    Instead this reports its size (pypylog_file_bytes) and the synthesised
    jit-backend-counts section (pypylog_extra); the client then fetches the file
    piece by piece with dump_log_chunk() and appends pypylog_extra."""
    out = {"mode": MODE, "jit_enabled": not JIT_DISABLED, "iterations": _next_iteration,
           "compilations": _compile_event_count, "hook_overhead_total_ns": _hook_overhead_total_ns,
           "process": process_info(), "jit_snapshot_after": _snapshot(include_loop_run_times=True)}
    with _lock:
        global _events
        out["events"], _events = _events, []          # anything not handed out yet
    log_path = _log_path()
    if log_path:
        if debug_flush is not None:
            try:
                debug_flush()
            except Exception:
                pass
        try:
            out["pypylog_file_bytes"] = os.path.getsize(log_path)
            out["pypylog_path"] = log_path
            after = out["jit_snapshot_after"] or {}
            out["pypylog_extra"] = (_backend_counts_section(after["loop_run_times"])
                                    if after.get("loop_run_times") else "")
        except OSError as exc:
            out["pypylog_error"] = str(exc)
    return json_safe(out)


def dump_log_chunk(offset, size):
    """Bytes [offset, offset+size) of the PYPYLOG file, gzip + base64."""
    log_path = _log_path()
    if not log_path:
        raise OSError("no PYPYLOG file configured (set SEBS_JIT_LOG)")
    offset, size = max(0, int(offset)), max(1, min(int(size), DUMP_CHUNK_MAX))
    with open(log_path, "rb") as f:
        f.seek(offset)
        data = f.read(size)
    return {"offset": offset, "bytes": len(data),
            "gzip_b64": base64.b64encode(gzip.compress(data)).decode("ascii")}
