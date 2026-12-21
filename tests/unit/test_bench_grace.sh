#!/bin/bash
# Campaign 10916, decode c=32: the point produced no data at all and the console still said
# "6 points, 6 medians". Not an engine failure - warmup completed 32/32 with 0 errors in 89.7s.
# The profiling window is BENCH_DURATION_S (30s) plus the grace period AIPerf waits for requests
# still in flight, and that grace period was the constant 60. One 1024-token generation at c=32
# outlived the whole 90s window, so all 32 requests were cancelled and AIPerf exported nothing.
#
# A constant cannot cover a quantity that grows with output length and concurrency. At the `full`
# profile (60s, concurrency to 64) the same hole reopens at c=64 and is marginal at c=32, so the
# comparable profile would have lost its top decode points before it was ever queued.
#
# These tests execute the sizing arithmetic rather than grepping for it, because the defect was
# never that the flag was missing - it was there, with a number that was too small.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

B=$ROOT/bench/oif-bench.sh

# The constant that failed must be gone. Written as a fixed string: the point is the literal.
grep -qF -- '--benchmark-grace-period 60' "$B" \
  && fail "the grace period is still the constant 60 that lost campaign 10916's decode c=32 point"

# Pull the sizing function out and run it. If it is not a function this fails loudly here, which
# is the intent: the arithmetic has to be reachable on its own to be testable at all.
fn=$(sed -n '/^grace_s()/,/^}/p' "$B")
[ -n "$fn" ] || fail "no grace_s() in bench/oif-bench.sh to size the grace period"
eval "$fn" 2>/dev/null || fail "grace_s() does not parse on its own"

if [ -n "$fn" ]; then
  # The case that actually failed: osl=1024 at c=32, inside a 30s measurement window. The grace
  # period has to outlast one whole generation, so it must clear the 60 that did not.
  g=$(grace_s 1024 32)
  [ "$g" -gt 60 ] && pass || fail "grace for osl=1024 c=32 is $g, no better than the constant 60"
  # 1024 tokens at the pessimistic floor is the quantity being covered; anything under that is
  # the same bug with a bigger number.
  [ "$g" -ge 256 ] && pass || fail "grace for osl=1024 c=32 is $g, under 1024 tokens at 4 tok/s"

  # It must grow with both terms, or it is a constant wearing a function's clothes.
  [ "$(grace_s 2048 32)" -gt "$(grace_s 1024 32)" ] && pass || fail "grace does not grow with osl"
  [ "$(grace_s 1024 64)" -gt "$(grace_s 1024 32)" ] && pass || fail "grace does not grow with concurrency"

  # A short point must not inherit a long one's wait. The grace period is a cap and not a sleep,
  # but a 10-minute cap on chat:128:128 would turn one hung request into a ten-minute stall.
  g=$(grace_s 128 1)
  [ "$g" -lt 200 ] && pass || fail "grace for osl=128 c=1 is $g, too generous for a short point"

  # Overridable, and bounded. BENCH_GRACE_S is the escape hatch for a run that knows better;
  # BENCH_GRACE_MAX_S stops a 128K-token workload asking for hours.
  eq "$(BENCH_GRACE_S=7 grace_s 1024 32)" "7" "BENCH_GRACE_S overrides the computed value:"
  eq "$(BENCH_GRACE_MAX_S=100 grace_s 131072 64)" "100" "BENCH_GRACE_MAX_S caps the computed value:"
fi

# The call site has to pass the computed value through. A function nothing calls is not a fix.
grep -qE -- '--benchmark-grace-period "\$\(grace_s ' "$B" \
  && pass || fail "the aiperf invocation does not call grace_s"

finish
