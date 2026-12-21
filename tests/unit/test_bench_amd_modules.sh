#!/bin/bash
# B-7/B-8: how the cluster launcher resolves apptainer.
#
# The module tree is not the same on every AMD FAE cluster. On one, apptainer
# sits on the default modulepath as `apptainer/1.2.5`; on another it owns a
# modulepath and is named by bare version:
#
#     module use /home/modules/tools/apptainer/
#     module load 1.2.5
#
# A single hardcoded module name works on one of them. The failure on the other
# does not mention modules at all - the load succeeds silently under
# `2>/dev/null`, and the first symptom is `apptainer: command not found` from a
# job script, minutes into an allocation, after the queue wait. So both forms
# are tried every time, on the login node and inside every job script the
# launcher writes, and that is what this file pins.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

S=$ROOT/bench/amd-fae/oif-amd.sh
[ -f "$S" ] || { echo "      SKIP: no oif-amd.sh"; finish; }

# the script still parses
ok_ bash -n "$S"

# both module spellings are present, and neither is the only one
grep -q 'APPTAINER_MOD=\${APPTAINER_MOD:-apptainer/1\.2\.5}' "$S" \
  && pass || fail "the default-modulepath spelling apptainer/1.2.5 must survive"
grep -q 'APPTAINER_MOD_ALT=\${APPTAINER_MOD_ALT:-1\.2\.5}' "$S" \
  && pass || fail "the bare-version spelling must be tried as well"
grep -q 'APPTAINER_MODPATH=\${APPTAINER_MODPATH:-/home/modules/tools/apptainer/}' "$S" \
  && pass || fail "the tool's own modulepath must be added with module use"

# `module use` has to be attempted, or the bare-version name can never resolve
grep -qF 'module use' "$S" && pass || fail "module use must be issued before module load"

# ...and it must not be able to kill the script. oif-amd.sh runs under
# `set -eEuo pipefail`, so a bare `[ -d dir ] && module use dir` exits the whole
# launcher on any cluster that does not have that directory - which is every
# cluster the fallback exists for.
guarded=$(grep -c 'module use "\$APPTAINER_MODPATH" 2>/dev/null || true' "$S" || true)
[ "$guarded" -ge 1 ] && pass || fail "module use must be guarded: set -e turns a missing modulepath into an exit"
grep -qF 'set -eEuo pipefail' "$S" && pass || fail "this test assumes the launcher runs under set -e"

# every job script the launcher writes loads apptainer the same way the login
# node does. Three job scripts (bench, campaign, serve) plus the versions probe.
emitted=$(grep -c '\$APPTAINER_LOAD' "$S" || true)
[ "$emitted" -ge 4 ] && pass \
  || fail "every generated job script must use the shared loader, found $emitted call sites"

# the old single-name form must be gone from the generated scripts, or one of
# them silently keeps the behaviour this change was made to remove
stale=$(grep -c '^module load \$APPTAINER_MOD 2>/dev/null$' "$S" || true)
eq "$stale" "0" "no job script may hardcode a single apptainer module name"

# ------------------------------------------- the help must list every subcommand
# The help IS the header comment, so the two drift apart silently. It used to be sliced by line number, and adding
# `sandbox-test` pushed the last subcommand past the end - the help simply stopped listing `logs`, and nothing
# complained. The dispatcher now prints to a marker instead of a number, and this asserts the other half: every
# subcommand that can be dispatched is one a reader can find.
help_out=$(bash "$S" help 2>&1)
for c in $(sed -n '/^case ${1:-help} in/,/^esac/p' "$S" | sed -n 's/^  \([a-z][a-z-]*\)).*/\1/p'); do
  grep -q -- "oif-amd.sh $c" <<< "$help_out" ||
    fail "subcommand '$c' is dispatched but missing from the help (widen the sed range in the dispatcher)"
done

# ------------------------- the engine-env override must survive the whole chain
# A kernel flag that differs between two campaigns is a confound, and the only defence against a confound is that it
# is visible beside the numbers. That needs an unbroken chain: oif-amd.sh captures BENCH_ENGINE_ENV at SUBMIT time
# (not from the compute node, which starts hours later in another shell), oif-bench.sh turns it into --env flags, and
# both ends echo it into the log. A break anywhere means a campaign runs with a flag nobody can see afterwards.
B="$(dirname "$S")/../oif-bench.sh"

grep -qF 'export BENCH_ENGINE_ENV="${BENCH_ENGINE_ENV:-}"' "$S" ||
  fail "the campaign job script must capture BENCH_ENGINE_ENV at submit time, unescaped so it expands now"
grep -qF 'engine env overrides' "$S" ||
  fail "the campaign job must echo its engine-env overrides into the log"
grep -qF 'for _kv in ${BENCH_ENGINE_ENV:-}' "$B" ||
  fail "oif-bench.sh must consume BENCH_ENGINE_ENV"
grep -qF '_eng_env+=(--env "$_kv")' "$B" ||
  fail "oif-bench.sh must turn each override into an apptainer --env flag"
grep -qF 'aflags+=("${_eng_env[@]}")' "$B" ||
  fail "the overrides must reach the apptainer flag list, not just be collected"
pass

# The serve path has its own, separate flag list; it must carry the overrides too, or a smoke test proves nothing
# about the campaign that follows it.
grep -qF 'for kv in ${VLLM_ENV:-}' "$S" ||
  fail "the serve path must accept VLLM_ENV overrides"
grep -qF 'VLLM_ROCM_USE_AITER=1$extra_env' "$S" ||
  fail "the serve path must append its overrides to the apptainer env flags"
pass

# ------------------------------------- job 11035: the readiness cap, not the engine
# 11035 was killed at 25 min with the engine at 41/65 shards and NO error anywhere in 717 log lines. A 120B FP8
# checkpoint is ~112 GiB over shared storage and takes ~36 min to load cold. Two separate caps were both too small,
# and the campaign's was the smaller of the two - so releasing the dependency on 11036 would have spent a 48h
# MI350P allocation to fail 5 minutes sooner than the 1h smoke did.
#
# The invariant: a readiness cap is a guess about slow storage, so it must be a SETTING, and it must fit inside the
# wall clock of the job that hosts it. A constant that cannot be raised without editing the script is how a cold
# cache turns into a failed campaign.
grep -qF 'BENCH_READY_TIMEOUT_S' "$B" ||
  fail "oif-bench.sh wait_ready must take its limit from BENCH_READY_TIMEOUT_S, not a hard-coded 1200"
grep -qE 'while \[ \$\(\( \$\(date \+%s\) - t0 \)\) -lt 1200 \]' "$B" &&
  fail "wait_ready still hard-codes 1200s; the campaign path dies before the smoke path does"
grep -qF 'export BENCH_READY_TIMEOUT_S' "$S" ||
  fail "the campaign job script must carry BENCH_READY_TIMEOUT_S to the compute node"
pass

# The serve smoke must wait long enough to actually serve, and its job wall must outlast its own readiness cap -
# otherwise Slurm kills the job while the script is still politely waiting.
grep -qF 'SERVE_WAIT_S' "$S" ||
  fail "the serve path's readiness cap must be a setting (SERVE_WAIT_S), not a hard-coded 25 min"
wall=$(sed -n '/^cmd_serve()/,/^}/p' "$S" | grep -oE 'SERVE_WALL_MIN:-[0-9]+' | head -1 | cut -d- -f2)
capm=$(sed -n '/^cmd_serve()/,/^}/p' "$S" | grep -oE 'SERVE_WAIT_S:-[0-9]+' | head -1 | cut -d- -f2)
[ -n "$wall" ] && [ -n "$capm" ] || fail "could not read the serve wall ($wall) or readiness cap ($capm)"
[ "$(( capm / 60 ))" -lt "$wall" ] ||
  fail "serve readiness cap ${capm}s does not fit inside the ${wall}min wall - Slurm would kill it mid-wait"
pass

# A "root cause" heading must either produce a cause or admit it has none. On 11035 it printed an empty grep, and the
# slurmstepd teardown lines that followed in the job log read as the diagnosis. That is the same defect as a check
# that passes when nothing ran, moved into the reporting path.
grep -qF 'this is a TIMEOUT, not a crash' "$S" ||
  fail "the serve failure path must distinguish a timeout from a crash instead of printing an empty exception grep"
grep -qF 'Loading .*shards|Prefetching checkpoint' "$S" ||
  fail "a timeout report must show how far the load actually got, or the reader cannot size the next cap"
pass

finish
