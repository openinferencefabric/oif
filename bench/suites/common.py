#!/usr/bin/env python3
"""Shared endpoint client for the sandboxed suites (B-8).

The one piece of real substance here is `answer_of`. Campaign 10753 scored a
reasoning model and every text probe matched against its chain of thought
rather than its answer: the vision probe "failed" having been told
"the user wants to identify the dominant ...", and the chat probe *passed* on
equally wrong text. A benchmark that reads the thinking trace is not measuring
the model, and it fails in the direction that looks like a model defect.

So answers are extracted, not taken:

  1. `message.reasoning_content` - vLLM populates it when started with a
     reasoning parser, and then `content` is already clean.
  2. `<think>...</think>` (and the common variants) inside `content` - strip
     the span, keep what follows.
  3. an unterminated opening tag - the model ran out of budget mid-thought and
     there is no answer at all. Say so, rather than scoring the thought.

Standard library only.
"""
from __future__ import annotations

import json
import os
import re
import time
import urllib.error
import urllib.request
from typing import Any

# Per request, and a request here is not a chat turn: AA-LCR sends ~100k tokens
# of documents, so the server prefills for a minute or more before the first
# output token, and a reasoning model then thinks for thousands more. Campaign
# 10805 lost 4 of 10 AA-LCR items to this at 600s - and a timeout counts as a
# wrong answer, so the score was a floor set by the clock rather than by the
# model. Raise it with BENCH_SUITE_TIMEOUT_S for long-context work.
TIMEOUT = int(os.environ.get("BENCH_SUITE_TIMEOUT_S") or 600)

_OPEN = r"(?:think|thinking|reasoning|thought)"
_SPAN = re.compile(rf"<{_OPEN}>.*?</{_OPEN}>", re.DOTALL | re.IGNORECASE)
_UNCLOSED = re.compile(rf"<{_OPEN}>", re.IGNORECASE)


def answer_of(resp: dict[str, Any]) -> tuple[str, str]:
    """Return (answer, reasoning). Either may be empty."""
    msg = (resp.get("choices") or [{}])[0].get("message") or {}
    content = msg.get("content") or ""
    reasoning = msg.get("reasoning_content") or msg.get("reasoning") or ""
    if reasoning:
        return content.strip(), reasoning
    stripped = _SPAN.sub("", content)
    if stripped != content:
        return stripped.strip(), content[: len(content) - len(stripped)]
    if _UNCLOSED.search(content):
        # opened a thought and never closed it: truncated before any answer
        return "", content
    return content.strip(), ""


class Endpoint:
    """The served OpenAI-compatible endpoint, as the suites see it."""

    def __init__(self, base_url: str, model: str, max_tokens: int = 2048,
                 temperature: float = 0.0) -> None:
        self.base_url = base_url.rstrip("/")
        self.model = model
        self.max_tokens = max_tokens
        self.temperature = temperature
        self.calls = 0
        self.failures = 0

    def chat(self, messages: list[dict[str, str]], max_tokens: int | None = None,
             retries: int = 2, **extra: Any) -> tuple[str, str, str]:
        """Return (answer, reasoning, error). On failure answer is empty."""
        body = {
            "model": self.model,
            "messages": messages,
            "temperature": self.temperature,
            "max_tokens": max_tokens or self.max_tokens,
            **extra,
        }
        last = ""
        for attempt in range(retries + 1):
            try:
                self.calls += 1
                req = urllib.request.Request(
                    f"{self.base_url}/chat/completions",
                    data=json.dumps(body).encode(),
                    headers={"Content-Type": "application/json"},
                    method="POST",
                )
                with urllib.request.urlopen(req, timeout=TIMEOUT) as r:  # noqa: S310
                    resp = json.loads(r.read())
                answer, reasoning = answer_of(resp)
                if not answer and reasoning:
                    last = "truncated inside the reasoning span (raise max_tokens)"
                    continue
                return answer, reasoning, ""
            except urllib.error.HTTPError as e:
                last = f"HTTP {e.code}: {e.read()[:200].decode('utf-8', 'replace')}"
            except (OSError, ValueError) as e:
                last = f"{type(e).__name__}: {e}"
            if attempt < retries:
                time.sleep(2 * (attempt + 1))
        self.failures += 1
        return "", "", last


def fenced_code(text: str, language: str = "python") -> str:
    """The code inside the last fenced block, or the whole text if unfenced.

    The last, not the first: a model that explains itself before answering
    opens an illustrative block and then gives the real one.
    """
    blocks = re.findall(rf"```(?:{language}|py)?\s*\n(.*?)```", text, re.DOTALL)
    return blocks[-1].strip() if blocks else text.strip()
