# 20 - Sandboxed benchmark suites (B-8)

The benchmarks that lm-eval does not ship, run through the same served endpoint as the
performance numbers: **IFBench**, **SciCode** and **AA-LCR v1.1**. SciCode scores a model by
executing the code it wrote, so this step also brings up the execution sandbox.

Written from a real bring-up on an AMD FAE MI350P cluster (Slurm, rootless, no Docker) on
2026-12-09. See [18-oif-bench.md](18-oif-bench.md) for the performance half and
[ADR-034](../DECISIONS.md) for why the sandbox is bubblewrap and not a container runtime.

---

## What you can and cannot run

`python3 bench/suite.py --list` prints this, with reasons:

| Benchmark | State |
|---|---|
| IFBench | runs — `ifbench` package, 83 verifiers, no sandbox needed |
| SciCode | runs — **sandboxed**; 65 problems / 291 subproblems in the test split |
| AA-LCR v1.1 | runs — needs a judge; self-judged by default and labelled not comparable |
| Terminal-Bench 2.1 | **blocked** — one Docker image per task (Harbor harness) |
| DeepSWE v1.1 | **blocked** — per-instance Docker images with hidden tests |
| NL2Repo | **blocked** — whole-repository generation scored in a container |
| Agents' Last Exam | **blocked** — 78 of 122 tasks are Docker |
| AutomationBench | **blocked** — drives live third-party SaaS APIs |

The four Docker ones are blocked by the cluster, not by this repo:

```console
$ for c in podman docker; do printf '%-8s %s\n' "$c" "$(command -v $c || echo -)"; done
podman   -
docker   -
$ grep "^$(whoami):" /etc/subuid /etc/subgid
(no output)
```

No `subuid`/`subgid` ranges means **rootless Podman cannot work even if it were installed**.
Unblocking them is an administrator request to AMD, not a change here.

---

## 1. Check the node can sandbox at all

```console
$ command -v bwrap && cat /proc/sys/user/max_user_namespaces
/usr/bin/bwrap
1543365
```

`bwrap` plus unprivileged user namespaces is all that is required. If `bwrap` is absent the
harness **refuses to run** rather than executing model output unsandboxed.

## 2. Fetch the datasets — on the login node

The compute node has no network, and the sandbox drops the network namespace by design, so
every byte must be on shared storage before the job starts.

```console
$ module load python/3.12.13.rocm
$ python3 bench/fetch_data.py ~/oifbench/benchdata
  scicode  problems_all.jsonl       FAIL  HTTP 404
  scicode  problems_test.jsonl      ok  0.9 MB  sha256:38797fef78f43472
  scicode  test_data.h5             ok  1049.3 MB  sha256:48b0272a88b17dbd
  aalcr    AA-LCR_Dataset.csv       ok  0.1 MB  sha256:aea5198982436fa7
  aalcr    AA-LCR_extracted-text.zip ok  4.0 MB  sha256:5e839249826f6b9b

4 assets in /home/mabrahma/oifbench/benchdata; 0 failed
```

The `problems_all.jsonl` 404 is expected — upstream publishes per split, and the fetcher falls
back to `problems_test.jsonl`. `test_data.h5` comes from a pinned Hugging Face mirror because
upstream distributes it through a Google Drive folder that is not scriptable and rate-limits.
Every source is pinned in `versions.env`.

## 3. Prove the sandbox

Do this before generating anything. A SciCode run is hours of inference; finding out at scoring
time that nothing could be executed wastes all of it.

```console
$ python3 bench/sandbox.py --selftest --python "$(command -v python3)"
  runs                 pass  ok
  no_network           pass  blocked: OSError
  no_dns               pass  blocked: gaierror
  home_readonly        pass  blocked: OSError
  scratch_writable     pass  x
  timeout_enforced     pass  [sandbox] killed after 8s
  memory_capped        pass  start
sandbox selftest: 7/7 checks passed
```

Anything less than 7/7 stops the suite. `suite.py` runs this automatically before SciCode.

## 4. Run

Through `oif bench quality`, which starts the server, runs the probes, the lm-eval tasks and
the suites in one allocation:

```console
$ ./oif-amd.sh campaign <hf-repo> quick quality-suite
```

Or one suite directly against an already-served endpoint:

```console
$ python3 bench/suite.py http://127.0.0.1:8000/v1 <model> ./out ifbench \
    --data-dir ~/oifbench/benchdata --limit 20
```

Profiles: `quality-suite` (all three), or `quality-full` which adds IFBench to the lm-eval
tasks. Use `--limit` while bringing SciCode up — 291 subproblems is 291 separate generations,
each with the previous ones in context.

---

## Host changes

| What | Where | Reversal |
|---|---|---|
| datasets, ~1.05 GB | `$BENCH_QUALITY_DATA` (default `~/oifbench/benchdata`) | `rm -rf` the directory |
| suite venv | `$BENCH_OUT/suite-venv` | removed with the run directory |
| sandbox scratch | `$BENCH_OUT/<suite>/work/` | removed with the run directory |

Nothing is installed system-wide and nothing needs root.

---

## Troubleshooting

**`bwrap: Can't create file /work: Read-only file system`**
The scratch mount point must live under the private tmpfs (`/tmp/work`), not at `/` — bwrap
cannot create a mount point inside a read-only bind. Fixed in `sandbox.py`; if you see it
again, something changed the bind order.

**`can't open file '/home/.../\_sandboxed.py'`**
The script was handed its *host* path. Inside the sandbox it lives at `/tmp/work/`. This reads
like the model's code failed, which is why `run_python` translates the path.

**Every SciCode step fails with `ModuleNotFoundError: No module named 'scicode'`**
96 of the test cases import `cmp_tuple_or_list` or `are_dicts_close` from
`scicode.compare.cmp`. Those are vendored verbatim into each test script and registered in
`sys.modules`; the package itself is not installed. If the import fails, `CMP_MODULE` is not
being concatenated into the script.

**The selftest reports passes but nothing ran**
It cannot any more, and this is worth knowing about. The first version tested for the *absence*
of a success marker, so when bwrap failed to start, four checks passed having executed nothing.
Every predicate now asserts something the sandboxed process printed.

**`ModuleNotFoundError: ... ['tenacity'] ... pip install lm-eval[api]`**
The lm-eval venv was built without the `[api]` extra. Campaign 10753 lost all three scored
tasks to this after a full server start-up.

---

## Validation

Two checks establish that the harness measures what it claims:

**The sandbox selftest** — 7/7 on an MI350P node (above).

**SciCode's own gold solutions** — the dev split carries `ground_truth_code` (the test split
holds it back to limit contamination), so upstream's answers can be scored through this harness
and must pass:

```
GOLD: 48 pass, 2 fail  (96%)
   78.3: ValueError: operands could not be broadcast together with shapes (10001,2) (2,2)
   70.8: AssertionError
```

Both failures are upstream disagreements between the gold code and the stored reference
outputs: 78.3 fails all three of its test cases on a shape mismatch, 70.8 one assertion of
four. Running either step *without* its predecessors fails with `NameError` instead, which is
what confirms the cumulative context assembly is working.

**Treat 48/50 as the gold baseline.** A future run scoring gold lower has a harness regression;
one scoring higher has had its data change underneath it.

---

## Honesty notes that travel with the numbers

- **IFEval is not IFBench.** Both can appear in one report; each is labelled as itself.
- **AA-LCR self-judged is not an AA-LCR score.** Artificial Analysis publish numbers judged by
  GPT-5.6 Luna (medium). Without `BENCH_JUDGE_URL` the model grades its own answers, and the
  result carries `judge_mode: self` and a note in the report. It is a regression signal between
  precisions, nothing more.
- **A missing dataset is never a zero.** A suite that cannot run records `rc=1`, empty scores
  and the reason; the report prints the note instead of a score.

---

## The second sandbox: whole-task images under Apptainer (ADR-035)

> **Status: isolation proven on a node; no suite wired up yet.** `sandbox-test` returned
> **9/9, 0 skipped** on a compute node (job 11034) — including `no_connect`, which proves the
> block by attempting a real outbound connection rather than inferring it from a file.
> ADR-035's precondition ("the isolation is proved before use") is therefore met. What is
> *not* done: nothing here is wired into a scored suite, no real task image digests are
> resolved, and all four container benchmarks are still listed as blocked by `suite.py --list`.
> Shipping the sandbox is not shipping the suites.
>
> Two results worth carrying into any future debugging here, because both were discovered by
> being wrong first:
>
> - **Use `--mem-mode rlimit` (the default). `cgroup` cannot work on this cluster** and fails
>   0/9, not 8/9: Apptainer reaches its cgroup manager over the user's dbus *session* bus, and
>   a Slurm batch step has no login session to provide one. `explain_apptainer()` translates
>   the resulting FATAL, which otherwise reads as a runc documentation link.
> - **Never check network isolation with `ls /sys/class/net`.** sysfs reports the interfaces of
>   the namespace that *mounted* it, so an isolated container lists the host's NICs. This cost
>   a full debugging cycle on job 11010, where a correct sandbox was reported as leaking. Read
>   `/proc/net/dev`, which resolves per-netns on every read.

SciCode scores a **snippet**, so it runs under bubblewrap against the host's own interpreter.
Terminal-Bench, DeepSWE, NL2Repo and Agents' Last Exam score a **whole task** that ships as a
container image with its own filesystem and hidden tests. bubblewrap cannot host that — the
thing being isolated *is* a root filesystem — so those use `ContainerSandbox`.

### The one thing to understand first

**The login node can build an image but cannot run one.** Apptainer there is not setuid and the
node has no `squashfuse`, so a SIF's squashfs cannot be mounted:

```
FATAL: ... while mounting image /proc/self/fd/5: squashfuse not found
```

That message names an internal file descriptor and reads like a broken image. It is not. It
means *you are on the wrong node*. The split is deliberate and it is why the flow has two
halves: **convert where there is network, execute where there is a GPU.**

If a *compute* node ever reports the same, convert with `--format sandbox` instead — an
extracted directory needs no squashfs and runs anywhere, at the cost of disk and inodes.

### Convert — on the login node, which has network

```bash
# 1. tag -> digest, once per image. Nothing may be scored against a tag.
python3 bench/images.py resolve --suite terminal-bench-2.1 --refs-file tasks.txt

# 2. digest -> SIF. An allocation has no network, so this cannot wait until run time.
python3 bench/images.py convert --suite terminal-bench-2.1 --limit 5

# 3. what is ready, and what still has to be converted
python3 bench/images.py status --suite terminal-bench-2.1

# runs in CI: fails if any manifest entry is not repo@sha256:...
python3 bench/images.py verify
```

The manifest `bench/task-images.json` ships with **empty image lists**. That is honest — it says
the conversion step has not been run — where a plausible-looking digest nobody resolved would not
be. Start with `--limit` and watch the disk: one image per task means the image count is the task
count.

### Prove the sandbox — on a compute node, before anything is scored

```bash
./bench/amd-fae/oif-amd.sh sandbox-test          # queues a 15-minute job
./bench/amd-fae/oif-amd.sh logs <job-id>
```

Nine checks, each asserting something the container **printed**: `runs`, `not_root`,
`no_network`, `no_default_route`, `root_readonly`, `scratch_writable`, `pid_isolated`,
`memory_capped`, `timeout_enforced`. A container that fails to launch prints nothing, and
nothing must never read as a pass — that mistake has been made twice in this repo already.

With no argument it uses the engine SIF, which is fair: the selftest asserts properties of the
**runtime**, not of the image. A task image has to pass the same checks before it scores anything.

### What a score from these suites may claim

This is the part that matters, and it is the reason ADR-035 exists rather than someone just
swapping the runtime. ADR-034 had rejected an Apptainer substitute because a swapped runtime
*"would produce numbers that no longer compare with the leaderboards those benchmarks exist for"*.
Isolation is the easy half of answering that. The arithmetic is the half that gets lied about.

- A task needing root, the Docker API, or the network **cannot run here**, and is reported
  `unsupported` **with its reason — never as a wrong answer**. Scoring it zero would blame the
  model for a property of our cluster.
- Every run carries `tasks_executable / tasks_total`.
- When those are equal the headline key is the benchmark's own, e.g. `resolve_rate`. When they
  are not, the key is **`resolve_rate_subset`** and `comparable` is false. The name changes, not
  just a flag, so no table can put the two in one column by accident.
- A subset score is still perfectly comparable **between our own runs**, which is the question
  this suite exists to answer. The note says so — a reader told only "not comparable" throws away
  a number that was fit for their purpose.
