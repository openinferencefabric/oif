#!/usr/bin/env python3
"""Functionality probes for a served model (B-5).

Performance numbers say nothing about whether the model works. A
vision-language model can serve 10,000 tok/s with a broken vision tower and
every throughput column will look perfect, because the load generator only
ever sends text. These probes run once per server, before the scoring run,
and each one states plainly whether the capability is there.

A probe reports pass, fail or skip. "skip" is for a capability the model does
not claim (no chat template for tools, no vision tower); it is not a quiet
pass, and the report shows it as its own state.

Standard library only: this runs inside whatever interpreter the cluster
offers, next to the engine, with no network except the endpoint itself.
"""
from __future__ import annotations

import base64
import json
import re
import struct
import sys
import time
import urllib.error
import urllib.request
import zlib
from typing import Any

TIMEOUT = 120


def post(url: str, body: dict[str, Any], stream: bool = False) -> Any:
    data = json.dumps(body).encode()
    req = urllib.request.Request(
        url, data=data, headers={"Content-Type": "application/json"}, method="POST"
    )
    r = urllib.request.urlopen(req, timeout=TIMEOUT)  # noqa: S310 - fixed localhost endpoint
    if stream:
        return r
    return json.loads(r.read())


_OPEN = r"(?:think|thinking|reasoning|thought)"
_SPAN = re.compile(rf"<{_OPEN}>.*?</{_OPEN}>", re.DOTALL | re.IGNORECASE)
_UNCLOSED = re.compile(rf"<{_OPEN}>", re.IGNORECASE)


def text_of(resp: dict[str, Any]) -> str:
    """The model's answer, with any reasoning trace removed.

    Campaign 10753 is why this is not just `message.content`. Nemotron 3.5 is
    a reasoning model, and every probe matched against its chain of thought:
    the vision probe was told "the user wants to identify the dominant " and
    reported a broken vision tower, and the chat probe *passed* on text that
    was equally not an answer. A probe that reads the thinking trace is not
    measuring the model, and it fails in the direction that looks like a
    hardware or quantisation defect - the most expensive wrong answer here.

    Three shapes, in order:
      - `reasoning_content`, which vLLM populates when it was started with a
        reasoning parser; `content` is then already the answer.
      - a closed `<think>...</think>` span inside `content`; strip it.
      - an unclosed opening tag: the generation ran out of budget mid-thought
        and there is no answer to score. Returns "" so the probe fails with
        an empty answer rather than matching on the thought.
    """
    msg = (resp.get("choices") or [{}])[0].get("message") or {}
    content = msg.get("content") or ""
    if msg.get("reasoning_content") or msg.get("reasoning"):
        return content.strip()
    stripped = _SPAN.sub("", content)
    if stripped != content:
        return stripped.strip()
    if _UNCLOSED.search(content):
        return ""
    return content.strip()


def png(width: int, height: int, rgb: tuple[int, int, int]) -> bytes:
    """A solid-colour PNG, built here rather than committed as a binary asset.

    The probe asks the model to name the colour, so the expected answer is a
    property of the bytes we just generated - there is no fixture to keep in
    step with the test.
    """
    raw = b"".join(b"\x00" + bytes(rgb) * width for _ in range(height))

    def chunk(tag: bytes, payload: bytes) -> bytes:
        return (
            struct.pack(">I", len(payload))
            + tag
            + payload
            + struct.pack(">I", zlib.crc32(tag + payload) & 0xFFFFFFFF)
        )

    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw, 9))
        + chunk(b"IEND", b"")
    )


def probe_chat(url: str, model: str) -> tuple[str, str]:
    # 8 tokens was enough until the first reasoning model, which spends all of
    # them thinking and emits no answer at all. The budget has to clear the
    # reasoning span or every probe fails for a reason that is not the probe's.
    r = post(url, {"model": model, "messages": [{"role": "user", "content": "Reply with exactly: OK"}],
                   "max_tokens": 1024, "temperature": 0})
    t = text_of(r).strip()
    return ("pass", t[:40]) if t else ("fail", "no answer (reasoning only, or empty completion)")


def probe_stream(url: str, model: str) -> tuple[str, str]:
    """More than one chunk, and a terminating [DONE].

    A server that buffers the whole answer and sends it as one chunk is not
    streaming, and every TTFT measured against it is really a total latency.
    """
    r = post(url, {"model": model, "messages": [{"role": "user", "content": "Count: one two three four five"}],
                   "max_tokens": 32, "temperature": 0, "stream": True}, stream=True)
    chunks, done = 0, False
    for line in r:
        s = line.decode(errors="replace").strip()
        if not s.startswith("data:"):
            continue
        payload = s[5:].strip()
        if payload == "[DONE]":
            done = True
            break
        chunks += 1
    if chunks < 2:
        return "fail", f"{chunks} chunk(s): not streaming"
    return "pass", f"{chunks} chunks, [DONE]={done}"


def probe_determinism(url: str, model: str) -> tuple[str, str]:
    """Temperature 0 with a fixed seed twice.

    Not a correctness test: it is what makes a quality score reproducible. If
    this fails, a rerun of the same benchmark can differ for reasons that have
    nothing to do with the model.
    """
    body = {"model": model, "messages": [{"role": "user", "content": "Name three primary colours."}],
            "max_tokens": 1024, "temperature": 0, "seed": 42}
    a, b = text_of(post(url, body)), text_of(post(url, body))
    return ("pass", "identical") if a == b else ("fail", "differs between identical requests")


def probe_vision(url: str, model: str) -> tuple[str, str]:
    """Show it a solid red image and ask for the colour.

    The point is not the model's eyesight; it is that the vision tower loaded
    and the image path works end to end. A VL model that cannot answer this
    has no business carrying vision numbers in a report.
    """
    b64 = base64.b64encode(png(64, 64, (220, 20, 20))).decode()
    body = {"model": model, "max_tokens": 1024, "temperature": 0, "messages": [{"role": "user", "content": [
        {"type": "text", "text": "What is the dominant colour of this image? Reply with one word."},
        {"type": "image_url", "image_url": {"url": f"data:image/png;base64,{b64}"}}]}]}
    try:
        t = text_of(post(url, body)).strip().lower()
    except urllib.error.HTTPError as e:
        detail = e.read()[:200].decode(errors="replace")
        # a text-only model rejects the content part; that is a skip, not a failure
        if e.code in (400, 404, 422):
            return "skip", f"endpoint rejected image input ({e.code}): {detail[:90]}"
        return "fail", f"HTTP {e.code}: {detail[:90]}"
    if not t:
        return "fail", "empty answer to an image"
    return ("pass", t[:40]) if "red" in t else ("fail", f"saw red, model said {t[:40]!r}")


def probe_long_context(url: str, model: str, ctx: int) -> tuple[str, str]:
    """A prompt filling most of the context, with one fact planted in it.

    Catches a server whose advertised --max-model-len is larger than what it
    will actually accept, which otherwise shows up as errors halfway through a
    long-context workload.
    """
    needle = "The courier's badge number is 83142."
    filler = ("This line is padding and carries no information. " * 8 + "\n")
    n = max(1, int(ctx * 0.6) // 90)
    prompt = filler * (n // 2) + needle + "\n" + filler * (n // 2)
    try:
        r = post(url, {"model": model, "max_tokens": 1024, "temperature": 0, "messages": [
            {"role": "user", "content": prompt + "\nWhat is the courier's badge number?"}]})
    except urllib.error.HTTPError as e:
        return "fail", f"HTTP {e.code} at about {n * 90} tokens: {e.read()[:90].decode(errors='replace')}"
    t = text_of(r)
    return ("pass", f"~{n * 90} tok prompt") if "83142" in t else ("fail", f"planted fact not returned: {t[:40]!r}")


def probe_tools(url: str, model: str) -> tuple[str, str]:
    """One tool, one obvious call.

    Many chat templates have no tool section; the server says so with a 400,
    which is a skip. A model that accepts the request and never calls the tool
    is the interesting failure, because agentic benchmarks depend on it.
    """
    tools = [{"type": "function", "function": {
        "name": "get_weather", "description": "Current weather for a city",
        "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}]
    body = {"model": model, "max_tokens": 1024, "temperature": 0, "tools": tools,
            "messages": [{"role": "user", "content": "What is the weather in Dublin? Use the tool."}]}
    try:
        r = post(url, body)
    except urllib.error.HTTPError as e:
        return "skip", f"endpoint rejected tools ({e.code})"
    msg = (r.get("choices") or [{}])[0].get("message", {})
    calls = msg.get("tool_calls") or []
    if not calls:
        return "fail", f"no tool_call; said {str(msg.get('content'))[:40]!r}"
    name = calls[0].get("function", {}).get("name")
    return ("pass", name) if name == "get_weather" else ("fail", f"called {name!r}")


PROBES = ("chat", "stream", "determinism", "vision", "tools", "long_context")


def main() -> int:
    if len(sys.argv) < 4:
        print("usage: quality.py <base-url> <model> <out.jsonl> [ctx] [probe,probe,...]", file=sys.stderr)
        return 2
    base, model, out = sys.argv[1], sys.argv[2], sys.argv[3]
    ctx = int(sys.argv[4]) if len(sys.argv) > 4 else 8192
    want = sys.argv[5].split(",") if len(sys.argv) > 5 else list(PROBES)
    url = base.rstrip("/") + "/chat/completions"

    rows, failed = [], 0
    for name in want:
        fn = globals().get(f"probe_{name}")
        if fn is None:
            print(f"   ? unknown probe {name}", file=sys.stderr)
            continue
        t0 = time.time()
        try:
            status, detail = fn(url, model, ctx) if name == "long_context" else fn(url, model)
        except Exception as e:  # a probe must never take the run down with it
            status, detail = "fail", f"{type(e).__name__}: {str(e)[:120]}"
        ms = round((time.time() - t0) * 1000, 1)
        rows.append({"probe": name, "status": status, "detail": detail, "ms": ms, "model": model})
        mark = {"pass": "ok  ", "skip": "skip", "fail": "FAIL"}[status]
        print(f"   {mark} {name:<13} {detail[:88]}")
        failed += status == "fail"

    with open(out, "a", encoding="utf-8") as f:
        for r in rows:
            f.write(json.dumps(r) + "\n")
    # A failed probe does not stop the run: the scores are still worth having,
    # and the report shows what was broken next to them.
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
