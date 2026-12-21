#!/bin/bash
# T-212: build Dynamo's SGLang runtime image for the W7900 (gfx1100) and optionally push it to GHCR.
#
# Why this is not just `build.sh --framework sglang`: upstream Dynamo's sglang/rocm device is pinned to
# lmsysorg/sglang:v1.0.0-rocm724-mi35x, and mi35x is Instinct (gfx942/gfx950/gfx1250). On RDNA3 that image
# has no kernels, which is the whole reason S-5 exists. So the recipe is upstream's, rendered unchanged,
# and only the four image ARGs are redirected at the gfx1100 image S-5 built (BENCH_SGLANG_IMAGE).
#
# The skew that decides whether this works: BENCH_SGLANG_IMAGE carries SGLang from branch amd_march at
# SGLANG_ROCM_REF (2026-10-29, between v0.5.22 and v0.5.23), while the recipe on branch rocm-main targets
# v1.0.0. Dynamo's components/src/dynamo/sglang/_compat.py exists precisely for this - its stated policy is
# "current release + 1 back", and in practice it still carries fallbacks for the XPU pin at 0.5.11 - but
# 0.5.22 is outside the declared window. The smoke test below is what settles it, and it needs no GPU, so
# a failure costs the build and not an allocation. `--ref rocm` builds from the branch T-211's vLLM image
# came from instead; that one targets SGLang v0.5.16, which puts our image NEWER than the recipe expects -
# the direction the shim is not written for.
#
# Needs Docker (or Podman), git, about 150 GB free for images and build cache, 1-2 h; no GPU.
#   images/dynamo-sglang-rocm/build.sh                 build and smoke-test; prints the image name
#   images/dynamo-sglang-rocm/build.sh --push          also push to $DYNAMO_SGLANG_ROCM_IMAGE_REPO (log in to
#                                                      ghcr.io first: a token with write:packages, guide 16)
#   images/dynamo-sglang-rocm/build.sh --ref <commit>  another fork commit or branch (default: rocm-main)
#   images/dynamo-sglang-rocm/build.sh --base <image>  another SGLang base (default: $BENCH_SGLANG_IMAGE)
# Run it under tmux or nohup: the build outlives an SSH session only if its shell does.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
# shellcheck source=../../versions.env
. "$ROOT/versions.env"
# shellcheck source=../lib.sh
. "$ROOT/images/lib.sh"
REF=rocm-main; PUSH=0; BASE_REF=${BENCH_SGLANG_IMAGE:-}
while [ $# -gt 0 ]; do
  case $1 in
    --push) PUSH=1 ;;
    --ref)  REF=${2:?--ref needs a commit or branch}; shift ;;
    --base) BASE_REF=${2:?--base needs an image reference}; shift ;;
    *) echo "unknown option $1"; exit 2 ;;
  esac
  shift
done
REPO=${DYNAMO_SGLANG_ROCM_IMAGE_REPO:?DYNAMO_SGLANG_ROCM_IMAGE_REPO is not set in versions.env}
WORK=${WORK:-$HOME/oif-build/dynamo-sglang-rocm}
say() { echo "== $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# The base must be an OIF gfx1100 build, never upstream's Instinct image. Getting this wrong produces an
# image that builds, pushes, smoke-tests green on a CPU and then serves nothing on the W7900, because the
# failure is missing kernels at load time. Refusing here is the only cheap place to catch it.
[ -n "$BASE_REF" ] || die "BENCH_SGLANG_IMAGE is empty: S-5 must publish the gfx1100 SGLang image first"
case $BASE_REF in
  *mi35x*|*mi30*|*gfx94*|*gfx95*) die "base '$BASE_REF' is an Instinct build; the W7900 is gfx1100 (RDNA3) and would load no kernels. Use the S-5 image (BENCH_SGLANG_IMAGE) or pass --base deliberately." ;;
esac
# split registry/name:tag[@sha256:...] - the digest stays attached to the tag, because `name:tag@digest` is
# a valid reference and dropping it would unpin the one thing S-5 went to trouble to pin.
BASE_NAME=${BASE_REF%%:*}; BASE_TAG=${BASE_REF#*:}
[ "$BASE_NAME" != "$BASE_REF" ] || die "base '$BASE_REF' has no tag; it must be registry/name:tag[@sha256:...]"

# ---------------------------------------------------------------- prerequisites
if command -v docker >/dev/null 2>&1; then CT=docker; elif command -v podman >/dev/null 2>&1; then CT=podman; else die "needs docker or podman"; fi
command -v git >/dev/null || die "needs git"
$CT info >/dev/null 2>&1 || die "$CT is installed but not usable by $(id -un) (daemon down, or not in the docker group)"
root=$($CT info --format '{{.DockerRootDir}}' 2>/dev/null || $CT info --format '{{.Store.GraphRoot}}' 2>/dev/null || echo /var/lib)
mkdir -p "$WORK"
free_gb() { df -P -BG "$1" 2>/dev/null | awk 'NR==2 {sub("G", "", $4); print $4}'; }
for d in "$root" "$WORK"; do
  f=$(free_gb "$d" || true)
  [ -n "$f" ] || { echo "   (cannot read free space of $d; continuing)"; continue; }
  echo "   $d: ${f} GB free"
  [ "$f" -ge 150 ] || die "$d needs about 150 GB free (the SGLang base twice, Rust/UCX/NIXL build layers, the result)"
done
if [ "$PUSH" = 1 ]; then
  cfg=${DOCKER_CONFIG:-$HOME/.docker}/config.json
  grep -q '"ghcr.io"' "$cfg" "${XDG_RUNTIME_DIR:-/nonexistent}/containers/auth.json" 2>/dev/null \
    || die "not logged in to ghcr.io: echo <token> | $CT login ghcr.io -u <github user> --password-stdin (token scope write:packages)"
fi

# ---------------------------------------------------------------- source: the fork at one commit
say "Dynamo fork $DYNAMO_ROCM_GIT, $REF"
src=$WORK/src
if [ -d "$src/.git" ]; then git -C "$src" fetch -q origin; else git clone -q "$DYNAMO_ROCM_GIT" "$src"; fi
git -C "$src" -c advice.detachedHead=false checkout -q --force "origin/$REF" 2>/dev/null || git -C "$src" -c advice.detachedHead=false checkout -q --force "$REF"
commit=$(git -C "$src" rev-parse HEAD); short=${commit:0:10}
echo "   commit $commit"

# ---------------------------------------------------------------- render (in a throwaway Python container)
say "render: sglang, rocm, runtime"
$CT run --rm -v "$src":/src:Z -w /src "$DYNAMO_ROCM_RENDER_IMAGE" sh -c \
  "pip -q install --root-user-action=ignore pyyaml jinja2 >/dev/null && python container/render.py --framework sglang --device rocm --target runtime --output-short-filename >/dev/null"
df=$src/container/rendered.Dockerfile
[ -s "$df" ] || die "render produced no $df"
upstream_base=$(sed -n 's/^ARG BASE_IMAGE_TAG=//p' "$df" | head -1)
echo "   recipe default base: $upstream_base (Instinct; replaced)"
echo "   building on:         $BASE_NAME:$BASE_TAG"
# The recipe must still take the ARGs; if upstream ever hardcodes the FROM, the override would be ignored
# and the build would silently produce the Instinct image again.
for a in BASE_IMAGE BASE_IMAGE_TAG RUNTIME_IMAGE RUNTIME_IMAGE_TAG; do
  grep -qE "^ARG $a=" "$df" || die "the rendered Dockerfile has no 'ARG $a': the base can no longer be redirected, and building would produce an Instinct image"
done

# ---------------------------------------------------------------- build
img=$REPO:$short-$SGLANG_ROCM_ARCH-sgl${SGLANG_ROCM_REF:0:10}
log=$WORK/build-$short.log
say "build $img (log: $log)"
start=$(date +%s)
if ! (cd "$src" && DOCKER_BUILDKIT=1 $CT build --platform linux/amd64 -f container/rendered.Dockerfile \
        --build-arg "BASE_IMAGE=$BASE_NAME"    --build-arg "BASE_IMAGE_TAG=$BASE_TAG" \
        --build-arg "RUNTIME_IMAGE=$BASE_NAME" --build-arg "RUNTIME_IMAGE_TAG=$BASE_TAG" \
        --label org.opencontainers.image.source=https://github.com/openinferencefabric/dynamo \
        --label org.opencontainers.image.revision="$commit" \
        --label ai.oif.sglang.base="$BASE_REF" \
        -t "$img" . ) > "$log" 2>&1; then
  tail -40 "$log"; die "build failed after $(( ($(date +%s) - start) / 60 )) min; full log $log"
fi
echo "   built in $(( ($(date +%s) - start) / 60 )) min"

# ---------------------------------------------------------------- smoke test (no GPU needed)
# This is the test the version skew turns on: importing dynamo.sglang executes _compat.py, which is where
# every SGLang internal this component depends on is resolved. An ImportError here is the answer to "does
# Dynamo's worker run against the SGLang S-5 pinned", arrived at for the price of a build rather than a
# GPU allocation. torch must still be the base's ROCm build - a CUDA wheel pulled in by a dependency would
# produce an image that imports fine and serves nothing.
say "smoke test"
$CT run --rm -i --entrypoint python3 "$img" - <<'PY' || die "smoke test failed: this Dynamo does not import against the SGLang in $BASE_REF (see the skew note at the top of this script)"
import importlib.metadata as m, importlib.util, torch, sglang
assert torch.version.hip, "torch is not a ROCm build"
assert not torch.version.cuda, "a CUDA torch was pulled in over the base's ROCm build"
assert importlib.util.find_spec("nixl") or importlib.util.find_spec("nixl_rocm"), "no NIXL in the image"
assert not importlib.util.find_spec("nixl_cu12"), "nixl_cu12 must not be installed"
import dynamo.sglang, dynamo.frontend  # noqa: F401  the worker and frontend import
print(f"   torch {torch.__version__} (HIP {torch.version.hip}), sglang {sglang.__version__}, "
      f"ai-dynamo {m.version('ai-dynamo')}, ai-dynamo-runtime {m.version('ai-dynamo-runtime')}")
PY
echo "   size $($CT image inspect "$img" --format '{{.Size}}' | awk '{printf "%.1f GB", $1/1e9}')"

# ---------------------------------------------------------------- push
if [ "$PUSH" = 1 ]; then
  say "push $img"
  digest=$(push_image "$CT" "$img" "$WORK/push-$short.log") && [ -n "$digest" ] || { tail -20 "$WORK/push-$short.log"; die "push failed"; }
  echo "   pushed; pin it in versions.env:  DYNAMO_SGLANG_ROCM_IMAGE=$img@$digest"
  echo "   a new GHCR package is private: make it public in the organisation's Packages settings when it should be"
else
  echo "   not pushed (add --push)"
fi
say "done: $img"
