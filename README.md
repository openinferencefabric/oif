<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="brand/oif-logo-dark-1200x400.png">
    <img src="brand/oif-logo-light-1200x400.png" alt="Open Inference Fabric" width="480">
  </picture>
</p>

# Open Inference Fabric

[![ci](https://github.com/openinferencefabric/oif/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/openinferencefabric/oif/actions/workflows/ci.yml)

**One open-source platform to schedule, serve, benchmark and observe LLMs on NVIDIA and AMD GPUs.**

<p align="center">
  <img src="docs/guides/img/07-fleet.png" alt="OIF Fleet dashboard in Grafana: an AMD Radeon PRO W7900 and an NVIDIA RTX A6000 on the same panels for utilisation, memory, power and temperature" width="720">
  <br><sub>One Grafana dashboard for both vendors: a Radeon PRO W7900 and an RTX A6000 on the same panels (<a href="docs/guides/07-observability.md">guide 7</a>).</sub>
</p>

Open Inference Fabric (OIF) assembles open-source AI infrastructure into a suite you can install on GPU servers with one command:

| Layer | Built on |
| --- | --- |
| Orchestration | NVIDIA Run:ai (open source) with the KAI Scheduler: projects, quotas, node pools |
| Serving | NVIDIA Dynamo with vLLM (SGLang and TensorRT-LLM later), one OpenAI-compatible endpoint; AMD GPUs through a ROCm build |
| Performance | NVIDIA AIPerf benchmark profiles and comparison reports |
| Observability | Prometheus and Grafana with DCGM and AMD device metrics exporters, normalised into one vendor-neutral schema |
| Platform | Upstream Kubernetes (kubeadm), NVIDIA GPU Operator, AMD GPU Operator |

> **Status: v0.1 in development.** Built and tested on real hardware: Run:ai with the KAI Scheduler on both vendors
> (a node pool and quota per vendor, fractional GPUs on NVIDIA and AMD), a highly available multi-node cluster, Dynamo
> serving under Run:ai on NVIDIA, Dynamo on the W7900 through OIF's ROCm image, and `oif bench`. Next: the
> cross-vendor benchmark, Dynamo on AMD under Run:ai, then one AI gateway. Start with the
> [install guides](docs/guides/README.md); progress is in [TASKS.md](TASKS.md).

## Why

Teams with both NVIDIA and AMD GPUs run separate stacks per vendor: different serving endpoints, different dashboards, no shared quotas, and benchmarks that cannot be compared. OIF puts both vendors behind one scheduler, one API, one benchmark tool and one set of dashboards — with a clean, reversible installer.

## Usage

```bash
./oif check                                # read-only host and GPU report
cp .env.example .env && $EDITOR .env      # addresses, tokens
sudo ./oif install                         # questions first, then unattended
sudo ./oif status | plan                   # progress; preview of uninstall
sudo ./oif uninstall                       # back to the OS default
sudo ./oif bench --profile quick          # on a GPU node: Dynamo against its plain engine, AIPerf, HTML report
```

## Requirements

| | Tested |
| --- | --- |
| Operating system | Ubuntu 26.04 on bare metal or VMs with GPU passthrough; OIF installs Kubernetes 1.35 itself (kubeadm) |
| GPUs | NVIDIA RTX A6000 and AMD Radeon PRO W7900 (gfx1100); one vendor or both, in one server or in separate ones |
| Layout | One server, or 3 control-plane nodes and GPU workers with a highly available API ([guide 10](docs/guides/10-multi-node.md)) |
| Settings | Addresses, GPU choices and passwords in `.env` ([.env.example](.env.example)); `oif install` asks for what is missing |
| Hard VRAM cap for AMD GPU fractions | Linux 6.14 or later (dmem cgroup) |

Run `./oif check` first: it reports, without changing anything, what it finds on the host and its GPUs. Every change
`oif install` makes is recorded, and `oif uninstall` returns the host to the OS default.

Reference server: AMD EPYC 9684X, 751 GiB RAM, NVIDIA RTX A6000 and AMD Radeon PRO W7900, Ubuntu 26.04. Multi-node
work uses the [hybrid-gpu-lab](https://github.com/manmohanbrahma/hybrid-gpu-lab).

## Results

**Where Dynamo's faster first token comes from.** `oif bench` runs Dynamo against the plain vLLM it is built on, same
vLLM release (0.33.0), same GPU, same model (Qwen3-0.6B). Dynamo's time to first token is lower on both vendors: on the
RTX A6000, chat at 32 users, 90 ms with vLLM against 36 ms with Dynamo. Tracing showed why: the cost sits in vLLM's
output path, in its single API process (about 37 ms on the A6000 and 39 ms on the W7900 at 16 users), not in the GPU or
the vendor. Queueing, prefill and the HTTP layer take the same time in both stacks.

Method in [guide 18](docs/guides/18-oif-bench.md) and [docs/BENCHMARK.md](docs/BENCHMARK.md); raw results, versions
and traces in [docs/evidence/B-1b](docs/evidence/B-1b/README.md) (W7900) and
[docs/evidence/B-2](docs/evidence/B-2/README.md) (A6000). A fair comparison of the two GPUs is the next benchmark step.

## Upstream contributions

OIF's patches go back to the projects it builds on, each with lab evidence:

| Pull request | Change | State |
| --- | --- | --- |
| [KAI Scheduler #2557](https://github.com/kai-scheduler/KAI-Scheduler/pull/2557) | binder: do not modify the configured reservation pod resources | merged |
| [KAI Scheduler #2594](https://github.com/kai-scheduler/KAI-Scheduler/pull/2594) | scheduler: honour a required topology level above the job's lowest common domain | merged |
| [gpu-fractioning #175](https://github.com/kai-scheduler/gpu-fractioning/pull/175) | fractiond: limit AMD GPU memory with the dmem cgroup | merged |
| [Dynamo #21033](https://github.com/ai-dynamo/dynamo/pull/21033) | container: ROCm builds of the vLLM and SGLang runtimes | open |
| [run-ai #3950](https://github.com/dsx-ai-factory/run-ai/pull/3950) | cluster-sync: count AMD GPUs in the node inventory | open |
| [run-ai #8040](https://github.com/dsx-ai-factory/run-ai/pull/8040) | frontend: cancel on the installation step of the New cluster flow | open |
| [kwok #1808](https://github.com/kubernetes-sigs/kwok/pull/1808) | docs: an AMD GPU nodes example | open |

Every patch, issue and workaround, with its status: [docs/UPSTREAM.md](docs/UPSTREAM.md).

## Documentation

Start here:

| Document | Purpose |
| --- | --- |
| [Install guides](docs/guides/README.md) | Step-by-step install and deployment, each written from a tested run |
| [Project brief](docs/PROJECT-BRIEF.md) | One page for partners, sponsors and new contributors |
| [Architecture](docs/ARCHITECTURE.md) | Layers, flows, telemetry schema, repository layout |
| [Benchmark method](docs/BENCHMARK.md) | How `oif bench` measures: hardware configurations, metrics, workloads, quality benchmarks |
| [Upstream changes](docs/UPSTREAM.md) | Every patch and workaround, prepared for the upstream projects |
| [Security](docs/SECURITY.md) | Security requirements |

<details>
<summary>For contributors: how the project is planned, built and recorded</summary>

| Document | Purpose |
| --- | --- |
| [PRD](docs/PRD.md) | What we are building and why; goals and success criteria |
| [SDLC](docs/SDLC.md) | How we build, test, document and release (process for humans and agents) |
| [Design](docs/DESIGN.md) | CLI, dashboard and report conventions |
| [Rules](docs/RULES.md) | How code is written and changed |
| [Tasks](TASKS.md) | What we build next, in order |
| [Decisions](docs/DECISIONS.md) | Architecture Decision Records (ADRs) |
| [Memory](docs/MEMORY.md) | Current project state |
| [Test plan](docs/TEST_PLAN.md) | What "working" means |
| [Design sketches](docs/design/) | Vendor-agnostic job model, lab acceptance checks |
| [Presentations](presentations/) | Feature and product decks |
| [Research](docs/RESEARCH.md) | Sources behind the decisions |

</details>

## Contributing

Testers with NVIDIA, AMD or mixed GPU servers, reviewers for the upstream Run:ai and KAI work
([docs/UPSTREAM.md](docs/UPSTREAM.md)), and contributors are all welcome: see [CONTRIBUTING.md](CONTRIBUTING.md) and
the [Code of Conduct](CODE_OF_CONDUCT.md). Report security problems privately ([docs/SECURITY.md](docs/SECURITY.md)).

## Licence

Apache-2.0. NVIDIA, Run:ai, Dynamo, AMD, ROCm and Radeon are trademarks of their owners; this project is not affiliated with or endorsed by them.
