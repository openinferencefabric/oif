#!/bin/bash
# oif bench: Dynamo against the plain engine it is built on, on the GPU of this node, with AIPerf (ADR-006).
#
#   ./oif bench gpus                   list the GPUs on this node (name, PCI address, memory, usable or why not)
#   sudo ./oif bench [run] [options]   benchmark on this GPU node (plain containers, no Kubernetes in the request path)
#   ./oif bench quality [options]      B-5: does the model work, and is it still correct? Functionality probes
#                                     (text, streaming, determinism, images, tools, long context) and scored
#                                     benchmarks through the same endpoint, with --profile quality|quality-full
#        --gpu N|PCI                   which GPU (number or PCI address from oif bench gpus); asked when not given
#        --profile full|quick          bench/profiles/*.env (default full: 4 workloads x 7 concurrencies x 3 repeats)
#        --stacks "vllm dynamo-vllm sglang dynamo-sglang"   default: every stack with an image in versions.env
#        --models "Qwen/Qwen3-0.6B Qwen/Qwen3-8B"           Hugging Face ids, asked when not given (Enter keeps the
#                                      default); HF_TOKEN in the environment for gated models
#        --repeats N                   override the profile's repeats (order of the stacks flips every repeat)
#        --out DIR                     default /var/tmp/oif-bench/<date>
#        --trace                       B-1b: per point, CPU of every server process, py-spy profiles of its Python
#                                      processes and the server's /metrics before and after; summary by bench/attrib.py.
#                                      Profiling costs time on the server: use traced points for where time goes only
#   ./oif bench report DIR             rebuild DIR/report.html from DIR/results.jsonl
#
#   stack            image on AMD / on NVIDIA (versions.env)          server
#   vllm             BENCH_VLLM_IMAGE / BENCH_VLLM_CUDA_IMAGE         vllm serve
#   dynamo-vllm      DYNAMO_ROCM_IMAGE / DYNAMO_CUDA_IMAGE            dynamo.frontend + dynamo.vllm worker (aggregated),
#                                                                     FROM the vllm image of the same vendor
#   sglang           BENCH_SGLANG_IMAGE / -                           sglang.launch_server (S-5)
#   dynamo-sglang    DYNAMO_SGLANG_ROCM_IMAGE / -                     dynamo.frontend + dynamo.sglang worker (T-212)
#   vllm-api4        as vllm                                          vllm serve --api-server-count 4 (B-1b, only when
#                                                                     named in --stacks)
#   vllm-rs          as vllm                                          vllm serve with vLLM's Rust frontend,
#                                                                     VLLM_USE_RUST_FRONTEND=1 (B-1b, ditto)
# Each Dynamo image is built FROM its engine image, so engine, torch and ROCm match; the difference measured is
# Dynamo's frontend, request plane and worker wrapper. Same engine arguments within a pair, same AIPerf prompts
# (fixed seed), exact output lengths (ignore_eos), GPU below BENCH_MAX_START_TEMP_C before every point (ADR-009).
# Every server listens on 127.0.0.1 only (host network, nothing reachable from outside the node).
# GPUs: AMD on the amdgpu driver (ROCm stacks), NVIDIA on the nvidia driver with a CDI device (CUDA stacks, B-2). Only
# the chosen GPU is passed to the containers; a GPU with a monitor connected is never offered.
set -uo pipefail
HERE=$(cd "$(dirname "$(readlink -f "$0")")" && pwd); ROOT=$(dirname "$HERE")
# shellcheck source=../versions.env
. "$ROOT/versions.env"

say() { echo "== $*"; }
die() { echo "oif bench: $*" >&2; exit 1; }
warn() { echo "   ! $*" >&2; }
usage() { sed -n '2,33p' "$0" | sed 's/^# \{0,1\}//'; }

cmd=run; case ${1:-} in run) shift ;; quality) cmd=quality; shift ;; report) cmd=report; shift ;; gpus) exec python3 "$HERE/gpus.py" ;; help|-h|--help) usage; exit 0 ;; esac
if [ $cmd = report ]; then [ -d "${1:-}" ] || die "report needs a result directory"; exec python3 "$HERE/report.py" "$1"; fi

GPU_SEL=""; MODELS=""; TRACE=0; DEFAULT_MODELS="Qwen/Qwen3-0.6B Qwen/Qwen3-8B"; STACKS="vllm dynamo-vllm sglang dynamo-sglang"; STACKS_SET=0; PROFILE=full; REPEATS=""
RUNTIME=${BENCH_RUNTIME:-auto}   # auto | podman | docker | apptainer
# /var/tmp is NODE-LOCAL. Under a batch scheduler the results are written on
# the compute node and vanish with the allocation, so the destination has to be
# overridable to somewhere shared.
OUT=${BENCH_OUT:-/var/tmp/oif-bench/$(date +%Y%m%d-%H%M)}

# A private /tmp for the container.
#
# AITER writes its tuned-GEMM tables to /tmp/aiter_configs, and Apptainer binds
# the HOST /tmp straight through. On a shared cluster node that directory
# already exists owned by whoever ran first, so the engine dies at start with
#   PermissionError: /tmp/aiter_configs/bf16_tuned_gemm.csv.lock
# A per-run /tmp also stops two users on one node from corrupting each other.
BENCH_TMP=${BENCH_TMP:-$OUT/tmp}
HF_HOME_HOST=${HF_HOME_HOST:-/var/tmp/oif-bench/hf}
PORT=8000; CTX=${BENCH_CTX:-8192}; MAXT=${BENCH_MAX_START_TEMP_C:-60}

# Where AIPerf runs.
#
# It used to be installed inside the server image, which couples the load
# generator to whatever Python the engine happens to ship. rocm/vllm:latest is
# Python 3.14 and AIPerf 0.13 requires >=3.11,<3.14, so that coupling simply
# stops working. AIPerf only speaks HTTP to the server, so it belongs outside:
# set BENCH_AIPERF_PYTHON to a suitable interpreter and it runs on the host.
AIPERF_PY=${BENCH_AIPERF_PYTHON:-}
VLLM_ARGS="--max-model-len $CTX --gpu-memory-utilization 0.90 --max-num-seqs 256 --seed 0"
# Per-checkpoint engine arguments. Some checkpoints need one that is a property
# of the weights, not of the benchmark: the Nemotron VL models ship their own
# config and modeling code (auto_map) and will not load without
# --trust-remote-code. Appended last so it can also override a default above.
VLLM_ARGS="$VLLM_ARGS ${BENCH_VLLM_EXTRA_ARGS:-}"
SGLANG_EXTRA=${BENCH_SGLANG_EXTRA_ARGS:-}
# SGLang on gfx1100: no aiter (Instinct-only), Triton attention (S-5 settles the exact flags).
SGLANG_ARGS="--context-length $CTX --mem-fraction-static 0.85 --max-running-requests 256 --random-seed 0 --attention-backend triton --sampling-backend pytorch"
SGLANG_ARGS="$SGLANG_ARGS $SGLANG_EXTRA"

# A warm prefix cache turns a prefill measurement into a cache measurement.
# AIPerf recycles its prompt set, so after the first pass almost every prompt
# is a hit: the published B-1b/B-2 chat points were ~98% hits at c>=8, which
# means their TTFT contains almost no prefill at all.
#
# Two different remedies, and they are not interchangeable:
#   BENCH_PREFIX_CACHE=off  removes the cache entirely. Right for measuring
#     raw prefill, wrong everywhere else, because it is no longer the engine
#     a user would run.
#   unique prompts (below)  keep the engine at its default and stop the
#     ACCIDENTAL hits. This is the general fix, and the agentic workload needs
#     it: that one is meant to run at ~90% hits, so disabling the cache would
#     destroy the very thing it measures.
if [ "${BENCH_PREFIX_CACHE:-on}" = off ]; then VLLM_ARGS+=" --no-enable-prefix-caching"; SGLANG_ARGS+=" --disable-radix-cache"; fi

while [ $# -gt 0 ]; do case $1 in
  --profile) PROFILE=$2; shift 2 ;; --models) MODELS=$2; shift 2 ;; --stacks) STACKS=$2; STACKS_SET=1; shift 2 ;;
  --runtime) RUNTIME=$2; shift 2 ;;
  --repeats) REPEATS=$2; shift 2 ;; --out) OUT=$2; shift 2 ;; --gpu) GPU_SEL=$2; shift 2 ;; --trace) TRACE=1; shift ;;
  *) die "unknown option $1 (oif bench help)" ;; esac; done
[ -f "$HERE/profiles/$PROFILE.env" ] || die "no profile $PROFILE in bench/profiles"
# shellcheck source=/dev/null
. "$HERE/profiles/$PROFILE.env"
# The engine argument strings were built above, before the profile was sourced,
# so a profile that sets BENCH_CTX would otherwise have no effect. It has to:
# AA-LCR prompts average ~100k tokens, and at the 8192 default every one of
# them came back "maximum context length is 8192 tokens" in campaign 10777 -
# ten HTTP 400s that the suite then reported as accuracy 0.0.
if [ "${BENCH_CTX:-$CTX}" != "$CTX" ]; then
  VLLM_ARGS=${VLLM_ARGS/--max-model-len $CTX/--max-model-len $BENCH_CTX}
  SGLANG_ARGS=${SGLANG_ARGS/--context-length $CTX/--context-length $BENCH_CTX}
  CTX=$BENCH_CTX
fi
WORKLOADS=$BENCH_WORKLOADS; CONCS=$BENCH_CONCURRENCY; DUR=$BENCH_DURATION_S; REPEATS=${REPEATS:-$BENCH_REPEATS}
# B-1a: one oif bench per node (ADR-009: one GPU under load at a time; the server has one fixed port). The lock file
# holds the PID of the run that has it; containers never inherit it (ct closes fd 8), so it ends with this script.
LOCK=${BENCH_LOCK:-/run/lock/oif-bench.lock}
exec 8<>"$LOCK" || die "cannot open the lock file $LOCK"
flock -n 8 || die "another oif bench is running on this node (PID $(tr -dc 0-9 < "$LOCK")): one GPU under load at a time (ADR-009); wait for it to end or stop it"
echo $$ > "$LOCK"
# Root is a DOCKER requirement, not a benchmark one. Apptainer is rootless by
# design and podman can be, so demanding sudo up front locked the suite out of
# every HPC cluster, where no-root is policy rather than preference.
# The check moved into rt_detect, which asks only for what the chosen runtime
# actually needs.

image_of() { case $VENDOR:$1 in  # VENDOR is set once the GPU is chosen
  AMD:vllm|AMD:vllm-api4|AMD:vllm-rs) echo "${BENCH_VLLM_IMAGE:-}" ;; AMD:dynamo-vllm) echo "${DYNAMO_ROCM_IMAGE:-}" ;;
  AMD:sglang) echo "${BENCH_SGLANG_IMAGE:-}" ;; AMD:dynamo-sglang) echo "${DYNAMO_SGLANG_ROCM_IMAGE:-}" ;;
  NVIDIA:vllm|NVIDIA:vllm-api4|NVIDIA:vllm-rs) echo "${BENCH_VLLM_CUDA_IMAGE:-}" ;; NVIDIA:dynamo-vllm) echo "${DYNAMO_CUDA_IMAGE:-}" ;;
  NVIDIA:sglang) echo "${BENCH_SGLANG_CUDA_IMAGE:-}" ;; NVIDIA:dynamo-sglang) echo "${DYNAMO_SGLANG_CUDA_IMAGE:-}" ;;
  *) die "unknown stack $1" ;; esac; }

# ---------------------------------------------------------------- preflight
rt_detect() {
  case $RUNTIME in
    docker)    CT=$(command -v docker)    || die "docker not found" ;;
    podman)    CT=$(command -v podman)    || die "podman not found" ;;
    apptainer) CT=$(command -v apptainer) || CT=$(command -v singularity)                  || die "apptainer not found (on a module system: module load apptainer)" ;;
    auto)      CT=$(command -v docker || command -v podman || command -v apptainer || command -v singularity)                  || die "no container runtime: install podman, or load the apptainer module" ;;
    *) die "--runtime must be auto, docker, podman or apptainer" ;;
  esac
  case $(basename "$CT") in
    apptainer|singularity) CT_KIND=apptainer ;;
    docker)                CT_KIND=docker ;;
    podman)                CT_KIND=podman ;;
  esac
  # Only Docker needs us to be root; its daemon socket is root-owned.
  if [ "$CT_KIND" = docker ] && [ "$(id -u)" != 0 ]; then die "the docker runtime needs sudo"; fi
}
rt_detect
ct() { "$CT" "$@" 8>&-; }   # the container runtime, without the lock

# Apptainer runs images as .sif files. versions.env pins docker references, so
# each is mapped to a SIF beside the results and pulled once if missing - the
# pull needs no root either.
BENCH_SIF_DIR=${BENCH_SIF_DIR:-$HOME/oifbench/images}
sif_of() {
  local ref=$1 name
  name=$(printf '%s' "$ref" | tr '/:' '__').sif
  printf '%s/%s' "$BENCH_SIF_DIR" "$name"
}
ensure_sif() {
  local ref=$1 sif; sif=$(sif_of "$ref")
  [ -f "$sif" ] && { printf '%s' "$sif"; return 0; }
  mkdir -p "$BENCH_SIF_DIR"
  say "pulling $ref -> $sif (once)" >&2
  APPTAINER_CACHEDIR=${APPTAINER_CACHEDIR:-$HOME/.apptainer/cache}   APPTAINER_TMPDIR=${APPTAINER_TMPDIR:-$HOME/.apptainer/tmp}     ct pull "$sif" "docker://$ref" >&2 || die "could not pull $ref"
  printf '%s' "$sif"
}

# Run a one-off command in an image, whichever runtime is in use. Engine
# servers go through start_server; this is for the short-lived helpers: the
# version probe, the AIPerf install and AIPerf itself.
rt_oneshot() {  # image  bind("host:ctr" or "")  cmd...
  img=$1; bind=$2; shift 2
  if [ "$CT_KIND" = apptainer ]; then
    sif=$(ensure_sif "$img") || return 1
    bflags=()
    [ -n "$bind" ] && bflags=(--bind "$bind")
    # --rocm, or `import torch` fails and the version probe records null.
    mkdir -p "$BENCH_TMP"
    ct exec --cleanenv --rocm --bind "$BENCH_TMP:/tmp" "${bflags[@]}" --bind "$HF_HOME_HOST:/hf" --env HF_HOME=/hf "$sif" "$@"
  else
    vflags=()
    [ -n "$bind" ] && vflags=(-v "$bind")
    ct run --rm --network host "${vflags[@]}" "${HF_FLAGS[@]}" --entrypoint "$1" "$img" "${@:2}"
  fi
}

say "oif bench, profile $PROFILE ($REPEATS repeat(s)), stacks: $STACKS, runtime $CT ($CT_KIND)"
# ---------------------------------------------------------------- GPU: list this node's GPUs, ask which one
export BENCH_MIN_VRAM_GIB
mapfile -t GPUS < <(python3 "$HERE/gpus.py" --json)
[ ${#GPUS[@]} -gt 0 ] || die "no AMD or NVIDIA GPU found on this node"
echo "   GPUs on this node:"; python3 "$HERE/gpus.py" | sed 's/^/   /'
field() { python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get(sys.argv[2]) or "")' "$1" "$2"; }
pick() {  # number or PCI address -> the GPU's JSON line
  local g; for g in "${GPUS[@]}"; do
    [ "$(field "$g" index)" = "$1" ] || [[ "$(field "$g" pci)" == *"$1" ]] && { echo "$g"; return 0; }
  done; return 1; }
if [ -z "$GPU_SEL" ]; then
  [ -t 0 ] || die "choose the GPU with --gpu N|PCI (see the list above); a detached run cannot ask"
  read -rp "   Which GPU should oif bench use? Number from the list: " GPU_SEL
fi
if [ -z "$MODELS" ]; then
  if [ -t 0 ]; then
    read -rp "   Which model(s)? Hugging Face ids, space-separated [$DEFAULT_MODELS]: " MODELS
  fi
  MODELS=${MODELS:-$DEFAULT_MODELS}
fi
say "models: $MODELS"
G=$(pick "$GPU_SEL") || die "no GPU $GPU_SEL in the list"
[ "$(field "$G" usable)" = True ] || die "GPU $GPU_SEL ($(field "$G" name)) cannot be used: $(field "$G" why_not)"
gpu=$(field "$G" sysfs); GPU_NAME=$(field "$G" name); VENDOR=$(field "$G" vendor); UUID=$(field "$G" uuid)
CARD=/dev/dri/$(field "$G" card); DEVNODE=$(field "$G" dev)   # DEVNODE: held open only by the GPU's users
hw=$(ls -d "$gpu"/hwmon/hwmon* 2>/dev/null | head -1)
say "GPU: $GPU_NAME ($VENDOR) at $(field "$G" pci), $(field "$G" vram_gib) GiB ($DEVNODE)"
# A stack with no image for this vendor is SKIPPED when the list is the default -
# dynamo-sglang has no ROCm image until T-212 builds one, and a default run should
# not die for it. It is FATAL when --stacks named it: the caller asked for that
# stack by name, and dropping it leaves one line of preflight standing between them
# and a campaign that measured something other than what they asked for.
use=""; missing=""
for s in $STACKS; do
  if [ -n "$(image_of "$s")" ]; then use="$use $s"; else missing="$missing $s"; echo "   skip $s: no $VENDOR image pinned in versions.env"; fi
done
if [ "$STACKS_SET" = 1 ] && [ -n "$missing" ]; then
  die "--stacks asked for$missing, and this run has no $VENDOR image for$missing. Pin one in versions.env or drop it from --stacks; it will not be run silently."
fi
STACKS=${use# }; [ -n "$STACKS" ] || die "no stack to run"
# Is anything else on this GPU?
#
# fuser comes from psmisc and is a hard dependency no longer: on a managed
# cluster we cannot apt-get install it, and dying for the want of a check is
# worse than doing the check another way. rocm-smi already knows which pids
# hold the device, so it is the fallback; if neither is available the run
# proceeds and says that it could not look.
gpu_busy() {
  if command -v fuser >/dev/null; then
    fuser "$DEVNODE" >/dev/null 2>&1; return $?
  elif command -v rocm-smi >/dev/null; then
    # `<<<` and not a pipe: under pipefail `rocm-smi | grep -q` returns 141 when the
    # match is early enough to SIGPIPE rocm-smi, so a GPU that IS busy reports free -
    # the one direction this check must never fail in (B-1b), on the one path that
    # exists for clusters without fuser.
    grep -qE "^[0-9]+[[:space:]]" <<< "$(rocm-smi --showpids 2>/dev/null)"; return $?
  fi
  return 1
}
if ! command -v fuser >/dev/null && ! command -v rocm-smi >/dev/null; then
  warn "neither fuser nor rocm-smi: cannot tell whether another process holds $DEVNODE"
elif gpu_busy; then
  die "something already uses this GPU ($DEVNODE): stop it first (e.g. systemctl stop kubelet)"
fi
mkdir -p "$OUT"/{raw,logs,tmp} "$HF_HOME_HOST" "$BENCH_TMP"
free_gb=$(df -BG --output=avail "$(dirname "$OUT")" | tail -1 | tr -dc 0-9)
[ "$free_gb" -ge 60 ] || die "need 60 GB free next to $OUT, have ${free_gb} GB"

say "pull images"
for s in $STACKS; do
  # Apptainer has no image store to pull into: an image IS a .sif file, so
  # ensure_sif both fetches and caches it. Calling `apptainer pull -q` here
  # fails on the flags alone and never reaches the registry.
  if [ "$CT_KIND" = apptainer ]; then
    ensure_sif "$(image_of "$s")" >/dev/null || die "could not obtain $(image_of "$s")"
  else
    ct pull -q "$(image_of "$s")" >/dev/null || die "pull $(image_of "$s") failed (network, or a private registry needing $CT login)"
  fi
  echo "   $s"
done
if [ "$VENDOR" = NVIDIA ]; then  # the GPU by its CDI name (nvidia-ctk cdi generate), nothing else of the host's GPUs
  GPU_FLAGS=(--device "nvidia.com/gpu=$UUID" --ipc host --network host)
else
  GPU_FLAGS=(--device /dev/kfd --device "$CARD" --device "$DEVNODE" --group-add video --ipc host
             --security-opt seccomp=unconfined --network host)
  getent group render >/dev/null && GPU_FLAGS+=(--group-add "$(getent group render | cut -d: -f3)")
fi
HF_FLAGS=(-v "$HF_HOME_HOST:/hf" -e HF_HOME=/hf)
[ -n "${HF_TOKEN:-}" ] && HF_FLAGS+=(-e HF_TOKEN)

# Apptainer: --rocm wires /dev/kfd, /dev/dri and the ROCm libraries in, and the
# host network is already shared, so none of the docker flags above apply.
# --cleanenv is not optional here.
#
# Apptainer passes the host environment into the container, and this cluster
# needs `module load python/...` for the load generator - which exports
# PYTHONHOME. The image's Python 3.14 then boots against the host's 3.12
# prefix and dies with "No module named encodings" before running anything.
# Everything the container legitimately needs is passed with --env instead.
APP_FLAGS=(--cleanenv --rocm --bind "$BENCH_TMP:/tmp" --bind "$HF_HOME_HOST:/hf" --env HF_HOME=/hf)

[ -n "${HF_TOKEN:-}" ] && APP_FLAGS+=(--env "HF_TOKEN=$HF_TOKEN")

# AITER is AMD's kernel library and it is CDNA/Instinct only. The suite
# hard-set SGLANG_USE_AITER=0 because the W7900 is gfx1100 (RDNA), where AITER
# does not work; on gfx94x/gfx95x leaving it off throws away most of the point
# of an Instinct part. Decided from the GPU in front of us, so the W7900 keeps
# exactly the behaviour it had and MI350P gets AITER with no second code path.
GFX=$(rocminfo 2>/dev/null | grep -m1 -oE 'gfx[0-9a-z]+')
case $GFX in
  gfx94*|gfx95*) AITER_DEFAULT=1 ;;
  *)             AITER_DEFAULT=0 ;;
esac
AITER=${BENCH_AITER:-$AITER_DEFAULT}
say "GPU arch ${GFX:-unknown}: AITER=$AITER"

# AITER's JIT needs a writable package directory, and a SIF has none.
#
# AITER compiles a missing kernel into $HOME/.aiter/jit/build and then imports
# it as aiter.jit.<name>, i.e. it expects the built .so to end up INSIDE the
# installed package. In a container image that path is read-only, so the build
# succeeds (48 s for one attention kernel) and the import then fails with
#   ModuleNotFoundError: No module named 'aiter.jit.mha_varlen_fwd_...'
# which reads like a missing dependency rather than a read-only filesystem.
#
# Only models needing a kernel AITER does not ship prebuilt hit this: Qwen3
# runs fine, the Nemotron VL checkpoints do not. The fix is a writable copy of
# that directory bound over it, which also caches the build between runs.
if [ "$CT_KIND" = apptainer ] && [ "$AITER" = 1 ]; then
  AITER_JIT_HOST=${BENCH_AITER_JIT_DIR:-$HOME/.oif-aiter-jit}
  first_img=$(image_of "$(awk '{print $1}' <<< "$STACKS")")
  if [ -n "$first_img" ]; then
    jit_ctr=$(rt_oneshot "$first_img" "" python3 -c       'import aiter, os; print(os.path.join(os.path.dirname(aiter.__file__), "jit"))' 2>/dev/null | tr -d '
' | tail -1)
    if [ -n "$jit_ctr" ]; then
      if [ ! -d "$AITER_JIT_HOST" ] || [ -z "$(ls -A "$AITER_JIT_HOST" 2>/dev/null)" ]; then
        say "seeding a writable AITER jit dir at $AITER_JIT_HOST (once)"
        mkdir -p "$AITER_JIT_HOST"
        rt_oneshot "$first_img" "$AITER_JIT_HOST:/aiterjit"           bash -c "cp -a $jit_ctr/. /aiterjit/" >/dev/null 2>&1 ||
          warn "could not seed the AITER jit dir; JIT kernels will fail to install"
      fi
      APP_FLAGS+=(--bind "$AITER_JIT_HOST:$jit_ctr")
      say "AITER jit dir: $AITER_JIT_HOST -> $jit_ctr"
    else
      warn "could not find aiter's jit directory in the image; a JIT kernel will fail to install"
    fi
  fi
fi

say "versions inside each image"
: > "$OUT/images.jsonl"
for s in $STACKS; do
  img=$(image_of "$s")
  inside=$(rt_oneshot "$img" "" python3 -c '
import importlib.metadata as m, json, torch
d = {"torch": torch.__version__, "hip": torch.version.hip, "cuda": torch.version.cuda}
for p in ("vllm", "sglang", "sgl-kernel", "sglang-kernel", "ai-dynamo", "ai-dynamo-runtime", "triton", "transformers"):
    try: d[p] = m.version(p)
    except Exception: pass
try:
    import os, vllm; d["vllm_rs"] = os.access(os.path.join(os.path.dirname(vllm.__file__), "vllm-rs"), os.X_OK)
except Exception: pass
print(json.dumps(d))' 2>/dev/null) || inside=null
  digest=$(ct image inspect "$img" --format '{{index .RepoDigests 0}}' 2>/dev/null)
  echo "{\"stack\":\"$s\",\"image\":\"$img\",\"digest\":\"$digest\",\"inside\":${inside:-null}}" >> "$OUT/images.jsonl"
  echo "   $s: $inside"
  if [ "$s" = vllm-rs ] && ! grep -q '"vllm_rs": true' <<< "$inside"; then
    echo "   skip vllm-rs: the image has no vllm-rs binary (vLLM's Rust frontend is not built into it)"; drop="${drop:-} $s"
  fi
done
for s in ${drop:-}; do STACKS=$(tr ' ' '\n' <<< "$STACKS" | grep -vx "$s" | xargs); done
[ -n "$STACKS" ] || die "no stack to run"
rd() { cat "$1" 2>/dev/null || true; }
nv() { nvidia-smi -i "$UUID" --query-gpu="$1" --format=csv,noheader,nounits 2>/dev/null | head -1 | tr -d ' '; }
if [ "$VENDOR" = NVIDIA ]; then
  v=$(nv memory.total | cut -d. -f1); vram_total=$(( ${v:-0} * 1048576 )); power_cap=$(nv power.limit | cut -d. -f1)
  drv="nvidia $(nv driver_version)"
else
  vram_total=$(rd "$gpu/mem_info_vram_total"); v=$(rd "$hw/power1_cap"); power_cap=$(( ${v:-0} / 1000000 ))
  drv="amdgpu $(rd /sys/module/amdgpu/version)"
fi
python3 - "$OUT/env.json" <<PY
import json, os, platform, sys
env = {"oif_version": "${OIF_VERSION:-}", "kernel": platform.release(), "cpus": os.cpu_count(),
       "driver": "$drv", "gpu": "$GPU_NAME", "gpu_vendor": "$VENDOR", "gpu_pci": "$(field "$G" pci)",
       "vram_total_bytes": int("${vram_total:-0}" or 0),
       "power_cap_w": int("${power_cap:-0}" or 0), "max_start_temp_c": $MAXT,
       "profile": "$PROFILE", "repeats": $REPEATS, "duration_s": $DUR, "aiperf": "$AIPERF_VERSION",
       "workloads": "$WORKLOADS".split(), "concurrency": [int(c) for c in "$CONCS".split()], "models": "$MODELS".split(),
       "vllm_args": "$VLLM_ARGS", "sglang_args": "$SGLANG_ARGS", "trace": $TRACE, "stacks": "$STACKS".split(),
       "images": [json.loads(l) for l in open("$OUT/images.jsonl")]}
json.dump(env, open(sys.argv[1], "w"), indent=1)
PY

say "models into $HF_HOME_HOST"
first=$(image_of "${STACKS%% *}")

for m in $MODELS; do
  rt_oneshot "$first" "" bash -c \
    "if command -v hf >/dev/null; then hf download $m >/dev/null; else huggingface-cli download $m >/dev/null; fi" \
    || die "download $m failed"
  echo "   $m"
done

say "AIPerf $AIPERF_VERSION (venv in $OUT)"
if [ -n "$AIPERF_PY" ]; then
  "$AIPERF_PY" -m venv "$OUT/aiperf-venv" >"$OUT/logs/aiperf-install.log" 2>&1 &&
  "$OUT/aiperf-venv/bin/pip" install -q "aiperf==$AIPERF_VERSION" >>"$OUT/logs/aiperf-install.log" 2>&1 ||
    die "aiperf install failed: $OUT/logs/aiperf-install.log"
else
  rt_oneshot "$first" "$OUT:/out" bash -c     "python3 -m venv /out/aiperf-venv && /out/aiperf-venv/bin/pip install -q aiperf==$AIPERF_VERSION"     > "$OUT/logs/aiperf-install.log" 2>&1 || die "aiperf install failed: $OUT/logs/aiperf-install.log"
fi
if [ "$TRACE" = 1 ]; then
  say "py-spy $PYSPY_VERSION (venv in $OUT, for --trace)"
  rt_oneshot "$first" "$OUT:/out" bash -c     "python3 -m venv /out/tools-venv && /out/tools-venv/bin/pip install -q py-spy==$PYSPY_VERSION"     > "$OUT/logs/py-spy-install.log" 2>&1 || die "py-spy install failed: $OUT/logs/py-spy-install.log"
fi

# ---------------------------------------------------------------- server control
SRV_LOG="$OUT/logs/server-current.log"; SRV_PID="$OUT/logs/server.pid"
srv_logs() { if [ "$CT_KIND" = apptainer ]; then cat "$SRV_LOG" 2>/dev/null; else ct logs oifb-srv 2>&1; fi; }
stop_server() {
  if [ "$CT_KIND" = apptainer ]; then
    # No daemon and no container name to remove: the server is a child
    # process, so it is stopped by pid. The whole process group goes, because
    # apptainer execs the engine underneath itself.
    if [ -s "$SRV_PID" ]; then
      pid=$(cat "$SRV_PID")
      # SIGINT first, and give it time.
      #
      # SIGKILL on a vLLM worker while the SIF is still mmapped produces
      #   Bus error (core dumped)
      # after an otherwise clean run. It cost nothing there - every point was
      # already recorded - but in a long run it reads like a crash and would
      # hide a real one. vLLM exits cleanly on SIGINT, so that is tried first,
      # then SIGTERM, and SIGKILL only as a last resort.
      kill -INT  "-$pid" 2>/dev/null || kill -INT  "$pid" 2>/dev/null
      for _ in $(seq 20); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
      if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null
        for _ in $(seq 10); do kill -0 "$pid" 2>/dev/null || break; sleep 1; done
      fi
      kill -KILL "-$pid" 2>/dev/null || true
      rm -f "$SRV_PID"
    fi
  else
    ct rm -f oifb-srv >/dev/null 2>&1
  fi
  for _ in $(seq 30); do gpu_busy || return 0; sleep 2; done
}
start_server() {  # stack model
  local s=$1 m=$2 img; img=$(image_of "$1")
  local dyn=(-e DYN_DISCOVERY_BACKEND=file -e DYN_FILE_KV=/tmp/dynamo_kv -e DYN_REQUEST_PLANE=tcp -e DYN_SYSTEM_PORT=8081
             -e DYN_SYSTEM_HOST=127.0.0.1 -e DYN_TCP_RPC_HOST=127.0.0.1 -e DYN_TCP_RESPONSE_STREAM_HOST=127.0.0.1)
  stop_server
  cmd=""
  case $s in
    vllm)          cmd="exec vllm serve $m --host 127.0.0.1 --port $PORT $VLLM_ARGS" ;;
    vllm-api4)     cmd="exec vllm serve $m --host 127.0.0.1 --port $PORT --api-server-count 4 $VLLM_ARGS" ;;
    vllm-rs)       cmd="exec vllm serve $m --host 127.0.0.1 --port $PORT $VLLM_ARGS" ;;
    dynamo-vllm)   cmd="python3 -m dynamo.frontend --http-host 127.0.0.1 --http-port $PORT & exec python3 -m dynamo.vllm --model $m $VLLM_ARGS" ;;
    sglang)        cmd="exec python3 -m sglang.launch_server --model-path $m --host 127.0.0.1 --port $PORT $SGLANG_ARGS" ;;
    dynamo-sglang) cmd="python3 -m dynamo.frontend --http-host 127.0.0.1 --http-port $PORT & exec python3 -m dynamo.sglang --model-path $m $SGLANG_ARGS" ;;
  esac
  # AITER is Instinct-only (gfx94x/gfx95x); on RDNA it must stay off, which is
  # what SGLANG_USE_AITER=0 did unconditionally before.
  aiter=(-e "VLLM_ROCM_USE_AITER=$AITER" -e "SGLANG_USE_AITER=$AITER")
  [ "$s" = vllm-rs ] && aiter+=(-e VLLM_USE_RUST_FRONTEND=1)
  # Declared engine-env overrides, as BENCH_ENGINE_ENV="K=V K=V". These exist
  # for kernel flags that a specific checkpoint forces - MI350P's AITER FP8 MoE
  # kernel refuses a model whose MLP is not act_and_mul, and the way past it is
  # VLLM_ROCM_USE_AITER_MOE=0. Such a flag is a CONFOUND between campaigns, so
  # it is named on the command line and echoed into the log rather than edited
  # in here, where the next reader would compare two numbers and never see it.
  _eng_env=()
  for _kv in ${BENCH_ENGINE_ENV:-}; do
    aiter+=(-e "$_kv"); _eng_env+=(--env "$_kv")
  done
  [ ${#_eng_env[@]} -gt 0 ] && say "engine env overrides: ${BENCH_ENGINE_ENV}" || true
  if [ "$CT_KIND" = apptainer ]; then
    sif=$(ensure_sif "$img") || return 1
    aflags=("${APP_FLAGS[@]}" --env "VLLM_ROCM_USE_AITER=$AITER" --env "SGLANG_USE_AITER=$AITER")
    [ ${#_eng_env[@]} -gt 0 ] && aflags+=("${_eng_env[@]}") || true
    [ "$s" = vllm-rs ] && aflags+=(--env VLLM_USE_RUST_FRONTEND=1)
    case $s in dynamo-*) aflags+=(--env DYN_DISCOVERY_BACKEND=file --env DYN_FILE_KV=/tmp/dynamo_kv
                                  --env DYN_REQUEST_PLANE=tcp --env DYN_SYSTEM_PORT=8081) ;; esac
    mkdir -p "$(dirname "$SRV_LOG")"
    setsid "$CT" exec "${aflags[@]}" "$sif" bash -c "$cmd" > "$SRV_LOG" 2>&1 8>&- &
    echo $! > "$SRV_PID"
    # disown, or bash prints its own job-status line for the server when it
    # exits ("Bus error", "Terminated") in the middle of the result lines.
    disown 2>/dev/null || true
  else
    case $s in
      dynamo-*) ct run -d --name oifb-srv "${GPU_FLAGS[@]}" "${HF_FLAGS[@]}" "${dyn[@]}" "${aiter[@]}" --entrypoint bash "$img" -c "$cmd" ;;
      *)        ct run -d --name oifb-srv "${GPU_FLAGS[@]}" "${HF_FLAGS[@]}" "${aiter[@]}" --entrypoint bash "$img" -c "$cmd" ;;
    esac >/dev/null
  fi
}
# model -> seconds until the first chat is answered; fails when the server exits,
# or after BENCH_READY_TIMEOUT_S of it being alive but not answering.
#
# This cap was 1200s and that is what failed campaign 11035's successor: a 120B
# FP8 checkpoint is ~112 GiB over shared storage and took ~36 min to load from a
# cold cache, so the engine was still at 41/65 shards - with no error anywhere -
# when the clock ran out. A dead engine is caught in the loop above by `kill -0`
# and returns immediately, so this number only ever bounds a LOADING engine; it
# costs nothing to be generous and costs a whole allocation to be tight.
wait_ready() {
  local m=$1 t0 limit=${BENCH_READY_TIMEOUT_S:-3600}; t0=$(date +%s)
  while [ $(( $(date +%s) - t0 )) -lt "$limit" ]; do
    if [ "$CT_KIND" = apptainer ]; then
      { [ -s "$SRV_PID" ] && kill -0 "$(cat "$SRV_PID")" 2>/dev/null; } || return 1
    else
      [ -n "$(ct ps -q -f name=oifb-srv)" ] || return 1
    fi
    # same pipefail race as gpu_busy: piped, a model that IS listed can report 141 and
    # the server stays "not ready" until the cap expires. curl failing still fails the
    # check - it prints nothing, so grep finds nothing.
    if grep -q "\"$m\"" <<< "$(curl -sf "http://127.0.0.1:$PORT/v1/models" 2>/dev/null)" \
       && curl -sf "http://127.0.0.1:$PORT/v1/chat/completions" -H 'Content-Type: application/json' \
            -d "{\"model\":\"$m\",\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}],\"max_tokens\":4}" >/dev/null 2>&1; then
      echo $(( $(date +%s) - t0 )); return 0
    fi
    sleep 3
  done; return 1
}
# seconds AIPerf waits, after the measurement window closes, for requests still in
# flight before it cancels them - and a cancelled request takes its whole point with
# it, because AIPerf exports nothing when none finished.
#
# This was the constant 60, and campaign 10916 is what a constant costs: at
# decode:1024 c=32 one generation outlived DUR+60, every request was cancelled, and
# the run recorded no data for the point while the console still read "6 points, 6
# medians". Only the HTML report's "Points with failed runs or request errors: 1"
# said otherwise.
#
# The quantity to cover is the slowest single request: osl tokens at whatever decode
# rate one stream gets while c of them share the GPU, plus the time to first token
# under that queueing. Neither is known before the run, so both are floors -
# deliberately pessimistic ones, because the two errors are not symmetric. Too
# generous costs seconds on a point that was going to finish anyway, since this is a
# CAP and not a sleep: AIPerf proceeds the moment the last request lands. Too tight
# costs the entire point, and silently.
#
# The 4 tok/s floor is roughly a quarter of the per-stream decode rate 10916 actually
# saw at c=32 on a 120B checkpoint. It is meant to be absurd for a healthy run.
grace_s() {  # osl concurrency
  local osl=$1 c=$2 g
  [ -n "${BENCH_GRACE_S:-}" ] && { echo "$BENCH_GRACE_S"; return; }
  g=$(( osl / ${BENCH_MIN_DECODE_TPS:-4} + c * 2 + 60 ))
  [ "$g" -gt "${BENCH_GRACE_MAX_S:-1800}" ] && g=${BENCH_GRACE_MAX_S:-1800}
  echo "$g"
}
junction() {  # hottest sensor: AMD hotspot (temp2), else edge; NVIDIA reports one GPU temperature
  local v; [ "$VENDOR" = NVIDIA ] && { v=$(nv temperature.gpu); echo "${v:-0}"; return; }
  v=$(rd "$hw/temp2_input"); [ -n "$v" ] || v=$(rd "$hw/temp1_input"); echo $(( ${v:-0} / 1000 )); }
vram_used() { local v; if [ "$VENDOR" = NVIDIA ]; then v=$(nv memory.used | cut -d. -f1); echo $(( ${v:-0} * 1048576 )); else rd "$gpu/mem_info_vram_used"; fi; }
gpu_others() {  # pid=name of every process outside the server and this script that holds this GPU open (B-1b: another
                # program shared the GPU mid-run and slowed or failed every later point; the script's own nvidia-smi
                # telemetry holds /dev/nvidiaN and is not "another program")
  python3 "$HERE/proc_sampler.py" --others "$(ct inspect -f '{{.State.Pid}}' oifb-srv 2>/dev/null || echo -1)" "$DEVNODE" "$$"; }
cool_down() {  # ADR-009: wait (up to 10 min) until the GPU is below MAXT; prints the start temperature
  local t0; t0=$(date +%s)
  while [ "$(junction)" -ge "$MAXT" ] && [ $(( $(date +%s) - t0 )) -lt 600 ]; do sleep 5; done
  junction
}

# ---------------------------------------------------------------- --trace (B-1b): where the time goes
scrape() {  # dir when: /metrics of the server (port 8000) and of a Dynamo worker (8081), when they answer
  local port; for port in $PORT 8081; do
    curl -sf --max-time 5 "http://127.0.0.1:$port/metrics" > "$OUT/$1/metrics-$port-$2.txt" 2>/dev/null \
      || rm -f "$OUT/$1/metrics-$port-$2.txt"
  done; }
trace_start() {  # dir: CPU of the server's process tree for the whole point; py-spy on each Python process from 10 s in
                 # (after the warm-up) for the benchmark duration, sampling without pausing the process (--nonblocking).
                 # py-spy can hang unwinding a busy process past its --duration (B-1b: 4 hours on the engine core), so it
                 # runs under timeout; a killed py-spy leaves no profile for that process and the log ends without "Wrote"
  local root pid; scrape "$1" before
  root=$(ct inspect -f '{{.State.Pid}}' oifb-srv)
  python3 "$HERE/proc_sampler.py" "$root" "$OUT/$1/procs.csv" & tp=$!
  tspy=()
  for pid in $(python3 "$HERE/proc_sampler.py" --python "$root"); do
    ( sleep 10; ct run --rm --pid host --privileged -v "$OUT:/out" --entrypoint timeout "$first" -k 10 "$((DUR + 30))" /out/tools-venv/bin/py-spy record \
        --pid "$pid" --duration "$DUR" --rate 100 --nonblocking --format speedscope -o "/out/$1/pyspy-$pid.json" \
        > "$OUT/$1/pyspy-$pid.log" 2>&1 ) & tspy+=($!)
  done; }
trace_stop() {  # dir
  scrape "$1" after
  kill "$tp" 2>/dev/null; wait "$tp" 2>/dev/null
  [ ${#tspy[@]} -gt 0 ] && wait "${tspy[@]}" 2>/dev/null; }

# ---------------------------------------------------------------- quality (B-5)
#
# Throughput says nothing about whether the model works or is still correct
# after quantisation. Two layers, because they answer different questions:
# the probes ask whether a capability is there at all (seconds), the scored
# tasks ask whether the answers are right (minutes to hours).
#
# Scoring is lm-eval-harness through the served endpoint, not a scorer written
# here: the whole value of a GSM8K or GPQA number is that it compares with
# published ones, and that depends on using the same prompts and parsing.
if [ "$cmd" = quality ]; then
  PROBES=${BENCH_QUALITY_PROBES:-"chat stream determinism vision tools long_context"}
  # `-` not `:-`: a profile that sets BENCH_QUALITY_TASKS="" means "no lm-eval
  # tasks, suites only". With `:-` the empty string fell through to the default
  # and campaign 10758 spent most of its allocation on an unasked-for 1319-
  # sample GSM8K, leaving the suites no time to run.
  QTASKS=${BENCH_QUALITY_TASKS-gsm8k}
  QLIMIT=${BENCH_QUALITY_LIMIT:-200}
  QCONC=${BENCH_QUALITY_CONCURRENCY:-16}
  QSHOT=${BENCH_QUALITY_FEWSHOT:-5}
  # suites are the B-8 half: benchmarks lm-eval does not ship. QDATA must be on
  # shared storage, not under the allocation - the datasets are fetched from the
  # login node and the compute node has no network to fetch them itself.
  QSUITES=${BENCH_QUALITY_SUITES:-}
  QDATA=${BENCH_QUALITY_DATA:-$HOME/oifbench/benchdata}
  [ -n "$AIPERF_PY" ] || die "quality needs a host interpreter: set BENCH_AIPERF_PYTHON (lm-eval needs python >=3.10)"

  # ---- suites (B-8): their own venv, built only when a suite is asked for.
  # --system-site-packages because the cluster's python module already carries
  # numpy, scipy and sympy, which SciCode's problems import 110 times between
  # them; only h5py (the reference outputs) and matplotlib (one problem's
  # mpl_toolkits import) have to be added.
  SUITE_PY=$AIPERF_PY
  if [ -n "$QSUITES" ]; then
    say "suites [$QSUITES] (venv in $OUT, data in $QDATA)"
    [ -d "$QDATA" ] || die "no dataset directory $QDATA.
  fetch it on the login node first, where there is a network:
    python3 bench/fetch_data.py $QDATA"
    "$AIPERF_PY" -m venv --system-site-packages "$OUT/suite-venv" > "$OUT/logs/suite-install.log" 2>&1 &&
      "$OUT/suite-venv/bin/pip" install -q "h5py==$H5PY_VERSION" \
        "matplotlib==$MATPLOTLIB_VERSION" \
        "ifbench @ git+$IFBENCH_GIT@$IFBENCH_REF" \
        >> "$OUT/logs/suite-install.log" 2>&1 ||
      die "suite dependency install failed: $OUT/logs/suite-install.log"
    SUITE_PY=$OUT/suite-venv/bin/python3
  fi

  say "lm-eval $LM_EVAL_VERSION (venv in $OUT)"
  "$AIPERF_PY" -m venv "$OUT/lmeval-venv" > "$OUT/logs/lm-eval-install.log" 2>&1 &&
    # [api], not plain lm-eval: the local-chat-completions model needs tenacity
    # and it is not a base dependency. Campaign 10753 installed the base package,
    # waited out a full server start-up, and then lost all three scored tasks to
    # a ModuleNotFoundError at the first request.
    "$OUT/lmeval-venv/bin/pip" install -q "lm-eval[api]==$LM_EVAL_VERSION" >> "$OUT/logs/lm-eval-install.log" 2>&1 ||
    die "lm-eval install failed: $OUT/logs/lm-eval-install.log"

  say "plan: probes [$PROBES]; tasks [$QTASKS] limit ${QLIMIT:-all}; results in $OUT"
  trap 'stop_server; kill $(jobs -p) 2>/dev/null' EXIT
  for model in $MODELS; do
    tag=${model//\//_}
    for stack in $STACKS; do
      say "$model  $stack"
      log="$OUT/logs/server-$tag-$stack.log"
      start_server "$stack" "$model"
      if ! ready=$(wait_ready "$model"); then
        srv_logs > "$log" 2>&1; echo "   not ready; last lines of $log:"; tail -15 "$log" | sed 's/^/     /'
        echo "{\"type\":\"startup\",\"model\":\"$model\",\"stack\":\"$stack\",\"ready_s\":null}" >> "$OUT/results.jsonl"
        stop_server; continue
      fi
      echo "   ready in ${ready}s"

      say "functionality"
      # a failed probe does not stop the run: the scores are still worth
      # having, and the report shows what was broken next to them
      python3 "$HERE/quality.py" "http://127.0.0.1:$PORT/v1" "$model"         "$OUT/functionality.jsonl" "$CTX" "$(tr ' ' ',' <<< "$PROBES")" || true

      for task in $QTASKS; do
        say "scoring $task"
        tdir="$OUT/raw/quality/$tag/$stack/$task"; mkdir -p "$tdir"
        lim=(); [ "${QLIMIT:-0}" -gt 0 ] && lim=(--limit "$QLIMIT")
        # tokenized_requests=False: the endpoint takes text, and asking the
        # harness to tokenise locally would need the tokenizer on this host.
        "$OUT/lmeval-venv/bin/lm_eval" --model local-chat-completions           --model_args "base_url=http://127.0.0.1:$PORT/v1/chat/completions,model=$model,num_concurrent=$QCONC,max_retries=2,tokenized_requests=False"           --tasks "$task" --num_fewshot "$QSHOT" "${lim[@]}" --apply_chat_template           --output_path "$tdir" > "$tdir/console.txt" 2>&1
        rc=$?
        python3 "$HERE/collect.py" --quality "$tdir" "$model" "$stack" "$task" "$rc" >> "$OUT/results.jsonl"
        printf '   %-26s %s
' "$task" "$(tail -1 "$OUT/results.jsonl" | python3 "$HERE/collect.py" --qline)"
      done

      # The benchmarks lm-eval does not ship (B-8), through the same endpoint
      # and the same results.jsonl. SciCode executes the model's own code and
      # so proves the sandbox before it generates anything; a suite that
      # cannot run records why and the others still run.
      for suite in $QSUITES; do
        say "suite $suite"
        sdir="$OUT/raw/suite/$tag/$stack/$suite"; mkdir -p "$sdir"
        # exported, not just set: a profile assigns a shell variable, and
        # bench/suites/common.py reads this one from os.environ in the child.
        # With a judge of our own to serve, AA-LCR only generates here: the
        # judge needs this card, and it cannot have it until the engine lets go.
        qphase=()
        [ "$suite" = aalcr ] && [ -n "${BENCH_JUDGE_LOCAL:-}" ] && qphase=(--phase generate)
        BENCH_SUITE_TIMEOUT_S="${BENCH_SUITE_TIMEOUT_S:-600}" \
        "$SUITE_PY" "$HERE/suite.py" "http://127.0.0.1:$PORT/v1" "$model" "$sdir" "$suite" \
          "${qphase[@]}" \
          --data-dir "$QDATA" --limit "$QLIMIT" --stack "$stack" \
          --max-tokens "${BENCH_SUITE_MAX_TOKENS:-4096}" \
          --python "${BENCH_SANDBOX_PYTHON:-$SUITE_PY}" \
          ${BENCH_JUDGE_URL:+--judge-url "$BENCH_JUDGE_URL"} \
          ${BENCH_JUDGE_MODEL:+--judge-model "$BENCH_JUDGE_MODEL"} \
          2>&1 | tee "$sdir/console.txt" || true
        [ -f "$sdir/results.jsonl" ] && cat "$sdir/results.jsonl" >> "$OUT/results.jsonl"
      done
      stop_server

      # ---- AA-LCR, second phase: the judge takes the card the engine just freed.
      # One GPU under load at a time (ADR-009), and the answers are already on
      # disk, so a re-judge never costs the ~2 h the generation did.
      if [ -n "${BENCH_JUDGE_LOCAL:-}" ] && [[ " $QSUITES " == *" aalcr "* ]]; then
        sdir="$OUT/raw/suite/$tag/$stack/aalcr"
        if [ ! -f "$sdir/aalcr-answers.jsonl" ]; then
          echo "   no stored answers; nothing for the judge to grade"
        else
          say "judge $BENCH_JUDGE_LOCAL (second phase, same GPU)"
          # The engine flags belong to the model under test - a reasoning parser
          # named for one checkpoint is wrong for any other - so the judge gets
          # its own, and plain defaults when none are given.
          _saved_args=$VLLM_ARGS
          VLLM_ARGS="--max-model-len ${BENCH_JUDGE_CTX:-8192} --gpu-memory-utilization 0.90 --seed 0 ${BENCH_JUDGE_VLLM_ARGS:-}"
          start_server vllm "$BENCH_JUDGE_LOCAL"
          if jready=$(wait_ready "$BENCH_JUDGE_LOCAL"); then
            echo "   judge ready in ${jready}s"
            "$SUITE_PY" "$HERE/suite.py" "http://127.0.0.1:$PORT/v1" "$model" "$sdir" aalcr \
              --data-dir "$QDATA" --limit "$QLIMIT" --stack "$stack" --phase judge \
              --judge-url "http://127.0.0.1:$PORT/v1" --judge-model "$BENCH_JUDGE_LOCAL" \
              2>&1 | tee -a "$sdir/console.txt" || true
            [ -f "$sdir/results.jsonl" ] && cat "$sdir/results.jsonl" >> "$OUT/results.jsonl"
          else
            srv_logs > "$OUT/logs/judge-$tag-$stack.log" 2>&1
            echo "   judge did not start: $OUT/logs/judge-$tag-$stack.log"
            echo "   AA-LCR answers are stored ungraded in $sdir - re-judge without regenerating"
          fi
          stop_server
          VLLM_ARGS=$_saved_args
        fi
      fi
    done
  done
  say "report"
  python3 "$HERE/report.py" "$OUT" || true
  echo "   $OUT/report.html"
  # same rule as the run path: probes and scores both absent means the server
  # never came up, and that is a failure however tidy the results file looks
  python3 "$HERE/collect.py" --verdict "$OUT"
  exit $?
fi

# ---------------------------------------------------------------- run
total=$(( REPEATS * $(wc -w <<< "$MODELS") * $(wc -w <<< "$STACKS") * $(wc -w <<< "$WORKLOADS") * $(wc -w <<< "$CONCS") ))
say "plan: $total points of ${DUR}s plus warm-ups, start-ups and cool-downs; results in $OUT"
trap 'stop_server; kill $(jobs -p) 2>/dev/null' EXIT
n=0
for rep in $(seq "$REPEATS"); do
  order=$STACKS; [ $((rep % 2)) = 0 ] && order=$(tr ' ' '\n' <<< "$STACKS" | tac | xargs)
  for model in $MODELS; do
    tag=${model//\//_}
    for stack in $order; do
      say "repeat $rep  $model  $stack"
      log="$OUT/logs/server-$rep-$tag-$stack.log"
      t_case=$(date +%s)
      start_server "$stack" "$model"
      if ! ready=$(wait_ready "$model"); then
        srv_logs > "$log" 2>&1; echo "   not ready; last lines of $log:"; tail -15 "$log" | sed 's/^/     /'
        echo "{\"type\":\"startup\",\"rep\":$rep,\"model\":\"$model\",\"stack\":\"$stack\",\"ready_s\":null}" >> "$OUT/results.jsonl"
        stop_server; continue
      fi
      vram=$(vram_used)
      echo "   ready in ${ready}s, VRAM $(( ${vram:-0} / 1048576 )) MiB"
      echo "{\"type\":\"startup\",\"rep\":$rep,\"model\":\"$model\",\"stack\":\"$stack\",\"ready_s\":$ready,\"vram_bytes\":${vram:-0}}" >> "$OUT/results.jsonl"
      for wl in $WORKLOADS; do
        IFS=: read -r wname isl osl <<< "$wl"
        for c in $CONCS; do
          n=$((n + 1)); dir="raw/$rep/$tag/$stack/$wname/c$c"; mkdir -p "$OUT/$dir"
          start_temp=$(cool_down)
          others=$(gpu_others)
          python3 "$HERE/gpu_sampler.py" "$([ "$VENDOR" = NVIDIA ] && echo "nvidia:$UUID" || echo "$gpu")" "$OUT/$dir/gpu.csv" & sp=$!
          [ "$TRACE" = 1 ] && trace_start "$dir"
          # Enough distinct prompts that the point never reuses one.
          #
          # AIPerf defaults to 100 and recycles them, which is the whole defect.
          #
          # The budget is c*DUR*10. One request per second per stream looked like a
          # safe ceiling and is not: a 128-token answer at 200 tok/s finishes in
          # 0.6 s, so short:128:128 at c=64 sends 6,000-12,000 requests in a 60 s
          # point against a c*DUR budget of 3,840 - still recycling, on precisely
          # the fastest points where TTFT matters most.
          #
          # Bounded by memory, because the prompts are generated up front: at 128K
          # tokens a prompt is about half a megabyte, so an unbounded count would be
          # tens of gigabytes of text before the first request is sent.
          entries=$(( c * DUR * 10 ))
          [ "$entries" -lt 1000 ] && entries=1000
          max_entries=$(( 2000000000 / (isl * 4 + 1) ))
          [ "$max_entries" -lt 200 ] && max_entries=200
          [ "$entries" -gt "$max_entries" ] && entries=$max_entries
          # collect.py records prefix_hit_pct per point, so if this budget is ever
          # still too small the evidence is in the results rather than in nobody.
          # host AIPerf writes host paths; the in-image one writes /out paths
          if [ -n "$AIPERF_PY" ]; then aprun=("$OUT/aiperf-venv/bin/aiperf") ; art="$OUT/$dir"
          else aprun=(rt_oneshot "$first" "$OUT:/out" /out/aiperf-venv/bin/aiperf) ; art="/out/$dir"; fi
          "${aprun[@]}" profile             --model "$model" --url "http://127.0.0.1:$PORT" --endpoint-type chat --streaming \
            --concurrency "$c" --benchmark-duration "$DUR" --benchmark-grace-period "$(grace_s "$osl" "$c")" \
            --num-dataset-entries "$entries" --warmup-request-count $(( c > 4 ? c : 4 )) \
            --isl "$isl" --isl-stddev 0 --osl "$osl" --osl-stddev 0 --extra-inputs ignore_eos:true \
            --random-seed 42 --artifact-dir "$art" > "$OUT/$dir/console.txt" 2>&1
          rc=$?
          kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
          [ "$TRACE" = 1 ] && trace_stop "$dir"
          others=$(xargs -n1 <<< "$others $(gpu_others)" | sort -u | xargs)
          python3 "$HERE/collect.py" "$OUT/$dir" "$rep" "$model" "$stack" "$wname" "$isl" "$osl" "$c" "$rc" "$start_temp" "$others" >> "$OUT/results.jsonl"
          printf '   [%d/%d] %-8s c=%-3s %s\n' "$n" "$total" "$wname" "$c" "$(tail -1 "$OUT/results.jsonl" | python3 "$HERE/collect.py" --line)"
          [ -z "$others" ] || die "another program used this GPU during the point ($others): the point counts as failed and the run stops; results so far in $OUT (oif bench report $OUT)"
        done
      done
      srv_logs > "$log" 2>&1
      stop_server
      run_s=$(( $(date +%s) - t_case ))
      echo "{\"type\":\"runtime\",\"rep\":$rep,\"model\":\"$model\",\"stack\":\"$stack\",\"run_s\":$run_s}" >> "$OUT/results.jsonl"
      echo "   $model on $stack: $((run_s / 60)) min $((run_s % 60)) s"
    done
  done
done
trap - EXIT
say "report"
python3 "$HERE/report.py" "$OUT" && echo "   $OUT/report.html"
if [ "$TRACE" = 1 ]; then python3 "$HERE/attrib.py" "$OUT"; fi

# A run that produced nothing must not exit 0 (collect.py --verdict says why).
python3 "$HERE/collect.py" --verdict "$OUT"
