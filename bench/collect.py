"""One benchmark point -> one JSON line.

collect.py DIR REP MODEL STACK WORKLOAD ISL OSL CONC RC START_TEMP_C [GPU_OTHERS]
                                                           reads DIR/**/profile_export_aiperf.json and DIR/gpu.csv;
                                                           GPU_OTHERS: pid=name of other processes on the GPU
collect.py --line                                          reads a result line on stdin, prints a one-line summary
collect.py --quality DIR MODEL STACK TASK RC               reads lm-eval's results JSON under DIR -> one JSON line
collect.py --qline                                         reads a quality line on stdin, prints a one-line summary
collect.py --verdict DIR                                   did the run produce anything? exit 1 if it did not"""
import csv, glob, json, statistics, sys

if sys.argv[1] == "--verdict":
    # A run that produced nothing must not exit 0. Campaign 10749 lost all
    # three of its server start-ups to the AITER JIT defect, wrote three
    # `"ready_s": null` rows and no points at all, printed "report: 0 points" -
    # and returned 0, so the batch job recorded "performance finished rc=0"
    # and COMPLETED. Twenty-two minutes of an allocation, reported as success.
    # Exit status is what a scheduler, a CI step and the next script read; a
    # well-formed results file with nothing in it is not a result.
    rows = []
    try:
        with open(sys.argv[2] + "/results.jsonl", encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if line:
                    try:
                        rows.append(json.loads(line))
                    except ValueError:
                        pass
    except OSError as e:
        print("oif bench: no results file to judge: %s" % e, file=sys.stderr)
        sys.exit(1)
    points = [r for r in rows if r.get("type") == "point"]
    scored = [r for r in rows if r.get("type") == "quality" and r.get("scores")]
    probes = [r for r in rows if r.get("type") == "functionality"]
    failed = [r for r in rows if r.get("type") == "startup" and r.get("ready_s") is None]
    if points or scored or probes:
        if failed:
            print("   note: %d server start-up(s) failed; see %s/logs/server-*.log"
                  % (len(failed), sys.argv[2]))
        sys.exit(0)
    print("oif bench: the run produced no points and no scores.", file=sys.stderr)
    if failed:
        print("  %d server start-up(s) failed - that is the cause, not the symptom."
              % len(failed), file=sys.stderr)
    print("  inspect: grep -nE 'Error|Traceback' %s/logs/server-*.log | tail"
          % sys.argv[2], file=sys.stderr)
    sys.exit(1)

if sys.argv[1] == "--qline":
    d = json.loads(sys.stdin.read())
    sc = d.get("scores") or {}
    # the headline metric first, then whatever else the task reported, so a
    # task whose primary metric we do not know still prints something useful
    parts = ["%s %s" % (k, v) for k, v in sc.items()]
    print("rc=%s  %s  n=%s  %s" % (
        d.get("rc"), ", ".join(parts) or "no score parsed", d.get("n_samples"),
        d.get("error") or ""))
    sys.exit(0)

if sys.argv[1] == "--quality":
    dirp, model, stack, task, rc = sys.argv[2:7]
    row = {"type": "quality", "model": model, "stack": stack, "task": task, "rc": int(rc),
           "scores": {}, "n_samples": None, "error": None}
    # lm-eval writes results_<timestamp>.json under a directory named after the
    # model; the exact path depends on the version, so find it rather than
    # build it.
    files = sorted(glob.glob(f"{dirp}/**/results*.json", recursive=True))
    if not files:
        con = f"{dirp}/console.txt"
        try:  # the reason it produced nothing is more useful than "missing"
            tail = [ln.strip() for ln in open(con, encoding="utf-8", errors="replace") if ln.strip()]
            row["error"] = (tail[-1] if tail else "no output")[:200]
        except OSError:
            row["error"] = "no results file and no console log"
    else:
        try:
            doc = json.load(open(files[-1], encoding="utf-8"))
            res = doc.get("results", {})
            # The results file must be this task's. Falling back to "whatever
            # score is in there" would report one benchmark's number under
            # another benchmark's name, which is worse than reporting nothing.
            got = res.get(task)
            if got is None:
                row["error"] = "results file holds %s, not %s" % (
                    ",".join(sorted(res)) or "no task", task)
                got = {}
            for k, v in got.items():
                # keep the scores, drop stderr entries and the alias label
                if isinstance(v, (int, float)) and not k.endswith("_stderr") and "stderr" not in k:
                    row["scores"][k] = round(float(v), 4)
            ns = doc.get("n-samples", {}).get(task, {})
            row["n_samples"] = ns.get("effective") or ns.get("original")
        except Exception as e:
            row["error"] = f"{type(e).__name__}: {e}"[:200]
    print(json.dumps(row))
    sys.exit(0)

if sys.argv[1] == "--line":
    d = json.loads(sys.stdin.read())
    # cache% is on the live line on purpose. A TTFT that is really a cache
    # lookup looks identical to a fast prefill in every other column, and the
    # B-1b/B-2 chat points were published at ~98% hits without anyone seeing it.
    hit = d.get("prefix_hit_pct")
    print("rc=%s  %s tok/s  TTFT p50 %s ms  TPOT p50 %s ms  errors %s  OSL %s  GPU %s%% %s W  cache %s" % (
        d.get("rc"), d.get("out_tok_s"), d.get("ttft_p50_ms"), d.get("itl_p50_ms"), d.get("errors"),
        d.get("osl_avg"), d.get("gpu_busy_avg"), d.get("power_avg_w"),
        "n/a" if hit is None else ("%s%%" % hit)))
    sys.exit(0)

dirp, rep, model, stack, wl, isl, osl, conc, rc, t0 = sys.argv[1:11]
row = {"type": "point", "rep": int(rep), "model": model, "stack": stack, "workload": wl,
       "isl": int(isl), "osl": int(osl), "concurrency": int(conc), "rc": int(rc), "start_temp_c": int(t0)}
if len(sys.argv) > 11 and sys.argv[11].strip():
    row["gpu_others"] = sys.argv[11].strip()  # another program used the GPU during the point: not a valid measurement

f = (glob.glob(f"{dirp}/**/profile_export_aiperf.json", recursive=True) or [None])[0]
d = json.load(open(f)) if f else {}


def m(key, stat="avg"):
    v = d.get(key)
    if isinstance(v, dict):
        return v.get(stat)
    return v


for name, key in (("ttft", "time_to_first_token"), ("itl", "inter_token_latency"), ("e2e", "request_latency")):
    for s in ("avg", "p50", "p90", "p99"):
        v = m(key, s)
        row[f"{name}_{s}_ms"] = round(v, 2) if isinstance(v, (int, float)) else None
row["out_tok_s"] = round(m("output_token_throughput") or 0, 1) or None
row["tok_s_per_user"] = round(m("output_token_throughput_per_user") or 0, 1) or None
row["req_s"] = round(m("request_throughput") or 0, 3) or None
row["requests"] = m("request_count")
row["errors"] = m("error_request_count") or 0
row["error_kinds"] = len(d.get("error_summary") or [])
row["osl_avg"] = round(m("output_sequence_length") or 0, 1) or None
row["isl_avg"] = round(m("input_sequence_length") or 0, 1) or None
row["prefill_tok_s"] = round(row["isl_avg"] * row["req_s"], 1) if row["isl_avg"] and row["req_s"] else None  # prompt processing rate
row["export"] = bool(d)

# How much of the prompt the engine served from its prefix cache.
#
# Without this the cache state of a point is invisible, and a TTFT that is
# really a cache lookup is indistinguishable from a fast prefill. The B-1b/B-2
# chat points were ~98% hits and nothing in the results said so. Recording it
# per point means the number carries its own caveat, whatever the profile did.
#
# vLLM counters, over the profiling phase. Dynamo timing runs scrape only its
# frontend, so there is no share to read there.
sm = (glob.glob(f"{dirp}/**/server_metrics_export.csv", recursive=True) or [None])[0]
row["prefix_hit_pct"] = None
try:  # one section per metric type, each with its own header; counters carry their delta in "total"
    cnt, head = {}, None
    for r in csv.reader(l for l in open(sm) if not l.startswith("#")) if sm else []:
        if not r:
            continue
        if r[0] == "Endpoint":
            head = r
        elif head and "total" in head and r[head.index("Type")] == "counter":
            cnt[r[head.index("Metric")]] = float(r[head.index("total")] or 0)
    if "vllm:prefix_cache_queries" in cnt:  # cache off: vLLM counts no queries, so 0%
        q = cnt["vllm:prefix_cache_queries"]
        row["prefix_hit_pct"] = round(100 * cnt.get("vllm:prefix_cache_hits", 0) / q, 1) if q else 0.0
except Exception as e:  # the cache share must never cost the point its line
    row["metrics_error"] = str(e)[:120]

try:  # GPU telemetry: keep the samples while the GPU is working (the window AIPerf measured)
    rows = [r for r in csv.DictReader(open(f"{dirp}/gpu.csv"))]
    busy = [r for r in rows if r["busy"] and float(r["busy"]) > 5] or rows
    num = lambda k, rs: [float(r[k]) for r in rs if r[k] not in ("", None)]
    row["gpu_busy_avg"] = round(statistics.mean(num("busy", busy)), 1) if num("busy", busy) else None
    row["power_avg_w"] = round(statistics.mean(num("power_w", busy)), 1) if num("power_w", busy) else None
    row["vram_max_mib"] = max(num("vram_mib", rows)) if num("vram_mib", rows) else None
    row["junction_max_c"] = max(num("junction_c", rows)) if num("junction_c", rows) else None
    row["sclk_avg_mhz"] = round(statistics.mean(num("sclk_mhz", busy))) if num("sclk_mhz", busy) else None
    if row["power_avg_w"] and row["out_tok_s"]:
        row["tok_per_joule"] = round(row["out_tok_s"] / row["power_avg_w"], 2)
except Exception as e:
    row["gpu_error"] = str(e)[:120]
print(json.dumps(row))
