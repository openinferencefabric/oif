# Why this suite exists

> The short version: existing LLM benchmarks tell you how fast a server went. They do not
> tell you whether the number is real, and they do not tell you what you gave up to get it.
> `oif bench` is built around the second and third questions.

## 1. The question nobody answers

You have a GPU. It might be an MI355X, an MI300X, an H200, a B200, an RTX PRO 6000, or a
W7900 under a desk. You have a model you want to serve. On Hugging Face that model exists
as four or five different checkpoints — BF16, FP8, NVFP4, MXFP4, sometimes INT4 — and the
cards disagree about what each one costs you.

The question you actually have is:

> **On *this* silicon, which checkpoint should I serve, how much throughput does it buy,
> and how much task quality does it cost?**

No public tool answers that, because the answer is the product of three measurements that
live in three different ecosystems:

| You need to know | Measured by | Which tells you nothing about |
| --- | --- | --- |
| Does it run at all on this card? | nothing, really | — |
| Tokens/s, TTFT, watts | AIPerf, GuideLLM, `vllm bench serve`, LLMPerf, inference-perf | quality |
| Did quantization break it? | lm-eval, HELM, the benchmark's own repo | throughput, power, this GPU |

So people assemble the answer from three sources that never touched the same GPU: a vendor
throughput chart from a B200, a quality table from the model card measured on whatever the
quantizer had, and a hope that the two compose. They do not.

**Format accuracy is checkpoint-specific *and* silicon-specific.** Both halves of that
sentence are load-bearing:

- *Checkpoint-specific.* In the MR-GPTQ study (ICLR 2026), plain round-to-nearest NVFP4
  keeps 94.8% of FP16 quality on Llama-3.1-8B but 99.8% on Qwen3-32B; MXFP4 keeps 88.1%
  and 91.8% on the same two. The format did not change. The model did.
- *Silicon-specific.* Native FP4 tensor-core math requires Blackwell. On Hopper and Ada,
  a 4-bit checkpoint runs through a weight-only Marlin path: you keep the memory saving
  and lose the compute speedup. A model that is 1.6× faster on a B200 can be roughly the
  same speed as FP8 on an H100 — same checkpoint, same engine, different answer.

A format comparison published on one vendor's silicon is therefore not transferable to
yours. It has to be re-measured on the card in front of you. That is the gap this suite
is built for.

## 2. The harder problem: a wrong number that looks right

A benchmark that crashes is harmless — you notice. The dangerous failure is the one that
produces a well-formed number in the expected units, within the expected range, which goes
into a table and is never questioned again.

This is not a hypothetical risk we designed against in the abstract. It is the single most
common failure in our own campaign logs, and it recurs in a different disguise every time:

| Campaign | What the report said | What had actually happened |
| --- | --- | --- |
| 10758 | GSM8K strict **0.162** for a 120B model | no reasoning parser, so every answer was scored against the chain of thought |
| 10777 | AA-LCR accuracy **0.0** | `--max-model-len 8192` against ~100k-token prompts: ten HTTP 400s, zero generations |
| 10777 | sandbox selftest "passed" | nothing had run |
| 10777 | IFBench **0.7** | two of ten answers truncated mid-reasoning and scored as instruction failures |
| 10799 | engine died on `vit_hidden_size` | `--trust-remote-code` was dropped silently crossing an ssh hop |
| 10805 | AA-LCR **0.3** | four of ten items hit a 600 s client timeout and counted as wrong answers |

Every one of those is a number a reader would have accepted. `0.0` reads as "this model
is bad at long context." It actually meant "the server was never asked a question it could
answer." Those two facts are indistinguishable in a results table, and only one of them is
about the model.

**The field has this problem at scale, not just us.** The independent work we read while
writing this says the same thing from four directions:

- *Seven tools, seven definitions.* A single simulated run yields per-user speed anywhere
  between **53.2 and 105.5 tokens/s** depending on whose definition of "time per output
  token" you apply. vLLM's TPOT, GuideLLM's `time_per_output_token`, LLMPerf's gap-sum and
  AIPerf's usage-based divisor are four different formulas sharing three names.
  ([Seven Stopwatches, One Server](https://thesoftwarefrontier.com/p/llm-inference-benchmarks-seven-stopwatches), Oct 2026)
- *The first wave.* In a fixed-concurrency run with an infinite request rate — the default
  in `vllm bench serve` and the setup SemiAnalysis's InferenceX uses — all N requests arrive
  at an idle server simultaneously. The reported **p99 TTFT of 1,105 ms drops to 53 ms** once
  the first wave is excluded. The published p99 describes a thundering herd, not a server
  under load, and it grows linearly with concurrency. (ibid.)
- *Coordinated omission.* When a client caps concurrency, the time a request waits for a
  slot is not in its TTFT. Measured from the send, p99 TTFT stays at 39–47 ms at every
  offered load including 150% of capacity. Measured from when the request was *due*: 135 ms
  at 80% load, 2.43 s at 90%, **16.9 s at 100%, 139 s at 150%**. The printed number does not
  rise. The user's experience rises by three orders of magnitude. (ibid.; the pattern is
  Gil Tene's, named in "How NOT to Measure Latency")
- *The same flag, inverted.* `vllm bench serve --random-range-ratio` had its meaning
  reversed upstream at v0.8.4. The identical command produces prompts of either
  `Uniform[0, len]` or exactly `len` depending on the version — a 2× workload difference,
  and the documented root cause of a reported cross-tool throughput gap.
  ([inference-perf comparability docs](https://github.com/kubernetes-sigs/inference-perf/blob/main/docs/comparability.md))

And a result worth sitting with: at 98% of a concurrency sweep's measured peak, three
four-hour runs *all* collapsed into a preemption spiral — but **a ten-minute benchmark,
which is MLPerf's minimum duration, would have seen a healthy server in all seventeen
runs.** The peak of a concurrency sweep is not a plateau; it is the edge of a cliff that a
closed-loop benchmark structurally cannot fall off. (Seven Stopwatches, Oct 2026; the
failure mode is the metastable failure of Bronson et al., HotOS 2021.)

So the field's defining problem is not measurement precision. It is that **tools report
numbers they cannot defend, in units they share with tools that mean something else.**

### The principle that follows

> **A benchmark's first job is to refuse to produce a number it cannot defend.**

This is the design axis `oif bench` is organised around, and as far as we can tell it is
not the organising axis of any other suite. Concretely, in this codebase:

- A suite where **every generation failed** exits non-zero with the cause named, and writes
  `scores: {}` — never `accuracy: 0.0`. A dead endpoint and a bad model must not look alike.
  ([`bench/suite.py`](../suite.py))
- A suite with **partial** failures still scores, but prints *"N/M generations failed and
  count as wrong; the score is a floor"* — because the reader has to know by how much.
- A truncated answer is reported as **"truncated inside the reasoning span (raise
  max_tokens)"**, not as a wrong answer, because a reasoning model that ran out of budget
  mid-thought did not fail the instruction. ([`bench/suites/common.py`](../suites/common.py))
- A missing dataset is **skipped and named**, never scored as zero.
- An LLM-judged benchmark with no separate judge endpoint is labelled **self-judged and not
  comparable**, rather than published as a score.
- A sandbox that cannot start **prints the five namespace counters and bisects which
  namespace refuses**, because "it failed" costs the next person a three-hour allocation to
  learn nothing. ([`bench/sandbox.py`](../sandbox.py))
- Every setting that crosses a host boundary is **echoed** (`== forwarding: ...`), because a
  flag that silently vanishes between two machines surfaces three hours later as what looks
  like a model defect.

Every one of those guards exists because its absence already cost us a campaign. They are
written down in the code with the campaign number attached.

## 3. Vendor asymmetry

Most LLM serving benchmarks are written on NVIDIA hardware, validated on NVIDIA hardware,
and quietly assume it. The assumptions are rarely in the flags; they are in the
preconditions:

- **Root, or Docker, or both.** MLPerf's reference implementations, and most agentic quality
  benchmarks (Terminal-Bench, DeepSWE, NL2Repo), want one container per task. On a shared
  HPC cluster you have no root, no Docker, no `/etc/subuid` entry to build rootless podman
  on, and a scheduler between you and the GPU.
- **Telemetry.** `nvidia-smi` is assumed. AMD's equivalents live in `amdgpu` sysfs with
  different names, different units, and different availability per card.
- **Quantization paths.** `--quantization modelopt_fp4` on SGLang is NVIDIA's path;
  `quark_mxfp4` is AMD's. A suite that hard-codes one cannot measure the other.

`oif bench` runs **rootless, under Slurm, through Apptainer, with no privileged operation
anywhere**, and samples AMD telemetry from `amdgpu` sysfs directly. That is not a
philosophical stance — it is the only way the hardware we have access to can be measured at
all. It happens to also be the configuration most people with a shared cluster are in.

## 4. The landscape, and where this sits

| Tool | What it is | What it does not do |
| --- | --- | --- |
| **MLPerf Inference** (MLCommons) | The industry standard. Closed division fixes model, dataset and preprocessing for apples-to-apples vendor comparison; LoadGen enforces arrival schedules and has a binomial early-stopping rule for latency targets. | Submission-oriented and heavyweight. Fixed reference models, so it cannot answer "what about *my* checkpoint". Quality enters only as an accuracy gate, not as a measured trade-off. Ten-minute minimum run can miss metastable collapse. |
| **AIPerf** (NVIDIA, successor to GenAI-Perf) | The strongest general load generator. Any OpenAI-compatible endpoint; the only `effective_latency` that is documented as coordinated-omission-aware. Matched the simulated server within 0.5 ms at p50 at every rate tested. | Performance only. Defaults to opening every slot at once; default request count `max(10, concurrency*2)` means a default run is two waves. |
| **`vllm bench serve`** | Ships with the engine, delivers load reliably to 500 rps. | Performance only. Infinite default request rate. Its own TTFT p99 at 500 rps carried 42–50 ms of client-side cost invisible in the output. |
| **GuideLLM** (vLLM project) | The best statistical hygiene of the load generators: warmup/cooldown are phases of the measured run, order-statistic confidence intervals, and it *refuses* to print one the sample cannot support. | Performance only. Topped out near 400 rps in independent testing. Nearest-rank percentiles, so not directly comparable to the others' interpolated ones. |
| **inference-perf** (kubernetes-sigs) | Config-driven and explicitly comparability-focused; ships a converter and a documented list of what cannot be translated. | Performance only. No warmup exclusion — every request it sends is measured. |
| **LLMPerf** (Ray/Anyscale) | Simple provider comparison. | Counts every token with the Llama 2 tokenizer regardless of the model, inflating tokens/s by ~18% on English prose and ~31% on code for a Llama 3 model. |
| **lm-evaluation-harness** (EleutherAI) | The quality workhorse; huge task catalogue. | No performance, no power, no hardware awareness. Does not ship SciCode or IFBench. |
| **Artificial Analysis** | Broad, current, public leaderboards. | Hosted endpoints. You cannot choose the GPU, the engine version, or the checkpoint format — which is the entire question here. |

**Where `oif bench` sits:** it is not a better load generator. It *uses* AIPerf for load,
deliberately, because that comparison has already been won. It is the layer above — the
thing that holds one GPU constant and sweeps what you can actually change about a
deployment, then reports the result with its failures still attached.

```
                     measures quality
                            ^
                            |
     lm-eval, HELM  .       |       .  ** oif bench **
                            |          (one GPU, N formats,
                            |           quality + perf + watts,
     ---------------------- + ----------  failures preserved)
                            |
                            |
     Artificial Analysis .  |  . AIPerf, GuideLLM, vllm bench,
       (no hardware         |    inference-perf, LLMPerf, MLPerf
        control)            v
                   measures serving performance
```

Three things are in the top-right quadrant together, and we have not found another tool
that puts them there:

1. **Functionality first.** Before any score, six probes: chat, streaming, determinism,
   vision, tool calling, long context. A benchmark that scores a model which cannot stream
   is measuring the wrong thing. This catches serving misconfiguration *before* it becomes
   a quality number — the exact failure of campaign 10758.
2. **Quality and performance on the same silicon, in the same allocation**, against the same
   engine build and the same flags — so the trade-off is measured rather than composed from
   two sources.
3. **Precision as the swept axis.** BF16 / FP8 / NVFP4 / MXFP4 of the same model, same card,
   same engine. See [PRECISION.md](PRECISION.md).

## 5. What this is not

Stated plainly, because a benchmark that oversells itself is the thing this document is
against:

- **Not an MLPerf submission.** No LoadGen, no closed-division equivalence proof, no
  official standing. Numbers from here are not MLPerf numbers and must never be presented
  as such.
- **Not a better stopwatch.** Load generation is AIPerf's job. If you need the best possible
  arrival-schedule fidelity at 500+ rps, read the comparisons cited above and pick from them.
- **Not a leaderboard.** It measures *your* hardware. Two `oif bench` reports from different
  nodes are comparable only if the report headers say they are — which is why every report
  carries image digests, engine arguments, driver version, power cap, clocks and start
  temperature.
- **Not complete.** Agentic benchmarks that need one container per task (Terminal-Bench 2.1,
  DeepSWE v1.1, NL2Repo, Agents' Last Exam) are *not runnable* in a rootless allocation with
  no subuid range. `python3 bench/suite.py --list` prints that list with the reason for each,
  rather than quietly omitting them.

## Sources

Independent measurement work this document draws on, read 2026-12-10. The first three are
independent analyses rather than primary documentation; they are cited for the mechanisms
they demonstrate, which we reproduced in our own campaign logs.

- "LLM Inference Benchmarks: Seven Stopwatches, One Server", Oct 2026 —
  https://thesoftwarefrontier.com/p/llm-inference-benchmarks-seven-stopwatches
- "Four LLM load generators against a server with known timing", Oct 2026 —
  https://rockyshi.dev/posts/llm-load-generators-against-known-timing
- inference-perf, "Comparing Results Across Benchmarking Tools" —
  https://github.com/kubernetes-sigs/inference-perf/blob/main/docs/comparability.md
- "NVFP4 vs MXFP4 vs FP8", Nov 2026 — https://gpuwerk.com/blog/nvfp4-vs-mxfp4-vs-fp8
- MLPerf Inference submission rules — https://docs.mlcommons.org/inference/submission
- Schroeder, Wierman, Harchol-Balter, "Open Versus Closed: A Cautionary Tale", NSDI 2006
- Bronson et al., "Metastable Failures in Distributed Systems", HotOS 2021
- Agrawal et al., "Etalon: Holistic Performance Evaluation Framework for LLM Inference
  Systems", 2024
- "MR-GPTQ: Accurate 4-bit weight formats", ICLR 2026 — https://arxiv.org/html/2611.00486
