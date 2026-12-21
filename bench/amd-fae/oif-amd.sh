#!/usr/bin/env bash
#
#  oif bench on the AMD FAE clusters (Slurm, rootless, Apptainer)
#  ───────────────────────────────────────────────────────────────────────────
#  Runs ON a Slurm cluster login node. Everything here
#  works as a normal user: no root, no docker, no podman.
#
#    ./oif-amd.sh setup                      stage the suite, pull the SIF
#    ./oif-amd.sh refresh [repo:tag]         re-resolve a moving tag, pin the digest
#    ./oif-amd.sh versions                   vllm/torch/transformers inside the image
#    ./oif-amd.sh sandbox-test [image]       prove the task sandbox on a compute node (ADR-035)
#    ./oif-amd.sh fetch <hf-repo>            download weights to the shared cache
#    ./oif-amd.sh bench [profile] [stacks] [models]
#    ./oif-amd.sh campaign <hf-repo> [bench-profile] [quality-profile]   all of it, one allocation
#    ./oif-amd.sh serve <hf-repo> [vllm args...]
#    ./oif-amd.sh cancel [job-id]            scancel it (default: last serve/bench)
#    ./oif-amd.sh status                     queue, downloads, disk
#    ./oif-amd.sh logs [job-id]              tail the newest (or named) job log
#
#  Why a script and not a handful of ssh one-liners: every one of the settings
#  below was a failed run first. They are written down so the next run starts
#  from the fixed state instead of rediscovering it.
#
set -eEuo pipefail   # RULES.md
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ---------------------------------------------------------------- settings
ROOT=${OIF_AMD_ROOT:-$HOME/oifbench}
PART=${PART:-MI350P_450W}
MINUTES=${MINUTES:-180}
GPU_PCI=${GPU_PCI:-0000:03:00.0}     # first MI350P; oif bench drives ONE GPU
# engine arguments that belong to the checkpoint, not the benchmark
VLLM_EXTRA=${VLLM_EXTRA:-}
# No tag is defaulted here: RULES.md requires every image pinned in
# versions.env. The cluster copy of versions.env supplies BENCH_VLLM_IMAGE.
# The cluster's own versions.env is the pin of record (the repo's file points
# at gfx1100 builds, wrong for Instinct). Read it here, or every subcommand but
# setup has to be told the image again on the command line.
if [ -f "$ROOT/versions.env" ]; then set -a; . "$ROOT/versions.env"; set +a; fi

# Apptainer cannot parse a docker reference carrying BOTH a tag and a digest
# ("Docker references with both a tag and digest are currently not supported"),
# and the repo's own pins are written that way. Campaign 10757 died one second
# into its allocation on exactly this, twice, with a FATAL from deep inside the
# pull. Checked here instead, before anything is submitted, because the cost of
# finding out later is a node and the wait for it.
check_image_ref() {  # name value
  case "$2" in
    *:*@sha256:*) die "$1 has both a tag and a digest:
    $2
  apptainer cannot pull that. Pin it by digest alone (repo@sha256:...).
  The cluster's own pin lives in $ROOT/versions.env and is not the repo's;
  if it looks like the repo's, it has been overwritten - restore it with
    ./oif-amd.sh refresh rocm/vllm:latest
  inspect: grep BENCH_VLLM_IMAGE $ROOT/versions.env" ;;
  esac
}
VLLM_IMAGE=${VLLM_IMAGE:-${BENCH_VLLM_IMAGE:-}}
APPTAINER_MOD=${APPTAINER_MOD:-apptainer/1.2.5}
# Not every FAE cluster lays the module tree out the same way. Where the tool
# owns a modulepath the module is named by bare version:
#     module use /home/modules/tools/apptainer/ && module load 1.2.5
# elsewhere it is apptainer/1.2.5 on the default path. Guessing wrong does not
# fail here - it fails minutes into an allocation at `apptainer pull`, with
# "command not found" and no mention of modules. So try both, every time.
APPTAINER_MODPATH=${APPTAINER_MODPATH:-/home/modules/tools/apptainer/}
APPTAINER_MOD_ALT=${APPTAINER_MOD_ALT:-1.2.5}
# AIPerf needs python >=3.11,<3.14 and the server image is 3.14, so the load
# generator uses a host interpreter instead of the one inside the image.
PYTHON_MOD=${PYTHON_MOD:-python/3.12.13.rocm}

say()  { printf '== %s\n' "$*"; }
die()  { printf 'oif-amd: %s\n' "$*" >&2; exit 1; }
warn() { printf 'oif-amd: ! %s\n' "$*" >&2; }
mods() { source /etc/profile.d/modules.sh 2>/dev/null || true; }

# Shared by this script and by every job script it writes, so the login node and
# the compute node resolve apptainer the same way.
APPTAINER_LOAD="source /etc/profile.d/modules.sh 2>/dev/null || true
[ -d \"$APPTAINER_MODPATH\" ] && module use \"$APPTAINER_MODPATH\" 2>/dev/null || true
module load $APPTAINER_MOD 2>/dev/null || module load $APPTAINER_MOD_ALT 2>/dev/null || true"

load_apptainer() {
  mods
  [ -d "$APPTAINER_MODPATH" ] && module use "$APPTAINER_MODPATH" 2>/dev/null || true
  module load "$APPTAINER_MOD" 2>/dev/null && return 0
  module load "$APPTAINER_MOD_ALT" 2>/dev/null && return 0
  command -v apptainer >/dev/null 2>&1 && return 0
  die "cannot load apptainer: tried '$APPTAINER_MOD' and '$APPTAINER_MOD_ALT' (modulepath $APPTAINER_MODPATH)"
}

# ---------------------------------------------------------------- setup
cmd_setup() {
  mkdir -p "$ROOT"/{images,runs,serve,logs,hf}
  load_apptainer

  # versions.env pins the images oif bench uses. The repo's own file points at
  # gfx1100 (W7900) builds, which are wrong for Instinct, so the cluster keeps
  # its own.
  [ -n "$VLLM_IMAGE" ] || die "set BENCH_VLLM_IMAGE (pinned, by digest) in $ROOT/versions.env or the environment"
  check_image_ref BENCH_VLLM_IMAGE "$VLLM_IMAGE"
  if [ ! -f "$ROOT/versions.env" ]; then
    cat > "$ROOT/versions.env" <<VER
BENCH_VLLM_IMAGE=$VLLM_IMAGE
BENCH_SGLANG_IMAGE=
DYNAMO_ROCM_IMAGE=
DYNAMO_SGLANG_ROCM_IMAGE=
AIPERF_VERSION=0.13.0
BENCH_MAX_START_TEMP_C=60
BENCH_MIN_VRAM_GIB=16
VER
    say "wrote $ROOT/versions.env"
  fi

  # The SIF name must be what bench/oif-bench.sh derives from the docker ref,
  # or it pulls a second 21 GB copy.
  local sif; sif="$ROOT/images/$(printf '%s' "$VLLM_IMAGE" | tr '/:' '__').sif"
  if [ -f "$sif" ]; then
    say "image present: $sif ($(du -h "$sif" | cut -f1))"
  else
    say "pulling $VLLM_IMAGE -> $sif (about 21 GB, once)"
    APPTAINER_CACHEDIR=$HOME/.apptainer/cache APPTAINER_TMPDIR=$HOME/.apptainer/tmp \
      apptainer pull "$sif" "docker://$VLLM_IMAGE" || die "pull failed"
  fi
  [ -d "$ROOT/bench" ] || say "now copy the suite in:  rsync -a bench/ $ROOT/bench/"
  say "setup complete under $ROOT"
}

# ---------------------------------------------------------------- refresh
#
# 'latest' is a moving tag: the SIF on disk is whatever :latest meant the day
# it was pulled, and setup will not re-pull over it. refresh resolves the tag
# to the immutable manifest digest it points at *today*, pins that digest in
# versions.env (RULES.md: no floating tags), and pulls it alongside the old
# SIF rather than over it, so a regression can be rolled back by editing one
# line instead of re-downloading 21 GB.
#
#   ./oif-amd.sh refresh                 rocm/vllm:latest -> pinned digest
#   ./oif-amd.sh refresh rocm/vllm:7.2   any other tag
#
digest_of() {                            # repo:tag -> sha256:...  (empty on failure)
  local ref=$1 repo tag tok
  repo=${ref%%:*}; tag=${ref##*:}
  [ "$tag" = "$ref" ] && tag=latest
  case $repo in */*) : ;; *) repo="library/$repo" ;; esac
  # -4: the cluster's resolver hands back IPv6 addresses that do not route.
  tok=$(curl -4 -sS --max-time 30 \
        "https://auth.docker.io/token?service=registry.docker.io&scope=repository:$repo:pull" \
        | tr ',' '\n' | sed -n 's/.*"token":"\([^"]*\)".*/\1/p' | head -1)
  [ -n "$tok" ] || return 1
  curl -4 -sS --max-time 30 -I -H "Authorization: Bearer $tok" \
    -H 'Accept: application/vnd.oci.image.index.v1+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' \
    -H 'Accept: application/vnd.docker.distribution.manifest.v2+json' \
    "https://registry-1.docker.io/v2/$repo/manifests/$tag" \
    | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p' | head -1
}

cmd_refresh() {
  local ref=${1:-rocm/vllm:latest}
  load_apptainer
  mkdir -p "$ROOT/images"

  say "resolving $ref"
  local dig; dig=$(digest_of "$ref") || true
  local pinned
  if [ -n "$dig" ]; then
    pinned="${ref%%:*}@$dig"
    say "$ref is $dig"
  else
    warn "could not reach the registry; pulling the floating tag instead"
    warn "versions.env will hold an unpinned ref - repin once egress is back"
    pinned=$ref
  fi

  local sif; sif="$ROOT/images/$(printf '%s' "$pinned" | tr '/:' '__').sif"
  if [ -f "$sif" ]; then
    say "already have this exact image: $sif"
  else
    say "pulling $pinned (about 21 GB)"
    APPTAINER_CACHEDIR=$HOME/.apptainer/cache APPTAINER_TMPDIR=$HOME/.apptainer/tmp \
      apptainer pull "$sif" "docker://$pinned" || die "pull failed"
  fi

  # repin, keeping the previous value as a one-line rollback
  touch "$ROOT/versions.env"
  local prev; prev=$(sed -n 's/^BENCH_VLLM_IMAGE=//p' "$ROOT/versions.env" | head -1)
  if [ "$prev" != "$pinned" ]; then
    sed -i "/^BENCH_VLLM_IMAGE=/d;/^#PREV_BENCH_VLLM_IMAGE=/d" "$ROOT/versions.env"
    { echo "BENCH_VLLM_IMAGE=$pinned"
      [ -n "$prev" ] && echo "#PREV_BENCH_VLLM_IMAGE=$prev"
      true
    } >> "$ROOT/versions.env"
    say "versions.env: BENCH_VLLM_IMAGE=$pinned"
    [ -n "$prev" ] && say "rollback: previous was $prev" || true
  fi

  say "images on disk"
  du -h "$ROOT"/images/*.sif 2>/dev/null | sed 's/^/   /'
  say "now:  VLLM_IMAGE=$pinned $0 serve <hf-repo>"
}

# ---------------------------------------------------------------- versions
#
# What actually shipped inside the image. Run this after every refresh and
# keep the output with the results: 'rocm/vllm:latest' names nothing a year
# from now, and a benchmark without its stack versions is an anecdote.
cmd_versions() {
  load_apptainer
  [ -n "$VLLM_IMAGE" ] || die "set BENCH_VLLM_IMAGE"
  local sif; sif="$ROOT/images/$(printf '%s' "$VLLM_IMAGE" | tr '/:' '__').sif"
  [ -f "$sif" ] || die "no SIF for $VLLM_IMAGE - run refresh"
  mkdir -p "$ROOT/logs"
  local probe="$ROOT/.versions-probe.py"
  cat > "$probe" <<'PROBE'
import importlib
for m in ("vllm", "torch", "transformers", "triton", "aiter"):
    try:
        mod = importlib.import_module(m)
        print("%-14s %s" % (m, getattr(mod, "__version__", "?")))
    except Exception as e:
        print("%-14s -- %s" % (m, type(e).__name__))
PROBE
  say "$VLLM_IMAGE"
  if apptainer exec --cleanenv --bind "$ROOT:$ROOT" "$sif" python3 "$probe" 2>/dev/null; then
    return 0
  fi
  # The login node has no squashfuse and cannot mount a SIF, so the probe needs
  # a compute node. It must be sbatch and never srun: an interactive allocation
  # holds the terminal, and when it ends it takes the relayed ssh session with
  # it - which costs a TOTP code to rebuild.
  say "(login node cannot mount the SIF; queued on a compute node)"
  local j
  j=$(sbatch --parsable -p "$PART" -N1 -t 10 --job-name=versions         -o "$ROOT/logs/versions-%j.txt"         --wrap "$APPTAINER_LOAD; apptainer exec --cleanenv --bind $ROOT:$ROOT $sif python3 $probe")     || die "sbatch failed"
  say "job $j   result $ROOT/logs/versions-$j.txt"
}

# ------------------------------------------------------------ sandbox-test
#
# ADR-035 acceptance: prove the task sandbox on a compute node before any suite
# runs a task in it. Same rule as the bubblewrap selftest - a sandbox nobody
# checked is the same risk as no sandbox, with more confidence attached.
#
# It must be sbatch and never srun, and it must run on a compute node, for the
# two reasons cmd_versions already gives: an interactive allocation takes the
# relayed ssh session with it when it ends (a TOTP code to rebuild), and the
# login node cannot mount a SIF at all.
#
# The image argument defaults to the engine SIF because that is the only image
# converted so far, and it is a fair one to use: the selftest asserts
# properties of the RUNTIME - no network, a read-only root, a writable scratch,
# a wall-clock kill, a memory cap - not properties of the image. A task image
# will have to pass the same checks before it scores anything.
cmd_sandbox_test() {
  load_apptainer
  local sif=${1:-}
  if [ -z "$sif" ]; then
    [ -n "$VLLM_IMAGE" ] || die "give an image, or set BENCH_VLLM_IMAGE"
    sif="$ROOT/images/$(printf '%s' "$VLLM_IMAGE" | tr '/:' '__').sif"
  fi
  [ -f "$sif" ] || [ -d "$sif" ] || die "no image at $sif - run refresh, or bench/images.py convert"
  mkdir -p "$ROOT/logs"
  local j
  j=$(sbatch --parsable -p "$PART" -N1 -t 15 --job-name=sbxtest \
        -o "$ROOT/logs/sandbox-test-%j.txt" \
        --wrap "$APPTAINER_LOAD; cd $ROOT && python3 bench/sandbox.py --container-selftest $sif") \
    || die "sbatch failed"
  say "job $j   result $ROOT/logs/sandbox-test-$j.txt"
  say "a FAIL here means no container suite may run; the log says which property"
}

# ---------------------------------------------------------------- fetch
cmd_fetch() {
  local repo=${1:?usage: oif-amd.sh fetch <hf-repo>}
  mods; module load "$PYTHON_MOD" 2>/dev/null || die "no $PYTHON_MOD"
  mkdir -p "$ROOT/hf" "$ROOT/logs"
  local tag; tag=$(printf '%s' "$repo" | tr '/' '_')
  if pgrep -f "huggingface_cli download $repo" >/dev/null; then
    say "$repo already downloading"; return 0
  fi
  # Detached: a 130 GB checkpoint outlives any ssh session. The login node has
  # egress (IPv4 only - DNS returns v6 addresses that do not route), and /home
  # is shared with the compute nodes, so this needs no GPU allocation.
  HF_HOME="$ROOT/hf" nohup setsid python3 -m huggingface_hub.commands.huggingface_cli \
      download "$repo" > "$ROOT/logs/dl-$tag.log" 2>&1 &
  say "downloading $repo -> $ROOT/logs/dl-$tag.log (pid $!)"
}

# ---------------------------------------------------------------- bench
cmd_bench() {
  check_image_ref BENCH_VLLM_IMAGE "$VLLM_IMAGE"
  local profile=${1:-quick} stacks=${2:-vllm} models=${3:-Qwen/Qwen3-0.6B}
  [ -d "$ROOT/bench" ] || die "no suite at $ROOT/bench - run setup and copy bench/ in"
  mkdir -p "$ROOT/runs"
  cat > "$ROOT/.bench-job.sh" <<JOB
#!/bin/bash
set -u
$APPTAINER_LOAD
module load $PYTHON_MOD 2>/dev/null
export BENCH_AIPERF_PYTHON=\$(command -v python3)
export APPTAINER_CACHEDIR=\$HOME/.apptainer/cache
export APPTAINER_TMPDIR=\$HOME/.apptainer/tmp
export BENCH_SIF_DIR=$ROOT/images
export BENCH_OUT=$ROOT/runs/${profile}-\$SLURM_JOB_ID
export HF_HOME_HOST=$ROOT/hf
export BENCH_LOCK=$ROOT/oif-bench.lock
mkdir -p "\$BENCH_OUT" "\$HF_HOME_HOST"
set -a; . $ROOT/versions.env; set +a
echo "node=\$(hostname) profile=$profile stacks=$stacks out=\$BENCH_OUT"
cd $ROOT/bench
bash ./oif-bench.sh run --runtime apptainer --profile $profile \\
     --stacks "$stacks" --models "$models" --gpu $GPU_PCI
JOB
  chmod +x "$ROOT/.bench-job.sh"
  local j
  j=$(sbatch --parsable -p "$PART" -N1 -t "$MINUTES" --job-name="oif-$profile" \
        -o "$ROOT/runs/${profile}-%j.log" "$ROOT/.bench-job.sh") || die "sbatch failed"
  echo "$j" > "$ROOT/last-job"
  say "job $j   log $ROOT/runs/${profile}-$j.log   results $ROOT/runs/${profile}-$j/"
  say "follow: $0 logs $j    cancel: scancel $j"
}

# ---------------------------------------------------------------- campaign
#
# Everything about one model in a SINGLE allocation: functionality probes,
# quality scores, then the performance sweep.
#
# The partition is shared and a job waits hours for a node, so the loop
# "submit one small job, wait, read one error, submit the next" costs a day
# per question. A campaign asks the whole question at once. It also runs in
# the right order: probes first, because a score or a throughput figure for a
# capability that does not work is worse than no figure at all.
#
#   ./oif-amd.sh campaign <hf-repo> [bench-profile] [quality-profile]
#
cmd_campaign() {
  check_image_ref BENCH_VLLM_IMAGE "$VLLM_IMAGE"
  local repo=${1:?usage: oif-amd.sh campaign <hf-repo> [bench-profile] [quality-profile]}
  local bprof=${2:-full} qprof=${3:-quality}
  [ -d "$ROOT/bench" ] || die "no suite at $ROOT/bench - run setup and sync bench/ in"
  mkdir -p "$ROOT/runs"
  local tag; tag=$(printf '%s' "$repo" | tr '/' '_' | cut -c1-28)
  cat > "$ROOT/.campaign-job.sh" <<JOB
#!/bin/bash
set -u
$APPTAINER_LOAD
module load $PYTHON_MOD 2>/dev/null
export BENCH_AIPERF_PYTHON=\$(command -v python3)
export APPTAINER_CACHEDIR=\$HOME/.apptainer/cache
export APPTAINER_TMPDIR=\$HOME/.apptainer/tmp
export BENCH_SIF_DIR=$ROOT/images
export HF_HOME_HOST=$ROOT/hf
export BENCH_LOCK=$ROOT/oif-bench.lock
export BENCH_VLLM_EXTRA_ARGS="\${BENCH_VLLM_EXTRA_ARGS:-$VLLM_EXTRA}"
# Engine-env overrides are captured at SUBMIT time, not read from the compute
# node's environment, so the job records the flags it actually ran with even
# when it starts hours later in a different shell.
export BENCH_ENGINE_ENV="${BENCH_ENGINE_ENV:-}"
# Sized for a cold ~112 GiB checkpoint on shared storage (~36 min observed), not
# for the 20 min the suite defaulted to. Captured at submit time like the rest.
export BENCH_READY_TIMEOUT_S="${BENCH_READY_TIMEOUT_S:-3600}"
set -a; . $ROOT/versions.env; set +a
BASE=$ROOT/runs/campaign-\$SLURM_JOB_ID
mkdir -p "\$BASE" "\$HF_HOME_HOST"
echo "node=\$(hostname)  model=$repo  bench=$bprof  quality=$qprof  out=\$BASE"
echo "engine extra args: \$BENCH_VLLM_EXTRA_ARGS"
echo "engine env overrides: \${BENCH_ENGINE_ENV:-(none)}"
cd $ROOT/bench

# 1. functionality and quality. First because a throughput number for a
#    capability that does not work is worse than no number.
export BENCH_OUT=\$BASE/quality
mkdir -p "\$BENCH_OUT"
bash ./oif-bench.sh quality --runtime apptainer --profile $qprof \
     --stacks vllm --models "$repo" --gpu $GPU_PCI
qrc=\$?
echo "=== quality finished rc=\$qrc ==="

# 2. performance, in the same allocation whatever the above said: a failed
#    probe is recorded next to the numbers, not a reason to waste the node.
export BENCH_OUT=\$BASE/perf
mkdir -p "\$BENCH_OUT"
bash ./oif-bench.sh run --runtime apptainer --profile $bprof \
     --stacks vllm --models "$repo" --gpu $GPU_PCI
prc=\$?
echo "=== performance finished rc=\$prc ==="
echo "results: \$BASE"
JOB
  chmod +x "$ROOT/.campaign-job.sh"
  local j
  _depend
  j=$(sbatch --parsable -p "$PART" -N1 -t "$MINUTES" --job-name="camp-$tag" ${DEP[@]+"${DEP[@]}"} \
        -o "$ROOT/runs/campaign-%j.log" "$ROOT/.campaign-job.sh") || die "sbatch failed"
  echo "$j" > "$ROOT/last-job"
  say "campaign $j   log $ROOT/runs/campaign-$j.log   results $ROOT/runs/campaign-$j/"
  say "a shorter job backfills sooner: keep MINUTES no larger than the work needs"
}

# Optional Slurm dependency, as SBATCH_DEPEND="afterok:12345". Chaining matters
# here because the expensive job should not start unless the cheap one proved
# the engine boots: a 48h allocation is the wrong place to discover a kernel
# flag is wrong. `${a[@]+"${a[@]}"}` and not `"${a[@]}"` - under `set -u` an
# empty array expansion is an unbound variable on bash before 4.4, and this
# launcher runs under `set -eEuo pipefail`.
_depend() {
  DEP=()
  [ -n "${SBATCH_DEPEND:-}" ] && DEP=(--dependency="$SBATCH_DEPEND") || true
}

# ---------------------------------------------------------------- serve
#
# A standalone serve + smoke test, separate from oif bench on purpose: the
# suite drives ONE GPU (ADR-009), and a 120B checkpoint needs tensor parallel
# across both.
cmd_serve() {
  local repo=${1:?usage: oif-amd.sh serve <hf-repo> [vllm args]}; shift || true
  mkdir -p "$ROOT/serve"
  local tp=${TP:-2} ctx=${CTX:-8192} port=${PORT:-8011}
  # Readiness cap, and the wall that must outlast it. 11035 died because a 25 min
  # cap sat inside a 60 min wall while the engine needed ~36 min to load: the
  # script gave up with 35 min of allocation still unused.
  local wait_s=${SERVE_WAIT_S:-4200} wall=${SERVE_WALL_MIN:-90}

  # Extra engine env, given as VLLM_ENV="K=V K=V". Passed on the command line
  # and echoed into the log rather than edited into this file, because a kernel
  # flag that differs between two campaigns is a confound, and a confound that
  # only exists in git history is invisible beside the numbers it moved.
  local extra_env="" kv
  for kv in ${VLLM_ENV:-}; do extra_env="$extra_env --env $kv"; done

  cat > "$ROOT/.serve-job.sh" <<JOB
#!/bin/bash
set -u
$APPTAINER_LOAD
SIF=$ROOT/images/\$(printf '%s' "$VLLM_IMAGE" | tr '/:' '__').sif
RUN=$ROOT/serve/\$SLURM_JOB_ID
mkdir -p "\$RUN/tmp"
export HF_HOME=$ROOT/hf

echo "node   : \$(hostname)"
echo "model  : $repo"
echo "tp     : $tp   ctx: $ctx   port: $port"
echo "env    : VLLM_ROCM_USE_AITER=1${extra_env:-  (no overrides)}"

# --cleanenv : the host exports PYTHONHOME via the module system, and the
#              image's python 3.14 then boots against it and dies.
# --bind tmp : AITER writes /tmp/aiter_configs; the host /tmp on a shared node
#              belongs to whoever ran first.
setsid apptainer exec --cleanenv --rocm \\
  --bind "\$RUN/tmp:/tmp" --bind "$ROOT/hf:/hf" \\
  --env HF_HOME=/hf --env VLLM_ROCM_USE_AITER=1$extra_env \\
  "\$SIF" bash -c "exec vllm serve '$repo' --host 127.0.0.1 --port $port \\
     --tensor-parallel-size $tp --max-model-len $ctx --gpu-memory-utilization 0.90 $*" \\
  > "\$RUN/server.log" 2>&1 &
SP=\$!
echo "server pid \$SP, waiting up to \$(( $wait_s / 60 )) min"
for i in \$(seq $(( wait_s / 5 ))); do
  if curl -sf "http://127.0.0.1:$port/v1/models" >/dev/null 2>&1; then
    echo "READY after \$((i*5))s"
    curl -s "http://127.0.0.1:$port/v1/models" | head -c 300; echo
    echo "--- VRAM ---"; rocm-smi --showmeminfo vram 2>/dev/null | grep -i used | head -4
    echo "--- completion ---"
    curl -s "http://127.0.0.1:$port/v1/chat/completions" -H 'Content-Type: application/json' \\
      -d '{"model":"$repo","messages":[{"role":"user","content":"In one sentence: what is tensor parallelism?"}],"max_tokens":64}' \\
      | head -c 800; echo
    kill -INT -\$SP 2>/dev/null; sleep 10; kill -KILL -\$SP 2>/dev/null
    exit 0
  fi
  kill -0 \$SP 2>/dev/null || { echo "SERVER EXITED EARLY"; break; }
  sleep 5
done
echo "=== not ready - root cause ==="
# the useful line is the exception, not the 200 frames of stack decoration
exc=\$(tr -d '\r' < "\$RUN/server.log" | grep -E '^[A-Za-z_.]*(Error|Exception):' | sort -u | tail -5)
if [ -n "\$exc" ]; then
  echo "\$exc"
else
  # No exception means the engine never crashed - it simply had not finished.
  # Job 11035 is why this branch exists: the grep found nothing, "root cause"
  # was printed above an empty result, and the next lines in the job log were
  # slurmstepd teardown noise, which read exactly like the answer. A heading
  # that promises a cause must either give one or say it has none.
  echo "no exception in the server log: this is a TIMEOUT, not a crash."
  echo "the engine was alive and had got this far:"
  tr -d '\r' < "\$RUN/server.log" | grep -E 'Loading .*shards|Prefetching checkpoint' | tail -3
  echo "if the shard count was still climbing, raise SERVE_WAIT_S (now \$(( $wait_s / 60 )) min)."
fi
echo "--- full log: \$RUN/server.log ---"
kill -KILL -\$SP 2>/dev/null
exit 1
JOB
  chmod +x "$ROOT/.serve-job.sh"
  local tag; tag=$(printf '%s' "$repo" | tr '/' '_' | cut -c1-28)
  local j
  _depend
  j=$(sbatch --parsable -p "$PART" -N1 -t "$wall" --job-name="serve" ${DEP[@]+"${DEP[@]}"} \
        -o "$ROOT/serve/${tag}-%j.log" "$ROOT/.serve-job.sh") || die "sbatch failed"
  echo "$j" > "$ROOT/last-serve"
  say "serve job $j   log $ROOT/serve/${tag}-$j.log"
}

# ---------------------------------------------------------------- cancel
cmd_cancel() {
  local j=${1:-}
  [ -n "$j" ] || j=$(cat "$ROOT/last-serve" 2>/dev/null || cat "$ROOT/last-job" 2>/dev/null)
  [ -n "$j" ] || die "no job id, and no last-job/last-serve to fall back on"
  scancel "$j" && say "cancelled $j"
}

# ---------------------------------------------------------------- status
cmd_status() {
  say "queue"
  squeue -u "$(whoami)" -o '   %.8i %.14j %.9T %.8M %R' 2>/dev/null | sed 1d || echo "   (none)"
  say "partition $PART"
  sinfo -p "$PART" -o '   %.14P %.5D %.11T %N' 2>/dev/null | sed 1d
  say "downloads"
  for l in "$ROOT"/logs/dl-*.log; do
    [ -e "$l" ] || continue
    printf '   %-46s %s\n' "$(basename "$l" .log | sed s/^dl-//)" \
      "$(pgrep -f "$(basename "$l" .log | sed s/^dl-// | tr '_' '/')" >/dev/null && echo running || echo "done")"
  done
  say "models cached"
  find "$ROOT/hf/hub" -maxdepth 1 -name 'models--*' -printf '   %f\n' 2>/dev/null
  say "disk"
  df -h "$ROOT" | tail -1 | awk '{print "   "$4" free of "$2}'
}

# ---------------------------------------------------------------- logs
cmd_logs() {
  local j=${1:-}
  [ -n "$j" ] || j=$(cat "$ROOT/last-job" 2>/dev/null)
  [ -n "$j" ] || die "no job id and no $ROOT/last-job"
  # `|| true`: a job has a log under runs/ OR serve/, never both, so one of
  # these globs always matches nothing and ls exits 2. Its message goes to
  # /dev/null, pipefail propagates the 2, and `set -e` then killed the whole
  # command before it printed a thing - `oif-amd.sh logs <id>` returned exit 2
  # with zero bytes on stdout and stderr, which reads as "no output yet"
  # rather than as a defect in the command itself.
  local f
  f=$(ls -t "$ROOT"/runs/*-"$j".log "$ROOT"/serve/*-"$j".log 2>/dev/null | head -1 || true)
  [ -n "$f" ] || die "no log for job $j (looked in $ROOT/runs and $ROOT/serve)"
  say "$f"
  tr -d '\r' < "$f" | grep -vE '^Fetching|^Hint|gocryptfs|bind mounts|^\[aiter\]' | tail -40
}

case ${1:-help} in
  setup)  shift; cmd_setup "$@" ;;
  refresh) shift; cmd_refresh "$@" ;;
  versions) shift; cmd_versions "$@" ;;
  sandbox-test) shift; cmd_sandbox_test "$@" ;;
  fetch)  shift; cmd_fetch "$@" ;;
  bench)  shift; cmd_bench "$@" ;;
  campaign) shift; cmd_campaign "$@" ;;
  serve)  shift; cmd_serve "$@" ;;
  cancel) shift; cmd_cancel "$@" ;;
  status) shift; cmd_status "$@" ;;
  logs)   shift; cmd_logs "$@" ;;
  # The header is the help. Printed to the line before the "Why a script"
  # paragraph rather than to a line NUMBER: a fixed range silently drops the
  # last subcommand off the help the next time one is added, and prints half
  # a paragraph when one is not. tests/unit/test_bench_amd_modules.sh checks
  # that every dispatched subcommand actually appears here.
  *) sed -n '2,/^#  Why a script/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' ;;
esac
