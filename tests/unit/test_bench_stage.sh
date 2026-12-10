#!/bin/bash
# B-8: stage.sh must carry the client's settings across both ssh hops.
#
# Campaign 10799 ran `VLLM_EXTRA="--trust-remote-code ..." ./stage.sh run campaign ...`, the natural form, and the
# assignment stopped on the client: only OIF_AMD_ENV used to cross. vLLM then loaded the checkpoint without
# --trust-remote-code and died on 'NemotronH_Omni_Reasoning_V3_Config' object has no attribute 'vit_hidden_size',
# an error that names neither the missing flag nor the hop that dropped it. Four hours of allocation.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

S=$ROOT/bench/amd-fae/stage.sh
[ -x "$S" ] || [ -f "$S" ] || { echo "      SKIP: no stage.sh"; finish; }

# no command: it prints usage and exits, after building the prefix - enough to see what would be forwarded.
fwd() { env -i PATH="$PATH" HOME="$HOME" OIF_AMD_HOST=nowhere "$@" bash "$S" 2>&1 | sed -n 's/^== forwarding://p'; }

out=$(fwd VLLM_EXTRA="--trust-remote-code --reasoning-parser nemotron_v3")
grep -q 'VLLM_EXTRA=' <<< "$out" || fail "VLLM_EXTRA must be forwarded, got: [$out]"
grep -q 'trust-remote-code' <<< "$out" || fail "the flag itself must survive, got: [$out]"
grep -q 'nemotron_v3' <<< "$out" || fail "a multi-word value must survive whole, got: [$out]"

out=$(fwd MINUTES=240 BENCH_QUALITY_LIMIT=10 BENCH_CTX=131072)
for k in MINUTES=240 BENCH_QUALITY_LIMIT=10 BENCH_CTX=131072; do
  grep -q -- "$k" <<< "$out" || fail "$k must be forwarded, got: [$out]"
done

# an explicit OIF_AMD_ENV is the deliberate one and must not be overwritten by the ambient value
out=$(fwd OIF_AMD_ENV="MINUTES=30" MINUTES=240)
grep -q "MINUTES=30" <<< "$out" || fail "OIF_AMD_ENV must win, got: [$out]"
grep -q "MINUTES=240" <<< "$out" && fail "the ambient value must not also be sent: [$out]"

# nothing set: nothing announced, and no stray prefix that would confuse the far side
out=$(fwd)
eq "$(tr -d ' ' <<< "$out")" "" "with nothing to forward, nothing is forwarded"

finish
