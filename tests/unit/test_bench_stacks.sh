#!/bin/bash
# Every stack oif bench runs by DEFAULT must resolve to a versions.env variable on BOTH vendors.
#
# This exists because `image_of` carried the arm
#
#     NVIDIA:sglang|NVIDIA:dynamo-sglang) echo "" ;;
#
# and a hardcoded empty string is not a missing pin - it is an arm no pin can ever
# fill. The suite's own skip line then reads "no NVIDIA image pinned in
# versions.env", which points the reader at a file where adding the pin would have
# changed nothing. A full-stack run on the A6000 therefore produced two stacks and
# said so once, in preflight, above an hour of output.
#
# An empty VARIABLE is a different thing and is allowed: it says the image is not
# built yet (DYNAMO_SGLANG_ROCM_IMAGE, T-212) and names what to build.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
B=$ROOT/bench/oif-bench.sh

defaults=$(sed -n 's/.*STACKS="\([^"]*\)".*/\1/p' "$B" | head -1)
[ -n "$defaults" ] || fail "could not read the default stack list out of bench/oif-bench.sh"
arms=$(sed -n '/^image_of()/,/esac; }/p' "$B")
[ -n "$arms" ] || fail "could not read image_of out of bench/oif-bench.sh"

# one record per case arm: "pat1|pat2) body" - the `case ... in` header dropped first,
# or its own `image_of()` parenthesis would be read as the first arm's.
records=$(awk 'BEGIN{RS=";;"} {sub(/^.*VENDOR:\$1 in[^\n]*\n/,""); gsub(/\n/," ");
                gsub(/^[ \t]+|[ \t]+$/,""); if (length($0)) print}' <<< "$arms")

for v in AMD NVIDIA; do
  for s in $defaults; do
    arm=$(grep -E "(^|[|[:space:]])${v}:${s}[[:space:]]*[|)]" <<< "$records" | head -1)
    [ -n "$arm" ] || { fail "$v:$s has no arm in image_of"; continue; }
    body=${arm#*)}
    grep -qE '\$\{[A-Z_]+(:-)?\}' <<< "$body" \
      || fail "$v:$s resolves to a literal, not a versions.env variable: $arm"
  done
done

# The filter itself, run: a named stack with no image must stop the run, a default
# one must only be skipped. Grepping for the branch would pass on a branch that
# never fires, so the block is extracted and executed against stubs.
block=$(sed -n '/^use=""; missing=""/,/^STACKS=\${use# }/p' "$B")
[ -n "$block" ] || fail "could not extract the stack filter out of bench/oif-bench.sh"
run_filter() {  # STACKS_SET stacks -> stdout, exit status
  bash -uo pipefail -c '
    die() { echo "DIE: $*"; exit 2; }
    image_of() { case $1 in sglang) echo "" ;; *) echo "img" ;; esac; }
    VENDOR=NVIDIA; STACKS_SET=$1; STACKS=$2
    '"$block"'
    echo "RAN: $STACKS"' _ "$1" "$2"
}
out=$(run_filter 1 "vllm sglang"); st=$?
eq "$st" "2" "--stacks with an unpinned stack exits non-zero:"
grep -q "DIE:.*sglang" <<< "$out" || fail "the fatal message must name the stack that has no image: '$out'"
out=$(run_filter 0 "vllm sglang"); st=$?
eq "$st" "0" "the default list survives an unpinned stack:"
eq "$(sed -n 's/^RAN: //p' <<< "$out")" "vllm" "the default list drops only the unpinned stack:"
out=$(run_filter 1 "vllm dynamo-vllm"); st=$?
eq "$st" "0" "--stacks with every image pinned runs:"
eq "$(sed -n 's/^RAN: //p' <<< "$out")" "vllm dynamo-vllm" "--stacks keeps its order:"

# the variables the NVIDIA sglang pair needs, by digest, so two runs are the same run
for var in BENCH_SGLANG_CUDA_IMAGE DYNAMO_SGLANG_CUDA_IMAGE; do
  grep -qE "^$var=" "$ROOT/versions.env" || fail "$var is not declared in versions.env"
done
for var in BENCH_VLLM_IMAGE BENCH_VLLM_CUDA_IMAGE BENCH_SGLANG_IMAGE BENCH_SGLANG_CUDA_IMAGE \
           DYNAMO_ROCM_IMAGE DYNAMO_CUDA_IMAGE DYNAMO_SGLANG_CUDA_IMAGE; do
  val=${!var:-}
  [ -n "$val" ] || { fail "$var is empty"; continue; }
  [[ $val =~ ^[a-z0-9.-]+\.[a-z]+/[^@]+@sha256:[0-9a-f]{64}$ ]] \
    || fail "$var must be registry/name:tag@sha256:... (podman refuses short names; a tag alone moves): '$val'"
done

# ADR-006: a Dynamo image is measured against the engine image it was built FROM.
# Dynamo 1.6.1's sglang runtime carries ai.sglang.image.tag=lmsysorg/sglang:v0.5.21-runtime.
grep -q "lmsysorg/sglang:v0.5.21-runtime@" <<< "${BENCH_SGLANG_CUDA_IMAGE:-}" \
  || fail "the plain NVIDIA sglang image must be the base Dynamo's sglang-runtime was built from (v0.5.21-runtime): '${BENCH_SGLANG_CUDA_IMAGE:-}'"
grep -q "ai-dynamo/sglang-runtime:1.6.1@" <<< "${DYNAMO_SGLANG_CUDA_IMAGE:-}" \
  || fail "DYNAMO_SGLANG_CUDA_IMAGE must be the sglang runtime at DYNAMO_VERSION 1.6.1: '${DYNAMO_SGLANG_CUDA_IMAGE:-}'"
finish
