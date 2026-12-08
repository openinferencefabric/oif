#!/usr/bin/env bash
#
#  Push the suite to an AMD FAE cluster and take it through the first run.
#  Runs on the laptop; everything it does on the far side goes through
#  oif-amd.sh, so there is no ad-hoc ssh to get out of step with the repo.
#
#    OIF_AMD_HOST=<ssh-alias> ./stage.sh sync      copy bench/ and oif-amd.sh
#    OIF_AMD_HOST=<ssh-alias> ./stage.sh pin       refresh the image, record versions
#    OIF_AMD_HOST=<ssh-alias> ./stage.sh smoke     quick profile, one stack, small model
#    OIF_AMD_HOST=<ssh-alias> ./stage.sh all       the three above, in order
#
#  The host is an ssh alias and never a name or address in the repo
#  (docs/RULES.md). Open the connection first so one TOTP covers the session:
#    ssh -fN <ssh-alias>
#
set -eEuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
H=${OIF_AMD_HOST:?set OIF_AMD_HOST to the ssh alias of the login node}
ROOT=${OIF_AMD_ROOT:-oifbench}

say() { printf '== %s\n' "$*"; }
on()  { ssh "$H" "cd $ROOT && $*"; }

cmd_sync() {
  say "checking the connection is already open (no TOTP prompt)"
  ssh -o BatchMode=yes "$H" true || {
    echo "no open session. run:  ssh -fN $H" >&2; exit 1; }
  say "copying the suite to $H:$ROOT"
  ssh "$H" "mkdir -p $ROOT/bench"
  # --delete keeps the far side identical to the repo, so a stale copy of a
  # script cannot be what actually ran.
  rsync -a --delete --exclude '__pycache__' "$REPO/bench/" "$H:$ROOT/bench/"
  rsync -a "$REPO/versions.env" "$H:$ROOT/bench/versions.env"
  ssh "$H" "chmod +x $ROOT/bench/*.sh $ROOT/bench/amd-fae/*.sh"
  say "synced"
}

cmd_pin()   { on "./bench/amd-fae/oif-amd.sh refresh" ; on "./bench/amd-fae/oif-amd.sh versions"; }
cmd_smoke() {
  # The merged oif-bench.sh has never run: main's NVIDIA/trace/lock work and
  # the rootless rework met for the first time in a rebase. One small model,
  # one stack, the quick profile - enough to prove the script before a long run.
  on "./bench/amd-fae/oif-amd.sh bench quick vllm Qwen/Qwen3-0.6B"
  say "follow it:  ssh $H 'cd $ROOT && ./bench/amd-fae/oif-amd.sh logs'"
}

case ${1:-help} in
  sync)  cmd_sync ;;
  pin)   cmd_pin ;;
  smoke) cmd_smoke ;;
  all)   cmd_sync; cmd_pin; cmd_smoke ;;
  *) sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
