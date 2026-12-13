#!/bin/bash
# ADR-035: the second sandbox kind - a whole task image under Apptainer - and, more importantly, what its score may
# claim. ADR-034 rejected a substituted runtime because it "would produce numbers that no longer compare with the
# leaderboards those benchmarks exist for". Isolation is the easy half of answering that; the arithmetic is the half
# that gets lied about, so most of this file is about the arithmetic.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

PY=
for c in python3 python; do
  command -v "$c" >/dev/null 2>&1 || continue
  "$c" -c "import sys; sys.exit(0)" >/dev/null 2>&1 && { PY=$(command -v "$c"); break; }
done
[ -n "$PY" ] || { echo "      SKIP: no working python"; finish; }

# Paths go in as arguments, never inside the -c string: the shell that stages these runs rewrites a path it passes as
# an argument and leaves one embedded in inline code alone.
BENCH=$ROOT/bench

# ------------------------------------------------------------------ stdlib only
# Same rule as sandbox.py: these run under the cluster's system interpreter, where nothing can be installed.
for f in images.py suites/container_task.py; do
  # stderr is deliberately NOT discarded: a checker that crashes must fail the
  # assertion, not quietly produce the empty output that means "all clean".
  mods=$("$PY" "$ROOT/tests/unit/stdlib_only.py" "$BENCH/$f" 2>&1)
  eq "$mods" "" "bench/$f must be standard library only"
done

# --------------------------------------------------------- the container argv
# Each flag here is load-bearing and none of it can be checked by reading the class, so the argv is asserted directly.
argv=$("$PY" -c "
import pathlib, sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
img = pathlib.Path(sys.argv[3]); img.write_text('not a real sif')
box = S.ContainerSandbox(image=img, workdir=pathlib.Path(sys.argv[2]), nproc=11, mem_mb=2048)
print(' '.join(box._argv(['/bin/true'])))
" "$BENCH" "$SANDBOX/cw1" "$SANDBOX/fake.sif" 2>&1)

grep -q -- "--containall" <<< "$argv" || fail "a task container needs --containall (pid, ipc, clean env, no host home): $argv"
grep -q -- "--net --network none" <<< "$argv" || fail "network isolation must be a namespace, not a firewall rule: $argv"
grep -q -- "--pwd /work" <<< "$argv" || fail "the task must start in its scratch directory: $argv"
# matched on the leaf, not the whole path: the staging host spells a temp directory differently from the
# cluster, and what matters here is that the caller's scratch dir is what lands at /work
grep -q "cw1:/work" <<< "$argv" || fail "the scratch directory must be bound at /work: $argv"
grep -q "ulimit -u 11" <<< "$argv" || fail "the process cap belongs inside the container: $argv"
grep -q "ulimit -v 2097152" <<< "$argv" || fail "rlimit mem_mode must cap address space inside the container: $argv"
# --writable would make the image's own filesystem mutable, and a task that edits its own tests is not scoring anything
grep -q -- "--writable" <<< "$argv" && fail "the task image must stay read-only: $argv"

# ------------------------------------- the memory cap must not be charged to the launcher
# The same lesson as campaign 10777's RLIMIT_NPROC, one level up. Apptainer is a Go program and its runtime reserves
# address space it never touches; RLIMIT_AS on the launcher kills the launcher for the task's arithmetic. The cap
# belongs inside, where the count starts fresh - which is why it is `ulimit -v` in the argv above and not setrlimit.
lim=$("$PY" -c "
import inspect, sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
src = inspect.getsource(S.ContainerSandbox._limits)
body = [l for l in src.splitlines() if 'setrlimit' in l]
print('AS_OUTSIDE' if any('RLIMIT_AS' in l for l in body) else 'as_not_outside')
print('NPROC_OUTSIDE' if any('RLIMIT_NPROC' in l for l in body) else 'nproc_not_outside')
" "$BENCH" 2>&1)
eq "$(sed -n 1p <<< "$lim")" "as_not_outside" "RLIMIT_AS must not be set on the apptainer process:"
eq "$(sed -n 2p <<< "$lim")" "nproc_not_outside" "RLIMIT_NPROC must not be set on the apptainer process:"

# cgroup mode asks apptainer for a real RSS limit instead, and then must NOT also apply the rlimit
argv2=$("$PY" -c "
import pathlib, sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
img = pathlib.Path(sys.argv[3])
box = S.ContainerSandbox(image=img, workdir=pathlib.Path(sys.argv[2]), mem_mb=2048, mem_mode='cgroup')
print(' '.join(box._argv(['/bin/true'])))
" "$BENCH" "$SANDBOX/cw2" "$SANDBOX/fake.sif" 2>&1)
grep -q -- "--memory 2048M" <<< "$argv2" || fail "cgroup mem_mode must pass --memory: $argv2"
grep -q "ulimit -v" <<< "$argv2" && fail "cgroup mode must not also impose the address-space rlimit: $argv2"

# ------------------------------------------------ there is no unsafe override
# For a snippet, "run it on the bare node" is a coherent fallback worth an env var. For a whole-task image there is no
# such thing - without the container there is no filesystem for the task to run in - so the override must not exist.
no_override=$("$PY" -c "
import inspect, sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
src = inspect.getsource(S.ContainerSandbox)
print('HAS_OVERRIDE' if 'OIF_SANDBOX_UNSAFE' in src or 'allow_unsafe' in src else 'no_override')
" "$BENCH" 2>&1)
eq "$no_override" "no_override" "ContainerSandbox must have no unsafe fallback:"

# and with the override set, a missing apptainer is still fatal
out=$(OIF_SANDBOX_UNSAFE=1 PATH=/nonexistent "$PY" -c "
import pathlib, sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
box = S.ContainerSandbox(image=pathlib.Path(sys.argv[3]), workdir=pathlib.Path(sys.argv[2]))
try:
    box.backend(); print('RAN ANYWAY')
except S.SandboxUnavailable as e:
    print('refused:', str(e).splitlines()[0])
" "$BENCH" "$SANDBOX/cw3" "$SANDBOX/fake.sif" 2>&1)
grep -q "RAN ANYWAY" <<< "$out" && fail "OIF_SANDBOX_UNSAFE must not unlock the container backend: $out"
grep -q "refused:\|no POSIX resource limits" <<< "$out" || fail "refusal must say why: $out"

# a missing image names the step that creates it, on the node that can
out=$("$PY" -c "
import pathlib, sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
box = S.ContainerSandbox(image=pathlib.Path(sys.argv[2]) / 'absent.sif', workdir=pathlib.Path(sys.argv[2]))
try:
    box.backend(); print('no complaint')
except S.SandboxUnavailable as e:
    print(str(e).replace(chr(10), ' '))
" "$BENCH" "$SANDBOX" 2>&1)
if command -v apptainer >/dev/null 2>&1; then
  grep -q "images.py convert" <<< "$out" || fail "a missing image must name the conversion step: $out"
  grep -qi "login" <<< "$out" || fail "a missing image must say where conversion happens: $out"
fi

# ------------------------------------------------- the squashfuse translation
# Discovered 2026-12-12: on the login node apptainer cannot mount a SIF at all (not setuid, no squashfuse). The raw
# FATAL names an internal file descriptor and sends the reader to the image, which is the wrong place entirely.
hint=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
print(S.explain_apptainer('FATAL: while mounting image /proc/self/fd/5: squashfuse not found'))
# bracketed so an empty hint survives command substitution, which eats trailing blank lines
print('quiet=[%s]' % S.explain_apptainer('all fine here'))
" "$BENCH" 2>&1)
grep -qi "login node" <<< "$hint" || fail "the squashfuse failure must point at the login/compute split: $hint"
grep -qi "sandbox" <<< "$hint" || fail "the squashfuse failure must name the --format sandbox escape hatch: $hint"
grep -q "quiet=\[\]" <<< "$hint" || fail "an unremarkable stderr must get no invented hint: $hint"

# ------------------------------- a check that passes when nothing ran is the defect
# This is the bubblewrap selftest's own history repeating: four checks once passed because bwrap never started and the
# predicates tested for the ABSENCE of a failure marker. A container that will not launch prints nothing, so every
# predicate must reject an empty result.
empty=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
dead = S.Result(rc=1, stdout='', stderr='FATAL: container creation failed', seconds=0.1,
                timed_out=False, sandboxed=True, backend='apptainer')
bad = [n for n, (_s, pred) in S.CONTAINER_CHECKS.items() if pred(dead)]
print(','.join(bad) if bad else 'none')
" "$BENCH" 2>&1)
eq "$empty" "none" "no container check may pass on a container that never started:"

# and the predicates do accept the outputs they are written for
good=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
ok = {
  'runs': 'ok',
  'not_root': 'uid=1234',
  'no_network': 'ifaces=lo',
  'no_connect': 'blocked: OSError',
  'root_readonly': 'blocked',
  'scratch_writable': 'read=x',
  'pid_isolated': 'procs=3',
  'memory_capped': 'cap=1048576\nMemoryError',
}
bad = []
for name, out in ok.items():
    r = S.Result(rc=0, stdout=out, stderr='', seconds=0.1, timed_out=False,
                 sandboxed=True, backend='apptainer')
    if not S.CONTAINER_CHECKS[name][1](r):
        bad.append(name)
# the timeout check is about the flag, not the output
r = S.Result(rc=-1, stdout='', stderr='', seconds=20, timed_out=True, sandboxed=True, backend='apptainer')
if not S.CONTAINER_CHECKS['timeout_enforced'][1](r):
    bad.append('timeout_enforced')
print(','.join(bad) if bad else 'none')
" "$BENCH" 2>&1)
eq "$good" "none" "the container checks must accept a healthy container:"

# ------------------------------------------- job 11034: cgroup mode cannot work here
# `--mem-mode cgroup` fails 0/9 on a compute node: Apptainer reaches its cgroup manager over the user dbus session
# bus, and a Slurm batch step has no login session to provide one. The raw FATAL talks about dbus and runc docs and
# sends the reader nowhere near the real choice, which is "use the default rlimit mode".
dbus=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
h = S.explain_apptainer('FATAL: while creating cgroup manager: failed to connect to dbus (hint: ...)')
print('translated' if 'rlimit' in h and 'batch' in h else 'UNTRANSLATED')
" "$BENCH" 2>&1)
eq "$dbus" "translated" "the dbus cgroup failure must name rlimit mode as the way out:"

# And rlimit must stay the default, because it is the only mode that works on this cluster.
defmode=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
print(S.ContainerSandbox.__dataclass_fields__['mem_mode'].default)
" "$BENCH" 2>&1)
eq "$defmode" "rlimit" "rlimit is the only memory mode that works on this cluster and must stay the default:"

# ---------------------------------------------- job 11010, encoded as a test
# The first run of this selftest on a compute node reported `no_network FAIL  ifaces=eno1 eno2 ibp49s0 ibp49s0d1 lo`.
# I read that as a network leak. It was not. `ls /sys/class/net` lists the interfaces of the namespace that MOUNTED
# sysfs, so a container with a perfectly isolated netns still shows the host's four interfaces; probe 11022 confirmed
# it on a bare `unshare --user --map-root-user --net`, where /sys listed four NICs and /proc/net/dev listed only lo.
# The leak was in the measurement. These assertions pin the lessons from that log.

# (1) An empty interface list must FAIL. If the read fails, the container prints a bare "ifaces=", and the
# original predicate asked whether that set was a SUBSET of {lo} - the empty set is, so a container that listed
# nothing scored a pass. Same defect as the four bwrap checks that once passed while bwrap was not starting.
empty_if=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
r = S.Result(rc=0, stdout='ifaces=', stderr='', seconds=0.1, timed_out=False,
             sandboxed=True, backend='apptainer')
print('PASSED' if S.CONTAINER_CHECKS['no_network'][1](r) else 'caught')
" "$BENCH" 2>&1)
eq "$empty_if" "caught" "an empty interface list proves nothing and must not pass:"

# (2) The interface check must read /proc/net/dev and never `ls /sys/class/net`. This is the whole lesson of 11010:
# the two commands look equivalent, and one of them cannot observe a network namespace at all. Asserting on the
# command text is crude, but the alternative is a check that silently measures the wrong kernel interface again.
src=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
cmd = S.CONTAINER_CHECKS['no_network'][0]
print('procfs' if '/proc/net/dev' in cmd and 'sys/class/net' not in cmd else 'WRONG_SOURCE')
" "$BENCH" 2>&1)
eq "$src" "procfs" "sysfs cannot see a netns; the interface check must read /proc/net/dev:"

# (3) A check the image cannot answer is a SKIP, never a pass. The connect probe needs an interpreter; a task image
# may not have one, and "could not determine" must not be recorded as "proved".
skip=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
r = S.Result(rc=0, stdout='no-interpreter', stderr='', seconds=0.1, timed_out=False,
             sandboxed=True, backend='apptainer')
v = S.CONTAINER_CHECKS['no_connect'][1](r)
print('skip' if v is None else ('PASSED' if v else 'failed'))
r2 = S.Result(rc=0, stdout='REACHED', stderr='', seconds=0.1, timed_out=False,
              sandboxed=True, backend='apptainer')
print('REACHED_PASSED' if S.CONTAINER_CHECKS['no_connect'][1](r2) else 'caught')
" "$BENCH" 2>&1)
eq "$(sed -n 1p <<< "$skip")" "skip"   "an undeterminable check must skip, not pass:"
eq "$(sed -n 2p <<< "$skip")" "caught" "a container that reached the network must fail:"

# a second interface means the network namespace did not isolate, however healthy the rest looks
leak=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
r = S.Result(rc=0, stdout='ifaces=lo eth0', stderr='', seconds=0.1, timed_out=False,
             sandboxed=True, backend='apptainer')
print('LEAKED' if S.CONTAINER_CHECKS['no_network'][1](r) else 'caught')
" "$BENCH" 2>&1)
eq "$leak" "caught" "an extra interface must fail the network check:"

# an uncapped memory limit must fail even when nothing was allocated
uncapped=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import sandbox as S
r = S.Result(rc=0, stdout='cap=unlimited\nno-interpreter', stderr='', seconds=0.1,
             timed_out=False, sandboxed=True, backend='apptainer')
print('PASSED' if S.CONTAINER_CHECKS['memory_capped'][1](r) else 'caught')
" "$BENCH" 2>&1)
eq "$uncapped" "caught" "an unlimited address space must fail the memory check:"

# ====================================================== what the score may claim
# ------------------------------------------- an unsupported task has no verdict
inv=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
from suites.container_task import TaskOutcome
def bad(**kw):
    try:
        TaskOutcome(**kw); return 'ACCEPTED'
    except ValueError: return 'rejected'
# the central invariant: a task that could not run must not carry a pass/fail,
# because a False here travels downstream indistinguishable from a real failure
print(bad(task_id='t', status='unsupported', reason='needs_root', passed=False))
print(bad(task_id='t', status='unsupported', reason='made_up'))
print(bad(task_id='t', status='scored'))
print(bad(task_id='t', status='nonsense'))
" "$BENCH" 2>&1)
eq "$(sed -n 1p <<< "$inv")" "rejected" "an unsupported task must not carry a verdict:"
eq "$(sed -n 2p <<< "$inv")" "rejected" "an unsupported task needs a known reason:"
eq "$(sed -n 3p <<< "$inv")" "rejected" "a scored task must say whether it passed:"
eq "$(sed -n 4p <<< "$inv")" "rejected" "an unknown status must be refused:"

# ---------------------------------- a subset score is not spelled like the published one
cov=$("$PY" -c "
import json, sys
sys.path.insert(0, sys.argv[1])
from suites.container_task import TaskOutcome, summarise
full = [TaskOutcome(f't{i}', 'scored', passed=i < 3) for i in range(4)]
print(json.dumps(summarise(full, 'terminal-bench-2.1')))
part = ([TaskOutcome(f't{i}', 'scored', passed=i < 3) for i in range(4)]
        + [TaskOutcome('x1', 'unsupported', reason='needs_root'),
           TaskOutcome('x2', 'unsupported', reason='needs_docker_api')])
print(json.dumps(summarise(part, 'terminal-bench-2.1')))
" "$BENCH" 2>&1)
full=$(sed -n 1p <<< "$cov"); part=$(sed -n 2p <<< "$cov")

grep -q '"headline": "resolve_rate"' <<< "$full" || fail "a complete run uses the published metric name: $full"
grep -q '"comparable": true' <<< "$full" || fail "a complete run is comparable: $full"
grep -q '"tasks_executable": 4' <<< "$full" || fail "a complete run reports 4/4: $full"

grep -q '"headline": "resolve_rate_subset"' <<< "$part" || fail "a partial run must NOT reuse the published metric name: $part"
grep -q '"resolve_rate":' <<< "$part" && fail "a partial run must not emit the published metric key at all: $part"
grep -q '"comparable": false' <<< "$part" || fail "a partial run is not comparable with published numbers: $part"
grep -q '"tasks_executable": 4' <<< "$part" || fail "a partial run reports its executable count: $part"
grep -q '"tasks_total": 6' <<< "$part" || fail "a partial run reports its total: $part"
grep -q "needs_root" <<< "$part" || fail "a partial run names why tasks could not run: $part"

# the rate is over what ran, not over the total: 3 of 4 executable, never 3 of 6
grep -q '"resolve_rate_subset": 0.75' <<< "$part" ||
  fail "an unsupported task must not dilute the score like a failure would: $part"

# the note must keep the number that IS usable, not just refuse the one that is not
grep -qi "between runs" <<< "$part" || fail "the note must say a subset score still compares between our own runs: $part"

# ------------------------------------------------------ classify before running
cls=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
from suites.container_task import classify
def r(spec, ready=True, pinned=True, tid='t'):
    o = classify(tid, spec, image_ready=ready, image_pinned=pinned)
    return o.reason if o else 'run-it'
print(r({}))
print(r({'requires_root': True}))
print(r({'user': 'root'}))
print(r({'docker_in_docker': True}))
print(r({'requires_network': True}))
print(r({}, ready=False))
print(r({}, pinned=False))
" "$BENCH" 2>&1)
eq "$(sed -n 1p <<< "$cls")" "run-it"          "an ordinary task is attempted:"
eq "$(sed -n 2p <<< "$cls")" "needs_root"      "a root task is unsupported, not failed:"
eq "$(sed -n 3p <<< "$cls")" "needs_root"      "user: root is the same thing:"
eq "$(sed -n 4p <<< "$cls")" "needs_docker_api" "docker-in-docker is unsupported:"
eq "$(sed -n 5p <<< "$cls")" "needs_network"   "a task needing the network is unsupported in an allocation:"
eq "$(sed -n 6p <<< "$cls")" "image_missing"   "an unconverted image is unsupported:"
eq "$(sed -n 7p <<< "$cls")" "image_unpinned"  "an unpinned image must never be scored against:"

# ============================================================ the image manifest
# ----------------------------------------------- nothing may be pinned by a tag
pin=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import images as I
for ref in ('ghcr.io/o/r@sha256:' + 'a'*64, 'ghcr.io/o/r:latest', 'ubuntu:24.04',
            'ghcr.io/o/r@sha256:short', 'localhost:5000/o/r@sha256:' + 'b'*64):
    print(('pinned' if I.PINNED.match(ref) else 'unpinned'), ref)
" "$BENCH" 2>&1)
eq "$(sed -n 1p <<< "$pin" | cut -d' ' -f1)" "pinned"   "a digest reference is pinned:"
eq "$(sed -n 2p <<< "$pin" | cut -d' ' -f1)" "unpinned" "a :latest tag is not a pin:"
eq "$(sed -n 3p <<< "$pin" | cut -d' ' -f1)" "unpinned" "a version tag is still not a pin:"
eq "$(sed -n 4p <<< "$pin" | cut -d' ' -f1)" "unpinned" "a truncated digest is not a pin:"

# the file name carries the digest, so an images directory can be read
nm=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import images as I
print(I.sif_name('ghcr.io/laude/t-bench@sha256:' + 'c'*64))
try:
    I.sif_name('ghcr.io/laude/t-bench:1.0'); print('NAMED A TAG')
except I.ImageError: print('refused')
" "$BENCH" 2>&1)
grep -q "sha256_cccc" <<< "$nm" || fail "the converted file name must carry the digest: $nm"
eq "$(sed -n 2p <<< "$nm")" "refused" "an unpinned ref must not get a file name:"

# conversion refuses an unpinned reference before it touches the network
cv=$("$PY" -c "
import pathlib, sys
sys.path.insert(0, sys.argv[1])
import images as I
try:
    I.convert_one('ghcr.io/o/r:latest', pathlib.Path(sys.argv[2]))
    print('CONVERTED A TAG')
except I.ImageError as e:
    print('refused:', str(e).splitlines()[0])
" "$BENCH" "$SANDBOX/img" 2>&1)
grep -q "CONVERTED A TAG" <<< "$cv" && fail "an unpinned reference must never be converted: $cv"
grep -q "refused:" <<< "$cv" || fail "the refusal must say what is wrong: $cv"

# registry parsing, because getting this wrong resolves the wrong repository silently
reg=$("$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import images as I
for ref in ('ubuntu:24.04', 'vllm/vllm-openai:v1', 'ghcr.io/o/r:tag', 'localhost:5000/o/r'):
    print('%s %s %s' % I._registry_and_repo(ref))
" "$BENCH" 2>&1)
eq "$(sed -n 1p <<< "$reg")" "registry-1.docker.io library/ubuntu 24.04" "a bare name is a Docker Hub library image:"
eq "$(sed -n 2p <<< "$reg")" "registry-1.docker.io vllm/vllm-openai v1"  "a namespaced Hub image keeps its namespace:"
eq "$(sed -n 3p <<< "$reg")" "ghcr.io o/r tag"                            "a registry host is recognised:"
eq "$(sed -n 4p <<< "$reg")" "localhost:5000 o/r latest"                  "a registry port is not a tag:"

# the tracked manifest itself passes the check that runs in CI
out=$(cd "$ROOT" && "$PY" bench/images.py verify 2>&1)
eq "$?" "0" "the tracked task-images.json must verify: $out"
grep -q "digest-pinned" <<< "$out" || fail "verify must report what it checked: $out"

# ...and a manifest with a tag in it must fail, or the check above proves nothing
bad=$(cd "$ROOT" && "$PY" -c "
import sys
sys.path.insert(0, sys.argv[1])
import images as I, pathlib
I.MANIFEST = pathlib.Path(sys.argv[2])
I.MANIFEST.write_text('{\"suites\": {\"s\": {\"images\": {\"t\": \"ghcr.io/o/r:latest\"}}}}')
sys.exit(I.cmd_verify(None))
" "$BENCH" "$SANDBOX/bad.json" 2>&1; echo "rc=$?")
grep -q "rc=1" <<< "$bad" || fail "verify must fail on a tagged image: $bad"
grep -q "NOT PINNED" <<< "$bad" || fail "verify must name the offending entry: $bad"

# ---------------------------------------------- suite.py still tells the truth
# The four container suites stay BLOCKED until a harness adapter exists. Shipping the sandbox is not shipping the
# suites, and promoting them here before they can run would be the same defect in the other direction.
out=$(cd "$ROOT" && "$PY" bench/suite.py --list 2>&1)
for s in terminal-bench-2.1 deepswe-1.1 nl2repo agents-last-exam; do
  grep -qE "^  $s +.*" <<< "$(sed -n '/blocked on this cluster/,$p' <<< "$out")" ||
    fail "$s must still be listed as blocked until its adapter exists: $out"
done

finish
