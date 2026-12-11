# oif bench

**Measure what a GPU can actually do with a model — throughput, power, and task quality —
on the card in front of you, across precision formats, without root.**

Point it at an NVFP4 checkpoint and an FP8 checkpoint of the same model, on the same GPU,
with the same engine build. Get back tokens per second, watts, time to first token, and
IFBench / SciCode / AA-LCR scores for each — with every failure still attached to the
number it affected.

- **Why it exists and how it differs from AIPerf, GuideLLM, MLPerf and lm-eval:**
  [docs/WHY.md](docs/WHY.md)
- **Comparing precision formats on your own silicon:** [docs/PRECISION.md](docs/PRECISION.md)
- **The measurement method, metric by metric:** [`../docs/BENCHMARK.md`](../docs/BENCHMARK.md)

## The one-paragraph version

Every serving benchmark in common use measures how fast a server went. None of them tells
you whether the number is defensible, and none tells you what you gave up to get it. A
suite whose every generation failed still prints `accuracy: 0.0`, which is indistinguishable
in a table from a model that is genuinely bad. `oif bench` is built the other way round:
**a result that cannot be defended is not published as a score.** Dead endpoint, missing
dataset, truncated reasoning, self-judged answer, sandbox that never started — each one is
named in the output rather than averaged into a number.

## What it measures

**Three layers, in this order, because a score from a broken server is worse than no score.**

1. **Functionality** — six probes in seconds: chat, streaming, determinism, vision, tool
   calling, long context. Catches serving misconfiguration *before* it becomes a quality
   number.
2. **Performance** — AIPerf against the served endpoint: output throughput, prefill rate,
   TTFT, TPOT, end-to-end latency at p50/p90/p99, across workload shapes and concurrency
   levels. GPU busy, VRAM, board power, temperature and clocks sampled from sysfs at 2 Hz
   alongside, giving tokens per joule.
3. **Quality** — through the same endpoint, same engine, same flags:

   | Suite | Tests | Scoring |
   | --- | --- | --- |
   | **IFBench** | precise, verifiable output constraints unseen in training | 83 rule-based verifiers, strict + loose, prompt and instruction level |
   | **SciCode** | writing scientific code, sub-problem by sub-problem | generated code executed against reference tests in a `bwrap` sandbox |
   | **AA-LCR v1.1** | reasoning across ~100k tokens of real documents | LLM-judged; self-judged runs are labelled *not comparable*, never published as a score |
   | *(lm-eval tasks)* | GSM8K, GPQA Diamond, IFEval | via lm-evaluation-harness, labelled as themselves |

## Quickstart

Requires Python 3.9+, a container runtime (Docker, or Apptainer for rootless clusters), and
a GPU with its vendor driver. **No root is required on the cluster path.**

```bash
# 1. datasets, on a machine with network access
python3 bench/fetch_data.py ~/oifbench/benchdata

# 2. check the sandbox can start before trusting any SciCode number
python3 bench/sandbox.py selftest

# 3. a 25-minute smoke run: a check, not a result
./oif bench --profile quick --models "Qwen/Qwen3-0.6B"

# 4. the comparable result: 3 repeats, full workload set
./oif bench --profile full --models "<hf-id> <hf-id-other-format>"

# 5. quality on the same silicon and engine
./oif bench quality --profile quality-suite --models "<hf-id>"

# rebuild a report from an existing run
./oif bench report /var/tmp/oif-bench/<run>
```

On a Slurm cluster (rootless, Apptainer, one allocation for everything):

```bash
cd bench/amd-fae
OIF_AMD_HOST=<host> OIF_AMD_VIA=<jump-host> MINUTES=480 \
  ./stage.sh run campaign <hf-repo> quick quality-suite
```

### Before you trust a number

```bash
python3 bench/suite.py --list     # what can run here, and why each absent one cannot
```

## What is in the box

| File | Role |
| --- | --- |
| `oif-bench.sh` | preflight (GPU free, disk, start temperature), image pulls, version capture, server per stack, AIPerf per point, quality orchestration |
| `profiles/*.env` | workload shapes (`name:input:output`), concurrency levels, duration, repeats, quality task and suite selection |
| `suite.py` | the quality-suite driver and the guard that refuses to score an all-failed run |
| `suites/ifbench.py`, `suites/scicode.py`, `suites/aalcr.py` | the three benchmarks lm-eval does not ship |
| `suites/common.py` | the endpoint client: reasoning/answer separation, retries, truncation detection |
| `sandbox.py` | `bwrap` isolation for model-written code, with a selftest and a namespace bisect when it fails |
| `fetch_data.py` | pinned dataset download (compute nodes have no network; SciCode's sandbox has none by construction) |
| `gpu_sampler.py`, `proc_sampler.py`, `gpus.py` | GPU and process telemetry, GPU discovery |
| `collect.py`, `report.py` | one point into `results.jsonl`; medians, noise verdicts, `report.html`, `summary.csv` |
| `amd-fae/` | the Slurm + Apptainer path: staging across ssh hops, job submission, log retrieval |

Images and dataset commits are pinned by digest in `versions.env`. There are no `latest`
tags. A stack with no image configured is skipped and named, not silently omitted.

## Design rules

These are enforced in code, not aspirations. Each exists because its absence cost a run.

- **One GPU under load at a time**, below a start temperature — a chassis that cannot cool
  two cards produces a thermal result labelled as a throughput result.
- **Fresh server per model, precision, stack and hardware configuration.**
- **Same work for everyone**: fixed seed, exact output lengths via `ignore_eos`, identical
  engine version and arguments within a comparison.
- **Only common ground**: a workload or benchmark that not every compared configuration can
  run is dropped for all of them, and the report says what was dropped and why.
- **Quality measured separately** from performance, never inferred from it.
- **Everything recorded**: image digests, versions inside each image, engine arguments,
  driver, power cap, clocks, start temperature, and the exact load-client command.
- **Every setting that crosses a machine boundary is echoed**, so a flag that vanishes
  between hosts is visible at submit time rather than three hours later.

## Status and limits

Read [docs/WHY.md §5](docs/WHY.md) and [docs/PRECISION.md](docs/PRECISION.md) for the full
list. In short: this is **not** an MLPerf submission, **not** a better load generator
(it uses AIPerf deliberately), and **not** a leaderboard — it measures *your* hardware.

Known gaps, stated rather than omitted:

- A format-vs-format delta table with a noise verdict is **not built**; the noise verdict
  today covers stack pairs. Compare format rows by hand.
- Automatic detection of whether this GPU runs a checkpoint's format **natively or on a
  weight-only fallback** is not built, and a silent Marlin fallback is exactly the kind of
  well-formed wrong answer this suite is otherwise built to prevent.
- Agentic benchmarks needing one container per task (Terminal-Bench 2.1, DeepSWE v1.1,
  NL2Repo, Agents' Last Exam) cannot run rootless without a subuid range. `suite.py --list`
  names each one and why.
- SciCode's sandbox failed four consecutive campaigns on our MI350P cluster, and was
  reported as a failure rather than as a score of zero throughout. Fixed: the suite was
  capping `RLIMIT_NPROC` on the `bwrap` process itself, which is counted per UID across the
  machine rather than per process tree, so the cap collided with whatever else the user was
  already running. The cap now applies inside the sandbox. Selftest 7/7 and a scored run on
  a loaded node confirm it.

## Licence

Apache-2.0, as the rest of [Open Inference Fabric](https://github.com/openinferencefabric/oif).
