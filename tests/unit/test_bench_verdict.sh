#!/bin/bash
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
PY=
for c in python3 python; do command -v "$c" >/dev/null 2>&1 || continue; "$c" -c "import sys" >/dev/null 2>&1 && { PY=$(command -v "$c"); break; }; done
[ -n "$PY" ] || { echo "      SKIP: no working python"; finish; }
C=$ROOT/bench/collect.py
mk() { mkdir -p "$SANDBOX/$1"; : > "$SANDBOX/$1/results.jsonl"; }

# 1. campaign 10749 exactly: three dead server start-ups, nothing else
mk r1
for r in 1 2 3; do echo "{\"type\":\"startup\",\"rep\":$r,\"model\":\"m\",\"stack\":\"vllm\",\"ready_s\":null}" >> "$SANDBOX/r1/results.jsonl"; done
out=$("$PY" "$C" --verdict "$SANDBOX/r1" 2>&1); rc=$?
eq "$rc" "1" "a run with 0 points must exit 1 (10749 returned 0)"
grep -q "no points and no scores" <<< "$out" || fail "must say the run produced nothing: $out"
grep -q "3 server start-up(s) failed" <<< "$out" || fail "must name the cause: $out"
grep -q "server-\*.log" <<< "$out" || fail "must give the command to inspect: $out"

# 2. a real point present -> success
mk r2
echo '{"type":"startup","rep":1,"ready_s":271}' >> "$SANDBOX/r2/results.jsonl"
echo '{"type": "point", "rep": 1, "out_tok_s": 69.2}' >> "$SANDBOX/r2/results.jsonl"
ok_ "$PY" "$C" --verdict "$SANDBOX/r2"

# 3. one stack failed, another produced points: still a success, but say so
mk r3
echo '{"type":"startup","rep":1,"stack":"sglang","ready_s":null}' >> "$SANDBOX/r3/results.jsonl"
echo '{"type": "point", "rep": 1, "stack": "vllm", "out_tok_s": 10}' >> "$SANDBOX/r3/results.jsonl"
out=$("$PY" "$C" --verdict "$SANDBOX/r3" 2>&1); rc=$?
eq "$rc" "0" "a partial run still succeeds"
grep -q "1 server start-up(s) failed" <<< "$out" || fail "a partial run must still mention the failure: $out"

# 4. a quality run that only scored (no perf points) is a success
mk r4
echo '{"type": "quality", "task": "gsm8k", "scores": {"exact_match,strict-match": 0.16}}' >> "$SANDBOX/r4/results.jsonl"
ok_ "$PY" "$C" --verdict "$SANDBOX/r4"

# 5. a quality run where every task errored is NOT a success (campaign 10753)
mk r5
echo '{"type": "quality", "task": "gsm8k", "rc": 1, "scores": {}, "error": "ModuleNotFoundError: tenacity"}' >> "$SANDBOX/r5/results.jsonl"
no_ "$PY" "$C" --verdict "$SANDBOX/r5"

# 6. no results file at all
no_ "$PY" "$C" --verdict "$SANDBOX/nope"

# 7. a truncated final line (killed job) must not crash the verdict
mk r7
echo '{"type": "point", "rep": 1, "out_tok_s": 5}' >> "$SANDBOX/r7/results.jsonl"
printf '{"type": "poi' >> "$SANDBOX/r7/results.jsonl"
ok_ "$PY" "$C" --verdict "$SANDBOX/r7"
finish
