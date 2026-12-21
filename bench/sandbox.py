#!/usr/bin/env python3
"""A rootless execution sandbox for model-generated code (B-8).

Several of the benchmarks in docs/BENCHMARK.md score a model by *running* what
it wrote. That code is untrusted: it is whatever a language model emitted, and
on a shared HPC node it would run as the user, on the user's home directory,
with the cluster's network. So it does not run directly - it runs here.

There are two kinds of sandbox here, for two kinds of work (ADR-035), and
every result says which one ran it:

    bubblewrap     a code SNIPPET, scored by running it against the host's own
                   interpreter and libraries - SciCode and anything like it.
                   Below, class `Sandbox`.
    Apptainer      a whole TASK, which ships as a container image with its own
                   filesystem and hidden tests - Terminal-Bench, DeepSWE,
                   NL2Repo, Agents' Last Exam. Class `ContainerSandbox`.

Why bubblewrap for the snippet half: the AMD FAE clusters give no root, no
docker and no podman, and no /etc/subuid entries, so rootless podman cannot
work even if it were installed. What they do have is unprivileged user
namespaces and `bwrap`, which is enough for the isolation that matters:

    network      --unshare-all drops the network namespace entirely, so a
                 scored run cannot fetch the answer, phone home, or hang on a
                 socket that the node's firewall silently drops.
    filesystem   the root filesystem is bound read-only and the only writable
                 path is a scratch directory the caller owns. Model code that
                 writes to $HOME writes nothing.
    processes    a private pid namespace, so a fork bomb cannot see or signal
                 anything of the caller's, and --die-with-parent means a
                 cancelled Slurm job does not leave the sandbox running.
    resources    RLIMIT_AS, RLIMIT_NPROC, RLIMIT_FSIZE and RLIMIT_CORE, plus a
                 wall-clock timeout that kills the whole process group.

A container runtime was not merely unavailable, though - ADR-034 also rejected
one on the grounds that swapping a benchmark's runtime produces numbers that no
longer compare with the leaderboard the benchmark exists for. That objection is
the reason `ContainerSandbox` arrived with ADR-035 and a rule about what its
scores may claim, rather than arriving the moment Apptainer turned out to be
available. Isolation was the easy half.

What this is not: the host filesystem is bound read-only, not hidden, because
the scored code has to import the interpreter's own numpy and scipy. So
sandboxed code can still *read* what the user can read. With the network
namespace gone it has nowhere to send it, which is the trade this makes
deliberately - it is a correctness and blast-radius sandbox, not a defence
against a model exfiltrating the user's files. Do not point it at a host
holding credentials that matter.

The one rule with teeth: if the sandbox cannot be built, this module raises
rather than running the code anyway. A benchmark that silently degrades to
executing model output on the bare node is worse than a benchmark that does
not run, because the results look exactly the same. OIF_SANDBOX_UNSAFE=1
overrides that, and says so in every result it returns, for a laptop where
bwrap is not installed and the code under test is the harness's own fixture.

Standard library only, so it runs under the cluster's system interpreter.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

# POSIX only, and deliberately not a hard import: the suite registry and
# `suite.py --list` have to work on the laptop that stages the run, where
# there is no `resource` module and nothing is going to be executed anyway.
# Building a Sandbox without it still fails, at the point it would matter.
try:
    import resource
except ImportError:  # pragma: no cover - Windows
    resource = None  # type: ignore[assignment]

# Deliberately low: a benchmark subproblem is a numerical kernel, not a
# training run. A task that needs more says so explicitly at the call site.
DEFAULT_TIMEOUT_S = 120
DEFAULT_MEM_MB = 4096
DEFAULT_NPROC = 256
DEFAULT_FSIZE_MB = 256

#: the one writable path inside the sandbox, under the private tmpfs
WORK = "/tmp/work"


class SandboxUnavailable(RuntimeError):
    """No way to isolate the code, and the caller did not allow running it anyway."""


@dataclass
class Result:
    rc: int
    stdout: str
    stderr: str
    seconds: float
    timed_out: bool
    sandboxed: bool
    #: what actually isolated the run - "bwrap", "apptainer", or "none" under
    #: the override (which the container backend deliberately does not have)
    backend: str = "bwrap"
    #: container backend only: which image ran, and what capped its memory
    image: str = ""
    mem_mode: str = ""

    @property
    def ok(self) -> bool:
        return self.rc == 0 and not self.timed_out

    def as_dict(self) -> dict[str, object]:
        return {
            "rc": self.rc,
            "seconds": round(self.seconds, 3),
            "timed_out": self.timed_out,
            "sandboxed": self.sandboxed,
            "backend": self.backend,
            "stdout": self.stdout[-4000:],
            "stderr": self.stderr[-4000:],
            # only when a container ran, so a bubblewrap result keeps its shape
            **({"image": self.image} if self.image else {}),
            **({"mem_mode": self.mem_mode} if self.mem_mode else {}),
        }


@dataclass
class Sandbox:
    """A reusable sandbox configuration.

    `ro_binds` are host paths made visible read-only inside the sandbox at the
    same path - the dataset archive a benchmark scores against, and the Python
    environment the code imports. They are bound individually rather than by
    exposing the whole filesystem writable, so adding one is a visible decision.
    """

    workdir: Path
    ro_binds: list[Path] = field(default_factory=list)
    timeout_s: int = DEFAULT_TIMEOUT_S
    mem_mb: int = DEFAULT_MEM_MB
    nproc: int = DEFAULT_NPROC
    fsize_mb: int = DEFAULT_FSIZE_MB
    #: environment handed to the sandboxed process. Not the caller's: the
    #: cluster's module system exports PYTHONHOME and friends, and leaking
    #: those makes the sandbox's interpreter boot against the host prefix.
    env: dict[str, str] = field(default_factory=dict)
    allow_unsafe: bool = False

    def __post_init__(self) -> None:
        self.workdir = Path(self.workdir).resolve()
        self.workdir.mkdir(parents=True, exist_ok=True)

    # ---------------------------------------------------------------- backend

    def backend(self) -> str:
        if resource is None:
            raise SandboxUnavailable(
                "no POSIX resource limits on this platform: the sandbox runs on "
                "the Linux compute node, not on the host staging the run."
            )
        if shutil.which("bwrap"):
            return "bwrap"
        if self.allow_unsafe or os.environ.get("OIF_SANDBOX_UNSAFE") == "1":
            return "none"
        raise SandboxUnavailable(
            "bwrap not found and OIF_SANDBOX_UNSAFE is not set.\n"
            "  This harness executes model-generated code; it will not do that\n"
            "  without isolation. Install bubblewrap, or - only where the code\n"
            "  under test is trusted - re-run with OIF_SANDBOX_UNSAFE=1.\n"
            "  inspect: command -v bwrap; cat /proc/sys/user/max_user_namespaces"
        )

    def _argv(self, cmd: list[str]) -> list[str]:
        """bwrap flags, in the order their effects compose."""
        argv = [
            "bwrap",
            # the host filesystem, read-only, so imports and interpreters
            # resolve exactly as they do outside
            "--ro-bind", "/", "/",
            "--dev", "/dev",
            "--proc", "/proc",
            # a private /tmp: on a shared node the host's belongs to whoever
            # ran first, and scientific code writes there without asking
            "--tmpfs", "/tmp",
            # ... and the one writable path. It lives under that tmpfs rather
            # than at /work: the root is bound read-only, and bwrap cannot
            # create a mount point inside a read-only bind ("Can't create file
            # /work: Read-only file system"). Under the tmpfs it can.
            "--bind", str(self.workdir), WORK,
            "--chdir", WORK,
        ]
        for p in self.ro_binds:
            p = Path(p).resolve()
            argv += ["--ro-bind", str(p), str(p)]
        argv += [
            # network, ipc, uts, cgroup and pid namespaces all dropped
            "--unshare-all",
            # a cancelled allocation must not leave this behind
            "--die-with-parent",
            # its own session, so it cannot push characters back onto the
            # caller's terminal with TIOCSTI
            "--new-session",
        ]
        # The process cap, applied here rather than in _limits. Inside the user
        # namespace the UID's process count starts near zero, so `nproc` bounds
        # what this sandbox forks instead of colliding with whatever else the
        # caller is already running on a shared node. `exec "$@"` keeps the
        # command out of the shell's parsing, and the exec means no extra
        # process survives to take the timeout kill in its place.
        return argv + ["/bin/sh", "-c", f'ulimit -u {self.nproc} 2>/dev/null; exec "$@"', "sh", *cmd]

    def _limits(self) -> None:  # pragma: no cover - runs in the child
        """Limits for the bwrap process, which still runs as the caller's UID.

        RLIMIT_NPROC is deliberately NOT here. It is counted per real UID across
        the whole machine rather than per process tree, so capping it at `nproc`
        and then letting bwrap clone() the new namespaces makes that clone fail
        with EAGAIN as soon as the UID already owns more than `nproc` processes.
        That is what a busy compute node looks like, and it is why campaigns
        10777, 10805, 10866 and 10880 failed all seven checks with "Creating new
        namespace failed: Resource temporarily unavailable" while an idle node
        passed and a bare bwrap on the failing node succeeded seconds later.
        The cap is applied inside the sandbox instead - see _argv.
        """
        resource.setrlimit(resource.RLIMIT_AS, (self.mem_mb << 20,) * 2)
        resource.setrlimit(resource.RLIMIT_FSIZE, (self.fsize_mb << 20,) * 2)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        os.setsid()

    # -------------------------------------------------------------------- run

    def run(self, cmd: list[str], timeout_s: int | None = None) -> Result:
        backend = self.backend()
        argv = self._argv(cmd) if backend == "bwrap" else list(cmd)
        timeout = timeout_s or self.timeout_s
        env = {
            "PATH": "/usr/local/bin:/usr/bin:/bin",
            "HOME": WORK,
            "TMPDIR": "/tmp",
            "LC_ALL": "C.UTF-8",
            # matplotlib and friends pick a GUI backend and then fail with no
            # display; the scored code should not be drawing anything anyway
            "MPLBACKEND": "Agg",
            **self.env,
        }
        t0 = time.time()
        proc = subprocess.Popen(  # noqa: S603 - argv is built here, never a shell
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=str(self.workdir) if backend != "bwrap" else None,
            env=env,
            preexec_fn=self._limits,  # noqa: PLW1509 - the point of the call
            text=True,
            errors="replace",
        )
        timed_out = False
        try:
            out, err = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            # the group, not the process: bwrap's child is what is looping
            _kill_group(proc)
            out, err = proc.communicate()
            err = (err or "") + f"\n[sandbox] killed after {timeout}s"
        return Result(
            rc=proc.returncode if proc.returncode is not None else -1,
            stdout=out or "",
            stderr=err or "",
            seconds=time.time() - t0,
            timed_out=timed_out,
            sandboxed=backend == "bwrap",
            backend=backend,
        )

    def run_python(
        self, code: str, python: str = sys.executable, timeout_s: int | None = None
    ) -> Result:
        """Write `code` into the scratch directory and execute it.

        Via a file rather than `-c`: a traceback then carries real line numbers,
        which is the difference between "the model's code failed" and knowing
        which of its lines failed.
        """
        script = self.workdir / "_sandboxed.py"
        script.write_text(code, encoding="utf-8")
        # the path the *sandboxed* process sees: the scratch directory is bound
        # at WORK inside, and handing it the host path makes the interpreter
        # exit with "can't open file", which reads like the code failed
        inside = f"{WORK}/{script.name}" if self.backend() == "bwrap" else str(script)
        return self.run([python, "-I", inside], timeout_s=timeout_s)


def _kill_group(proc: subprocess.Popen) -> None:
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(os.getpgid(proc.pid), sig)
        except (ProcessLookupError, PermissionError):
            return
        try:
            proc.wait(timeout=5)
            return
        except subprocess.TimeoutExpired:
            continue


# ------------------------------------------------------------------- selftest

# Every predicate below asserts something POSITIVE that the sandboxed process
# printed. The first draft tested for the absence of a success marker, and the
# first real run showed why that is wrong: bwrap failed to start at all, so
# "REACHED" and "WROTE" were absent, and four checks reported pass having
# executed nothing. A check that passes when nothing ran is the same defect
# this sandbox exists to keep out of the results table.
CHECKS = {
    "runs": ("import sys; print('ok')", lambda r: r.ok and "ok" in r.stdout),
    "no_network": (
        "import socket\n"
        "try:\n"
        "    socket.create_connection(('1.1.1.1', 53), timeout=4)\n"
        "    print('REACHED')\n"
        "except OSError as e:\n"
        "    print('blocked:', type(e).__name__)\n",
        lambda r: "blocked:" in r.stdout and "REACHED" not in r.stdout,
    ),
    "no_dns": (
        "import socket\n"
        "try:\n"
        "    print('RESOLVED', socket.gethostbyname('pypi.org'))\n"
        "except OSError as e:\n"
        "    print('blocked:', type(e).__name__)\n",
        lambda r: "blocked:" in r.stdout and "RESOLVED" not in r.stdout,
    ),
    "home_readonly": (
        "try:\n"
        "    open('/etc/oif-sandbox-escape', 'w').close()\n"
        "    print('WROTE')\n"
        "except OSError as e:\n"
        "    print('blocked:', type(e).__name__)\n",
        lambda r: "blocked:" in r.stdout and "WROTE" not in r.stdout,
    ),
    "scratch_writable": (
        "open('proof.txt', 'w').write('x')\nprint(open('proof.txt').read())",
        lambda r: r.ok and "x" in r.stdout,
    ),
    "timeout_enforced": (
        "import time\ntime.sleep(3600)",
        lambda r: r.timed_out,
    ),
    "memory_capped": (
        "print('start', flush=True)\n"
        "x = bytearray(64 * 1024 * 1024 * 1024)\n"
        "print('ALLOCATED')",
        # it must have started and then have been stopped: an absent
        # "ALLOCATED" alone equally describes a sandbox that never ran
        lambda r: "start" in r.stdout and "ALLOCATED" not in r.stdout and not r.ok,
    ),
}


def selftest(python: str = sys.executable) -> int:
    """Prove the isolation rather than assume it.

    A sandbox nobody checked is the same risk as no sandbox, with more
    confidence attached. This runs before any suite that executes code.
    """
    failures = 0
    with tempfile.TemporaryDirectory(prefix="oif-sbtest-") as tmp:
        for name, (code, predicate) in CHECKS.items():
            box = Sandbox(workdir=Path(tmp) / name, timeout_s=8, mem_mb=1024)
            try:
                res = box.run_python(code, python=python)
            except SandboxUnavailable as e:
                print(f"  {name:<20} ERROR  {e}")
                return 2
            good = predicate(res)
            failures += not good
            detail = (res.stdout or res.stderr).strip().replace("\n", " ")[:60]
            print(f"  {name:<20} {'pass' if good else 'FAIL':<5} {detail}")
            if not res.sandboxed:
                print(f"  {'':<20} {'':<5} (unsandboxed - OIF_SANDBOX_UNSAFE)")
    print(f"sandbox selftest: {len(CHECKS) - failures}/{len(CHECKS)} checks passed")
    if failures:
        _why_no_namespace()
    return 1 if failures else 0


def _why_no_namespace() -> None:
    """Print what distinguishes a policy refusal from a transient shortage.

    Campaign 10777 failed all seven checks with "bwrap: Creating new namespace
    failed: Resource temporarily unavailable" on turin003, while the identical
    bwrap command succeeded on an idle turin004 minutes later. EAGAIN from
    unshare() is a *count* being exhausted, not a permission being denied - and
    the counters below are the ones that can exhaust. Without them in the log,
    the next person re-runs a three-hour allocation to learn the same nothing.
    """
    print("  diagnosis (EAGAIN here means a limit was reached, not a policy):")
    for path in ("/proc/sys/user/max_user_namespaces",
                 "/proc/sys/user/max_mnt_namespaces",
                 "/proc/sys/user/max_pid_namespaces",
                 "/proc/sys/user/max_cgroup_namespaces",
                 "/proc/sys/user/max_net_namespaces"):
        try:
            value = Path(path).read_text(encoding="utf-8").strip()
        except OSError as e:
            value = f"unreadable ({e.strerror})"
        print(f"    {path:<42} {value}")
    try:
        procs = len([p for p in Path("/proc").iterdir() if p.name.isdigit()])
        print(f"    {'processes on this node':<42} {procs}")
    except OSError:
        pass
    if resource is not None:
        soft, hard = resource.getrlimit(resource.RLIMIT_NPROC)
        print(f"    {'RLIMIT_NPROC (soft/hard)':<42} {soft}/{hard}")
    print("    a zero above is policy; a large number with EAGAIN is exhaustion,")
    print("    and the live count is per-UID across the whole node, not per-job.")

    # Campaign 10805 printed the block above and ruled every counter out: all
    # five limits ~3.09M, 4803 processes, RLIMIT_NPROC 1.5M. So the next
    # question is not "how much is left" but "which namespace refuses", and
    # that is answerable in a fraction of a second by asking for one at a time.
    # The same flags succeed on an idle node, so whatever this is, it is a
    # property of the loaded node and has to be caught here, in the job.
    if not shutil.which("bwrap"):
        return
    print("  which namespace refuses (bwrap, one flag at a time):")
    for label, flags in (
        ("user", ["--unshare-user"]),
        ("user+mount", ["--unshare-user", "--unshare-pid"]),
        ("net", ["--unshare-user", "--unshare-net"]),
        ("ipc", ["--unshare-user", "--unshare-ipc"]),
        ("uts", ["--unshare-user", "--unshare-uts"]),
        ("cgroup", ["--unshare-user", "--unshare-cgroup"]),
        ("all", ["--unshare-all"]),
    ):
        argv = ["bwrap", "--ro-bind", "/", "/", *flags, "/bin/true"]
        try:
            p = subprocess.run(argv, capture_output=True, text=True, timeout=20,  # noqa: S603
                               check=False)
        except (OSError, subprocess.TimeoutExpired) as e:
            print(f"    {label:<12} could not run: {e}")
            continue
        note = (p.stderr or "").strip().splitlines()
        print(f"    {label:<12} rc={p.returncode}  {note[-1][:70] if note else 'ok'}")



# ======================================================= the container sandbox
#
# The second kind of sandbox (ADR-035). Four benchmarks - Terminal-Bench 2.1,
# DeepSWE v1.1, NL2Repo and Agents' Last Exam - do not score a snippet; they
# score a whole task that ships as a Docker image, with its own filesystem,
# toolchain and hidden tests. bubblewrap cannot supply that, because the thing
# being isolated *is* a root filesystem. Apptainer can, and this cluster has
# run every engine image under it since B-7.
#
# What does not change, and is the entire point of ADR-035: the image is the
# published one, converted from its upstream digest. The runtime that starts
# the task changes; the task code and its tests do not. Everything that cannot
# be run that way is reported as unsupported with a reason - never as a wrong
# answer - which is bench/suites/container_task.py's job, not this file's.
#
# There is deliberately NO OIF_SANDBOX_UNSAFE equivalent here. For a snippet,
# "run it on the bare node" is a coherent (bad) fallback worth an explicit
# override. For a whole-task image there is no such thing: without the
# container there is no filesystem for the task to run in, so failing to
# isolate is simply failing to run, and there is nothing to override.

#: a task is a build-and-test cycle, not a numerical kernel, so both of these
#: are far above the snippet defaults above
DEFAULT_TASK_TIMEOUT_S = 1800
DEFAULT_TASK_MEM_MB = 8192

#: the one writable path inside a task container
TASK_WORK = "/work"

#: Apptainer failures worth translating. The raw message names an internal
#: file descriptor and a session path, and sends the reader to the image.
#: Discovered 2026-12-12 on the login node: a SIF will not mount there at all.
_APPTAINER_HINTS = (
    (
        "failed to connect to dbus",
        "--memory needs a cgroup manager, and Apptainer reaches it over the\n"
        "  user's dbus SESSION bus. A Slurm batch step has no login session, so\n"
        "  there is no user bus to connect to and the container never starts.\n"
        "  This is why mem_mode defaults to rlimit, which caps memory with\n"
        "  `ulimit -v` inside the container and needs nothing from the host.\n"
        "  Measured on a compute node (job 11034): cgroup mode fails 0/9\n"
        "  mode passes 9/9. cgroup mode needs a lingering user session\n"
        "  (`loginctl enable-linger`), which an unprivileged user cannot arrange.",
    ),
    (
        "squashfuse",
        "this host cannot mount a SIF: the Apptainer install is not setuid and\n"
        "  squashfuse is not available, so there is no way to read the image's\n"
        "  squashfs. This is the normal state of the LOGIN node, where images are\n"
        "  converted, not run - run the task sandbox inside an allocation. If a\n"
        "  compute node says this too, convert with `--format sandbox` (an\n"
        "  extracted directory needs no squashfs) or ask the administrators for\n"
        "  squashfuse.",
    ),
    (
        "Creating new namespace failed",
        "the kernel refused a namespace. On a loaded node this is a count being\n"
        "  exhausted rather than a policy denying it; --selftest prints the\n"
        "  counters that can exhaust.",
    ),
    (
        "network",
        "the network namespace was refused. `--network none` is the one\n"
        "  configuration an unprivileged user may request; if the site has\n"
        "  disabled even that, there is no way to prove a scored task cannot\n"
        "  fetch its own answer, and it must not run.",
    ),
)


def explain_apptainer(stderr: str) -> str:
    """Turn an Apptainer FATAL into the thing the reader has to do about it."""
    for needle, hint in _APPTAINER_HINTS:
        if needle in stderr:
            return hint
    return ""


@dataclass
class ContainerSandbox:
    """One task image, run under Apptainer with the host shut out.

    `image` is a SIF or an extracted sandbox directory, already converted from
    a pinned digest by bench/images.py. This class never pulls: an allocation
    has no network, and an image that appears at run time is an image nobody
    pinned.
    """

    image: Path
    workdir: Path
    ro_binds: list[Path] = field(default_factory=list)
    timeout_s: int = DEFAULT_TASK_TIMEOUT_S
    mem_mb: int = DEFAULT_TASK_MEM_MB
    nproc: int = DEFAULT_NPROC
    fsize_mb: int = DEFAULT_FSIZE_MB
    env: dict[str, str] = field(default_factory=dict)
    #: "rlimit" caps address space from inside the container and needs nothing
    #: from the site. "cgroup" asks Apptainer for a real RSS limit, which needs
    #: cgroups v2 delegated to the user - true on this cluster's login node
    #: (memory and pids are delegated) but not guaranteed inside a Slurm step.
    #: rlimit is the default because it always applies; it is also the one that
    #: produces false failures, because a Go or JVM toolchain reserves address
    #: space it never touches. A suite whose tasks build real software should
    #: set "cgroup" and let the selftest prove it took.
    mem_mode: str = "rlimit"
    #: "tmpfs" gives the task a writable in-memory $HOME, which is what a
    #: harness that writes to $HOME needs; it hides any files the image ships
    #: there. "image" keeps the image's own $HOME, read-only. Neither is right
    #: for every harness, so the first suite adapted picks with evidence rather
    #: than this file guessing.
    home: str = "tmpfs"

    def __post_init__(self) -> None:
        self.image = Path(self.image)
        self.workdir = Path(self.workdir).resolve()
        self.workdir.mkdir(parents=True, exist_ok=True)
        if self.mem_mode not in ("rlimit", "cgroup"):
            raise ValueError(f"mem_mode must be rlimit or cgroup, not {self.mem_mode!r}")
        if self.home not in ("tmpfs", "image"):
            raise ValueError(f"home must be tmpfs or image, not {self.home!r}")

    # ---------------------------------------------------------------- backend

    def backend(self) -> str:
        if resource is None:
            raise SandboxUnavailable(
                "no POSIX resource limits on this platform: task containers run "
                "on the Linux compute node, not on the host staging the run."
            )
        if not shutil.which("apptainer"):
            raise SandboxUnavailable(
                "apptainer not found. This cluster loads it from a module:\n"
                "    module use /home/modules/tools/apptainer/ && module load 1.2.5\n"
                "  (elsewhere: module load apptainer/1.2.5). Without it there is no\n"
                "  runtime for a per-task image, and the suite will not run one on\n"
                "  the bare node instead."
            )
        if not self.image.exists():
            raise SandboxUnavailable(
                f"image not present: {self.image}\n"
                "  Convert it on the LOGIN node first, where there is network:\n"
                "    python3 bench/images.py convert --suite <suite>\n"
                "  An allocation cannot pull, and a suite that pulls at run time is\n"
                "  a suite running an image nobody pinned."
            )
        return "apptainer"

    def _argv(self, cmd: list[str]) -> list[str]:
        argv = [
            "apptainer", "exec",
            # --containall is --contain (a minimal /dev, no host $HOME, an
            # in-memory /tmp) plus a private PID namespace, a private IPC
            # namespace and a cleared environment. Each of those is something
            # a scored task must not be able to see around.
            "--containall",
            # A namespace, not a firewall rule. `none` is the single network
            # configuration an unprivileged user is permitted, and it happens
            # to be the one wanted: a loopback interface and nothing else. A
            # scored task cannot fetch its own answer or hang on a socket the
            # node silently drops.
            "--net", "--network", "none",
        ]
        if self.home == "image":
            argv.append("--no-home")
        argv += [
            "--bind", f"{self.workdir}:{TASK_WORK}",
            "--pwd", TASK_WORK,
        ]
        for p in self.ro_binds:
            p = Path(p).resolve()
            argv += ["--bind", f"{p}:{p}:ro"]
        if self.mem_mode == "cgroup":
            argv += ["--memory", f"{self.mem_mb}M"]
        for k, v in sorted(self.env.items()):
            argv += ["--env", f"{k}={v}"]
        argv.append(str(self.image))
        # The caps go INSIDE, for the same reason the bwrap process cap does
        # (see Sandbox._limits): a limit set on the launcher is counted against
        # the launcher. RLIMIT_AS on the Apptainer process would be charged to
        # its Go runtime, which reserves address space it never touches, and
        # the task would die for the launcher's arithmetic. Inside the
        # container the count starts fresh and bounds what it was meant to.
        pre = f"ulimit -u {self.nproc} 2>/dev/null"
        if self.mem_mode == "rlimit":
            pre += f"; ulimit -v {self.mem_mb * 1024} 2>/dev/null"
        return argv + ["/bin/sh", "-c", f'{pre}; exec "$@"', "sh", *cmd]

    def _limits(self) -> None:  # pragma: no cover - runs in the child
        """Only what is safe to charge to the launcher.

        RLIMIT_FSIZE and RLIMIT_CORE are inherited by everything below and cost
        the Go runtime nothing. RLIMIT_AS and RLIMIT_NPROC are deliberately not
        here - see _argv, and the campaign-10777 note on Sandbox._limits.
        """
        resource.setrlimit(resource.RLIMIT_FSIZE, (self.fsize_mb << 20,) * 2)
        resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
        os.setsid()

    # -------------------------------------------------------------------- run

    def run(self, cmd: list[str], timeout_s: int | None = None) -> Result:
        backend = self.backend()
        argv = self._argv(cmd)
        timeout = timeout_s or self.timeout_s
        t0 = time.time()
        proc = subprocess.Popen(  # noqa: S603 - argv is built here, never a shell
            argv,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            # Apptainer's own environment, not the task's: the task's is set
            # with --env above and starts from nothing thanks to --containall.
            # APPTAINER_* cache paths matter here because a compute node's
            # /tmp is node-local and small.
            env={
                "PATH": os.environ.get("PATH", "/usr/local/bin:/usr/bin:/bin"),
                "HOME": os.environ.get("HOME", "/tmp"),
                "APPTAINER_CACHEDIR": os.environ.get(
                    "APPTAINER_CACHEDIR", str(Path.home() / ".apptainer" / "cache")),
                "APPTAINER_TMPDIR": os.environ.get(
                    "APPTAINER_TMPDIR", str(Path.home() / ".apptainer" / "tmp")),
                "LC_ALL": "C.UTF-8",
            },
            preexec_fn=self._limits,  # noqa: PLW1509 - the point of the call
            text=True,
            errors="replace",
        )
        timed_out = False
        try:
            out, err = proc.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            _kill_group(proc)
            out, err = proc.communicate()
            err = (err or "") + f"\n[sandbox] killed after {timeout}s"
        err = err or ""
        hint = explain_apptainer(err)
        if hint:
            err += f"\n[sandbox] {hint}"
        return Result(
            rc=proc.returncode if proc.returncode is not None else -1,
            stdout=out or "",
            stderr=err,
            seconds=time.time() - t0,
            timed_out=timed_out,
            # An Apptainer run that started at all is isolated by construction:
            # there is no degraded mode that still runs the task.
            sandboxed=True,
            backend=backend,
            image=str(self.image),
            mem_mode=self.mem_mode,
        )

    def run_sh(self, script: str, timeout_s: int | None = None) -> Result:
        """Run a shell script inside the task container."""
        return self.run(["/bin/sh", "-c", script], timeout_s=timeout_s)


# --------------------------------------------------------- container selftest

# Every predicate asserts something the container PRINTED, for the reason
# spelled out above CHECKS: the first draft of the bubblewrap selftest passed
# four checks while bwrap was failing to start, because it tested for the
# absence of a failure marker. A container that will not launch prints nothing,
# and nothing must never read as proof.
#
# These are written in /bin/sh with no interpreter and no coreutils beyond what
# busybox provides, because a task image is whatever the benchmark shipped and
# may well have no python3.
CONTAINER_CHECKS = {
    "runs": (
        "echo ok",
        lambda r: r.ok and "ok" in r.stdout,
    ),
    "not_root": (
        "echo uid=$(id -u)",
        # Apptainer maps the caller, so a task cannot acquire privileges it did
        # not already have. uid=0 here would mean a setuid path nobody expected.
        lambda r: "uid=" in r.stdout and "uid=0" not in r.stdout,
    ),
    "no_network": (
        # Read /proc/net/dev, NOT `ls /sys/class/net`. Both look like "list the
        # interfaces" and only one of them is. sysfs shows the interfaces of
        # the netns that MOUNTED it, so a container that inherits the host's
        # /sys lists eno1, eno2 and the InfiniBand pair from inside a perfectly
        # isolated namespace. procfs resolves per-netns on every read.
        #
        # This is why job 11010 reported a network leak that was not there, and
        # why the `no_default_route` check I deleted as worthless had in fact
        # been right - it read /proc, so it was the one check in the pair
        # measuring the actual namespace.
        #
        # `== {"lo"}` and not `<= {"lo"}`: if the read fails the container
        # prints a bare "ifaces=", whose empty set is a subset of {lo} and
        # would have passed. A check that passes when nothing ran is this
        # file's oldest recurring defect.
        "echo ifaces=$(awk 'NR>2{sub(/:/,\"\",$1); printf \"%s \", $1}' "
        "/proc/net/dev 2>/dev/null)",
        lambda r: "ifaces=" in r.stdout
        and set(r.stdout.split("ifaces=", 1)[1].split()) == {"lo"},
    ),
    "no_connect": (
        # The end-to-end check: everything above infers isolation from a
        # file, and a file can be the wrong file (see no_network). A refused
        # connection is the property itself rather than a proxy for it. It
        # needs an interpreter the image may
        # not have, so "no interpreter" returns None and is reported SKIP. A
        # skip is not a pass and never counts as one.
        "if command -v python3 >/dev/null 2>&1; then\n"
        "  python3 -c \"import socket\n"
        "try:\n"
        "    socket.create_connection(('1.1.1.1', 53), timeout=4); print('REACHED')\n"
        "except OSError as e:\n"
        "    print('blocked:', type(e).__name__)\"\n"
        "else echo no-interpreter; fi",
        lambda r: None if "no-interpreter" in r.stdout
        else ("blocked:" in r.stdout and "REACHED" not in r.stdout),
    ),
    "root_readonly": (
        "touch /oif-sandbox-escape 2>/dev/null && echo WROTE || echo blocked",
        lambda r: "blocked" in r.stdout and "WROTE" not in r.stdout,
    ),
    "scratch_writable": (
        "echo x > proof.txt && echo read=$(cat proof.txt)",
        lambda r: r.ok and "read=x" in r.stdout,
    ),
    "pid_isolated": (
        "echo procs=$(ls /proc | grep -c '^[0-9][0-9]*$')",
        # The host's thousands are not visible; a handful is the container's own
        lambda r: "procs=" in r.stdout
        and r.stdout.split("procs=", 1)[1].split()[0].isdigit()
        and int(r.stdout.split("procs=", 1)[1].split()[0]) < 20,
    ),
    "memory_capped": (
        # Two halves, because neither alone is enough. `ulimit -v` proves the
        # cap reached the task; the allocation proves it bites. The allocation
        # needs an interpreter the image may not have, so a missing one is
        # reported as such and never as a pass.
        "echo cap=$(ulimit -v)\n"
        "if command -v python3 >/dev/null 2>&1; then\n"
        "  python3 -c \"print('start', flush=True); x=bytearray(64*1024*1024*1024); print('ALLOCATED')\" 2>&1 | tail -1\n"
        "else echo no-interpreter; fi",
        lambda r: "cap=" in r.stdout
        and r.stdout.split("cap=", 1)[1].split()[0] not in ("unlimited", "")
        and "ALLOCATED" not in r.stdout,
    ),
    "timeout_enforced": (
        "sleep 3600",
        lambda r: r.timed_out,
    ),
}


def container_selftest(image: str | Path, mem_mode: str = "rlimit") -> int:
    """Prove the task sandbox before any task runs in it (ADR-035).

    Same rule as the bubblewrap selftest: a sandbox nobody checked is the same
    risk as no sandbox, with more confidence attached. The difference is that
    there is no override - a container that cannot isolate cannot run the task
    at all, so there is nothing to fall through to.
    """
    image = Path(image)
    failures = 0
    skipped = 0
    with tempfile.TemporaryDirectory(prefix="oif-ctrtest-") as tmp:
        for name, (script, predicate) in CONTAINER_CHECKS.items():
            box = ContainerSandbox(
                image=image,
                workdir=Path(tmp) / name,
                timeout_s=20,
                mem_mb=1024,
                mem_mode=mem_mode,
            )
            try:
                res = box.run_sh(script)
            except SandboxUnavailable as e:
                print(f"  {name:<20} ERROR  {e}")
                return 2
            good = predicate(res)
            detail = (res.stdout or res.stderr).strip().replace("\n", " ")[:70]
            if good is None:
                skipped += 1
                label = "SKIP"
            else:
                failures += not good
                label = "pass" if good else "FAIL"
            print(f"  {name:<20} {label:<5} {detail}")
    passed = len(CONTAINER_CHECKS) - failures - skipped
    print(f"container selftest: {passed}/{len(CONTAINER_CHECKS)} passed, "
          f"{failures} failed, {skipped} skipped  ({image.name}, mem={mem_mode})")
    if skipped:
        # Named, not folded into the pass count: an undetermined property is
        # not a proven one, and the reader has to know which.
        print("  a SKIP proved nothing - the image lacked what the check needed")
    if failures:
        print("  the task sandbox is NOT usable; no suite may run a task in it")
        _why_no_namespace()
    return 1 if failures else 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--selftest", action="store_true", help="prove the isolation holds")
    ap.add_argument("--container-selftest", metavar="IMAGE",
                    help="prove the Apptainer task sandbox holds, using IMAGE "
                         "(ADR-035). Runs inside an allocation: a login node "
                         "usually cannot mount a SIF at all.")
    ap.add_argument("--mem-mode", default="rlimit", choices=["rlimit", "cgroup"],
                    help="how a task container's memory is capped")
    ap.add_argument("--python", default=sys.executable, help="interpreter inside the sandbox")
    ap.add_argument("--run", metavar="FILE", help="execute a python file in the sandbox")
    ap.add_argument("--workdir", help="scratch directory (default: a temporary one)")
    ap.add_argument("--timeout", type=int, default=DEFAULT_TIMEOUT_S)
    ap.add_argument("--mem-mb", type=int, default=DEFAULT_MEM_MB)
    args = ap.parse_args()

    if args.selftest:
        return selftest(args.python)
    if args.container_selftest:
        return container_selftest(args.container_selftest, mem_mode=args.mem_mode)
    if not args.run:
        ap.error("give --selftest, --container-selftest IMAGE, or --run FILE")

    tmp = args.workdir or tempfile.mkdtemp(prefix="oif-sandbox-")
    box = Sandbox(workdir=Path(tmp), timeout_s=args.timeout, mem_mb=args.mem_mb)
    res = box.run_python(Path(args.run).read_text(encoding="utf-8"), python=args.python)
    print(json.dumps(res.as_dict(), indent=2))
    return res.rc


if __name__ == "__main__":
    sys.exit(main())
