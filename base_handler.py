# OpenFaaS wrapper for SeBS benchmarks (python3-http / python3-http-debian templates).
# Adapted from benchmarks/wrappers/openwhisk/python/__main__.py in the SeBS repository.
import datetime
import json
import socket
import threading
import traceback

# Must come before function.py: registers the PyPy JIT hooks (if SEBS_JIT_TRACE is set)
# so that JIT activity while importing the benchmark is recorded as setup (iteration -1).
from . import jit_trace
from .function import handler as benchmark_handler   # the unmodified SeBS benchmark (function.py)

_lock = threading.Lock()
_first_request = True


def _is_cold():
    """True only for the first request served by this process (= this container)."""
    global _first_request
    with _lock:
        cold, _first_request = _first_request, False
    return cold


def _json_response(status, body):
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json"},
        "body": json.dumps(body, default=str),
    }


def handle(event, context):
    # JIT study only: return the process's final JIT state and PYPYLOG file instead of
    # running the benchmark (not an iteration, does not consume the cold start).
    #   {"__sebs_jit_dump__": true}                                  -> metadata (jit_trace.dump)
    #   {"__sebs_jit_dump__": {"log_offset": N, "log_size": M}}      -> a chunk of the PYPYLOG file
    if jit_trace.MODE is not None and event.body and jit_trace.DUMP_KEY.encode() in event.body:
        try:
            request = json.loads(event.body).get(jit_trace.DUMP_KEY)
        except (ValueError, AttributeError):
            request = None
        if request:
            try:
                if isinstance(request, dict) and "log_offset" in request:
                    payload = jit_trace.dump_log_chunk(request["log_offset"],
                                                       request.get("log_size", 8 << 20))
                else:
                    payload = jit_trace.dump()
            except Exception as e:                           # answer with the reason, not an empty 500
                return _json_response(500, {"container_id": socket.gethostname(),
                                            "error": "JIT dump failed: %r" % e,
                                            "trace": traceback.format_exc()})
            return _json_response(200, {"container_id": socket.gethostname(), "jit_dump": payload})

    jit_state = jit_trace.begin_request()                    # None unless SEBS_JIT_TRACE is set
    begin = datetime.datetime.now()
    is_cold = _is_cold()
    status = 200
    try:
        inputs = json.loads(event.body) if event.body else {}
        ret = benchmark_handler(inputs)
        log_data = {"result": ret["result"]}
        if "measurement" in ret:
            log_data["measurement"] = ret["measurement"]
    except Exception as e:                                   # report failures instead of crashing
        status = 500
        log_data = {"result": f"Error - invocation failed! Reason: {e}",
                    "trace": traceback.format_exc()}
    end = datetime.datetime.now()

    body = {
        "begin": begin.timestamp(),                          # epoch seconds (float)
        "end": end.timestamp(),
        "results_time": (end - begin) / datetime.timedelta(microseconds=1),   # microseconds, as in SeBS
        "is_cold": is_cold,
        "container_id": socket.gethostname(),
        "request_id": event.headers.get("X-Call-Id") if event.headers else None,
        "result": log_data,
    }
    if jit_state is not None:                                # collected after `end`: not timed
        body["jit"] = jit_trace.end_request(jit_state)
    return _json_response(status, body)