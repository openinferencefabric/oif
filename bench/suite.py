#!/usr/bin/env python3
"""Run a benchmark suite against a served endpoint (B-8).

The counterpart to the lm-eval half of `oif bench quality`: the benchmarks in
docs/BENCHMARK.md that lm-eval does not ship, run through the same endpoint,
on the same engine version and hardware, and written to the same results.jsonl
so one report covers both.

    python3 bench/suite.py --list
    python3 bench/suite.py http://127.0.0.1:8000/v1 <model> <out> scicode \\
        --data-dir /shared/benchdata --limit 5

Exit status is 0 when the suite produced a score, 1 when it could not run.
A suite that cannot run says what is missing and the command that fixes it;
it never reports a zero score for an absent dataset, because a zero and a
"never ran" are indistinguishable once they reach a table.
"""
from __future__ import annotations

import argparse
import importlib
import json
import sys
import time
import traceback
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from bench.sandbox import SandboxUnavailable, selftest  # noqa: E402
from bench.suites.common import Endpoint  # noqa: E402

SUITES = {
    "ifbench": ("bench.suites.ifbench", False, "precise instruction following, rule-verified"),
    "scicode": ("bench.suites.scicode", True, "research coding, scored by running the code"),
    "aalcr": ("bench.suites.aalcr", False, "long-context reasoning, LLM-judged"),
}

# Named here so `--list` tells the whole truth rather than only the runnable
# part of it. Reasons, not a shrug.
# The route for the four container suites is Apptainer, not rootless podman:
# the cluster already runs every engine image that way, so waiting on
# /etc/subuid ranges was waiting for the wrong thing. What is still missing is
# per-suite work, so they stay listed here with what each one needs rather than
# being promoted to SUITES before they can run.
BLOCKED = {
    "terminal-bench-2.1": "one Docker image per task (Harbor harness); needs SIF conversion on the login node "
                          "(an allocation has no network) and an adapter, because Harbor drives a Docker daemon",
    "deepswe-1.1": "per-instance Docker images with hidden tests; same two pieces",
    "nl2repo": "whole-repository generation scored in a container; same two pieces",
    "agents-last-exam": "78 of 122 tasks are containers and 14 need an LLM judge; same two pieces, plus a judge",
    "automationbench": "drives live third-party SaaS APIs; an allocation with no network cannot reach them",
}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("base_url", nargs="?", help="e.g. http://127.0.0.1:8000/v1")
    ap.add_argument("model", nargs="?")
    ap.add_argument("out_dir", nargs="?")
    ap.add_argument("suite", nargs="?", choices=sorted(SUITES))
    ap.add_argument("--data-dir", default="", help="where fetch_data.py put the datasets")
    ap.add_argument("--limit", type=int, default=0, help="first N items; 0 = all")
    ap.add_argument("--max-tokens", type=int, default=4096,
                    help="generation budget per item; a reasoning model spends "
                         "most of it thinking before it answers")
    ap.add_argument("--python", default="", help="interpreter for sandboxed code")
    ap.add_argument("--timeout", type=int, default=300, help="per sandboxed execution")
    ap.add_argument("--mem-mb", type=int, default=8192, help="per sandboxed execution")
    ap.add_argument("--phase", default="both", choices=["both", "generate", "judge"],
                    help="AA-LCR: generate answers, judge stored answers, or both in one pass. "
                         "The split exists so the judge can have the GPU the engine just released")
    ap.add_argument("--judge-url", default="", help="AA-LCR: a separate judge endpoint")
    ap.add_argument("--judge-model", default="", help="AA-LCR: model on the judge endpoint")
    ap.add_argument("--stack", default="vllm", help="recorded alongside the score")
    ap.add_argument("--list", action="store_true", help="suites, and what is blocked")
    args = ap.parse_args()

    if args.list:
        print("runnable:")
        for name, (_mod, sandboxed, why) in sorted(SUITES.items()):
            print(f"  {name:<22} {'sandboxed' if sandboxed else '         '}  {why}")
        print("\nblocked on this cluster:")
        for name, why in sorted(BLOCKED.items()):
            print(f"  {name:<22}            {why}")
        return 0

    missing = [n for n, v in (("base_url", args.base_url), ("model", args.model),
                              ("out_dir", args.out_dir), ("suite", args.suite)) if not v]
    if missing:
        ap.error("missing: " + ", ".join(missing))

    out_dir = Path(args.out_dir).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)
    data_dir = Path(args.data_dir).resolve() if args.data_dir else out_dir / "data"
    module_name, needs_sandbox, _why = SUITES[args.suite]

    # Prove the sandbox before generating a single token: a SciCode run is
    # hours of inference, and discovering at scoring time that nothing could
    # be executed wastes all of it.
    if needs_sandbox:
        print(f"== sandbox selftest (required by {args.suite})")
        rc = selftest(args.python or sys.executable)
        if rc != 0:
            print(f"suite: sandbox is not usable; {args.suite} will not run", file=sys.stderr)
            return 1

    endpoint = Endpoint(args.base_url, args.model)
    kw: dict[str, object] = {
        "limit": args.limit,
        "max_tokens": args.max_tokens,
        "timeout_s": args.timeout,
        "mem_mb": args.mem_mb,
        "phase": args.phase,
    }
    if args.python:
        kw["python"] = args.python
    if args.judge_url:
        kw["judge"] = Endpoint(args.judge_url, args.judge_model or args.model)

    print(f"== {args.suite}  model={args.model}  limit={args.limit or 'all'}")
    t0 = time.time()
    try:
        module = importlib.import_module(module_name)
        result = module.run(endpoint, data_dir, out_dir, **kw)
    except (SandboxUnavailable, RuntimeError) as e:
        print(f"suite: {args.suite} could not run:\n{e}", file=sys.stderr)
        row = {"type": "quality", "model": args.model, "stack": args.stack,
               "task": args.suite, "rc": 1, "scores": {}, "n_samples": None,
               "error": str(e).splitlines()[0]}
        (out_dir / "results.jsonl").open("a", encoding="utf-8").write(json.dumps(row) + "\n")
        return 1
    except Exception:  # noqa: BLE001 - the traceback is the useful artefact
        traceback.print_exc()
        return 1

    # Every generation failed, so the "score" counts failures, not wrong
    # answers. Campaign 10777 served the model with an 8192-token context,
    # all ten of AA-LCR's ~100k-token prompts came back HTTP 400, and the
    # suite reported accuracy 0.0 - a serving misconfiguration dressed up as
    # a quality regression, and indistinguishable from one in the table. The
    # docstring above promises this does not happen for an absent dataset; a
    # dead endpoint deserves the same treatment.
    gens = int(result.get("generations") or 0)
    errors = int(result.get("errors") or 0)
    if gens and errors >= gens:
        reason = result.get("first_error") or "every generation failed"
        print(f"suite: {args.suite} scored nothing - {errors}/{gens} generations "
              f"failed:\n  {reason}", file=sys.stderr)
        row = {"type": "quality", "model": args.model, "stack": args.stack,
               "task": args.suite, "rc": 1, "scores": {}, "n_samples": result.get("n_samples"),
               "generations": gens, "errors": errors, "error": reason}
        (out_dir / "results.jsonl").open("a", encoding="utf-8").write(json.dumps(row) + "\n")
        return 1

    # A phase that only stored answers has not scored anything. Writing it to
    # results.jsonl would put a row with no score next to rows that have one,
    # and every table downstream renders a missing score the same way it
    # renders a bad one. The work is recorded beside the answers instead.
    if result.get("deferred"):
        print(f"   {args.suite}: {result.get('note', 'deferred')}")
        (out_dir / f"{args.suite}-deferred.json").open("w", encoding="utf-8").write(
            json.dumps({"model": args.model, "stack": args.stack,
                        "seconds": round(time.time() - t0, 1),
                        "calls": endpoint.calls, "call_failures": endpoint.failures,
                        **result}, indent=2) + "\n")
        return 0

    row = {"type": "quality", "model": args.model, "stack": args.stack, "rc": 0,
           "seconds": round(time.time() - t0, 1),
           "calls": endpoint.calls, "call_failures": endpoint.failures, **result}
    (out_dir / "results.jsonl").open("a", encoding="utf-8").write(json.dumps(row) + "\n")

    headline = result.get("headline", "")
    print(f"   {args.suite:<22} {result['scores'].get(headline, '?')}  ({headline})")
    for k, v in result["scores"].items():
        if k != headline:
            print(f"   {'':<22} {v}  ({k})")
    if errors:
        # Partial failures still score, because most of the run is real - but
        # a failed generation counts as a wrong answer, so the number is a
        # floor and the reader has to be told by how much.
        print(f"   warning: {errors}/{gens} generations failed and count as wrong; "
              f"the score is a floor. first: "
              f"{(result.get('first_error') or '')[:120]}")
    if result.get("note"):
        print(f"   note: {result['note']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
