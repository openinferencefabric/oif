"""Benchmark suites that lm-eval does not ship (B-8).

Each module exposes `run(endpoint, data_dir, out_dir, limit, **kw) -> dict`
with the keys `task`, `scores`, `n_samples`, `errors` and `headline`, so
collect.py records them exactly as it records an lm-eval result.

What is here, and what is not:

  ifbench   the real IFBench, not lm-eval's IFEval stand-in. No sandbox.
  scicode   338 subproblems scored by executing the model's code. Sandboxed.
  aalcr     AA-LCR v1.1, ~100k-token document sets, LLM-judged. No sandbox.

Not here, and blocked rather than forgotten: Terminal-Bench 2.1, DeepSWE v1.1,
NL2Repo and Agents' Last Exam all run one container per task through the
Harbor/Docker harness. The AMD FAE clusters have no docker, no podman, and no
/etc/subuid entries, so rootless podman cannot be made to work either. That is
an administrator request, not something this package can route around, and
writing an Apptainer substitute for the Docker harness would produce numbers
that no longer compare with the leaderboards those benchmarks exist for.
AutomationBench additionally drives live third-party SaaS APIs, which an
allocation with no network cannot reach at all.
"""
