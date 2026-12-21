#!/bin/bash
# T-212: images/dynamo-sglang-rocm/build.sh redirects upstream's sglang/rocm recipe at the gfx1100 image
# S-5 built. The failure this guards is quiet and expensive: upstream's base is Instinct (mi35x), a build
# on it succeeds, pushes, and smoke-tests green on a CPU, and only fails on the W7900 at model load with
# no kernels for gfx1100. Every refusal below therefore has to happen BEFORE the script looks for docker,
# or it cannot run on a machine that has no container runtime - and the assertions here would start a
# 2-hour build on a machine that does.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
B=$ROOT/images/dynamo-sglang-rocm/build.sh
[ -x "$B" ] || fail "images/dynamo-sglang-rocm/build.sh is missing or not executable"
grep -qE "^DYNAMO_SGLANG_ROCM_IMAGE_REPO=ghcr\.io/" "$ROOT/versions.env" || fail "DYNAMO_SGLANG_ROCM_IMAGE_REPO is not declared in versions.env"

# the base checks must precede the runtime check, or none of this is reachable without docker
base_line=$(grep -n "is an Instinct build" "$B" | cut -d: -f1)
rt_line=$(grep -n "needs docker or podman" "$B" | cut -d: -f1)
[ -n "$base_line" ] && [ -n "$rt_line" ] && [ "$base_line" -lt "$rt_line" ] \
  || fail "the Instinct refusal must come before the container-runtime check (base=$base_line runtime=$rt_line)"

# The expected REASON is asserted, not merely a non-zero exit. Without it, deleting the Instinct filter
# still "refuses" - the run falls through to the free-space check and dies there - and the test passes
# while the guard it exists for is gone. It would also have started a clone on a machine with 150 GB free.
refuses() {  # want-pattern args... -> the script exits non-zero FOR THAT REASON, having done no work
  local want=$1; shift
  out=$(cd "$ROOT" && bash "$B" "$@" 2>&1); rc=$?
  [ "$rc" != 0 ] || { fail "expected a refusal for: $*"; return; }
  grep -qE "$want" <<< "$out" || { fail "refusal for '$*' was not '$want': $out"; return; }
  grep -q "needs docker or podman" <<< "$out" && { fail "refusal for '$*' reached the runtime check first: $out"; return; }
  pass
}
refuses "is an Instinct build" --base lmsysorg/sglang:v1.0.0-rocm724-mi35x
refuses "is an Instinct build" --base lmsysorg/sglang:v0.5.16-rocm720-mi35x
refuses "is an Instinct build" --base docker.io/rocm/sglang:gfx942-latest
refuses "has no tag"           --base ghcr.io/openinferencefabric/sglang-rocm
refuses "unknown option"       --frobnicate

# the reference split: name:tag@sha256 must keep the digest on the tag, because `name:tag@digest` is a
# valid reference and dropping it unpins exactly what S-5 pinned.
split() { BASE_REF=$1; BASE_NAME=${BASE_REF%%:*}; BASE_TAG=${BASE_REF#*:}; echo "$BASE_NAME | $BASE_TAG"; }
grep -q 'BASE_NAME=${BASE_REF%%:\*}; BASE_TAG=${BASE_REF#\*:}' "$B" || fail "the split in this test no longer matches the one in build.sh"
eq "$(split "ghcr.io/openinferencefabric/sglang-rocm:aaaf7c860d-gfx1100-prsd442febf@sha256:$(printf 'a%.0s' {1..64})")" \
   "ghcr.io/openinferencefabric/sglang-rocm | aaaf7c860d-gfx1100-prsd442febf@sha256:$(printf 'a%.0s' {1..64})" \
   "digest stays attached to the tag:"

# the real pin must itself survive the Instinct filter and carry a digest
[ -n "${BENCH_SGLANG_IMAGE:-}" ] || fail "BENCH_SGLANG_IMAGE is empty; T-212 has nothing to build on"
case ${BENCH_SGLANG_IMAGE:-} in *mi35x*|*gfx94*|*gfx95*) fail "BENCH_SGLANG_IMAGE looks like an Instinct build: $BENCH_SGLANG_IMAGE" ;; esac
grep -q "$SGLANG_ROCM_ARCH" <<< "${BENCH_SGLANG_IMAGE:-}" || fail "BENCH_SGLANG_IMAGE should name $SGLANG_ROCM_ARCH: ${BENCH_SGLANG_IMAGE:-}"

# the recipe is rendered for sglang/rocm, and the build must override all four image ARGs
grep -q -- "--framework sglang --device rocm --target runtime" "$B" || fail "build.sh must render sglang/rocm/runtime"
for a in BASE_IMAGE BASE_IMAGE_TAG RUNTIME_IMAGE RUNTIME_IMAGE_TAG; do
  grep -q -- "--build-arg \"$a=" "$B" || fail "build.sh does not override $a; the build would use upstream's Instinct base"
done
# and it must verify the rendered Dockerfile still TAKES them: if upstream ever hardcodes the FROM, every
# --build-arg above is accepted and ignored, and the build quietly produces the Instinct image again.
argcheck=$(sed -n '/^for a in BASE_IMAGE BASE_IMAGE_TAG RUNTIME_IMAGE RUNTIME_IMAGE_TAG; do/,/^done/p' "$B")
grep -q 'ARG \$a=' <<< "$argcheck" || fail "build.sh does not check that the rendered Dockerfile still takes the four image ARGs"
grep -q 'die ' <<< "$argcheck" || fail "the ARG check in build.sh does not stop the build"
finish
