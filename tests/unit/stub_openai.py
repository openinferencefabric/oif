#!/usr/bin/env python3
"""A stub OpenAI-compatible endpoint for the B-5 probe tests.

Each behaviour the probes care about is selectable, so a probe's pass, fail
and skip paths can all be exercised without a GPU: `python3 stub_openai.py
<port> <mode>` where mode is one of good, nostream, nondet, novision,
blindvision, notools, silenttools, shortctx.
"""
from __future__ import annotations

import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

MODE = "good"
COUNTER = {"n": 0}


class H(BaseHTTPRequestHandler):
    def log_message(self, *a):  # quiet
        pass

    def _json(self, code, obj):
        b = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def _msg(self, content=None, tool_calls=None):
        m = {"role": "assistant", "content": content}
        if tool_calls:
            m["tool_calls"] = tool_calls
        return {"choices": [{"message": m, "finish_reason": "stop"}]}

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])) or b"{}")
        msgs = body.get("messages") or [{}]
        content = msgs[-1].get("content")
        has_image = isinstance(content, list) and any(
            p.get("type") == "image_url" for p in content if isinstance(p, dict))
        text = content if isinstance(content, str) else " ".join(
            p.get("text", "") for p in content if isinstance(p, dict))

        if body.get("tools"):
            if MODE == "notools":
                return self._json(400, {"error": "this model does not support tools"})
            if MODE == "silenttools":
                return self._json(200, self._msg("I cannot do that."))
            return self._json(200, self._msg(None, [
                {"id": "c1", "type": "function",
                 "function": {"name": "get_weather", "arguments": '{"city": "Dublin"}'}}]))

        if has_image:
            if MODE == "novision":
                return self._json(400, {"error": "image input is not supported"})
            if MODE == "blindvision":
                return self._json(200, self._msg("blue"))
            return self._json(200, self._msg("Red"))

        if body.get("stream"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            parts = ["all at once"] if MODE == "nostream" else ["one ", "two ", "three"]
            for p in parts:
                self.wfile.write(b"data: " + json.dumps(
                    {"choices": [{"delta": {"content": p}}]}).encode() + b"\n\n")
            self.wfile.write(b"data: [DONE]\n\n")
            return

        if len(text) > 4000 and MODE == "shortctx":
            return self._json(400, {"error": "maximum context length exceeded"})
        if "badge number" in text:
            return self._json(200, self._msg("The badge number is 83142."))
        if "primary colours" in text:
            COUNTER["n"] += 1
            if MODE == "nondet":
                return self._json(200, self._msg(f"red green blue {COUNTER['n']}"))
            return self._json(200, self._msg("red green blue"))
        return self._json(200, self._msg("OK"))


if __name__ == "__main__":
    port = int(sys.argv[1])
    MODE = sys.argv[2] if len(sys.argv) > 2 else "good"
    HTTPServer(("127.0.0.1", port), H).serve_forever()
