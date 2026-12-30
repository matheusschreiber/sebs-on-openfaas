#!/usr/bin/env python3
"""Convert a `run.py --mode jit` results file into the layout of local-benchmarks,
so that plotting.py (this repo's copy of local-benchmarks/plotting.py) can be used on OpenFaaS runs.

Input:   results.jsonl written by run.py --mode jit (one line per call, each with the
         `jit` field returned by the function), and optionally the --jit-dump JSON.
Output:  OUTDIR/timings.jsonl, jit_events.jsonl, jit_stats.json and, if the dump
         carries a PYPYLOG file, jit.log (see local-benchmarks/tracing_pypy.py).

Differences from the local study:
  - one iteration = one HTTP request served by the same container (process);
    duration_ns is the wrapper's results_time (JSON parsing + benchmark call),
    not the client latency (which is kept as client_latency_ns);
  - jit.log has no jit-summary section (PyPy writes it at process exit, which never
    happens for a running function); its jit-backend-counts section is rebuilt from
    the loop_run_times counters at dump time.
"""
import argparse
import base64
import gzip
import json
import sys
from collections import Counter
from pathlib import Path


def read_jsonl(path):
    with open(path) as f:
        return [json.loads(line) for line in f if line.strip()]


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("results", help="results.jsonl of run.py --mode jit")
    ap.add_argument("--dump", help="JSON written by run.py --jit-dump (optional)")
    ap.add_argument("--runtime-label", required=True, help="e.g. pypy-jit, pypy-nojit, pypy-detailed")
    ap.add_argument("--input-size", default="test")
    ap.add_argument("--outdir", required=True)
    a = ap.parse_args()

    rows = [r for r in read_jsonl(a.results) if r.get("mode") == "jit"]
    if not rows:
        sys.exit("no jit-mode records in %s" % a.results)
    run_id = rows[-1]["run_id"]                       # the file may hold several runs: use the last
    rows = sorted((r for r in rows if r["run_id"] == run_id), key=lambda r: r["idx"])
    containers = {r.get("container_id") for r in rows if r.get("container_id")}
    if len(containers) > 1:
        print("WARNING: calls were served by %d containers; iterations are per container" % len(containers),
              file=sys.stderr)
    dump = json.load(open(a.dump)) if a.dump else None
    benchmark = rows[0]["benchmark"]

    out = Path(a.outdir)
    out.mkdir(parents=True, exist_ok=True)

    events, process = [], None
    with open(out / "timings.jsonl", "w") as timings:
        for r in rows:
            jit = r.get("jit") or {}
            for e in jit.get("events") or []:
                events.append({**e, "benchmark": benchmark})
            if jit.get("process"):
                process = jit["process"]
            ok = r.get("http_status") == 200 and r.get("function_time_s") is not None
            before, after = jit.get("compilations_before", 0), jit.get("compilations_after", 0)
            timings.write(json.dumps({
                "runtime": a.runtime_label,
                "benchmark": benchmark,
                "input_size": a.input_size,
                "iteration": jit.get("iteration", r["idx"]),
                "duration_ns": int(r["function_time_s"] * 1e9) if ok else None,
                "client_latency_ns": int(r["client_latency_s"] * 1e9),
                "success": ok,
                "error": r.get("error"),
                "is_cold": r.get("is_cold"),
                "container_id": r.get("container_id"),
                "compilations_before": before,
                "compilations_after": after,
                "compiled_during_iteration": after > before,
                "compilations_during_iteration": after - before,
                "hook_overhead_ns": jit.get("hook_overhead_ns", 0),
                "counters": jit.get("counters"),
                "counter_times": jit.get("counter_times"),
            }) + "\n")

    if dump:
        events += [{**e, "benchmark": benchmark} for e in dump.get("events") or []]
        process = process or dump.get("process")
    events.sort(key=lambda e: e.get("timestamp_ns", 0))
    with open(out / "jit_events.jsonl", "w") as f:
        for e in events:
            f.write(json.dumps(e) + "\n")

    kinds = Counter(e.get("compilation_type", "unknown") for e in events if e.get("event") == "compile")
    process = process or {}
    after_snapshot = (dump or {}).get("jit_snapshot_after")
    if after_snapshot is None:                       # fall back to the last per-call counters
        last = (rows[-1].get("jit") or {})
        if last.get("counters") is not None:
            after_snapshot = {"counters": last["counters"], "counter_times": last["counter_times"]}
    stats = {
        "runtime": a.runtime_label,
        "benchmark": benchmark,
        "input_size": a.input_size,
        "iterations": len(rows),
        "platform": "openfaas",
        "container_ids": sorted(containers),
        "jit_statistics_available": bool(after_snapshot and any(
            isinstance(v, (int, float)) and v for v in (after_snapshot.get("counters") or {}).values())),
        "jit_defaults": process.get("jit_defaults") or {},
        "environment": {k: process.get(k) for k in
                        ("python", "pypy_version_info", "fprocess", "PYPYLOG", "SEBS_JIT_LOG", "hook_operations")},
        "deploy_env": rows[0].get("deploy_env"),
        "compilation_summary": {
            "total_compilations": sum(kinds.values()),
            "compilation_types": dict(kinds),
            "trace_aborts": sum(e.get("event") == "trace_abort" for e in events),
            "trace_too_long": sum(e.get("event") == "trace_too_long" for e in events),
            "total_hook_overhead_ns": sum(e.get("hook_overhead_ns", 0) for e in events),
        },
        "jit_snapshot_before": process.get("jit_snapshot_before"),
        "jit_snapshot_after": after_snapshot,
    }
    (out / "jit_stats.json").write_text(json.dumps(stats, indent=2, default=str))

    if dump and dump.get("pypylog_gzip_b64"):
        (out / "jit.log").write_bytes(gzip.decompress(base64.b64decode(dump["pypylog_gzip_b64"])))
    elif dump and dump.get("pypylog_error"):
        print("WARNING: the function could not read its PYPYLOG file: %s" % dump["pypylog_error"], file=sys.stderr)

    print("%s: %d iterations, %d JIT events -> %s" % (a.runtime_label, len(rows), len(events), out))


if __name__ == "__main__":
    main()
