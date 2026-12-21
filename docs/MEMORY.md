# Memory

Current state of the project. Update after every task.

## Status (2026-10-28)

- Phase 0: research and project documents written (T-001). Repository public (T-002); moved to github.com/openinferencefabric/oif on 2026-11-02.
- **P1.1** (single-node NVIDIA stack) done through T-107: host prep, kubeadm, NVIDIA GPU Operator, Run:ai 3.0.20, observability, uninstall/reinstall verified on the reference host.
- **P1.2** (AMD on the same node) done through T-115: AMD GPU Operator v1.5.1, dual-vendor recording rules and dashboards, per-vendor ResourceQuota (ADR-015), Run:ai patches so AMD GPUs appear in inventory and UI (ADR-016).
- **P1.3** multi-node hybrid cluster on [hybrid-gpu-lab](https://github.com/manmohanbrahma/hybrid-gpu-lab) (cp1–3, gpu-amd W7900, gpu-nvidia A6000):
  - [x] T-119 lab VMs with GPU passthrough
  - [x] T-120 node list, cluster SSH key, per-node runner (`tests/lab/t120-nodes.sh`, 66 checks with reboot path)
  - [x] T-121 HA Kubernetes with kube-vip on `OIF_API_VIP` (`tests/lab/t121-cluster.sh --failover`, 14 checks)
  - [x] T-122 GPUs on their nodes (`tests/lab/t122-gpus.sh`, 20 checks)
  - [x] T-123 Run:ai node pools `nvidia` / `amd` (`tests/lab/t123-runai.sh`, 27 checks; regression T-120/T-121/T-122 pass). Guide 10. Presentation updated.
  - [ ] T-124 demonstration and multi-node guides (stop cp1, workloads in both pools, dashboards, uninstall across nodes, lab recreate)
- **P1.4 Topology & Intent** defined (ADR-019 accepted, ADR-020 testing strategy):
  - Design: `docs/design/Vendor-Agnostic-Job-Model.md` (includes supported/unsupported placement contract)
  - Lab acceptance: `docs/design/P1.4-Lab-Acceptance-Checks.md` (bounded by current lab hardware)
  - Tasks T-130 – T-136 in TASKS.md (not started)
- Product docs: PRD v0.1, Product Strategy presentation, AMD pitch deck (artifact), SDLC.md
- Presentations for T-119–T-123 and product strategy under `presentations/`
- Guide 9 (uninstall) and Guide 10 (multi-node hybrid cluster) written; guides 1–8 remain single-node focused until T-124 hardens the multi-node path

## Plan

Three projects (ADR-010): Project 1 orchestration (Run:ai on NVIDIA, then AMD, then multi-node HA, then topology & intent), Project 2 Dynamo serving and fair benchmark, Project 3 AI gateway and self-service API (ADR-018 proposed).

Process: [docs/SDLC.md](SDLC.md).

## Current task

T-120 – T-123 done and tested on hybrid-gpu-lab (guide 10; lab scripts t120–t123 pass). Next implementation work: **T-124** (demonstration: stop cp1, workloads in both pools, dashboards, uninstall across nodes, `lab recreate`, install again).

Still open from earlier slices: T-116 KAI vendor-aware placement on mixed nodes. T-003 CI done (guide 15): every push runs the static checks, Go tests, patch check and secret scan; keep it green before merging.

P1.4 (T-130+) is defined and ready to start after P1.3 checkpoint (or in parallel for design-only work). Cross-vendor distributed model-parallel execution remains unsupported by default until an engine and configuration are explicitly validated.

## Multi-agent note

- **Claude Code**: implementation (installer, stages, tests, guides from real runs).
- **Grok**: architecture, ADRs, PRD, design docs, presentations, acceptance criteria, SDLC alignment.
- Shared contract: TASKS.md + ADRs + RULES.md + SDLC.md. Claim tasks with `[~]` and agent name.

## Notes

- Multi-node design is ADR-017: one entry point on the first control-plane node; same stages and own change record on every node; cluster key only after initial install; uninstall walks every node.
- Single-node remains the default when `OIF_NODES` is empty.
- Vendor-agnostic job surface and AcceleratorDomain: ADR-019; testing environments ADR-020.
- Lab acceptance scripts: `tests/lab/t120-nodes.sh`, `t121-cluster.sh`, `t122-gpus.sh`, `t123-runai.sh`, `t124-ha.sh` with `t124-probe.py` run outside the cluster (inside, kube-proxy answers the ingress address itself).
- Platform HA is ADR-022 with its amendments: copies on different control-plane nodes, CloudNativePG database (always `clusters.postgresql.cnpg.io`: Run:ai has its own `cluster` CRD), `oif-conntrack-reaper` host service, MetalLB only on control-plane nodes, 20 s node detection, `wal_keep_size` 4GB.
- Long lab tests: run them detached (`systemd-run` on the node, `setsid nohup` on the host); a dropped laptop link lost run 5 and run 6 of T-124. Host clean check: `tests/host/verify-clean.sh`.
- The reference host has no `curl` or `git` out of the box; oif uses Python and `wget`.
- Every step ships with a guide in `docs/guides/` (owner's rule, 2026-10-24).
- KAI images (T-141, ADR-032 amendment 2026-11-14): stage amd-fractions picks stock (no AMD GPU, or AMD_FRACTIONS=none), kai (AMD GPUs only on mixed nodes: patched KAI, no sharing plugin) or kai+share (an AMD-only node). NVIDIA-only clusters run stock KAI on purpose; AIJob must not set a required topology level for a pool inside one domain there. Drop patch 0007 when Run:ai ships KAI with KAI#2594.
- `oif bench` (B-1, guide 18, docs/BENCHMARK.md, ADR-033 proposed): `oif bench` execs `bench/oif-bench.sh` before any install state is touched; plain containers on the GPU node (stop the kubelet first); images from versions.env (`BENCH_*`, `DYNAMO_ROCM_IMAGE`); a stack without an image is skipped. Dynamo runs without etcd/NATS: `DYN_DISCOVERY_BACKEND=file`, `DYN_REQUEST_PLANE=tcp`. Both vLLM and Dynamo accept `ignore_eos` at the request root, so AIPerf `--extra-inputs ignore_eos:true` gives exact output lengths. AIPerf 0.13.0 writes `profile_export_aiperf.json` with top-level metric objects (avg, p50, p90, p99). SGLang publishes ROCm images only for Instinct (gfx942, gfx950, gfx1250), so the SGLang pair waits on S-5. Roadmap B-2 to B-6: hardware configurations (A6000 against W7900), workload catalogue, knee and MTP, quality, through the platform. B-1 result (2026-11-14, docs/evidence/B-1): full profile takes about 7.5 h (8B) and 6 h (0.6B) on the W7900, so run one model per `systemd-run` unit and only one `oif bench` per GPU at a time (two runs share the container name oifb-srv and port 8000: B-1a). The W7900 runs at its 241 W cap from concurrency 1 and reaches 97-104 C hotspot during points. The noise verdict needs the 2% floor: spreads are 0.1-0.3%. The pinned Dynamo digest is an image index; runs record the amd64 manifest inside it. Podman's RepoDigests after `podman push` is the digest of its local manifest, not the pushed one (podman recompresses layers): pin the digest the registry gives for the tag (S-5). Run a bench under `systemd-run`, never in an SSH shell: a dropped session ends the bench and its cleanup removes the server mid-point (S-5 run 1).

## Known issues and risks

- Dynamo has no official ROCm support (ADR-002); decided by S-1. Since 2026-11-06 (ADR-002 amendment) oif builds Dynamo's vLLM image for AMD from its fork openinferencefabric/dynamo branch `rocm` (upstream draft ai-dynamo/dynamo#12537 by Andy Luo, AMD, rebased and co-developed): `render.py --device rocm` on `vllm/vllm-openai-rocm`, which installs into the system Python (no /opt/venv, unlike main's xpu/cpu images); vLLM >= 0.26.1 imports NIXL as `nixl_rocm` on ROCm, so no `rixl` alias; nixl_cu12 must not share the interpreter with nixl_rocm. Upstream requires DCO plus Verified signatures (signing key in ~/.ssh, configured only in the dynamo clone). Building needs about 150 GB free; the owner's workstation lacks it, so build on the lab (images/dynamo-vllm-rocm/build.sh, T-211).
- SGLang on the W7900 (gfx1100) needs OIF's build of AMD's RDNA line (S-5, images/sglang-rocm): torch 2.10 + ROCm 7.2.4, Triton attention, no aiter. The vLLM image is on ROCm 10.0, so vLLM against SGLang on the W7900 compares two ROCm generations as well as two engines; say so in every report.
- Run:ai GPU quotas count both vendors as one; per-vendor caps on a mixed node use ResourceQuota (ADR-015). On multi-node with one vendor per server, real node pools replace that (T-123).
- The KAI scheduler can bind an NVIDIA pod when only the AMD GPU is free on a mixed node; T-116.
- GPU fractions (T-108, ADR-032): NVIDIA driver branch 615-server makes Run:ai's fractioning daemons run (NRI memory limits enforced by the driver, MPS); a node below r615 keeps them off and Run:ai shows Missing prerequisites. AMD: done in T-126 (guide 13; soft isolation): KAI v0.18.3 fractions are NVIDIA-only (scheduler readiness check, binder, reservation pod on nvidia.com/gpu + NVML); a CDI pod annotation is not injected by containerd; the W7900 shares evenly between capped pods, an uncapped pod starves the others.
- Run:ai projects without their own `defaultNodePools` inherit their department's; Run:ai's own default is `default` only, a pool without GPUs. Stage one-vendor (T-125) sets `nvidia, amd, default` on every department. `GET /api/v1/org-unit/departments` leaves out `defaultNodePools` and `description`: read `/departments/<id>`. PUT takes the GET body without the read-only fields (no `name`).
- AMD GPU fractions (T-126): oif rebuilds KAI v0.18.3 (patches/kai/) and runs the oif-amd-share NRI plugin; only KAI's binder may set oif.ai/amd-gpu* (policy). KAI's admission gives every fraction pod runtimeClassName nvidia, so AMD-only nodes map that runtime to runc (node stage amd-runtime). RunaiConfig takes KAI image overrides (spec.binder.image, spec.binder.resourceReservation.image, spec.runai-scheduler.image). In the UI form, keep only pool amd or a fraction runs on NVIDIA first. KAI patches must be rebased when Run:ai bumps KAI (KRM).
- T-127: half-GPU AMD templates (pool amd) and the automatic PyTorch cap (PYTORCH_ALLOC_CONF=per_process_memory_fraction from the plugin); vLLM needs --gpu-memory-utilization below the share. A rebuilt patched image keeps its tag: oif restarts its deployment and copies it to a node unless the content (digest) matches. cluster-redis must stay single on the HA platform (workspace login sessions). The workstation <-> lab link is ~115 KB/s: a fresh browser needs ~80 s for the Run:ai UI; do not advise Ctrl+F5.
- T-128: AMD fraction memory isolation is soft in practice too: a pod that calls set_per_process_memory_fraction(1.0) takes more than its share (23 of 22.5 GiB next to a 20 GiB neighbour). An empty value in .env never overrides a saved setting (env_load), so switching a none back on needs an explicit value (AMD_FRACTIONS=all, RUNAI_PATCHES=all). Lab tests change settings with .env + install --reconfigure; `VAR=x sudo ./oif install` changes nothing.
- One job, one vendor (T-125): KAI binds a workload's PodGroup to one node pool; ValidatingAdmissionPolicy `oif-one-gpu-vendor` refuses a pod asking for both vendors. Run:ai distributed workloads (PyTorch, MPI) need the Kubeflow training operator, which oif does not install.
- Dynamo (S-4, guide 16): 1.6.1 runs under Run:ai 3.0.20 with the chart's defaults (Grove and its bundled KAI off); Run:ai lists a DynamoGraphDeployment as a workload and KAI applies the project quota. A DGD is non-preemptible: it never borrows over quota. Pool labels: set `runai/node-pool` in every component's `podTemplate.metadata.labels`; the DGD-level label does not reach the pods and the GPU-less frontend otherwise falls through to another pool (T-129). T-201: stage `dynamo` (installer/stages/85-dynamo.sh) installs it as release dynamo-platform in dynamo-system (takes over a hand install), only with an NVIDIA GPU; `DYNAMO=none` removes release, CRDs and namespace (and every DGD); uninstall removes it with the cluster. `runai_api.py workloads` lists workloads as Run:ai shows them.
- Kernel 7.0 inbox amdgpu reports phantom UMC ECC errors on the W7900; the AMD metrics exporter needs a raised threshold.
- Both GPUs throttle when loaded together on the reference chassis (ADR-009).
- Multi-GPU same-vendor domains (NVLink / Infinity Fabric packing of gpuCount > 1) and Instinct-class hardware are not available on the current hybrid-gpu-lab (1 GPU per vendor worker). Acceptance claims for those cases must be deferred or bounded until suitable hardware exists.
- Hard VRAM cap for AMD fractions (S-8, T-139): kai-scheduler/gpu-fractioning's `fractiond` with an AMD backend (fork `openinferencefabric/gpu-fractioning`, `--gpu-vendor=amd`) writes `dmem.max` on the pod cgroup from the binder's annotations; lab PASS 2026-11-03 (0.25 pod stopped at 11,264 of 11,516 MiB, 0.5 neighbour unaffected). The kubelet already enables `dmem` down kubepods.slice on kernel 7.0. The kubelet pulls images one at a time: a 20 GB pull blocks every other pod on the node; the lab test uses `manmohanbrahma/oif-vram-probe` (122 MB, HSA).
- T-139 (done 2026-11-03, t139 10/10, t128 18/18): OIF installs the hard VRAM cap: stage amd-fractions builds fractiond from the fork (GPU_FRACTIONING_REF, codeload tarball with checksum; `GOWORK=off`, the root module builds fractiond with its ./pkg replace), labels nodes `oif.ai/amd-vram-cap=dmem` after checking `dmem.capacity` over SSH, DaemonSet oif-fractiond (privileged, host /sys read-only, host cgroup tree read-write, plugin index 20). A unit-test kubectl stub must read stdin on `apply -f -`, or render gets a broken pipe and the stage dies with "rejected".
- T-129 (done 2026-11-03, t129 10/10, t123 31/31): Run:ai writes a workload's node pools as OR'd node-affinity terms (`oif.ai/gpu-vendor In [nvidia]`, `In [amd]`; pool default = `runai/node-pool DoesNotExist`), and the UI's whole GPU as `nvidia.com/gpu`; KAI counts AMD and NVIDIA GPUs alike, so a vendor-specific pod can be placed in the other vendor's pool. Webhook oif-vendor-pool (stdlib Go, no client-go; service account token against the API server) pins pods; policy oif-vendor-agnostic-gpu refuses vendor-less fractions allowed on both. Kubernetes 1.35 here has no MutatingAdmissionPolicy API. Project namespaces carry label `runai/queue`. Since T-129 a fraction submitted without choosing a pool is refused; T-125's lab Job names pool nvidia on the Job.
- T-137 (done 2026-11-03, 7/7): Run:ai exports one queue per project and node pool (`runai_*_per_queue{project, nodepool}`; department queues have no project and -1 = no quota). oif:project_gpu_* are sums over oif:project_pool_gpu_* (max per pool, -1 as 0). Grafana cannot hide a panel by its data: an empty panel gets a noValue explanation instead.
- T-138 (done 2026-11-04, 8/8): Run:ai's Overview and Analytics read every metric number from the control plane's Thanos (remote write from Prometheus runai/runai to https://<domain>/api/v1/receive); only node and GPU device counts come from its database. Thanos receive with more than one copy needs the Bitnami chart's `receive.service.additionalHeadless: true` or the hashring is 127.0.0.1 alone. A StatefulSet's serviceName cannot change: re-create it with `--cascade=orphan`, then wait on its revision status, not `kubectl rollout status` (returns at once on a new object). `runai_api.py telemetry TYPE` reads what the Overview shows.
- T-140 (done 2026-11-04, 13/13): Run:ai 3.0.20's workload forms share `hybrid-compute-resource-section` (UI patch 0005 adds the vendor choice there); "GPU devices" is always `nvidia.com/gpu`, a whole AMD GPU is the extended resource `amd.com/gpu`, and a form "whole GPU" has no `gpuRequestType` while a compute preset stores it as portion 1. KAI's scheduler reads GPU memory only from `nvidia.com/gpu.memory` (oif's KAI patch 0005 adds AMD's `beta.amd.com/gpu.vram.<size>`); never put `nvidia.com/gpu.memory` on an AMD node (Run:ai's status-updater adds both, KAI's pod-group controller refuses both). Run:ai's frontend image has no shell: check the UI over HTTPS. Workload REST: POST /api/v1/workloads/trainings with spec.compute and spec.nodePools; compute presets: /api/v1/asset/compute (name and description only, no labels).
- S-9 (done 2026-11-05, 14/14): KAI v0.18.3's topology scheduling keeps a gang in one domain (Topology levels of node labels, annotations `kai.scheduler/topology`, `kai.scheduler/topology-required-placement`; `kai.scheduler/batch-min-member` makes a Job one gang, the Job grouper's default is 1 pod and then the domain is chosen for one pod). KWOK v0.8.0's `stage-fast.yaml` has a `pod-complete` Stage that finishes Job pods at once: delete it, or fake pods free their GPUs (that was the first run's "over-commit"). Fake AMD nodes: tools/fake-gpu (labeller labels, naming strategies, SPX/DPX/QPX/CPX x NPS; MI350P SPX/DPX/CPX of 4; RDNA 2 SIMDs per CU, CDNA 4).
- T-130 (done 2026-11-05, 12/12): domain = node label (ADR-019 amendment). Agent oif-topology labels its own node; ServiceAccount tokens carry `authentication.kubernetes.io/node-name` in userInfo.extra (Kubernetes 1.35), which policy oif-topology-own-node checks. NVSwitch = NVIDIA PCI device of class 0x0680; AMD xGMI hive in `/sys/class/drm/card*/device/xgmi_hive_info/xgmi_hive_id` (0 or missing: none). KAI ignores nodes missing a Topology level's label, so every GPU node gets all three labels.
- T-132 (done 2026-11-06, t132 8/8, S-9 on oif-accelerator 14/14): A workload with any kai.scheduler/ annotation of its own gets no topology from Run:ai, and KAI ignores a required level when the pod group has no topology name (getJobTopology: "" = no constraint), so "require one domain" = kai.scheduler/topology AND the required level (lab: required alone ran unconstrained). Run:ai 3.0.20 network topologies (`/api/v1/network-topologies`, levels top first, no update: delete and recreate) become KAI Topologies of the same name (Run:ai agent); a node pool's `networkTopologyId` (PATCH `/api/v1/node-pools/{id}`; a PATCH without the field clears it) makes Run:ai add `kai.scheduler/topology` and `topology-preferred-placement=<lowest level>` to every workload submitted into the pool. KAI Topologies created in the cluster are synced up with source "Cluster". KAI v0.18.3 (and main 4261bdf) topology bug: lowestCommonDomainID walks down while all the job's nodes agree and stops only at the preferred level, so in a pool whose nodes share one domain below the required level (one-node pool) the required level's domains get no free resources computed and the job waits ("not enough resources: GPUs, pods"); oif KAI patch 0007 stops at the required level too. The patched KAI is built only by stage amd-fractions (AMD-only nodes), T-141.
- T-142 (done 2026-11-13, gf175 11/11): fractiond on AMD re-applies `dmem.max` in place on NRI `Synchronize` for containers created while it was down (ContainerUpdate with the same unified values; no restart). In a lab script, a remote command run through `amd_node_run` runs as the SSH user: containerd needs `sudo ctr`. Never `cmd | grep -q` under pipefail on a stream (kubectl logs): grep exits at its first match, the writer dies of SIGPIPE, and a found line reads as a failure; grep a captured string instead.
- tools/fake-gpu (2026-11-13): MI350X and MI355X (CDNA 4, two I/O dies) have memory modes NPS1 and NPS2 only, and NPS2 goes with DPX, QPX or CPX (AMD MI350 microarchitecture page; amdgpu 30.20.0 added NPS2 + CPX). The MI300X matrix (NPS2 with DPX, NPS4 with QPX or CPX) does not carry over; the generator had applied it and allowed an impossible MI355X cpx_nps4.
- T-143 (2026-11-14): Ubuntu's prebuilt NVIDIA modules are per kernel (linux-modules-nvidia-<branch>-open-<kernel>); the flavour package (-open-generic) depends only on the newest kernel's modules, which depend on that kernel's image, so with unattended-upgrades it adds nothing the node would not install anyway. The GPU Operator (v26.7.1) toolkit's driver-validation init container decides once at boot between host driver and driver container ("No pre-installed driver detected on the host" -> waits for a driver container forever): after loading a missing host driver, delete the node's toolkit pod. A virtual kernel (linux-image-virtual) is the generic flavour.
- T-131 (done 2026-11-14, t131 12/12): AcceleratorDomain (oif.ai/v1alpha1, cluster-scoped, short name adom) is a read-only view kept by Deployment oif-domains = the oif-topology image with --domains (one image, two modes); status only (status subresource: create the object, then JSON-patch "add /status"); a domain counts GPUs requested by unfinished pods bound to its nodes. Object names are the label value lower-cased with _ -> -.
- T-133 (done 2026-11-14, t133 17/17): AIJob (oif.ai/v1alpha1, namespaced) -> controller oif-aijob picks the vendor before the Job exists (a pod must name nvidia.com/gpu or amd.com/gpu; KAI cannot choose) from the AcceleratorDomain view (30 s old at most), preferVendor soft, nvidia first until T-134; the Job (owned by the AIJob, same name) carries runai/node-pool, schedulerName runai-scheduler, runtime class nvidia on NVIDIA; the Job is the source of truth for the vendor (status rebuilt from it). Spec immutability and the cross-vendor refusal are CRD CEL rules (no webhook). Job and pod label oif.ai/aijob=<name>.
- T-134 (done 2026-11-14, t134 10/10): PlacementPolicy "default" per project namespace, fallback "default" in oif-aijob; precedence AIJob > namespace > cluster > nvidia,amd. In a CRD, a description with a comma inside a YAML flow map {...} must be quoted: unquoted it adds a key with a null value, which the API server accepts on create and refuses on the next update (strict decoding); test_render.sh now fails on any null in a CRD schema. Lab tests that use the GPUs must wait until the AcceleratorDomain view shows them free before they start and before they exit.
- T-135 (done 2026-11-14, t135 13/13): domain and AIJob figures come from kube-state-metrics (metricLabelsAllowlist copies node label oif.ai/accelerator-domain and pod label oif.ai/aijob), no exporter of oif's own; stage prometheus reruns when kps-values*.yaml change. Prometheus runs two replicas that evaluate the rules each on its own: a check right after a rule change can see no value yet, and T-137's team-c total failed once after the upgrade (7/7 alone); if it recurs, query each replica.
- T-136 (done 2026-11-14): the vendor-agnostic path is documented in guide 19 (start-to-finish list, cross-vendor refusals) and guide 17 (domains); no separate P1.4 walkthrough guide, to avoid two copies. P1.4's tasks are done; its presentation is the owner's.
- T-901 (2026-11-15): a platform manifest that pins a pod to the platform node uses ${SYSTEM_NODE_SELECTOR} (from platform_render: the runai-system label on several nodes, {} on one node), never ${SYSTEM_LABEL} directly: stage system-nodes labels nothing on a single node, so such a pod stays Pending there. T-131 and T-133 were only tested multi-node.
- T-901 (2026-11-16): the resume unit (oif-resume.service) is Type=simple. As Type=oneshot the whole install was its start: it held the boot open (36 min) and, once the install removed the unit and ran daemon-reload, the start timeout came back and systemd killed the run ("start operation timed out"); the last step logs "install finished" before it removes the unit (install_finished, tests/unit/test_resume_unit.sh).
- T-901 (2026-11-15): a lab script that reads a view the controllers refresh on a timer (AcceleratorDomain, every 30 s) first waits for it to follow the node labels: run right after T-130 on one node, T-131 saw T-130's domain still in the view.
- B-1b (2026-11-19): vLLM 0.33.0 ships an experimental Rust frontend (`rust/`, binary `vllm/vllm-rs`, `VLLM_USE_RUST_FRONTEND=1`, off by default; both the CUDA and the ROCm Dockerfile build it). Its request path (entrypoints, renderers, tokenizers, v1/engine) has no is_cuda/is_rocm branch; async scheduling is on by default on both. vLLM's TTFT histogram starts at arrival in the input processor (after template and tokenizing) and ends in the API process's output processor. Dynamo's worker exports vLLM's `vllm:` metrics on its system port (8081); bind addresses: --http-host, DYN_SYSTEM_HOST, DYN_TCP_RPC_HOST, DYN_TCP_RESPONSE_STREAM_HOST.
- B-1b (2026-11-21): the bench lock only stops a second oif bench; any other program can open the GPU mid-run, so every
  point checks the render node for processes outside the server (proc_sampler.py --others). py-spy 0.4.1 can hang past
  --duration on vLLM's EngineCore (hundreds of threads), so it runs under timeout.
- B-1b result (2026-11-21, W7900, Qwen3-0.6B): Dynamo's lower TTFT comes from the output path (engine core's first
  token to the response via ZMQ and the output processor in vLLM's single API process): 39 against 12 ms at chat c=16.
  Queue + prefill and the HTTP/template layer are equal. vLLM's API process uses 40-65% of one core, so it is contention,
  not CPU. attrib.py cannot split vllm-api4/vllm-rs processes by role (identical multiprocessing command lines).
- B-2 (2026-11-21): at the T-211 fork commit (d893564741) Dynamo's container/context.yaml uses vllm/vllm-openai:v0.33.0
  as the CUDA 13.0 runtime and vllm/vllm-openai-rocm:v0.33.0 for ROCm: the same vLLM release on both, so render.py
  --device cuda from that commit is the NVIDIA counterpart. The CUDA recipe pins transformers 5.19.0 (vLLM's image has
  5.20.2; vllm-omni caps it). nvidia-ctk cdi generate names each GPU by index and UUID; oif bench uses the UUID.
- B-2 result (2026-11-22, A6000): the same TTFT gap on CUDA (chat c=32: vLLM 90 vs Dynamo 36 ms), same output-path
  cost as on the W7900 (37 vs 39 ms at chat c=16). The owner's ROCm-only hypothesis is not supported; the message is for
  vLLM (default single API process), not AMD. GDM opens the NVIDIA GPU on this node: stop it for benchmarks.
- T-146 R7 (2026-12-20, Run:ai 3.0.20): a pod created with kubectl in a Run:ai project gets node affinity from the
  project's effective default node pools (the department's order); a cluster-scope workload policy's
  `defaults.nodePools` does not reach it, only UI/CLI/API submissions. The policy API wants `meta.name` on PUT; a
  distributed policy keeps its node pools per role (`master`, `worker`). Deleting a Run:ai project leaves its namespace.
- B-8 (2026-12-09): the AMD FAE clusters have no docker, no podman, and **no `/etc/subuid` entries**, so rootless
  podman cannot work even if installed. That single fact, not anything in this repo, is what blocks Terminal-Bench
  2.1, DeepSWE v1.1, NL2Repo and Agents' Last Exam (one Docker image per task, Harbor harness). AutomationBench
  drives live SaaS APIs and is unreachable from an allocation besides. Unblocking them is an administrator request
  to AMD for subuid/subgid ranges. What the nodes do have is `bwrap` 0.6.3 and unprivileged user namespaces
  (`max_user_namespaces` 1543365), which is enough for a real sandbox: `--unshare-all` drops the network namespace
  outright. Two bwrap details cost a cycle each: the scratch mount point cannot be created inside a read-only bind
  (`--dir /work` fails; put it under the private tmpfs), and the sandboxed process sees the script at its *inside*
  path, so handing it the host path reads as "the model's code failed".
- B-8 (2026-12-09): the sandbox selftest earned its keep immediately. Its first version tested for the *absence* of
  a success marker ("REACHED" not in stdout), so when bwrap failed to start, four of seven checks reported pass
  having executed nothing. Every predicate now asserts something the sandboxed process actually printed. Same class
  of defect as collect.py reporting one benchmark's score under another's name: the result looks right.
- B-8 (2026-12-09): scoring methods are ported, never reimplemented. SciCode's test split holds back
  `ground_truth_code` but the **dev split carries it**, which gives a harness check no model is needed for:
  upstream's own solutions score 48/50 through this harness. The two failures are upstream gold-vs-reference
  mismatches (78.3 shape (10001,2) vs stored (2,2) on all three tests; 70.8 one assertion of four); running either
  step without its predecessors fails with NameError instead, which is what proves the cumulative assembly works.
  48/50 is the gold baseline - lower means a harness regression, higher means the data moved. 96 of the test cases
  import `cmp_tuple_or_list`/`are_dicts_close` from `scicode.compare.cmp`, vendored verbatim and registered in
  `sys.modules` (the sandbox runs with `-I`, so cwd is not importable).
- B-8 (2026-12-09): `ifbench` is **not on PyPI** despite its README saying `pip install ifbench` (checked: 404);
  install from git at a pinned commit. It ships 83 verifiers - 25 classic IFEval plus 58 OOD - so IFEval and
  IFBench can both appear in one report, each labelled as itself. AA-LCR v1.1 is LLM-judged (published numbers use
  GPT-5.6 Luna medium); with no network for an external judge the model grades itself, and that result is labelled
  not comparable rather than published as an AA-LCR score.
- B-5 (2026-12-09, campaign 10753, MI350P NVFP4): NVFP4 serves once AITER's JIT has a writable package dir - full
  perf sweep, 6/6 points, 0 errors, prefix_hit 0%. The quality half found two defects. lm-eval needs the **`[api]`
  extra** (tenacity is not a base dependency): all three scored tasks died at the first request after a full server
  start-up. And `text_of` returned the model's chain of thought: the vision probe reported a broken vision tower
  having been told "the user wants to identify the dominant ", and the chat probe *passed* on text equally not an
  answer. Reasoning traces are now stripped (`reasoning_content`, `<think>` spans, unterminated spans → no answer),
  and the probe budgets went from 8-48 tokens to 1024, because a reasoning model spends 8 tokens thinking.
- B-8 (2026-12-09, campaign 10758): **a reasoning model needs the engine to split thinking from answer, or every
  text-scored benchmark measures the thinking.** Nemotron 3.5 emits its chain of thought as plain `content` - no
  `<think>` tags, no `reasoning_content` - so nothing downstream can strip it. GSM8K scored **0.162 strict** for a
  120B model, and the chat and vision probes matched on "the user wants to identify the dominant ...". That is a
  serving artefact, not an NVFP4 quality result, and it would have been published as one. vLLM's own recipe for this
  checkpoint (recipes.vllm.ai) gives the missing args: `--reasoning-parser nemotron_v3` and, for the `tools` probe's
  400, `--enable-auto-tool-choice --tool-call-parser qwen3_coder`. Parser names are per model and per backend
  (vLLM `nemotron_v3` is `nemotron-v3` in TensorRT-LLM, `nemotron_3` in SGLang): check the recipe, never assume.
  Recorded in bench/profiles/quality-suite.env. Rule to carry: an implausibly low score on a standard benchmark is
  a harness or serving bug until proven otherwise - 0.16 on GSM8K is not a quantisation story.
- B-8 (2026-12-09): two precedence traps in `oif bench`, both found by a wasted allocation. A profile is sourced
  *after* the environment, so a plain `BENCH_QUALITY_LIMIT=0` in the profile silently overrode the operator's
  `BENCH_QUALITY_LIMIT=20`; the quality profiles now use `${VAR:-...}` so the environment wins. And
  `QTASKS=${BENCH_QUALITY_TASKS:-gsm8k}` treated a deliberately empty task list as "unset", so a suites-only profile
  spent its allocation on an unasked-for 1319-sample GSM8K - `-` not `:-` when empty is a meaningful value.
- Cluster habits (2026-12-09): the MI350P partition is 5 nodes and genuinely contended - 10777 queued behind seven
  jobs with an estimated start an hour out, after three runs that started immediately. Long-lived ssh through the
  jump host is reset after roughly 20-30 minutes idle, so a multi-hour `sleep`-poll over the relay always dies;
  poll in short bounded windows instead. A Windows checkout can hand the cluster CRLF scripts and a shebang then
  fails as `/usr/bin/env: 'bash\r': No such file or directory`, naming neither file nor cause - stage.sh now strips
  CR on arrival.
- B-8 (2026-12-09, campaign 10749): **a run that produced nothing exited 0.** All three vLLM start-ups died on the
  AITER JIT defect, results.jsonl held three `"ready_s": null` rows and no points, report.py printed "report: 0
  points" - and the script returned 0, so Slurm recorded "performance finished rc=0" and COMPLETED. Twenty-two
  minutes of allocation filed as a success. Exit status is what a scheduler, a CI step and the next script read, and
  a well-formed results file with nothing in it is not a result. `collect.py --verdict DIR` now judges both halves
  (points, scores or probes = success; otherwise exit 1 naming the failed start-ups). Checked against the real run
  directories: it flips 10749/perf and 10753/quality (whose three tasks all died on tenacity and which had also
  been reporting success) and leaves 10753/perf and 10758/quality alone. Third instance today of one defect class -
  a missing dataset scored as zero, a selftest passing because nothing ran, a failed run exiting 0 - all of them
  invisible downstream because the output was well formed.
- B-8 (2026-12-09, campaign 10777): **the first full suite run, and two of three suites reported failures as
  scores.** The campaign completed, both halves returned rc=0, the report said "2/2 benchmarks scored", and the
  perf half is sound (6/6 points, 69.4 tok/s at c=1 up to 377.5 at c=32, 0 errors). The quality half was not.
  *AA-LCR scored accuracy 0.0 on ten items, every one of which was an HTTP 400:* the server is started with
  `--max-model-len 8192` and AA-LCR's document sets average ~100k tokens, so no prompt ever reached the model.
  aalcr.py's own docstring predicted exactly this ("a 100k-token prompt against a model served with a 4k context
  window fails as a serving-configuration error, which is worth finding") and the code then buried it as a zero.
  Fixed in three places: `BENCH_CTX` (profile `quality-suite` sets 131072, and oif-bench.sh rebuilds the engine
  argument after the profile is sourced, since the profile is read *after* the defaults are built); suite.py
  refuses to record a score when `errors >= generations`, writing rc=1 and the first error instead; a partial
  failure still scores but prints that the number is a floor and by how much. *IFBench scored 0.7 with 2 of 10
  generations "truncated inside the reasoning span":* a reasoning model spends its budget thinking before it
  answers, and a cut-off answer scores as an instruction it failed to follow. `BENCH_SUITE_MAX_TOKENS` (16384 in
  the profile) now threads through `suite.py --max-tokens` to all three suites. *SciCode did not run at all:* the
  sandbox selftest failed 0/7 with "bwrap: Creating new namespace failed: Resource temporarily unavailable" on
  turin003 - but the identical bwrap command, minimal and full, succeeds in a batch step on turin004 (probe job
  10796: max_user_namespaces 3091514, no pids controller, RLIMIT_NPROC 1.5M, `unshare --user` rc=0). So it is not
  policy; EAGAIN is a count being exhausted while the engine is loaded, and the campaign log recorded none of the
  counters. `sandbox.py` now prints them on any selftest failure rather than making the next person spend another
  allocation learning nothing. Fifth and sixth instances of the same defect class in two days - a failure that is
  invisible downstream because the output is well formed.
- B-8 (2026-12-10, campaign 10799): **the client's environment stopped at the client.** `stage.sh` forwarded
  settings to the cluster only through `OIF_AMD_ENV`; the ordinary form, `VLLM_EXTRA=... ./stage.sh run campaign`,
  puts them in stage.sh's own environment on the laptop, where they died. Both halves started vLLM without
  `--trust-remote-code` and the engine failed at config load with `'NemotronH_Omni_Reasoning_V3_Config' object has
  no attribute 'vit_hidden_size'. Did you mean: 'vision_hidden_size'?` - an error naming neither the missing flag
  nor the hop that dropped it. stage.sh now forwards MINUTES, PART, TP, CTX, PORT, GPU_PCI, VLLM_EXTRA,
  SGLANG_EXTRA and every BENCH_* that is set, prints what it forwards, and lets an explicit OIF_AMD_ENV win;
  tests/unit/test_bench_stage.sh covers all four cases. Two things did work: `BENCH_CTX` reached the quality half
  as 131072 from the profile, and `collect.py --verdict` returned rc=1 on both halves instead of filing four empty
  hours as COMPLETED - which is the whole reason the cause was visible at all.
- B-8 (2026-12-10, campaign 10805): **the first run where every suite produced a real number, and the remaining
  limits are the harness's, not the model's.** Engine args crossed both hops (`trust_remote_code: True`,
  `max_model_len: 131072`, both parsers), functionality 6/6 with a ~78570-token long-context probe instead of
  ~4860, perf 6/6 points, both halves rc=0, 3h27m on turin005. AA-LCR went from a fabricated 0.0 to **0.3** -
  the HTTP 400s are gone, so the BENCH_CTX fix is confirmed - but 4 of 10 items now hit the 600s per-request
  timeout, which counts as a wrong answer, so 0.3 is a floor over 6 valid items. `BENCH_SUITE_TIMEOUT_S` (1800 in
  the profile) exists for that, and oif-bench.sh exports it into the child because a profile sets a shell
  variable and common.py reads os.environ. IFBench stayed at 0.7 with the *same* 2 of 10 items truncated inside
  the reasoning span at 16384 tokens, so that model's worst case needs more than four times its typical budget;
  the profile now asks for 32768. SciCode failed 0/7 again, and the diagnostic earned its place: every counter is
  ruled out (all five namespace limits ~3.09M, 4803 processes, RLIMIT_NPROC 1.5M), so EAGAIN is not exhaustion of
  anything measurable. sandbox.py now also asks bwrap for one namespace at a time on failure - user, pid, net,
  ipc, uts, cgroup, then all - because the next question is which namespace refuses, not how much is left. All
  seven pass on an idle login node, which is why it has to run inside the job.
- B-8 (2026-12-10, campaign 10880): **SciCode's sandbox failure, after four campaigns, is ours and not the
  cluster's.** The per-namespace bisect added after 10805 settled it by refuting the question it was built to
  answer: inside the failing job, all seven bwrap invocations - user, pid, net, ipc, uts, cgroup and
  `--unshare-all` - returned rc=0 seconds *after* all seven selftest checks had failed with "Creating new
  namespace failed: Resource temporarily unavailable". The namespaces were never refused. The difference is in
  the arguments: `Sandbox.run` passed `preexec_fn=self._limits`, and `_limits` set `RLIMIT_NPROC` to 256.
  RLIMIT_NPROC is counted per real UID across the whole machine, not per process tree, so capping it at 256 and
  then letting bwrap `clone()` the namespaces makes that clone return EAGAIN whenever the UID already owns more
  than 256 processes. That is what a loaded compute node looks like under a running vLLM server, and it is
  exactly why the identical command passed on an idle turin004 (probe 10796) and why a bare bwrap passed on the
  failing node. Two hypotheses died on the way and both are worth remembering: it was not namespace exhaustion
  (every counter ~3.09M) and it was not a policy refusal (every unshare flag works). The cap now lives inside
  the sandbox - `/bin/sh -c 'ulimit -u N; exec "$@"'` after the bwrap flags - where the user namespace gives the
  UID a fresh count and the limit actually bounds a fork bomb, which is what it was for. The lesson that
  generalises: **a diagnostic that does not reproduce the caller's conditions can rule out the truth.** The
  bisect ran bwrap through `subprocess.run` with no preexec, so it could never have failed.

- **2026-12-11, campaign 10916: the sandbox fix holds, and a floor is not an excuse.** Selftest 7/7 with the
  engine already serving on the node, so the pass came from the loaded condition that produced the failure
  rather than from an idle node - which matters, because an idle node is exactly what masked the bug for four
  campaigns. SciCode scored 0.2 main-problem / 0.2881 sub-problem over 59 sub-problems. Two things the numbers
  say that the scores do not: raising `BENCH_SUITE_MAX_TOKENS` is now ruled out as the IFBench fix - the **same
  two of ten** items truncate at 4096, 16384 and 32768, and an 8x budget that moves nothing is not a budget
  problem - and `BENCH_SUITE_TIMEOUT_S=1800` did not reduce AA-LCR's timeout count below the four it had at
  600s, so that setting was raised on the same mistaken reading. Both were changed because a number looked
  wrong, not because the mechanism was understood; the suite's own principle applies to its own settings.
  Budget note: 10880 spent ~2h of an 8h wall on four AA-LCR generations that produced nothing, which is why
  10916 runs at `MINUTES=2880`.

- **2026-12-12, campaign 10916 finished: the measurement window is shorter than the measurement.** `decode`
  at c=32 (OSL 1024) returned no number at all, and the engine was not at fault: the warmup phase completed
  32/32 requests with 0 errors in 89.7s immediately before. The profiling window is `BENCH_DURATION_S` plus
  `--benchmark-grace-period 60`, and that 60 is a **constant in bench/oif-bench.sh**, not derived from the
  workload. At the `quick` profile that is a 90s window for a generation that takes ~90s, so AIPerf sent 32,
  completed 0, cancelled 32 and exported nothing. The general shape: **a fixed grace period is a bet that
  request latency is bounded, and concurrency x output length is exactly what unbounds it.** The `full`
  profile is not safe either - 60s duration, concurrency to 64 - so the comparable run would lose its top
  decode points, and would lose them silently enough to look like a hardware limit. Size the window from
  ISL/OSL and concurrency. Second note: the HTML report is honest here ("Points with failed runs or request
  errors: 1"); only the console line, "6 points, 6 medians", reads as six medians when one group has none -
  it counts aggregate rows, not scored ones. Third: four campaigns have now returned IFBench 0.7 and AA-LCR
  0.3 on the same checkpoint, which is a reproducibility result worth having - and a reminder that all four
  were NVFP4. The FP8 half of the precision comparison, the reason the suite exists, has still never run.

- **2026-12-12, the blocker we were waiting on was the wrong one.** Four benchmark suites sat in `BLOCKED`
  for weeks behind "no /etc/subuid, so rootless podman cannot be built", and an administrator request to
  AMD was the plan. The cluster has been running every engine image under Apptainer the whole time. The
  lesson is not about containers: **a blocker written once stops being re-read**, and this one named a
  tool rather than a capability. "One container per task" is the requirement; podman was an implementation
  of it that we had quietly promoted to a dependency. The reasons in `BLOCKED` now name what is missing
  (SIF conversion before the allocation, an adapter for harnesses that drive a Docker daemon) and the unit
  test fails if subuid or podman is cited again.

  **Correction, same day, and the more useful half.** I wrote the above after reading the `BLOCKED` strings
  and not ADR-034 itself. The ADR had already considered Apptainer and rejected it for a *second* reason:
  a swapped runtime "would produce numbers that no longer compare with the leaderboards those benchmarks
  exist for". That reason is sound and survives. So the lesson is not only "a blocker stops being re-read" -
  it is that **a summary of a decision loses the strongest objection first**, because the weak reason
  (no subuid) is concrete and the strong one (comparability) is conditional. ADR-035 answers the real
  objection: same image by digest, unsupported tasks named rather than scored zero, and
  `tasks_executable / tasks_total` carried next to any score.

- **2026-12-12, the fix that would have broken the honesty rule.** AA-LCR self-judges by default and is
  labelled not comparable. The obvious improvement - serve a judge model locally - would have flipped
  `comparable` to true and blanked the caveat, because the code read "a judge was supplied" as "the
  published judge". A local 8B judge would then have published an AA-LCR score. The general shape:
  **a caveat conditioned on the mechanism rather than on the claim disappears exactly when someone
  improves the mechanism.** `judge_label()` now ties comparability to *which* model judged, and the result
  records it. The reproducing test came first and fails on the old code.

- **2026-12-12, 16-bit is a capacity answer, not a schedule.** 120B at BF16 is ~223 GiB of weights against
  a 144 GiB MI350P. It does not fit, and spreading it over both cards would compare a two-GPU run with
  one-GPU runs - a different measurement wearing the same label. The precision ladder on this hardware is
  **8-bit against 4-bit**. FP8 is ~112 GiB, leaving roughly 32 GiB for KV cache, which has to be checked
  before `BENCH_CTX=131072` is trusted rather than assumed.

- **2026-12-12, a module name is a silent dependency.** `module load apptainer/1.2.5` worked on one FAE
  cluster and is wrong on this one, where the tool owns a modulepath and is loaded as `module use
  /home/modules/tools/apptainer/` then `module load 1.2.5`. Under `2>/dev/null` the wrong name fails
  quietly; the first symptom is `apptainer: command not found` from a job script, after the queue wait,
  with no mention of modules. Both forms are now tried everywhere through one shared `$APPTAINER_LOAD`.
  The guard matters as much as the fallback: the launcher runs under `set -eEuo pipefail`, so a bare
  `[ -d dir ] && module use dir` exits the launcher on precisely the clusters the fallback is for.

- **2026-12-12, judging is a phase, not a second server.** The obvious way to stop AA-LCR self-judging is
  to serve a judge beside the model under test. It does not fit: one MI350P is already holding ~124 GiB,
  and the serving path allows one server per node by design (B-1a, written after a second run removed the
  first one’s server). Splitting generate from judge costs one file on disk and buys three things -
  one GPU under load at a time, a judge that cannot be confused with the model under test, and a re-judge
  that never repeats the ~2 h of generation. The generate phase deliberately returns **no** `scores` key:
  an empty score and a zero render the same way downstream, which is the mistake campaign 10777 made.

- **2026-12-16, the readiness cap was two constants, and the smaller one was in the expensive path.**
  Job 11035 was killed at 25 min with the engine at 41/65 shards and no error in 717 log lines: a 120B FP8
  checkpoint is ~112 GiB over shared storage and takes ~36 min to load cold. Two caps existed and neither
  was a setting - 25 min in `oif-amd.sh`'s smoke and **20 min** in `oif-bench.sh`'s `wait_ready`, which is
  the campaign path. So the obvious fix, releasing the `afterok` dependency on the waiting campaign, would
  have spent an MI350P allocation to fail five minutes sooner than the 1h smoke did. Both are now
  `SERVE_WAIT_S` / `BENCH_READY_TIMEOUT_S`, defaulting to 70 and 60 min, and a test asserts the serve cap
  fits inside its own Slurm wall. Two things worth keeping: a timeout and a crash are not the same failure
  and must not print the same report - `wait_ready` returns immediately when the engine dies, so a generous
  cap only ever bounds a LOADING engine and costs nothing; and the blocked job's stated reason
  (`DependencyNeverSatisfied`) named the mechanism, not the cause, which is a good way to fix the wrong thing.

- **2026-12-13, sysfs cannot see a network namespace.** The container selftest listed interfaces with
  `ls /sys/class/net` and reported a network leak on job 11010: four host NICs visible inside a
  container started with `--net --network none`. There was no leak. sysfs shows the interfaces of the
  namespace that MOUNTED it, so a container inheriting the host's `/sys` lists the host's NICs from
  inside a perfectly isolated netns. `/proc/net/dev` resolves per-netns on every read and showed `lo`
  alone. Proven directly: `unshare --user --map-root-user --net` gives `SYS=enp200s0f0 ... lo` and
  `PROCDEV=lo` in the same shell. Two consequences worth more than the fix. First, I deleted the
  `no_default_route` check for "passing on a leaking container" - it read `/proc`, so it was the one
  check in the pair that was measuring the real thing, and I removed the correct check and kept the
  broken one. Second, "the sandbox is broken" and "my instrument is broken" produce the same log line;
  the only way to tell them apart is to test the instrument against a case whose answer is already
  known, which is what the `unshare` one-liner was.

- **2026-12-12, a check that crashes is a check that passes.** `test_bench_sandbox.sh` asserted that
  `bench/sandbox.py` imports nothing outside the standard library. It did so with
  `sys.stdlib_module_names`, which arrived in Python 3.10; the cluster runs 3.9, so the check raised
  `AttributeError` on every cluster run - and the traceback went to `2>/dev/null`, leaving empty stdout,
  which compared equal to "no third-party imports". The assertion had never once run there. This is
  exactly the defect `bench/sandbox.py`'s own selftest was rewritten to avoid ("four checks reported pass
  having executed nothing"), reappearing one level up, in the tests that guard it. Two rules fall out.
  **Never discard a checker's stderr** - a tool that cannot run must fail the assertion, not satisfy it.
  And **a predicate must assert something positive that was produced**, not the absence of a marker,
  because absence is also what nothing looks like. The replacement, `tests/unit/stdlib_only.py`, was then
  wrong a second way worth keeping: it resolved each import and accepted anything under the interpreter's
  stdlib path, but `site-packages` lives **inside** that path on both platforms
  (`.../Lib/site-packages`, `/usr/lib64/python3.9/site-packages`), so it called a file importing numpy
  clean. A verification that has never been shown to fail has not been verified; it was pointed at a
  numpy import on both hosts before being believed.

- **2026-12-12, the login node cannot run what it builds.** Apptainer there is not setuid and the node has
  no `squashfuse`, so there is no way to mount a SIF's squashfs: `apptainer build` succeeds and
  `apptainer exec` fails with `while mounting image /proc/self/fd/5: squashfuse not found`, a message that
  names an internal file descriptor and sends the reader to the image. B-7 already knew this - the
  `versions` probe is queued on a compute node for exactly this reason - but the knowledge lived inside
  one function, so it had to be rediscovered before ADR-035 could be built. **A constraint recorded only
  as a workaround gets rediscovered**; it is now a translated error (`explain_apptainer`) and a line in
  ADR-035's consequences. It also decides the shape of the work: convert on the login node, execute in the
  allocation - and the escape hatch, if a compute node ever says the same, is `--format sandbox`, an
  extracted directory that needs no squashfs.

- **2026-12-12, a subset score needs a different name, not a footnote.** ADR-034 rejected an Apptainer
  substitute because a swapped runtime "would produce numbers that no longer compare with the leaderboards
  those benchmarks exist for". Isolation turned out to be the easy half of answering that; the arithmetic
  is the half that gets lied about. If 61 of 80 tasks can run, a `comparable: false` flag beside a key
  still called `resolve_rate` will be dropped by the first table that renders it. So the key itself
  changes - `resolve_rate_subset` - and a reader who compares the wrong pair has to do it on purpose. The
  same move as `judge_label` (comparability is a claim about *which* judge) and as the floor warning. And
  the task that could not run is `unsupported` with a reason, never `passed: false`: the constructor
  raises on that combination, because scoring it zero blames the model for a property of our cluster.

- **2026-12-21, a constant cannot bound a quantity that grows.** The AIPerf grace period - how long it
  waits, once the measurement window closes, for requests still in flight before cancelling them - was
  the literal `60`. Campaign 10916 lost its `decode c=32` point to it: one 1024-token generation outlived
  `DUR + 60`, all 32 requests were cancelled, and AIPerf exported nothing. The run recorded no data while
  the console still printed "6 points, 6 medians"; only the HTML report's "Points with failed runs or
  request errors: 1" disagreed. This is the readiness-cap lesson of 2026-12-16 in a second place, and the
  same asymmetry decides it: the grace period is a **cap, not a sleep** - AIPerf proceeds the moment the
  last request lands - so being generous costs seconds on a point that was fine, and being tight costs
  the whole point, silently. `grace_s()` now sizes it from `osl` and concurrency against a deliberately
  pessimistic per-stream decode floor (4 tok/s, about a quarter of what 10916 actually saw). The lesson
  worth keeping is not the formula: it is that **two constants had already been found too small in the
  same suite**, and nobody went looking for the third. The remaining ones are worth an audit before a
  campaign, not after.

- **2026-12-21, a test that accepts any refusal defends nothing.** `test_dynamo_sglang_rocm.sh` asserts
  that `build.sh` refuses an Instinct base, because on the W7900 that base builds, pushes and smoke-tests
  green on a CPU and only fails at model load with no gfx1100 kernels. The first version asserted a
  non-zero exit. Deleting the Instinct filter still passed it: the run fell through to the free-space
  check and died there, for an unrelated reason, having already decided to clone the fork. The test now
  asserts the expected *reason*. Same shape as the arrangement that let `gpu_busy` report a busy GPU as
  free: a check whose failure is indistinguishable from success. Worth asking of any negative test -
  **what else makes it pass?**
- **2026-12-21, a hardcoded empty string is not a missing value.** `oif bench` mapped NVIDIA's two SGLang
  stacks to a literal `""`, and then skipped them with "no NVIDIA image pinned in versions.env" - naming
  a file where adding a pin would have changed nothing. A four-stack A6000 campaign would have measured
  two. `test_bench_gpus.sh` had the gap written in as an expectation (`"cuda-vllm cuda-dyn []"`), so the
  tests were not silent about it, they were defending it. Two habits come out of it: a case arm that
  resolves to a literal where every sibling reads a variable is a bug, not a configuration; and a stack
  the caller **named** is now fatal when it has no image, while a default list still only skips.
