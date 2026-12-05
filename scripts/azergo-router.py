#!/usr/bin/env python3
"""azergo-router: the local endpoint Claude Code talks to under claude-ergo.

It looks at the model each request names and sends it one of two ways:

* Models the launcher serves locally (Amazon Ergo, and Claude on Bedrock if you chose that)
  go to the LiteLLM proxy this router starts as a child process. They must carry the
  launcher's local key (x-azergo-key header, x-api-key or Authorization: Bearer). The
  caller's own credentials are removed before the request reaches LiteLLM.
* Everything else (claude-opus-*, claude-sonnet-*, ...) goes unchanged to Anthropic, signed
  with whatever Claude Code itself sends: your Claude subscription sign-in or your own
  Anthropic API key. The router never stores, logs or rewrites those credentials, and it
  removes the local key before the request leaves this machine.

Only the Python standard library is used. Usage:

    python azergo-router.py --port 4000 --upstream-port 4001 --key-file ~/.azergo/master_key \
        --local-models global.amazon.ergo-1.0[,more] [--anthropic-url https://api.anthropic.com] \
        -- <command that starts LiteLLM on --upstream-port>
"""

import argparse
import hmac
import http.client
import json
import os
import signal
import subprocess
import sys
import threading
import time
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HOP_BY_HOP = {
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
    "trailers", "transfer-encoding", "upgrade", "host", "content-length",
}
LOCAL_KEY_HEADER = "x-azergo-key"
TIMEOUT = 900  # seconds; long streamed answers and Ergo's reasoning can take a while

ARGS = None
MASTER_KEY = ""
LOCAL_MODELS = set()
ANTHROPIC = None  # parsed URL
DEBUG = bool(os.environ.get("AZERGO_ROUTER_DEBUG"))  # logs method, path and route only, never headers or bodies


def log(msg):
    sys.stderr.write("[azergo-router] %s\n" % msg)
    sys.stderr.flush()


def is_local_model(model):
    if not isinstance(model, str) or not model:
        return False
    m = model.strip()
    if m.endswith("[1m]"):
        m = m[:-4]
    return m in LOCAL_MODELS


def presented_keys(headers):
    keys = []
    v = headers.get(LOCAL_KEY_HEADER)
    if v:
        keys.append(v.strip())
    v = headers.get("x-api-key")
    if v:
        keys.append(v.strip())
    v = headers.get("authorization")
    if v and v.lower().startswith("bearer "):
        keys.append(v[7:].strip())
    return keys


def has_local_key(headers):
    return any(hmac.compare_digest(k.encode(), MASTER_KEY.encode()) for k in presented_keys(headers))


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "azergo-router"

    def log_message(self, fmt, *args):  # quiet: no request lines with headers or paths in logs
        pass

    # ---- helpers -------------------------------------------------------------------------
    def read_body(self):
        te = (self.headers.get("transfer-encoding") or "").lower()
        if "chunked" in te:
            chunks = []
            while True:
                line = self.rfile.readline().strip()
                size = int(line.split(b";")[0] or b"0", 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""):
                        pass
                    break
                chunks.append(self.rfile.read(size))
                self.rfile.readline()
            return b"".join(chunks)
        n = int(self.headers.get("content-length") or 0)
        return self.rfile.read(n) if n > 0 else b""

    def send_json(self, status, obj):
        data = json.dumps(obj).encode()
        self.send_response(status)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def error(self, status, kind, message):
        self.send_json(status, {"type": "error", "error": {"type": kind, "message": message}})

    def relay(self, conn, path, body, headers):
        try:
            conn.request(self.command, path, body=body if body or self.command in ("POST", "PUT", "PATCH") else None,
                         headers=headers)
            resp = conn.getresponse()
        except Exception as e:  # upstream unreachable
            self.error(502, "api_error", "azergo-router could not reach the upstream: %s" % e)
            return
        try:
            self.send_response(resp.status, resp.reason)
            length = resp.getheader("content-length")
            for k, v in resp.getheaders():
                if k.lower() not in HOP_BY_HOP:
                    self.send_header(k, v)
            chunked = length is None and self.command != "HEAD" and resp.status not in (204, 304)
            if chunked:
                self.send_header("transfer-encoding", "chunked")
            elif length is not None:
                self.send_header("content-length", length)
            self.end_headers()
            if self.command == "HEAD":
                return
            while True:
                data = resp.read1(65536) if hasattr(resp, "read1") else resp.read(65536)
                if not data:
                    break
                if chunked:
                    self.wfile.write(b"%x\r\n%s\r\n" % (len(data), data))
                else:
                    self.wfile.write(data)
                self.wfile.flush()
            if chunked:
                self.wfile.write(b"0\r\n\r\n")
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            pass  # client went away (e.g. the user pressed Esc mid-stream)
        finally:
            conn.close()

    def base_headers(self):
        out = {}
        for k, v in self.headers.items():
            if k.lower() not in HOP_BY_HOP and k.lower() != LOCAL_KEY_HEADER:
                out[k] = v
        return out

    # ---- routing -------------------------------------------------------------------------
    def to_local(self, body):
        if not has_local_key(self.headers):
            self.error(401, "authentication_error",
                       "azergo-router: requests for local models must carry the claude-ergo key.")
            return
        h = self.base_headers()
        for k in list(h):
            if k.lower() in ("authorization", "x-api-key"):
                del h[k]
        h["Authorization"] = "Bearer " + MASTER_KEY
        h["Host"] = "127.0.0.1:%d" % ARGS.upstream_port
        conn = http.client.HTTPConnection("127.0.0.1", ARGS.upstream_port, timeout=TIMEOUT)
        self.relay(conn, self.path, body, h)

    def to_anthropic(self, body):
        h = self.base_headers()
        # Never pass the local key on to Anthropic (ergo mode sends it as the auth token).
        for k in list(h):
            if k.lower() in ("authorization", "x-api-key"):
                v = h[k]
                tok = v[7:].strip() if v.lower().startswith("bearer ") else v.strip()
                if hmac.compare_digest(tok.encode(), MASTER_KEY.encode()):
                    del h[k]
        h["Host"] = ANTHROPIC.netloc
        prefix = ANTHROPIC.path.rstrip("/")
        if ANTHROPIC.scheme == "https":
            conn = http.client.HTTPSConnection(ANTHROPIC.hostname, ANTHROPIC.port or 443, timeout=TIMEOUT)
        else:
            conn = http.client.HTTPConnection(ANTHROPIC.hostname, ANTHROPIC.port or 80, timeout=TIMEOUT)
        self.relay(conn, prefix + self.path, body, h)

    def local_model_entry(self, m):
        return {"type": "model", "id": m, "display_name": m, "created_at": "2026-01-01T00:00:00Z",
                "object": "model", "created": 1767225600, "owned_by": "azergo"}

    def fetch_anthropic_models(self):
        """Anthropic's model list for the caller's own credentials, or [] when it cannot be read."""
        h = self.base_headers()
        for k in list(h):
            if k.lower() in ("authorization", "x-api-key"):
                v = h[k]
                tok = v[7:].strip() if v.lower().startswith("bearer ") else v.strip()
                if hmac.compare_digest(tok.encode(), MASTER_KEY.encode()):
                    del h[k]
            elif k.lower() == "accept-encoding":
                del h[k]
        if not any(k.lower() in ("authorization", "x-api-key") for k in h):
            return []
        h["Host"] = ANTHROPIC.netloc
        try:
            cls = http.client.HTTPSConnection if ANTHROPIC.scheme == "https" else http.client.HTTPConnection
            conn = cls(ANTHROPIC.hostname, ANTHROPIC.port, timeout=30)
            conn.request("GET", ANTHROPIC.path.rstrip("/") + self.path, headers=h)
            resp = conn.getresponse()
            data = resp.read()
            conn.close()
            if resp.status == 200:
                return json.loads(data).get("data") or []
        except Exception:
            pass
        return []

    def models(self, path):
        """Claude Code checks the model it is asked to use against /v1/models. List the local
        models next to whatever Anthropic lists for the caller's own sign-in."""
        if path == "/v1/models":
            data = [m for m in self.fetch_anthropic_models() if m.get("id") not in LOCAL_MODELS]
            data += [self.local_model_entry(m) for m in sorted(LOCAL_MODELS)]
            self.send_json(200, {"data": data, "object": "list", "has_more": False,
                                 "first_id": data[0]["id"] if data else None,
                                 "last_id": data[-1]["id"] if data else None})
            return True
        mid = urllib.parse.unquote(path[len("/v1/models/"):])
        if is_local_model(mid):
            self.send_json(200, self.local_model_entry(mid))
            return True
        return False

    def route(self):
        path = self.path.split("?", 1)[0]
        if DEBUG:
            log("%s %s" % (self.command, path))
        if self.command == "GET" and (path == "/v1/models" or path.startswith("/v1/models/")):
            if self.models(path):
                return
        if path.startswith("/health"):
            conn = http.client.HTTPConnection("127.0.0.1", ARGS.upstream_port, timeout=10)
            self.relay(conn, self.path, b"", {"Host": "127.0.0.1"})
            return
        if path == "/azergo/router":
            self.send_json(200, {"router": "azergo", "local_models": sorted(LOCAL_MODELS)})
            return
        body = self.read_body()
        model = None
        if body and "json" in (self.headers.get("content-type") or "json").lower():
            try:
                parsed = json.loads(body)
                if isinstance(parsed, dict):
                    model = parsed.get("model")
            except ValueError:
                pass
        if DEBUG:
            log("  model=%r -> %s" % (model, "local" if is_local_model(model) else "anthropic"))
        if is_local_model(model):
            self.to_local(body)
        else:
            self.to_anthropic(body)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = do_HEAD = do_OPTIONS = route


def main():
    global ARGS, MASTER_KEY, LOCAL_MODELS, ANTHROPIC
    argv = sys.argv[1:]
    child = []
    if "--" in argv:
        i = argv.index("--")
        argv, child = argv[:i], argv[i + 1:]
    p = argparse.ArgumentParser()
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--upstream-port", type=int, required=True)
    p.add_argument("--key-file", required=True)
    p.add_argument("--local-models", required=True)
    p.add_argument("--anthropic-url", default="https://api.anthropic.com")
    ARGS = p.parse_args(argv)
    with open(os.path.expanduser(ARGS.key_file), encoding="ascii") as f:
        MASTER_KEY = f.read().strip()
    if not MASTER_KEY:
        sys.exit("azergo-router: empty key file")
    LOCAL_MODELS = {m.strip() for m in ARGS.local_models.split(",") if m.strip()}
    ANTHROPIC = urllib.parse.urlparse(ARGS.anthropic_url)

    proc = None
    if child:
        proc = subprocess.Popen(child)
        log("started LiteLLM (pid %d) on 127.0.0.1:%d" % (proc.pid, ARGS.upstream_port))

        def watch():
            code = proc.wait()
            log("LiteLLM exited (%s); stopping router" % code)
            os._exit(1)
        threading.Thread(target=watch, daemon=True).start()

    def stop(*_):
        if proc and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(10)
            except Exception:
                proc.kill()
        os._exit(0)
    for s in (signal.SIGINT, signal.SIGTERM):
        signal.signal(s, stop)
    if hasattr(signal, "SIGBREAK"):
        signal.signal(signal.SIGBREAK, stop)

    class Server(ThreadingHTTPServer):
        def handle_error(self, request, client_address):
            if isinstance(sys.exc_info()[1], (ConnectionResetError, BrokenPipeError, ConnectionAbortedError)):
                return  # a client closed its keep-alive connection: normal, not worth a traceback
            super().handle_error(request, client_address)

    srv = Server(("127.0.0.1", ARGS.port), Handler)
    srv.daemon_threads = True
    log("listening on 127.0.0.1:%d (local: %s; other models -> %s)"
        % (ARGS.port, ", ".join(sorted(LOCAL_MODELS)), ARGS.anthropic_url))
    try:
        srv.serve_forever()
    finally:
        stop()


if __name__ == "__main__":
    main()
