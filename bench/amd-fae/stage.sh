#!/usr/bin/env bash
#
#  Push the suite to an AMD FAE cluster and take it through the first run.
#  Runs on the laptop; everything it does on the far side goes through
#  oif-amd.sh, so there is no ad-hoc ssh to get out of step with the repo.
#
#    OIF_AMD_HOST=<alias> ./stage.sh sync      copy bench/ and versions.env
#    OIF_AMD_HOST=<alias> ./stage.sh pin       refresh the image, record versions
#    OIF_AMD_HOST=<alias> ./stage.sh smoke     quick profile, one stack, small model
#    OIF_AMD_HOST=<alias> ./stage.sh run ...   any oif-amd.sh subcommand
#    OIF_AMD_HOST=<alias> ./stage.sh all       sync, pin, smoke
#
#  Hosts are ssh aliases, never names or addresses in the tree (docs/RULES.md).
#
#  OIF_AMD_VIA: the alias of a jump host that holds the authenticated session.
#  The cluster wants a TOTP code per login, so the connection has to be reused,
#  and ssh connection multiplexing does not work on a Windows client: the master
#  starts, reports itself running, then resets on the first session or forward
#  and ssh silently falls back to a fresh connection - which prompts. So the
#  master lives on the (Linux) jump host and every command is relayed through
#  it. Commands cross that relay base64-encoded, because they would otherwise
#  pass through two levels of shell quoting.
#
set -eEuo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
H=${OIF_AMD_HOST:?set OIF_AMD_HOST to the ssh alias of the login node}
VIA=${OIF_AMD_VIA:-}
ROOT=${OIF_AMD_ROOT:-oifbench}
STAGE=${OIF_AMD_STAGE:-.oif-stage}      # on the jump host

say() { printf '== %s\n' "$*"; }
die() { printf 'stage: %s\n' "$*" >&2; exit 1; }

# OIF_AMD_ENV: VAR=VAL pairs prefixed to the remote command, so settings the
# far-side script reads from the environment (TP, CTX, PART, MINUTES) can be
# given here instead of being hard-coded there.
ENV_PREFIX=${OIF_AMD_ENV:-}

# ...and so can the ordinary form, `VLLM_EXTRA=... ./stage.sh run campaign ...`,
# which is what anyone reaches for first. It used to stop here: those assignments
# land in THIS script's environment on the client, and only OIF_AMD_ENV crossed
# the ssh. Campaign 10799 lost --trust-remote-code exactly that way and the
# engine died on the first config attribute it could not find - 'vit_hidden_size'
# - which names neither the missing flag nor the hop that dropped it.
for _v in MINUTES PART TP CTX PORT GPU_PCI VLLM_EXTRA SGLANG_EXTRA \
          $(env | sed -n 's/^\(BENCH_[A-Z0-9_]*\)=.*/\1/p'); do
  eval "_set=\${$_v+yes}"
  [ "${_set:-}" = yes ] || continue
  # an explicit OIF_AMD_ENV wins: it is the deliberate one
  case " $ENV_PREFIX " in *" $_v="*) continue ;; esac
  eval "_val=\$$_v"
  ENV_PREFIX="$ENV_PREFIX $_v=$(printf '%q' "$_val")"
done
unset _v _set _val
# Printed, not silent: a setting that vanishes between two hosts is the kind of
# failure that reads as a model or hardware problem three hours later.
[ -n "${ENV_PREFIX// /}" ] && printf '== forwarding:%s\n' "$ENV_PREFIX"

on() {  # run a command in $ROOT on the cluster
  local enc; enc=$(printf 'cd %s && %s %s' "$ROOT" "$ENV_PREFIX" "$*" | base64 | tr -d '\n')
  if [ -n "$VIA" ]; then
    ssh -o BatchMode=yes "$VIA" "ssh -o BatchMode=yes $H 'echo $enc | base64 -d | bash -s'"
  else
    ssh -o BatchMode=yes "$H" "echo $enc | base64 -d | bash -s"
  fi
}

cmd_check() {
  if [ -n "$VIA" ]; then
    ssh -o BatchMode=yes "$VIA" "ssh -O check $H" >/dev/null 2>&1 ||
      die "no live session to $H on $VIA. open one there:  ssh $VIA  then  ssh -fN $H  (enter the TOTP code)"
  fi
  on "hostname" >/dev/null || die "cannot reach $H"
}

cmd_sync() {
  cmd_check
  say "copying the suite to $H:$ROOT"
  # --delete keeps the far side identical to the repo: a stale script that
  # still runs is worse than a missing one, because the results look fine.
  if [ -n "$VIA" ]; then
    ssh -o BatchMode=yes "$VIA" "rm -rf $STAGE/bench $STAGE/tests && mkdir -p $STAGE/bench"
    # tar over ssh, not rsync: a Windows client has no rsync. Both remote hops
    # are Linux and do, so only the first leg needs this.
    # tests travels too: the cluster is where a working python3 lives, so it is
    # where the unit tests actually run. Without it the far side kept whatever
    # copy was pushed by hand once, and `bash tests/unit/test_bench_suite.sh`
    # there exercised code that no longer existed in the repo while reporting 0.
    # --exclude .cache: tests/.cache holds 225 MB of downloaded tool binaries
    # (promtool, the Run:ai and KAI charts). Tarring it pushed a quarter of a
    # gigabyte over the laptop's ssh on every sync, which reset the connection
    # rather than finishing.
    tar cz -C "$REPO" --exclude __pycache__ --exclude .cache bench tests versions.env |
      ssh -o BatchMode=yes "$VIA" "tar xz -C $STAGE"
    ssh -o BatchMode=yes "$VIA" "ssh -o BatchMode=yes $H 'mkdir -p $ROOT/bench' &&
      rsync -a --delete -e 'ssh -o BatchMode=yes' $STAGE/bench/ $H:$ROOT/bench/ &&
      rsync -a --delete --exclude .cache -e 'ssh -o BatchMode=yes' $STAGE/tests/ $H:$ROOT/tests/ &&
      rsync -a -e 'ssh -o BatchMode=yes' $STAGE/versions.env $H:$ROOT/bench/versions.env"
  else
    ssh -o BatchMode=yes "$H" "mkdir -p $ROOT/bench"
    rsync -a --delete --exclude '__pycache__' "$REPO/bench/" "$H:$ROOT/bench/"
    rsync -a --delete --exclude '__pycache__' --exclude '.cache' "$REPO/tests/" "$H:$ROOT/tests/"
    rsync -a "$REPO/versions.env" "$H:$ROOT/bench/versions.env"
  fi
  # A Windows checkout can hand a script CRLF line endings, and a shebang then
  # resolves to `bash\r`: "/usr/bin/env: 'bash\r': No such file or directory",
  # which names neither the file nor the cause. Strip them on arrival rather
  # than depend on every editor and git setting on the client agreeing.
  on "sed -i 's/\\r\$//' bench/*.sh bench/amd-fae/*.sh bench/*.py bench/suites/*.py bench/amd-fae/*.py tests/unit/*.sh tests/unit/lib.sh"
  on "chmod +x bench/*.sh bench/amd-fae/*.sh"
  # a key the repo ADDS is absent from the cluster's own versions.env, and
  # under set -u that is a crash mid-run, not a default
  on "python3 bench/amd-fae/merge_versions.py versions.env bench/versions.env"
  say "synced"
}

cmd_pin() {
  cmd_check
  # versions.env next to the results is the cluster's own: the repo's file
  # pins gfx1100 images, which are wrong for Instinct.
  on "./bench/amd-fae/oif-amd.sh refresh"
  on "./bench/amd-fae/oif-amd.sh versions"
}

cmd_smoke() {
  cmd_check
  # The merged oif-bench.sh has never run: main's NVIDIA, --trace and node-lock
  # work met the rootless rework for the first time in a rebase. One stack and
  # the smallest model prove the script before anything long is queued.
  on "./bench/amd-fae/oif-amd.sh bench quick vllm Qwen/Qwen3-0.6B"
}

case ${1:-help} in
  check) cmd_check; say "session to $H is live" ;;
  sync)  cmd_sync ;;
  pin)   cmd_pin ;;
  smoke) cmd_smoke ;;
  run)   shift; cmd_check; on "./bench/amd-fae/oif-amd.sh $*" ;;
  all)   cmd_sync; cmd_pin; cmd_smoke ;;
  *) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
