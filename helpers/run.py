#!/usr/bin/env python3
"""Minimal harness: invoke an OpenFaaS function and write one JSON line per invocation.

Modes (loosely modelled on the SeBS perf-cost experiment):
  warm   1 discarded warm-up call, then N sequential calls
  cold   N times: redeploy the function (new container), wait until ready, then 1 call
  burst  R rounds of N concurrent calls
  jit    JIT study: redeploy (fresh container, with --deploy-env such as SEBS_JIT_TRACE=light),
         then N sequential calls, all recorded (iteration 0 = first call of the process);
         with --jit-dump, finally fetch the process's JIT state and PYPYLOG file
"""
import argparse, base64, gzip, importlib.util, json, os, shutil, subprocess, sys, time, uuid
from concurrent.futures import ThreadPoolExecutor
import requests
import shlex

# The faas-cli command: local.sh points it at helpers/local_faas.py, which plays faasd locally.
FAAS_CLI = shlex.split(os.environ.get("SEBS_FAAS_CLI", "faas-cli"))


def invoke(url, payload, timeout):
    sent = time.time()
    status, error, body, raw = 0, None, {}, ""
    try:
        r = requests.post(url, json=payload, timeout=timeout)
        status = r.status_code
        raw = r.text
        try:
            body = r.json()
        except ValueError:
            error = raw[:500]
        if not r.ok and not error:          # was: `error is None`, which missed empty bodies
            error = "HTTP %d" % status
    except requests.RequestException as e:
        error = str(e)[:500]
    recv = time.time()
    if not isinstance(body, dict):
        body = {}
    result = body.get("result") if isinstance(body.get("result"), dict) else {}
    if status >= 400 and isinstance(result.get("result"), str):   # reason given by base_handler.py
        error = "HTTP %d: %s" % (status, result["result"][:400])
    return {
        "client_send": sent, "client_recv": recv, "client_latency_s": recv - sent,
        "http_status": status, "error": error,
        "function_begin": body.get("begin"), "function_end": body.get("end"),
        "function_time_s": body["results_time"] / 1e6 if "results_time" in body else None,
        "is_cold": body.get("is_cold"), "container_id": body.get("container_id"),
        "request_id": body.get("request_id"),
        "measurement": result.get("measurement", {}),
        "jit": body.get("jit"),       # per-call JIT data, only when SEBS_JIT_TRACE is set
        "_output": result,            # removed before writing unless --keep-output
        "_raw": raw,                  # removed before writing
    }
    
class Progress:
    """One-line progress bar, redrawn in place, only on a terminal, so that log files are
    not filled with it. It goes to stderr, or to the terminal the run_*.sh scripts keep
    open as SEBS_PROGRESS_FD while the rest of the output goes to their log file."""

    def __init__(self, label, total):
        self.label, self.total = label, total
        self.done = self.failed = 0
        self.start = self.drawn = time.time()
        self.out, self.separate = sys.stderr, False
        fd = os.environ.get("SEBS_PROGRESS_FD")
        if fd:
            try:
                self.out, self.separate = os.fdopen(int(fd), "w", closefd=False), True
            except (OSError, ValueError):
                pass
        self.active = self.out.isatty() and total > 0
        self.prefix = os.environ.get("SEBS_STAGE_PREFIX", "")

    @staticmethod
    def _clock(seconds):
        seconds = int(seconds)
        return "%d:%02d:%02d" % (seconds // 3600, seconds // 60 % 60, seconds % 60) if seconds >= 3600 \
            else "%d:%02d" % (seconds // 60, seconds % 60)

    def step(self, ok=True):
        self.done += 1
        self.failed += not ok
        now = time.time()
        if self.active and (self.done == self.total or now - self.drawn >= 0.2):
            self.drawn = now
            self._draw(now)

    def _draw(self, now):
        elapsed = now - self.start
        left = elapsed / self.done * (self.total - self.done) if self.done else 0
        width = max(10, min(40, shutil.get_terminal_size((100, 20)).columns - 75))
        filled = int(width * self.done / self.total)
        line = "%s%s [%s%s] %d/%d %3d%%  %s elapsed, ~%s left" % (
            self.prefix, self.label, "#" * filled, "." * (width - filled), self.done, self.total,
            100 * self.done // self.total, self._clock(elapsed), self._clock(left))
        if self.failed:
            line += "  \033[31m%d failed\033[0m" % self.failed
        self.out.write("\r\033[K" + line)
        self.out.flush()

    def log(self, message):
        """Print a line (also on the terminal, if the output goes to a log) without breaking the bar."""
        if self.active:
            self.out.write("\r\033[K")
        print(message, flush=True)
        if self.separate and self.out.isatty():
            self.out.write(message + "\n")
        if self.active and self.done:
            self._draw(time.time())

    def close(self):
        if self.active and self.done:
            self.out.write("\n")
            self.out.flush()


JIT_DUMP_KEY = "__sebs_jit_dump__"        # must match jit_trace.DUMP_KEY in the function


def _dump_call(url, request, timeout):
    """One dump request; returns (jit_dump payload, None) or (None, error message)."""
    rec = invoke(url, {JIT_DUMP_KEY: request}, timeout)
    try:
        body = json.loads(rec["_raw"]) if rec["_raw"] else {}
    except ValueError:
        body = {}
    if rec["http_status"] == 200 and isinstance(body, dict) and "jit_dump" in body:
        return body, None
    if not rec["_raw"] and rec["http_status"] in (500, 502, 503):
        return None, ("HTTP %s with an empty body: the function process died (most likely "
                      "OOM-killed, see `faas-cli logs` and `journalctl -k | grep -i oom` in the VM)"
                      % rec["http_status"])
    detail = body.get("error") if isinstance(body, dict) and body.get("error") else rec["error"]
    return None, "HTTP %s %s" % (rec["http_status"], detail)


def fetch_jit_dump(url, timeout, chunk_size=8 << 20):
    """Fetch the function's JIT dump: metadata first, then the PYPYLOG file in chunks
    (so the function never holds the whole log in memory). Returns (dump, error)."""
    body, err = _dump_call(url, True, timeout)
    if err:
        return None, err
    dump = body["jit_dump"]
    dump["container_id"] = body.get("container_id")
    total = dump.pop("pypylog_file_bytes", None)       # absent: old image or no PYPYLOG
    extra = dump.pop("pypylog_extra", "")
    if total is not None:
        parts, offset = [], 0
        while offset < total:
            body, err = _dump_call(url, {"log_offset": offset,
                                         "log_size": min(chunk_size, total - offset)}, timeout)
            if err:
                dump["pypylog_error"] = "log chunk at offset %d: %s" % (offset, err)
                break
            data = gzip.decompress(base64.b64decode(body["jit_dump"]["gzip_b64"]))
            if not data:
                dump["pypylog_error"] = "log ended at %d bytes, expected %d" % (offset, total)
                break
            parts.append(data)
            offset += len(data)
            print("  JIT log: %.1f / %.1f MB" % (offset / 1e6, total / 1e6))
        else:
            log = b"".join(parts) + extra.encode()
            dump["pypylog_bytes"] = len(log)
            dump["pypylog_gzip_b64"] = base64.b64encode(gzip.compress(log)).decode("ascii")
    return dump, None


def run_capture(cmd, timeout=30):
    """Run cmd and return (stdout, stderr), keeping partial output if it times out."""
    def dec(b):
        return b.decode(errors="replace") if isinstance(b, bytes) else (b or "")
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return p.stdout, p.stderr
    except subprocess.TimeoutExpired as e:
        return dec(e.stdout), dec(e.stderr) + "\n(timed out after %ds, output above is partial)" % timeout
    except OSError as e:
        return "", "could not run %s: %s" % (cmd[0], e)


def dump_logs(gateway, name, lines=100):
    """Print the function's recent container logs via faas-cli (best effort)."""
    print("\n===== faas-cli logs %s (last %d lines) =====" % (name, lines))
    out, err = run_capture(FAAS_CLI + ["logs", name, "--gateway", gateway, "--lines", str(lines)])
    print(out.strip() or "(no stdout)")
    if err.strip():
        print("--- stderr ---\n" + err.strip())
    print("===== end logs =====\n")


def dump_vm_diagnostics(ssh, name):
    """Run the faasd-side diagnostics inside the VM over SSH."""
    if not ssh:
        print("(no --vm-ssh given, skipping VM diagnostics)")
        return
    q = shlex.quote(name)
    cmds = [
        "sudo journalctl -t openfaas-fn:%s -n 100 --no-pager" % q,
        "sudo journalctl -u faasd-provider -n 50 --no-pager",
        "sudo ctr -n openfaas-fn task ls",
        "sudo dmesg | grep -i -E 'oom|killed process' | tail -20",
        "free -h",
    ]
    ssh_cmd = ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10"] + shlex.split(ssh)
    for c in cmds:
        print("\n===== VM: %s =====" % c)
        out, err = run_capture(ssh_cmd + [c])
        print(out.strip() or "(no output)")
        if err.strip():
            print("--- stderr ---\n" + err.strip())
    print("\n===== end VM diagnostics =====\n")

def force_cold(stack, gateway, name, extra_env=()):
    """Re-deploy with a changed env var so faasd replaces the container (SeBS does the same trick)."""
    env_args = []
    for item in ["SEBS_COLD_TOKEN=" + uuid.uuid4().hex[:8], *extra_env]:
        env_args += ["--env", item]
    subprocess.run(FAAS_CLI + ["deploy", "-f", stack, "--gateway", gateway, "--filter", name] + env_args,
                   check=True)


def wait_ready(stack, gateway, name, timeout=90):
    end = time.time() + timeout
    while time.time() < end:
        out = subprocess.run(FAAS_CLI + ["describe", name, "-f", stack, "--gateway", gateway],
                             capture_output=True, text=True).stdout
        if "Ready" in out:
            return
        time.sleep(0.5)
    raise RuntimeError("function did not become ready")

def invoke_when_up(url, payload, timeout, max_wait=180):
    """Like invoke(), but if the function's HTTP server isn't listening yet
    (the watchdog answers with an empty 5xx), wait and retry."""
    deadline = time.time() + max_wait
    retries = 0
    while True:
        rec = invoke(url, payload, timeout)
        not_up = rec["http_status"] in (500, 502, 503) and not rec["_raw"]
        if not not_up or time.time() > deadline:
            rec["startup_retries"] = retries
            return rec
        retries += 1
        time.sleep(0.5)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--gateway", required=True, help="e.g. http://127.0.0.1:8080")
    ap.add_argument("--function", required=True, help="function name in the stack file")
    ap.add_argument("--stack", default="stack.yaml")
    ap.add_argument("--input", default="input.json")
    ap.add_argument("--benchmark", required=True, help="label stored in every record, e.g. 110.dynamic-html")
    ap.add_argument("--mode", choices=["warm", "cold", "burst", "jit"], required=True)
    ap.add_argument("-n", type=int, default=50, help="calls (warm/cold) or concurrency (burst)")
    ap.add_argument("--rounds", type=int, default=5, help="burst rounds")
    ap.add_argument("--settle", type=float, default=1.0, help="seconds to wait after 'ready' in cold mode (not counted in client latency)")
    ap.add_argument("--timeout", type=float, default=300)
    ap.add_argument("--out", default="results.jsonl")
    ap.add_argument("--keep-output", action="store_true", help="store the function output in the log")
    ap.add_argument("--input-module", help="path to the benchmark's input.py to validate the first output")
    ap.add_argument("--data-dir", default=None)
    ap.add_argument("--vm-ssh", default=None, help='how to reach the faasd VM, e.g. "ubuntu@192.168.64.5" or "-p 2222 user@127.0.0.1"')
    ap.add_argument("--deploy-env", action="append", default=[], metavar="KEY=VALUE",
                    help="jit mode: extra environment for the fresh deployment (repeatable)")
    ap.add_argument("--jit-dump", metavar="PATH",
                    help="jit mode: after the calls, write the function's JIT dump (final counters, "
                         "events, PYPYLOG) to PATH as JSON")
    ap.add_argument("--max-failures", type=int, default=0,
                    help="jit mode: stop and exit with an error once more than this many calls "
                         "failed (default 0; -1 = never stop)")
    a = ap.parse_args()

    payload = json.load(open(a.input))
    url = "%s/function/%s" % (a.gateway.rstrip("/"), a.function)
    run_id = uuid.uuid4().hex[:8]
    records = []
    dump_error = None
    failures, failure_error = 0, None

    def add(rec, **extra):
        rec.update(benchmark=a.benchmark, mode=a.mode, run_id=run_id, **extra)
        records.append(rec)

    if a.mode == "warm":
        add(invoke_when_up(url, payload, a.timeout), idx=-1, warmup=True)
        bar = Progress("warm calls", a.n)
        for i in range(a.n):
            rec = invoke_when_up(url, payload, a.timeout)
            add(rec, idx=i, warmup=False)
            bar.step(rec["http_status"] == 200)
        bar.close()
    elif a.mode == "cold":
        bar = Progress("cold calls (redeploy each)", a.n)
        for i in range(a.n):
            t0 = time.time()
            force_cold(a.stack, a.gateway, a.function)
            wait_ready(a.stack, a.gateway, a.function)
            time.sleep(a.settle)
            rec = invoke_when_up(url, payload, a.timeout)
            rec["cold_total_s"] = rec["client_recv"] - t0       # deploy + ready + settle + first call
            add(rec, idx=i, warmup=False)
            bar.step(rec["http_status"] == 200)
        bar.close()
    elif a.mode == "jit":
        force_cold(a.stack, a.gateway, a.function, a.deploy_env)
        wait_ready(a.stack, a.gateway, a.function)
        time.sleep(a.settle)
        bar = Progress("jit calls (%s)" % a.function, a.n)
        for i in range(a.n):
            rec = invoke_when_up(url, payload, a.timeout)
            if rec["http_status"] == 200 and rec["jit"] is None:
                raise SystemExit("ERROR: the response has no 'jit' data: is SEBS_JIT_TRACE set "
                                 "(--deploy-env) and the image built with the current base_handler.py?")
            add(rec, idx=i, warmup=False, deploy_env=a.deploy_env)
            bar.step(rec["http_status"] == 200)
            if (not bar.active or bar.separate) and (i % 50 == 0 or i == a.n - 1):   # for logs
                print("  jit call %d/%d: %.2f ms" % (i + 1, a.n, (rec["function_time_s"] or 0) * 1e3))
            if rec["http_status"] != 200:
                failures += 1
                bar.log("  WARNING: jit call %d/%d failed: %s" % (i + 1, a.n, rec["error"]))
                if 0 <= a.max_failures < failures:
                    failure_error = ("stopped at call %d/%d: %d failed call(s), --max-failures is %d; "
                                     "last error: %s" % (i + 1, a.n, failures, a.max_failures, rec["error"]))
                    break
        bar.close()
        if a.jit_dump and not failure_error:   # failures are reported after the records are written, not instead
            dump, err = fetch_jit_dump(url, a.timeout)
            if err:
                dump_error = "JIT dump request failed: " + err
            else:
                with open(a.jit_dump, "w") as f:
                    json.dump(dump, f)
                print("JIT dump written to %s" % a.jit_dump)
                if dump.get("pypylog_error"):
                    print("WARNING: PYPYLOG not included in the dump: %s" % dump["pypylog_error"])
    else:  # burst
        bar = Progress("burst calls (%d rounds of %d)" % (a.rounds, a.n), a.rounds * a.n)
        for rnd in range(a.rounds):
            with ThreadPoolExecutor(max_workers=a.n) as ex:
                for i, rec in enumerate(ex.map(lambda _: invoke_when_up(url, payload, a.timeout), range(a.n))):
                    add(rec, idx=i, round=rnd, warmup=False)
                    bar.step(rec["http_status"] == 200)
        bar.close()

    if a.input_module:   # validate the first successful output with the benchmark's own checker
        spec = importlib.util.spec_from_file_location("bench_input", a.input_module)
        mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
        first = next((r for r in records if r["http_status"] == 200), None)
        verdict = mod.validate_output(a.data_dir, payload, first["_output"], "python", None) if first else "no successful call"
        print("validate_output:", "OK" if verdict is None else verdict)
        if first is None:
            for i, record in enumerate(records, start=1):
                print("failed call %d: HTTP status %s; error: %s" % (
                    i, record["http_status"], record["error"] or "no error details"))
                if record["_raw"]:
                    print("raw response body: %s" % record["_raw"][:1000])
                if record["_output"]:
                    print("response body:")
                    print(json.dumps(record["_output"], indent=2, default=str))
            dump_logs(a.gateway, a.function)
            dump_vm_diagnostics(a.vm_ssh, a.function)

    with open(a.out, "a") as f:
        for r in records:
            out = r.pop("_output")
            r.pop("_raw")
            if a.keep_output:
                r["output"] = out
            f.write(json.dumps(r, default=str) + "\n")

    ok = [r for r in records if r["http_status"] == 200]
    print("%d/%d calls OK, results appended to %s (run_id %s)" % (len(ok), len(records), a.out, run_id))
    if a.mode == "cold" and ok and not all(r["is_cold"] for r in ok):
        print("WARNING: some 'cold' calls were served by a warm container - redeploy did not replace it")
    if failure_error:
        dump_logs(a.gateway, a.function, lines=30)
        raise SystemExit("ERROR: " + failure_error)
    if dump_error:
        dump_logs(a.gateway, a.function, lines=30)
        raise SystemExit("ERROR: " + dump_error)


if __name__ == "__main__":
    main()
