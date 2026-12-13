#!/bin/bash
# B-5: the functionality probes. Performance numbers say nothing about whether the model works - a VL model can serve
# at full speed with a broken vision tower and every throughput column still looks right. Each probe is checked here
# against a stub endpoint, in the state that should make it pass, fail and (where it applies) skip, so a probe cannot
# quietly report "pass" for a capability that is not there.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
# a name on PATH is not an interpreter: Windows ships a python3 stub that only
# prints an advert, so each candidate has to actually run something
PY=
for c in python3 python; do
  command -v "$c" >/dev/null 2>&1 || continue
  "$c" -c "import sys; sys.exit(0)" >/dev/null 2>&1 && { PY=$(command -v "$c"); break; }
done
[ -n "$PY" ] || { echo "      SKIP: no working python"; finish; }

PORT=0; STUB=
start_stub() {  # mode
  PORT=$(( 18000 + RANDOM % 2000 ))
  "$PY" "$ROOT/tests/unit/stub_openai.py" "$PORT" "$1" >/dev/null 2>&1 &
  STUB=$!
  for _ in $(seq 50); do
    "$PY" -c "import socket,sys; s=socket.socket(); s.settimeout(0.2); sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT))==0 else 1)" && return 0
    sleep 0.1
  done
  return 1
}
stop_stub() { [ -n "$STUB" ] && kill "$STUB" 2>/dev/null; wait "$STUB" 2>/dev/null; STUB=; }
trap 'stop_stub' EXIT

probe() {  # mode  probes  -> output
  start_stub "$1" || { echo "      SKIP: stub would not start"; finish; }
  "$PY" "$ROOT/bench/quality.py" "http://127.0.0.1:$PORT/v1" stub-model "$SANDBOX/q.jsonl" 8192 "$2" 2>&1
  stop_stub
}

# every probe passes against a healthy endpoint
out=$(probe good chat,stream,determinism,vision,tools,long_context)
for p in chat stream determinism vision tools long_context; do
  grep -qE "^ *ok +$p " <<< "$out" || fail "$p should pass on a healthy endpoint: $out"
done
grep -q FAIL <<< "$out" && fail "no probe should fail on a healthy endpoint: $out"

# a server that sends the whole answer in one chunk is not streaming
grep -q "FAIL stream" <<< "$(probe nostream stream)" || fail "one-chunk answer must fail the stream probe"

# identical requests that differ make a quality score irreproducible
grep -q "FAIL determinism" <<< "$(probe nondet determinism)" || fail "differing answers must fail the determinism probe"

# a text-only model refusing an image is a skip, not a failure - and never a pass
out=$(probe novision vision)
grep -q "skip vision" <<< "$out" || fail "a rejected image must be a skip: $out"
grep -qE "^ *ok +vision" <<< "$out" && fail "a model that cannot see must never report vision ok"

# the failure that matters: it accepts the image and gets it wrong
out=$(probe blindvision vision)
grep -q "FAIL vision" <<< "$out" || fail "a wrong colour must fail the vision probe: $out"

# tools: a template without a tool section is a skip; accepting and not calling is a failure
grep -q "skip tools"  <<< "$(probe notools tools)"     || fail "a rejected tools request must be a skip"
grep -q "FAIL tools"  <<< "$(probe silenttools tools)" || fail "accepting tools and not calling one must fail"

# an advertised context the server will not actually take
grep -q "FAIL long_context" <<< "$(probe shortctx long_context)" || fail "a refused long prompt must fail"

# results are appended as JSONL, one row per probe, with a status we can report on
rows=$("$PY" -c "import json,sys; print(sum(1 for l in open(sys.argv[1]) if json.loads(l).get('probe')))" "$SANDBOX/q.jsonl")
[ "$rows" -ge 10 ] || fail "expected a JSONL row per probe, got $rows"
bad=$("$PY" -c "
import json,sys
ok={'pass','fail','skip'}
print(sum(1 for l in open(sys.argv[1]) if json.loads(l).get('status') not in ok))" "$SANDBOX/q.jsonl")
eq "$bad" "0" "every row carries a known status:"

# --- scoring: lm-eval's results file -> one result line -------------------
Q=$SANDBOX/lmeval/sub/model; mkdir -p "$Q"
cat > "$Q/results_2026.json" <<'J'
{"results": {"gsm8k": {"alias": "gsm8k", "exact_match,strict-match": 0.8234,
 "exact_match_stderr,strict-match": 0.012, "exact_match,flexible-extract": 0.8311}},
 "n-samples": {"gsm8k": {"original": 1319, "effective": 200}}}
J
row=$("$PY" "$ROOT/bench/collect.py" --quality "$SANDBOX/lmeval" Qwen/Qwen3-0.6B vllm gsm8k 0)
eq "$("$PY" -c "import json,sys; print(json.loads(sys.argv[1])['scores']['exact_match,strict-match'])" "$row")" "0.8234" "score parsed:"
eq "$("$PY" -c "import json,sys; print(json.loads(sys.argv[1])['n_samples'])" "$row")" "200" "sample count parsed:"
# stderr entries are not scores; reporting them as one would invent a metric
"$PY" -c "
import json,sys
sc=json.loads(sys.argv[1])['scores']
sys.exit(1 if any('stderr' in k for k in sc) else 0)" "$row" || fail "stderr entries must not be reported as scores"

# a task that produced nothing says why, instead of a bare zero
FAILDIR=$SANDBOX/failed; mkdir -p "$FAILDIR"
printf 'Traceback
ValueError: gated dataset, set HF_TOKEN
' > "$FAILDIR/console.txt"
line=$("$PY" "$ROOT/bench/collect.py" --quality "$FAILDIR" m vllm gpqa_diamond_zeroshot 1 | "$PY" "$ROOT/bench/collect.py" --qline)
grep -q "HF_TOKEN" <<< "$line" || fail "a failed task must carry its reason: $line"
grep -q "no score parsed" <<< "$line" || fail "a failed task must not look scored: $line"

# a missing score is never silently 0.0
val=$("$PY" "$ROOT/bench/collect.py" --quality "$FAILDIR" m vllm gsm8k 1 | "$PY" -c "import json,sys; print(json.load(sys.stdin)['scores'])")
eq "$val" "{}" "no invented score:"

# a results file for a different task must never be reported under this one
line=$("$PY" "$ROOT/bench/collect.py" --quality "$SANDBOX/lmeval" m vllm ifeval 0 | "$PY" "$ROOT/bench/collect.py" --qline)
grep -q "no score parsed" <<< "$line" || fail "another task's results must not be reported as this task's: $line"
grep -q "holds gsm8k, not ifeval" <<< "$line" || fail "the mismatch must say what it found: $line"

# --- the profiles the quality run reads ------------------------------------
for prof in quality quality-full; do
  f=$ROOT/bench/profiles/$prof.env
  [ -f "$f" ] || fail "missing profile $prof"
  # shellcheck source=/dev/null
  ( . "$f"; [ -n "${BENCH_QUALITY_TASKS:-}" ] && [ -n "${BENCH_QUALITY_PROBES:-}" ] ) || fail "$prof must set tasks and probes"
done

# --- the report shows them, or the run produced numbers nobody sees --------
R=$SANDBOX/rep; mkdir -p "$R"
cat > "$R/env.json" <<'J'
{"gpu": "AMD Instinct MI350P", "amdgpu": "6.19.4", "driver": null, "repeats": 1, "workloads": [], "concurrency": []}
J
cat > "$R/results.jsonl" <<'J'
{"type":"quality","model":"m","stack":"vllm","task":"gsm8k","rc":0,"scores":{"exact_match,strict-match":0.8234},"n_samples":200,"error":null}
{"type":"quality","model":"m","stack":"vllm","task":"gpqa_diamond_zeroshot","rc":1,"scores":{},"n_samples":null,"error":"gated dataset, set HF_TOKEN"}
J
cat > "$R/functionality.jsonl" <<'J'
{"probe":"chat","status":"pass","detail":"OK","ms":120.0,"model":"m"}
{"probe":"vision","status":"fail","detail":"saw red, model said blue","ms":300.0,"model":"m"}
J
"$PY" "$ROOT/bench/report.py" "$R" >/dev/null 2>&1 || fail "report.py failed on a quality-only run"
[ -f "$R/report.html" ] || fail "no report.html for a quality-only run"
grep -q "<h2>Functionality</h2>" "$R/report.html" || fail "report must show the probes"
grep -q "<h2>Quality scores</h2>" "$R/report.html" || fail "report must show the scores"
grep -q "probe(s) failed" "$R/report.html" || fail "a failed probe must be called out, not buried in a table"
# a benchmark that could not run must not read as a score of zero
grep -q "HF_TOKEN" "$R/report.html" || fail "an unscored benchmark must carry its reason"

# ------------------------------------------- AA-LCR local judge, second phase
# The judge is a different model and cannot share the card with a 120B engine,
# so it runs after stop_server, on the GPU the engine just released. Four
# things have to be true or the split quietly becomes something else.
B=$ROOT/bench/oif-bench.sh

ok_ bash -n "$B"

# the judge phase is ordered AFTER the engine is stopped, never beside it
gen_line=$(grep -n 'qphase=(--phase generate)' "$B" | head -1 | cut -d: -f1)
stop_line=$(grep -n '^      stop_server$' "$B" | head -1 | cut -d: -f1)
judge_line=$(grep -n 'judge \$BENCH_JUDGE_LOCAL (second phase' "$B" | head -1 | cut -d: -f1)
[ -n "$gen_line" ] && [ -n "$stop_line" ] && [ -n "$judge_line" ] \
  && pass || fail "the generate/stop/judge sequence must exist: $gen_line/$stop_line/$judge_line"
[ "${judge_line:-0}" -gt "${stop_line:-0}" ] \
  && pass || fail "the judge must start after stop_server, not beside the engine"

# the judge must not inherit the engine flags: a reasoning parser is named for
# one checkpoint and is wrong for any other model, judge included
grep -q 'BENCH_JUDGE_VLLM_ARGS' "$B" \
  && pass || fail "the judge needs its own engine flags"
grep -q '_saved_args=\$VLLM_ARGS' "$B" \
  && pass || fail "the model under test's flags must be restored after the judge"

# a judge that fails to start must leave the answers re-judgeable, not lose them
grep -q 're-judge without regenerating' "$B" \
  && pass || fail "a failed judge must say the answers survive"

finish
