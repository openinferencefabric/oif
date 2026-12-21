#!/bin/bash
# The bench scripts were never linted. An explicit file list goes to the linter in
# tests/run.sh, and bench, bench/amd-fae and images were absent from it - so the
# three largest shell programs in the repo, the ones that drive 48-hour allocations, had
# no static analysis at all while every 20-line installer helper did.
#
# Adding them found a real defect, not a style complaint. See the pipefail block below.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

B=$ROOT/bench/oif-bench.sh

# ---- every tracked shell script is linted -------------------------------------------
# A file list is a thing you forget to add to. This asserts the list covers what exists,
# so the next script added outside installer/ does not silently escape the linter too.
missing=""
for f in $(git -C "$ROOT" ls-files '*.sh'); do
  case "$f" in
    installer/lib/*|installer/stages/*) continue ;;
    tests/*.sh|patches/*|platform/kubernetes/*) continue ;;
    bench/*.sh|images/*.sh) continue ;;
  esac
  missing="$missing $f"
done
eq "$missing" "" "every tracked .sh is in a directory the shellcheck list covers:"

# The invocation spans continuation lines, so match the whole command, not one line.
cmd=$(sed -n '/shellcheck -x -S warning/,/fail=1/p' "$ROOT/tests/run.sh")
for pat in 'bench/*.sh' 'bench/amd-fae/*.sh' 'images/*.sh' 'images/*/*.sh'; do
  grep -qF -- "$pat" <<< "$cmd" && pass || fail "tests/run.sh does not pass $pat to shellcheck"
done

# ---- the pipefail race (SC2337) ------------------------------------------------------
# `producer | grep -q PATTERN` under `set -o pipefail` is not a boolean. grep -q exits at
# the first match, the producer gets SIGPIPE, and pipefail reports 141 for the pipeline -
# so a SUCCESSFUL match can return non-zero.
#
# gpu_busy() used that form on its rocm-smi fallback. The direction of the failure is the
# bad one: pids present -> grep matches -> rocm-smi killed by SIGPIPE -> gpu_busy returns
# non-zero -> "nothing else is on this GPU". That is the B-1b disaster (another program
# shared the GPU and ten hours of points were invalid) reintroduced in the one code path
# written for clusters that have no fuser.
#
# wait_ready() used it too, where the failure is milder but familiar: the model IS listed,
# the pipeline reports non-zero anyway, and the server is declared not ready until the cap
# runs out.
#
# First prove the race is real rather than theoretical, so the assertions below are known
# to be guarding something.
race=$(bash -c '
  set -uo pipefail
  p() { printf "1234 proc\n"; sleep 0.3; printf "x%.0s" $(seq 1 200000); }
  p | grep -qE "^[0-9]+[[:space:]]"; echo "$?"')
[ "$race" != 0 ] && pass || fail "the SIGPIPE/pipefail race did not reproduce; this test proves nothing"

# No `| grep -q` anywhere in the suite driver. The safe spellings are `<<<` and `< <(cmd)`.
# Strip comments BEFORE matching: with `grep -n` the line-number prefix defeats a
# `^[[:space:]]*#` filter, and this file's own explanatory comment then counts as a hit.
hits=$(sed 's/#.*//' "$B" | grep -cE '\|[[:space:]]*grep[[:space:]]+-[A-Za-z]*q')
eq "$hits" "0" "no pipe-into-grep -q in oif-bench.sh (pipefail makes it return 141 on a match):"

# and specifically the two that mattered
grep -q 'grep -qE "\^\[0-9\]+\[\[:space:\]\]" <<<' "$B" \
  && pass || fail "gpu_busy still pipes rocm-smi into grep -q"

finish
