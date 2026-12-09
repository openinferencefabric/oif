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
