#!/usr/bin/env python3
"""Local stand-in for faasd, used by local.sh: the functions run as local PyPy processes.

    local_faas.py gateway --port P --state DIR --staging DIR --python PYPY --stack FILE
        HTTP gateway on 127.0.0.1:P. POST /function/<name> goes to that function's process,
        started on first use with the staged code (DIR/<prefix>, imported as `function`, as in
        the OpenFaaS template) and replaced by a new one after each deploy: a fresh process
        is the local equivalent of a fresh container. Functions ending in -nojit run with
        "pypy --jit off". Their environment: the function's `environment:` in the stack file,
        then the --env values of the last deploy.

    local_faas.py cli <faas-cli arguments>
        The faas-cli subcommands helpers/run.py and helpers/jit_study.sh use (deploy, describe,
        logs, up, version), on the gateway whose state directory is $SEBS_LOCAL_STATE.

    local_faas.py backend PKG_DIR PORT
        One function process (started by the gateway, under PyPy).

Requests are served one at a time by each function process.
"""
import fnmatch
import http.client
import json
import os
import re
import signal
import socket
import subprocess
import sys
import time
from http.server import BaseHTTPRequestHandler, HTTPServer, ThreadingHTTPServer

HERE = os.path.abspath(__file__)


# ---------------------------------------------------------------- stack file

def stack_functions(stack):
    """{function name: {env var: value}} from the stack file's `environment:` blocks.
    (A small reader for the layout of benchmarks/*/stack.yaml, to avoid needing PyYAML.)"""
    functions, current, in_env = {}, None, False
    for line in open(stack):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        indent = len(line) - len(line.lstrip())
        m = re.match(r"^  ([\w.-]+):\s*$", line)
        if m and indent == 2:
            current, in_env = m.group(1), False
            functions[current] = {}
            continue
        if current is None:
            continue
        if indent == 4:
            in_env = line.strip() == "environment:"
            continue
        if in_env and indent >= 6:
            key, _, value = line.strip().partition(":")
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            functions[current][key.strip()] = value
    return functions


# ---------------------------------------------------------------- function process

def backend(pkg_dir, port):
    sys.path.insert(0, pkg_dir)
    from function import handler   # noqa: E402  (the staged code, as in the template)

    class Event:
        def __init__(self, body, headers, path):
            self.body, self.headers, self.method, self.query, self.path = body, headers, "POST", {}, path

    class Context:
        hostname = socket.gethostname()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            res = handler.handle(Event(body, self.headers, self.path), Context())
            if not isinstance(res, dict):
                res = {"body": res}
            out = res.get("body", "")
            out = out.encode() if isinstance(out, str) else (out or b"")
            self.send_response(res.get("statusCode", 200))
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

    HTTPServer(("127.0.0.1", port), Handler).serve_forever()


# ---------------------------------------------------------------- gateway

def gateway(port, state, staging, python, stack):
    functions = stack_functions(stack)
    procs = {}   # name -> (deploy stamp, process, port)

    def free_port():
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        p = s.getsockname()[1]
        s.close()
        return p

    def stop(name):
        if name in procs:
            proc = procs.pop(name)[1]
            proc.terminate()
            try:
                proc.wait(5)
            except subprocess.TimeoutExpired:
                proc.kill()

    def start(name):
        deploy_file = os.path.join(state, name + ".deploy.json")
        stamp = os.path.getmtime(deploy_file) if os.path.exists(deploy_file) else 0
        if name in procs and procs[name][0] == stamp and procs[name][1].poll() is None:
            return procs[name][2]
        stop(name)
        env = {k: v for k, v in os.environ.items() if k not in ("PYTHONPATH", "PYTHONHOME", "VIRTUAL_ENV")}
        env.update(functions.get(name, {}))
        if stamp:
            env.update(json.load(open(deploy_file)))
        nojit = name.endswith("-nojit")
        # As in the images: fprocess tells base_jit_trace.py whether PyPy runs with --jit off.
        env["fprocess"] = "pypy3 --jit off index.py" if nojit else "pypy3 index.py"
        pkg = os.path.join(state, "pkg", name)
        os.makedirs(pkg, exist_ok=True)
        link = os.path.join(pkg, "function")
        if os.path.islink(link):
            os.remove(link)
        os.symlink(os.path.join(staging, name.rsplit("-pypy-", 1)[0]), link)
        p = free_port()
        log = open(os.path.join(state, name + ".log"), "ab")
        cmd = [python] + (["--jit", "off"] if nojit else []) + [HERE, "backend", pkg, str(p)]
        proc = subprocess.Popen(cmd, env=env, cwd=pkg, stdout=log, stderr=subprocess.STDOUT)
        deadline = time.time() + 60
        while time.time() < deadline and proc.poll() is None:
            try:
                socket.create_connection(("127.0.0.1", p), 0.2).close()
                break
            except OSError:
                time.sleep(0.05)
        procs[name] = (stamp, proc, p)
        return p

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, code, out=b""):
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(out)))
            self.end_headers()
            self.wfile.write(out)

        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            if not self.path.startswith("/function/"):
                return self.reply(404)
            name = self.path[len("/function/"):].split("?")[0].strip("/")
            if name not in functions:
                return self.reply(404, b'{"error": "unknown function"}')
            c = http.client.HTTPConnection("127.0.0.1", start(name), timeout=300)
            try:
                c.request("POST", "/", body=body, headers={"Content-Type": "application/json"})
                r = c.getresponse()
                self.reply(r.status, r.read())
            except (OSError, http.client.HTTPException):
                # Not listening or died during the call: an empty 5xx, which helpers/run.py
                # treats as "not up yet" and retries for a while (the process is restarted).
                self.reply(502)
            finally:
                c.close()

    server = ThreadingHTTPServer(("127.0.0.1", port), Handler)

    def shutdown(*_):
        for name in list(procs):
            stop(name)
        sys.exit(0)

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)
    try:
        server.serve_forever()
    finally:
        for name in list(procs):
            stop(name)


# ---------------------------------------------------------------- faas-cli

def cli(args):
    state = os.environ.get("SEBS_LOCAL_STATE")
    if not state:
        sys.exit("SEBS_LOCAL_STATE is not set (local_faas.py cli is meant to be run by local.sh)")
    command = args[0] if args else ""

    def option(name, many=False):
        values = [args[i + 1] for i, a in enumerate(args[:-1]) if a == name]
        return values if many else (values[0] if values else None)

    if command == "deploy":
        stack, pattern = option("-f"), option("--filter") or "*"
        env = dict(item.split("=", 1) for item in option("--env", many=True))
        for name in stack_functions(stack):
            if fnmatch.fnmatch(name, pattern):
                # A new deploy file = a new process at the next call (like a new container).
                with open(os.path.join(state, name + ".deploy.json"), "w") as f:
                    json.dump(env, f)
                print("Deployed (locally): %s" % name)
    elif command == "describe":
        print("Name: %s\nStatus: Ready" % args[1])
    elif command == "logs":
        lines = int(option("--lines") or 100)
        path = os.path.join(state, args[1] + ".log")
        if os.path.exists(path):
            sys.stdout.write("".join(open(path, errors="replace").readlines()[-lines:]))
    elif command in ("up", "version"):
        print("local mode: no faasd (%s ignored)" % command)
    else:
        sys.exit("local_faas.py cli: unsupported command %r" % command)


def main():
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    mode = sys.argv[1]
    if mode == "backend":
        backend(sys.argv[2], int(sys.argv[3]))
    elif mode == "cli":
        cli(sys.argv[2:])
    elif mode == "gateway":
        import argparse
        ap = argparse.ArgumentParser()
        ap.add_argument("--port", type=int, required=True)
        ap.add_argument("--state", required=True)
        ap.add_argument("--staging", required=True)
        ap.add_argument("--python", required=True)
        ap.add_argument("--stack", required=True)
        a = ap.parse_args(sys.argv[2:])
        gateway(a.port, a.state, a.staging, a.python, a.stack)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
