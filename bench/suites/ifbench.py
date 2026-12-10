#!/usr/bin/env python3
"""IFBench: precise instruction following, rule-verified (B-8).

IFBench (Pyatkin et al., NeurIPS 2025 D&B) is IFEval's successor: 58 new
out-of-distribution constraints with verification functions, combined with
held-out WildChat prompts. It is what Artificial Analysis reports, and it is
what docs/BENCHMARK.md asks for.

It is *not* IFEval, which lm-eval does ship and which the quality-full profile
used as the closest available stand-in. The two are labelled separately
everywhere, because reporting one under the other's name is the single defect
this suite exists to avoid.

No sandbox: the verifiers are pure Python predicates over the response text,
so nothing the model wrote is ever executed. The suite is here because it is
one of the pending benchmarks, and because it shares the generation loop and
the reasoning-model answer extraction with the suites that do need one.

Scoring follows the paper: prompt-level accuracy, strict and loose. Loose
accuracy retries the verifier against the response with markdown emphasis
removed and with the first and/or last line dropped - a model that prefaces
its answer with "Sure, here you go:" has still followed the constraint, and
IFEval's own scorer has always allowed for it. The paper reports loose.
"""
from __future__ import annotations

import json
from pathlib import Path
from typing import Any, Callable

from .common import Endpoint


def load_dataset(data_dir: Path) -> list[dict[str, Any]]:
    """IFBench's test set.

    The wheel bundles it, so `ifbench.data_path()` is the source of truth and
    nothing has to be downloaded. A copy under the data directory wins if it
    is there, for an air-gapped node whose venv predates the pin.
    """
    local = data_dir / "ifbench" / "IFBench_test.jsonl"
    if local.is_file():
        rows = [json.loads(line) for line in local.read_text(encoding="utf-8").splitlines() if line.strip()]
        return rows
    try:
        import ifbench  # noqa: PLC0415 - optional, and the error below is the message
    except ImportError as e:
        raise RuntimeError(
            "IFBench is not installed and no local copy was found.\n"
            "  install:  pip install ifbench\n"
            f"  or place IFBench_test.jsonl at {local}"
        ) from e
    path = Path(ifbench.data_path())
    if path.is_dir():
        path = path / "IFBench_test.jsonl"
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def _registry() -> dict[str, Callable[..., Any]]:
    from ifbench import instructions_registry  # noqa: PLC0415

    return instructions_registry.INSTRUCTION_DICT


def _loose_variants(response: str) -> list[str]:
    """The response as IFEval's loose scorer considers it."""
    r = response.strip()
    lines = r.split("\n")
    candidates = [
        r,
        "\n".join(lines[1:]).strip(),
        "\n".join(lines[:-1]).strip(),
        "\n".join(lines[1:-1]).strip(),
    ]
    return [c for v in candidates for c in (v, v.replace("*", ""))]


def _follows(row: dict[str, Any], response: str, registry: dict[str, Any],
             loose: bool) -> list[bool]:
    """One bool per constraint on this prompt."""
    out: list[bool] = []
    kwargs_list = row.get("kwargs") or [{}] * len(row.get("instruction_id_list", []))
    for ident, kwargs in zip(row.get("instruction_id_list", []), kwargs_list):
        cls = registry.get(ident)
        if cls is None:
            # an unknown id is not a pass: say the verifier is missing
            out.append(False)
            continue
        checker = cls(ident)
        checker.build_description(**{k: v for k, v in (kwargs or {}).items() if v is not None})
        if hasattr(checker, "get_instruction_args_keys") and "prompt" in (
            checker.get_instruction_args_keys() or []
        ):
            checker.build_description(prompt=row.get("prompt", ""))
        texts = _loose_variants(response) if loose else [response.strip()]
        out.append(any(t and checker.check_following(t) for t in texts))
    return out


def run(endpoint: Endpoint, data_dir: Path, out_dir: Path, limit: int = 0,
        max_tokens: int = 4096, **_: Any) -> dict[str, Any]:
    # max_tokens is a knob because a reasoning model spends it on thinking
    # before it writes the answer: campaign 10777 lost 2 of 10 items to
    # "truncated inside the reasoning span" at 4096, and a truncated answer
    # scores as an instruction the model failed to follow. The budget is a
    # property of the model under test, not of IFBench.
    rows = load_dataset(data_dir)
    if limit:
        rows = rows[:limit]
    registry = _registry()

    strict_prompt = loose_prompt = 0
    strict_inst = loose_inst = inst_total = 0
    errors = 0
    first_error = ""
    detail = (out_dir / "ifbench.jsonl").open("w", encoding="utf-8")
    for i, row in enumerate(rows, 1):
        # temperature 0, as the paper specifies for generation
        answer, reasoning, err = endpoint.chat(
            [{"role": "user", "content": row["prompt"]}], max_tokens=max_tokens
        )
        if err:
            errors += 1
            first_error = first_error or err
        s = _follows(row, answer, registry, loose=False)
        ll = _follows(row, answer, registry, loose=True)
        strict_prompt += bool(s) and all(s)
        loose_prompt += bool(ll) and all(ll)
        strict_inst += sum(s)
        loose_inst += sum(ll)
        inst_total += len(s)
        detail.write(json.dumps({
            "key": row.get("key", i),
            "instruction_ids": row.get("instruction_id_list", []),
            "strict": s, "loose": ll,
            "error": err,
            "reasoned": bool(reasoning),
            "response": answer[:2000],
        }) + "\n")
    detail.close()

    n = len(rows) or 1
    return {
        "task": "ifbench",
        "n_samples": len(rows),
        "generations": len(rows),
        "errors": errors,
        "first_error": first_error,
        "scores": {
            "prompt_level_strict_acc": round(strict_prompt / n, 4),
            "prompt_level_loose_acc": round(loose_prompt / n, 4),
            "inst_level_strict_acc": round(strict_inst / (inst_total or 1), 4),
            "inst_level_loose_acc": round(loose_inst / (inst_total or 1), 4),
        },
        "headline": "prompt_level_loose_acc",
    }
