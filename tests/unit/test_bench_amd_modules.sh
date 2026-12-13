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

finish
