"""Tests for scripts/azergo-router.py (standard library only).

Runs the router between a fake LiteLLM and a fake Anthropic and checks what each one receives:
routing by model, which credentials reach which side, the merged /v1/models list, and streaming.

    python -m unittest discover -s tests -v
"""
import http.client
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ROUTER = os.path.join(ROOT, "scripts", "azergo-router.py")
KEY = "sk-azergo-unit-test-key"
ERGO = "global.amazon.ergo-1.0"
OAUTH = "Bearer sk-ant-oat01-fake-subscription-token"


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


class Recorder(BaseHTTPRequestHandler):
    """Fake upstream: records each request and answers with a fixed body."""
    protocol_version = "HTTP/1.1"
    name = "?"
    seen = None  # list, set per server
    models = None

    def log_message(self, *a):
        pass

    def handle_any(self):
        n = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(n) if n else b""
        self.server.seen.append({"method": self.command, "path": self.path,
                                 "headers": {k.lower(): v for k, v in self.headers.items()}, "body": body})
        if self.path.startswith("/health"):
            data = b'"I\'m alive!"'
        elif self.path == "/v1/models" and self.server.models is not None:
            data = json.dumps({"data": self.server.models}).encode()
        elif self.path == "/stream":
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("transfer-encoding", "chunked")
            self.end_headers()
            for i in range(3):
                chunk = ("data: %d\n\n" % i).encode()
                self.wfile.write(b"%x\r\n%s\r\n" % (len(chunk), chunk))
                self.wfile.flush()
            self.wfile.write(b"0\r\n\r\n")
            return
        else:
            data = json.dumps({"upstream": self.server.name}).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    do_GET = do_POST = do_HEAD = handle_any


def start_fake(name, models=None):
    srv = ThreadingHTTPServer(("127.0.0.1", free_port()), Recorder)
    srv.name, srv.seen, srv.models = name, [], models
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


class RouterTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.local = start_fake("litellm")
        cls.anthropic = start_fake("anthropic", models=[{"id": "claude-sonnet-4-6", "type": "model"}])
        fd, cls.keyfile = tempfile.mkstemp()
        os.write(fd, KEY.encode())
        os.close(fd)
        cls.port = free_port()
        cls.proc = subprocess.Popen(
            [sys.executable, ROUTER, "--port", str(cls.port), "--upstream-port", str(cls.local.server_address[1]),
             "--key-file", cls.keyfile, "--local-models", ERGO,
             "--anthropic-url", "http://127.0.0.1:%d" % cls.anthropic.server_address[1]],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", cls.port), 0.2).close()
                break
            except OSError:
                time.sleep(0.1)

    @classmethod
    def tearDownClass(cls):
        cls.proc.kill()
        cls.proc.wait()
        cls.local.shutdown()
        cls.anthropic.shutdown()
        os.unlink(cls.keyfile)

    def setUp(self):
        self.local.seen.clear()
        self.anthropic.seen.clear()

    def call(self, method, path, body=None, headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        data = json.dumps(body).encode() if body is not None else None
        h = {"content-type": "application/json"}
        h.update(headers or {})
        c.request(method, path, body=data, headers=h)
        r = c.getresponse()
        out = r.status, r.read()
        c.close()
        return out

    # ---- routing and credentials ----------------------------------------------------------
    def test_claude_model_goes_to_anthropic_with_users_own_signin(self):
        status, body = self.call("POST", "/v1/messages", {"model": "claude-opus-4-6", "messages": []},
                                 {"authorization": OAUTH, "x-azergo-key": KEY, "anthropic-beta": "oauth-2025-04-20"})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["upstream"], "anthropic")
        self.assertEqual(len(self.local.seen), 0)
        h = self.anthropic.seen[0]["headers"]
        self.assertEqual(h["authorization"], OAUTH)              # subscription sign-in passed through untouched
        self.assertEqual(h["anthropic-beta"], "oauth-2025-04-20")
        self.assertNotIn("x-azergo-key", h)                      # local key never leaves the machine
        self.assertNotIn(KEY, json.dumps(h))

    def test_local_key_used_as_auth_token_is_not_sent_to_anthropic(self):
        self.call("POST", "/v1/messages", {"model": "claude-sonnet-4-6"},
                  {"authorization": "Bearer " + KEY, "x-api-key": KEY})
        h = self.anthropic.seen[0]["headers"]
        self.assertNotIn("authorization", h)
        self.assertNotIn("x-api-key", h)

    def test_ergo_goes_to_litellm_without_the_users_signin(self):
        status, body = self.call("POST", "/v1/messages", {"model": ERGO, "messages": []},
                                 {"authorization": OAUTH, "x-azergo-key": KEY})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(body)["upstream"], "litellm")
        self.assertEqual(len(self.anthropic.seen), 0)
        h = self.local.seen[0]["headers"]
        self.assertEqual(h["authorization"], "Bearer " + KEY)    # Claude sign-in replaced by the local key
        self.assertNotIn("sk-ant-oat01", json.dumps(h))
        self.assertNotIn("x-azergo-key", h)

    def test_ergo_without_local_key_is_refused(self):
        status, body = self.call("POST", "/v1/messages", {"model": ERGO}, {"authorization": OAUTH})
        self.assertEqual(status, 401)
        self.assertEqual(len(self.local.seen) + len(self.anthropic.seen), 0)
        status, _ = self.call("POST", "/v1/messages", {"model": ERGO}, {"x-azergo-key": "wrong"})
        self.assertEqual(status, 401)

    def test_ergo_accepts_key_as_bearer_or_x_api_key(self):
        for h in ({"authorization": "Bearer " + KEY}, {"x-api-key": KEY}):
            status, _ = self.call("POST", "/v1/messages", {"model": ERGO}, h)
            self.assertEqual(status, 200)

    def test_count_tokens_routes_by_model(self):
        self.call("POST", "/v1/messages/count_tokens", {"model": ERGO}, {"x-azergo-key": KEY})
        self.call("POST", "/v1/messages/count_tokens", {"model": "claude-sonnet-4-6"}, {"authorization": OAUTH})
        self.assertEqual(self.local.seen[0]["path"], "/v1/messages/count_tokens")
        self.assertEqual(self.anthropic.seen[0]["path"], "/v1/messages/count_tokens")

    def test_requests_without_a_model_go_to_anthropic_not_litellm(self):
        # LiteLLM's admin endpoints must not be reachable through the router, even with the key.
        self.call("GET", "/key/list", None, {"x-azergo-key": KEY, "authorization": "Bearer " + KEY})
        self.assertEqual(len(self.local.seen), 0)
        self.assertEqual(self.anthropic.seen[0]["path"], "/key/list")
        self.assertNotIn("authorization", self.anthropic.seen[0]["headers"])

    def test_body_is_forwarded_unchanged(self):
        payload = {"model": "claude-sonnet-4-6", "messages": [{"role": "user", "content": "héllo"}]}
        self.call("POST", "/v1/messages", payload, {"authorization": OAUTH})
        self.assertEqual(json.loads(self.anthropic.seen[0]["body"]), payload)

    # ---- model list, health, streaming ----------------------------------------------------
    def test_models_list_merges_anthropic_and_local(self):
        status, body = self.call("GET", "/v1/models", None, {"authorization": OAUTH, "x-azergo-key": KEY})
        ids = [m["id"] for m in json.loads(body)["data"]]
        self.assertEqual(status, 200)
        self.assertIn("claude-sonnet-4-6", ids)
        self.assertIn(ERGO, ids)
        self.assertNotIn("x-azergo-key", self.anthropic.seen[0]["headers"])

    def test_models_list_without_credentials_still_lists_local(self):
        status, body = self.call("GET", "/v1/models")
        self.assertEqual([m["id"] for m in json.loads(body)["data"]], [ERGO])
        self.assertEqual(len(self.anthropic.seen), 0)

    def test_single_local_model_lookup(self):
        status, body = self.call("GET", "/v1/models/" + ERGO)
        self.assertEqual((status, json.loads(body)["id"]), (200, ERGO))

    def test_health_goes_to_litellm(self):
        status, _ = self.call("GET", "/health/liveliness")
        self.assertEqual(status, 200)
        self.assertEqual(self.local.seen[0]["path"], "/health/liveliness")

    def test_streamed_response_is_relayed(self):
        status, body = self.call("POST", "/stream", {"model": "claude-sonnet-4-6"}, {"authorization": OAUTH})
        self.assertEqual(status, 200)
        self.assertEqual(body, b"data: 0\n\ndata: 1\n\ndata: 2\n\n")


if __name__ == "__main__":
    unittest.main()
