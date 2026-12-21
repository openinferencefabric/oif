# Measuring a precision format on your own GPU

The flagship use of this suite: take one model, serve it in several numeric formats on the
same card with the same engine, and measure what each format costs and buys — in tokens per
second, in watts, and in task quality.

## Why this cannot be read off a vendor chart

Three independent reasons a published format comparison does not transfer to your hardware.

### 1. The accuracy cost depends on the model, not just the format

Percentage of FP16 quality retained, post-training round-to-nearest, from the MR-GPTQ study
(ICLR 2026):

| Model | NVFP4 | MXFP4 |
| --- | --- | --- |
| Llama-3.1-8B-Instruct (W4A4) | 94.8% | 88.1% |
| Llama-3.3-70B (W4A4) | 98.6% | 96.8% |
| Qwen3-32B (W4A4) | 99.8% | 91.8% |

A 5-point spread between models for the *same* format, and the ordering is not monotone in
size. You cannot read your model's number off another model's row.

### 2. The speed benefit depends on the silicon

Native FP4 tensor-core math requires Blackwell. Everywhere else a 4-bit checkpoint runs on a
weight-only path:

| Architecture | FP8 | NVFP4 / MXFP4 |
| --- | --- | --- |
| Blackwell (B200, B300, RTX 5090, GB10) | native | **native** |
| Hopper (H100, H200) | native | weight-only (Marlin) |
| Ada (L40S, RTX 4090) | native | weight-only (Marlin) |
| Ampere (A100, RTX 3090) | weight-only | weight-only (Marlin) |

Weight-only still quarters the weight memory, so **single-user decode — which is
bandwidth-bound — gets most of the benefit anywhere.** What you lose off Blackwell is the
compute speedup in prefill and in batched serving. So the value of FP4 depends on your
*workload shape* as much as your card: a long-prompt agentic workload and a short-prompt
chat workload will disagree about whether the format was worth it, on the same GPU.

AMD's formats are a separate matrix again (`quark_mxfp4` in SGLang; OCP MX support varies by
Instinct generation), and are far less covered by published comparisons than NVIDIA's — which
is precisely why measuring locally matters more, not less, on AMD.

### 3. A native-format checkpoint is not the same thing as a converted one

Models increasingly ship *trained into* a 4-bit format rather than quantized down to it.
gpt-oss-120b was post-trained with MXFP4 MoE weights and has no BF16 version to lose accuracy
against. Nemotron 3 Super was pretrained in NVFP4. For those, "the quantization cost" is not a
meaningful quantity — there is no higher-precision original.

NVIDIA's own DeepSeek-V4.1-Flash card shows the converse: converting MXFP4 experts to NVFP4
moved six benchmark scores by between **−0.4 and +1.2 points** while the checkpoint grew from
~476 to ~492 GiB. Within noise on quality, measurably worse on memory.

**The practical rule, which this suite is designed to let you verify rather than trust: a
model's native format beats a conversion.**

## What a precision comparison must hold constant

Everything except the checkpoint. The suite enforces most of this; the rest is on you.

| Held constant | How |
| --- | --- |
| GPU and node | one allocation, one GPU under load at a time (ADR-009) |
| Engine build | the same pinned image digest from `versions.env` for every format |
| Engine arguments | identical apart from what the checkpoint itself forces |
| Context length | one `BENCH_CTX` for the whole campaign |
| Prompts | fixed seed; exact output lengths via `ignore_eos` |
| Thermal state | every run starts below `BENCH_MAX_START_TEMP_C` |
| Token budget | one `BENCH_SUITE_MAX_TOKENS` across formats |

That last row is not bookkeeping. A reasoning model spends its generation budget thinking
before it answers; if one format gets 16k tokens and another 32k, the one with the smaller
budget loses items to truncation and scores worse for a reason that has nothing to do with
its numerics. We lost two IFBench items to exactly this in campaign 10777 and again at 16384
in 10805.

**Two things are not comparable and the suite says so rather than hiding them:**

- **KV cache precision is a separate axis from weight precision.** An FP8 KV cache with BF16
  weights is a different configuration from FP8 weights. Quality is far more sensitive here
  than the weight format: on Llama-3.3-70B, MMLU with an FP8 KV cache is ~82.5, NVFP4 ~81.9,
  but MXFP4 ~77.8 — a 4.7-point drop from the KV cache alone. Sweep one axis at a time.
- **A different checkpoint can be a different model.** Community quantizations are sometimes
  built from a different base revision than the one they claim. If the card carries no
  accuracy table against the original, you are the test set.

## How to run one today

The precision sweep works now by passing the format variants as separate models. They share
the card, the engine, the flags and the prompts, so the report rows are directly comparable.

```bash
# fetch each checkpoint once (login node; compute nodes have no network)
./oif-amd.sh fetch nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-NVFP4
./oif-amd.sh fetch RedHatAI/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-FP8

# performance across both formats, one GPU, one allocation
sudo ./oif bench --profile full \
  --models "nvidia/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-NVFP4 \
            RedHatAI/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-FP8"

# quality across both formats, same engine build
sudo ./oif bench quality --profile quality-suite \
  --models "<the same two ids>"
```

On a Slurm cluster, the same thing in one allocation:

```bash
OIF_AMD_HOST=<host> OIF_AMD_VIA=<jump> MINUTES=480 \
VLLM_EXTRA="--trust-remote-code --reasoning-parser nemotron_v3" \
./stage.sh run campaign <hf-repo> quick quality-suite
```

### Read the result like this

For each format the report gives you, on the same silicon:

- `ready in Ns` — load time, which scales with checkpoint size and matters operationally
- VRAM at steady state — what you actually got back for the smaller weights
- output tok/s and TTFT per workload and concurrency
- watts and tokens-per-joule
- the quality scores, with failures and floors attached

Then the trade-off is a subtraction you perform yourself, with both sides measured under
identical conditions. **That subtraction is the deliverable.** The absolute numbers belong to
your node; the difference between two rows of the same report is the transferable result.

## Honest status

What is built, and what is not, as of 2026-12-10:

| Capability | Status |
| --- | --- |
| Serve and measure any OpenAI-compatible checkpoint, any format the engine accepts | **works** |
| Several formats in one campaign, same card and engine | **works** (pass them as `--models`) |
| Functionality probes per format before scoring | **works** |
| Quality suites per format (IFBench, SciCode, AA-LCR) | **works**, SciCode included: its sandbox failed four campaigns on a process-limit bug, now fixed, selftest 7/7 |
| GPU telemetry: busy, VRAM, power, temperature, clocks | **works** on AMD (`amdgpu` sysfs) |
| A format-vs-format delta table with a noise verdict | **not built.** The report computes that verdict for *stack* pairs (Dynamo vs engine), not model pairs. Today you compare the rows by hand. |
| Automatic detection of which format a checkpoint is, and whether this GPU runs it natively or weight-only | **not built.** It is the single most useful thing to add next: a run that is silently on a Marlin fallback is a well-formed wrong answer about the format. |
| KV-cache precision as a swept axis | **not built** |
| Precision sweep as a first-class profile (B-3) | **planned** — see `docs/BENCHMARK.md` |

The last three rows are the honest gap between what this document argues for and what the
code does. They are listed here rather than omitted, for the reason the whole suite exists.
