#!/bin/bash
# B-8: the suites that lm-eval does not ship, and the answer extraction they share.
#
# The centre of this file is `answer_of`. Campaign 10753 scored a reasoning model and every text probe matched against
# its chain of thought instead of its answer: the vision probe was handed "the user wants to identify the dominant "
# and reported a broken vision tower, and the chat probe PASSED on text that was equally not an answer. Both failures
# point at the hardware, which is the most expensive wrong conclusion this suite can produce. So each response shape a
# reasoning model can emit is asserted here.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

PY=
for c in python3 python; do
  command -v "$c" >/dev/null 2>&1 || continue
  "$c" -c "import sys; sys.exit(0)" >/dev/null 2>&1 && { PY=$(command -v "$c"); break; }
done
[ -n "$PY" ] || { echo "      SKIP: no working python"; finish; }

# ------------------------------------------------- reasoning answer extraction
run_py() { "$PY" -c "
import sys; sys.path.insert(0, '$ROOT')
from bench.suites.common import answer_of, fenced_code
$1
" 2>&1; }

msg() { printf '{"choices":[{"message":%s}]}' "$1"; }

# a plain answer is untouched
out=$(run_py "print(answer_of({'choices':[{'message':{'content':'OK'}}]})[0])")
eq "$out" "OK" "a plain content field is the answer"

# reasoning_content set (vLLM with a reasoning parser): content is the answer
out=$(run_py "print(answer_of({'choices':[{'message':{'content':'red','reasoning_content':'the user wants the dominant colour'}}]})[0])")
eq "$out" "red" "with reasoning_content, content is already the answer"

# <think> inline: the span is stripped, not scored
out=$(run_py "print(answer_of({'choices':[{'message':{'content':'<think>the user wants me to reply exactly</think>OK'}}]})[0])")
eq "$out" "OK" "an inline <think> span must be stripped"

# the exact 10753 shape: a thought that never closed because the budget ran out.
# There is no answer; returning the thought would score the thinking.
out=$(run_py "print(repr(answer_of({'choices':[{'message':{'content':'<think>The user is asking for the courier bad'}}]})[0]))")
eq "$out" "''" "an unterminated reasoning span has no answer and must not be scored"

# and the trap that started it: a bare thinking trace with no tags at all still
# has to be treated as content - we cannot invent structure that is not there,
# so the fix is the token budget, not a guess. Assert we do NOT silently drop it.
out=$(run_py "print(answer_of({'choices':[{'message':{'content':'The user wants me to reply with exactly'}}]})[0])")
eq "$out" "The user wants me to reply with exactly" "untagged text is returned as-is"

# the last fenced block wins: a model that illustrates before answering opens
# a throwaway block first
out=$(run_py "print(fenced_code('try this:\n\`\`\`python\nbad()\n\`\`\`\nactually:\n\`\`\`python\ngood()\n\`\`\`'))")
eq "$out" "good()" "the last fenced block is the answer"

# ------------------------------------------------------------- suite registry
out=$("$PY" "$ROOT/bench/suite.py" --list 2>&1)
eq "$?" "0" "--list must work with no endpoint: $out"
for s in ifbench scicode aalcr; do
  grep -q "$s" <<< "$out" || fail "$s should be listed as runnable: $out"
done
# the blocked ones are named with a reason, so the table is never silently short
for s in terminal-bench-2.1 deepswe-1.1 nl2repo agents-last-exam automationbench; do
  grep -q "$s" <<< "$out" || fail "$s must be listed as blocked, with its reason: $out"
done
# The cause moved, so the word pinned here moved with it. It used to be
# "subuid": the four container suites were held up waiting for rootless podman.
# That was the wrong thing to wait for - the cluster already runs every engine
# image under Apptainer - so the reason now has to name the two pieces that are
# genuinely missing. The assertion is no weaker: a shrug still fails it.
grep -q "SIF" <<< "$out" || fail "the container blocker must say images need converting first: $out"
grep -q "adapter" <<< "$out" || fail "the container blocker must say the harness drives a daemon: $out"
grep -qi "subuid\|podman" <<< "$out" && fail "subuid/podman is no longer the blocker and must not be cited: $out"
grep -qE "scicode +sandboxed" <<< "$out" || fail "scicode must be marked as sandboxed: $out"

# ---------------------------------------------- a missing dataset is not a zero
# The defect this guards: a suite that cannot find its data reporting 0.0, which
# is indistinguishable from a model that got everything wrong.
out=$("$PY" "$ROOT/bench/suite.py" http://127.0.0.1:1 m "$SANDBOX/s1" ifbench --data-dir "$SANDBOX/empty" 2>&1)
rc=$?
[ "$rc" = 0 ] && fail "a suite with no dataset must not exit 0: $out"
grep -qiE "not installed|not found|fetch" <<< "$out" || fail "it must say what is missing: $out"
if [ -f "$SANDBOX/s1/results.jsonl" ]; then
  grep -q '"rc": 1' "$SANDBOX/s1/results.jsonl" || fail "the recorded row must carry rc=1"
  grep -q '"scores": {}' "$SANDBOX/s1/results.jsonl" || fail "a suite that did not run records no score"
fi

# ------------------------------------------------------------ IFBench scoring
# strict vs loose, on the registry's own verifiers, without an endpoint
out=$(run_py "
from bench.suites.ifbench import _loose_variants
v = _loose_variants('Sure, here you go:\nthe *answer*\ntrailing note')
assert 'the answer' in [x.strip() for x in v], v
assert 'the *answer*' in [x.strip() for x in v], v
print('ok')
")
eq "$out" "ok" "loose scoring must consider the response without its preamble and emphasis"

# ------------------------------------------------------------ SciCode plumbing
out=$(run_py "
from bench.suites.scicode import SUPPLIED, _test_script, PROMPT_TEMPLATE
import pathlib
# the three upstream-supplied steps are excluded from prompting and scoring
assert ('13', 5) in SUPPLIED and ('62', 0) in SUPPLIED and ('76', 2) in SUPPLIED
# the template keeps the three fields upstream formats into it
for k in ('{problem_steps_str}', '{next_step_str}', '{dependencies}'):
    assert k in PROMPT_TEMPLATE, k
s = _test_script('import numpy as np', 'def f(): pass', '1.1', ['assert f() == target'], pathlib.Path('/d/t.h5'))
assert 'process_hdf5_to_tuple' in s
assert \"targets = process_hdf5_to_tuple('1.1', 1,\" in s, s
assert 'target = targets[0]' in s, s
print('ok')
")
eq "$out" "ok" "the SciCode test script must match the upstream assembly"

# ------------------------------------------------------------- AA-LCR honesty
# A self-judged number must never be presented as an AA-LCR score.
out=$(run_py "
from bench.suites import aalcr
assert 'CORRECT or INCORRECT' in aalcr.JUDGE_USER
assert 'BEGIN INPUT DOCUMENTS' in aalcr.PROMPT
print('ok')
")
eq "$out" "ok" "AA-LCR must use the published v1.1 prompts"

# "INCORRECT" contains "CORRECT": the verdict parser must not read it as a pass
out=$(run_py "
from bench.suites.aalcr import _judge
class Stub:
    def chat(self, *a, **k): return ('{\"verdict\": \"INCORRECT\"}', '', '')
print(_judge(Stub(), 'q', 'a', 'b')[0])
")
eq "$out" "False" "INCORRECT must not be parsed as CORRECT"

# A judge that is not the published judge must not make the score "comparable".
# Standing up a local judge endpoint is the obvious way to stop AA-LCR
# self-judging, and it silently flips `comparable` to true and blanks the
# caveat - so a number judged by an 8B model on our own node would be published
# as an AA-LCR score. Comparable means comparable with the PUBLISHED numbers,
# and that is a claim about the judge, not about whether one was supplied.
out=$(run_py "
from bench.suites.aalcr import judge_label, PUBLISHED_JUDGE
c, n = judge_label('external', 'Qwen3-8B')
assert c is False, 'a local judge must not be marked comparable'
assert 'Qwen3-8B' in n, n
assert 'NOT' in n, n
c, n = judge_label('external', PUBLISHED_JUDGE)
assert c is True, 'the published judge is the one comparable case'
assert n == '', n
c, n = judge_label('self', '')
assert c is False and 'self-judged' in n, n
print('ok')
")
eq "$out" "ok" "only the published judge makes an AA-LCR score comparable"

# ------------------------------------------- AA-LCR generate / judge phases
# The judge cannot share the card with the 120B model under test, so judging
# is a second phase on the same GPU after the engine lets go. Two properties
# have to hold or the split is worse than self-judging: a generate phase must
# carry NO score (an ungraded answer is not a result, and an empty score reads
# as a zero three tables downstream), and a judge phase must grade the stored
# answers without asking the model under test anything at all.
out=$("$PY" -c "
import sys, json, pathlib, tempfile
sys.path.insert(0, '$ROOT')
from bench.suites import aalcr

class Stub:
    def __init__(self, reply): self.reply=reply; self.model='stub'; self.calls=0
    def chat(self, *a, **k):
        self.calls += 1
        return (self.reply, '', '')

out = pathlib.Path(tempfile.mkdtemp())
# two answered, one generation failure, one skipped - written as the generate phase leaves them
(out/aalcr.ANSWERS_FILE).write_text('\n'.join([
    json.dumps({'question_id':'a','question':'q1','official':'o1','answer':'A'}),
    json.dumps({'question_id':'b','question':'q2','official':'o2','answer':'B'}),
    json.dumps({'question_id':'c','error':'TimeoutError: timed out'}),
    json.dumps({'question_id':'d','skipped':'document set empty'}),
]) + '\n', encoding='utf-8')

engine = Stub('the model under test must not be asked')
judge  = Stub('{\"verdict\": \"CORRECT\"}')
r = aalcr.run(engine, pathlib.Path('/nonexistent'), out, judge=judge, phase='judge')

assert engine.calls == 0, 'the judge phase asked the model under test %d times' % engine.calls
assert judge.calls == 2, 'only answered items are judged, got %d' % judge.calls
# three scored (one skipped), two correct, the timeout counts as wrong
assert r['n_samples'] == 3, r
assert r['errors'] == 1, r
assert r['scores']['accuracy'] == round(2/3, 4), r
assert r['judge'] == 'stub', r
assert r['comparable'] is False, r
print('ok')
")
eq "$out" "ok" "the judge phase grades stored answers and never calls the model under test"

# a judge phase with no stored answers must say so, not score an empty set
out=$("$PY" -c "
import sys, pathlib, tempfile
sys.path.insert(0, '$ROOT')
from bench.suites import aalcr
class Stub:
    model='stub'
    def chat(self,*a,**k): return ('CORRECT','','')
try:
    aalcr.run(Stub(), pathlib.Path('/none'), pathlib.Path(tempfile.mkdtemp()),
              judge=Stub(), phase='judge')
    print('no error')
except RuntimeError as e:
    print('generate' in str(e))
")
eq "$out" "True" "judging with nothing stored must name the generate phase, not score 0"

# a judge phase without a judge endpoint is a configuration error, not a self-judge
out=$("$PY" -c "
import sys, pathlib, tempfile
sys.path.insert(0, '$ROOT')
from bench.suites import aalcr
class Stub:
    model='stub'
    def chat(self,*a,**k): return ('CORRECT','','')
try:
    aalcr.run(Stub(), pathlib.Path('/none'), pathlib.Path(tempfile.mkdtemp()), phase='judge')
    print('silently self-judged')
except RuntimeError as e:
    print('judge-url' in str(e) or 'judge_url' in str(e) or '--judge-url' in str(e))
")
eq "$out" "True" "--phase judge without a judge must fail, never fall back to self-judging"

# suite.py must keep a deferred phase out of results.jsonl
grep -q 'if result.get("deferred")' "$ROOT/bench/suite.py" \
  && pass || fail "suite.py must not write a quality row for a phase that stored no score"
grep -q '"phase": args.phase' "$ROOT/bench/suite.py" \
  && pass || fail "the phase must reach the suite"

# The generate phase must not carry a score key at all. An empty scores dict is
# not neutral: report.py renders a missing score and a zero identically, and
# campaign 10777 is the standing reminder of what that costs.
out=$("$PY" -c "
import sys, pathlib, tempfile
sys.path.insert(0, '$ROOT')
from bench.suites import aalcr
aalcr._generate = lambda *a, **k: {'total':10,'skipped':1,'errors':2,'answered':7,'first_error':'boom'}
class Stub:
    model='stub'
    def chat(self,*a,**k): return ('x','','')
r = aalcr.run(Stub(), pathlib.Path('/none'), pathlib.Path(tempfile.mkdtemp()), phase='generate')
assert 'scores' not in r, 'a generate phase must not carry a score: %r' % r
assert r['deferred'] is True, r
assert r['generations'] == 9 and r['errors'] == 2, r
assert 'judge' in r['note'], r
print('ok')
")
eq "$out" "ok" "the generate phase stores answers and reports no score"

# ------------------------------------------- dataset pins must reach the cluster
# merge_versions.py refuses to carry *image* pins to the cluster, because the
# repo's are gfx1100/CUDA and an Instinct node would run the wrong build. The
# skip rule matches on the key's suffix, and a benchmark's dataset pin
# (IFBENCH_REF, SCICODE_TESTDATA_REPO, ...) ends the same way while being the
# opposite kind of thing: the same everywhere, and the reason a score compares
# with a published one. Dropping them is a crash under `set -u` hours into an
# allocation - how campaign 10748 lost its quality half.
MV=$ROOT/bench/amd-fae/merge_versions.py
cat > "$SANDBOX/cluster.env" <<'EOF'
BENCH_VLLM_IMAGE=rocm/vllm@sha256:cluster-own-pin
EOF
cat > "$SANDBOX/repo.env" <<'EOF'
BENCH_VLLM_IMAGE=docker.io/vllm/vllm-openai-rocm:v0.33.0@sha256:repo-pin
DYNAMO_ROCM_IMAGE_REPO=ghcr.io/openinferencefabric/dynamo-vllm-rocm
LM_EVAL_VERSION=0.4.13
H5PY_VERSION=3.16.0
IFBENCH_GIT=https://github.com/allenai/IFBench.git
IFBENCH_REF=36e538d6c7fd293a810c662db36f2e359f87855d
SCICODE_TESTDATA_REPO=arcee-train/scicode-test-data
AALCR_REPO=ArtificialAnalysis/AA-LCR
EOF
"$PY" "$MV" "$SANDBOX/cluster.env" "$SANDBOX/repo.env" >/dev/null 2>&1
merged=$(cat "$SANDBOX/cluster.env")
for k in LM_EVAL_VERSION H5PY_VERSION IFBENCH_GIT IFBENCH_REF SCICODE_TESTDATA_REPO AALCR_REPO; do
  grep -q "^$k=" <<< "$merged" || fail "$k must reach the cluster or the job dies on set -u"
done
grep -q "repo-pin" <<< "$merged" && fail "the repo's image pin must never reach an Instinct cluster"
grep -q "^DYNAMO_ROCM_IMAGE_REPO=" <<< "$merged" && fail "image repos stay cluster-local"
eq "$(grep -c '^BENCH_VLLM_IMAGE=' <<< "$merged")" "1" "the cluster's own pin is left alone"
grep -q "cluster-own-pin" <<< "$merged" || fail "the cluster's own pin must survive the merge"


# ------------------------------------------------- a suite where every generation failed is not a score of zero
#
# Campaign 10777 served the model with an 8192-token context and sent AA-LCR's ~100k-token prompts at it. All ten
# came back HTTP 400 before the model saw a word, and the suite reported "aalcr 0.0 (accuracy)" with rc=0 - a
# serving misconfiguration that reads, in the table, exactly like a model that got every question wrong.
guard_py() { "$PY" -c "
import json, sys, types
sys.path.insert(0, '$ROOT')
import bench.suite as S
errors = int(sys.argv[2])
fake = types.ModuleType('oif_fake_suite')
fake.run = lambda ep, dd, od, **kw: {
    'task': 'fake', 'n_samples': 10, 'generations': 10, 'errors': errors,
    'first_error': 'HTTP 400: maximum context length is 8192 tokens',
    'scores': {'accuracy': 0.0}, 'headline': 'accuracy'}
sys.modules['oif_fake_suite'] = fake
S.SUITES['fake'] = ('oif_fake_suite', False, 'test double')
sys.argv = ['suite.py', 'http://127.0.0.1:1/v1', 'm', sys.argv[1], 'fake']
print('rc', S.main())
" "$1" "$2" 2>&1; }

out=$(guard_py "$SANDBOX/allfail" 10)
grep -q "rc 1" <<< "$out" || fail "a suite whose every generation failed must exit 1, got: $out"
row=$(cat "$SANDBOX/allfail/results.jsonl")
eq "$("$PY" -c "import json,sys; print(json.loads(sys.stdin.read())['rc'])" <<< "$row")" "1" \
   "the recorded row must carry rc=1"
eq "$("$PY" -c "import json,sys; print(json.loads(sys.stdin.read())['scores'])" <<< "$row")" "{}" \
   "a run that scored nothing must record no score, not a zero"
grep -q "maximum context length" <<< "$row" || fail "the row must name the cause, not just the absence"

# a partial failure is different: most of the run is real, so it scores - but the number is a floor and says so.
out=$(guard_py "$SANDBOX/partfail" 2)
grep -q "rc 0" <<< "$out" || fail "2 of 10 failed generations must still produce a score, got: $out"
grep -q "floor" <<< "$out" || fail "a partial failure must warn that the score is a floor"
eq "$("$PY" -c "import json,sys; print(json.loads(sys.stdin.read())['scores']['accuracy'])" \
      < "$SANDBOX/partfail/results.jsonl")" "0.0" "the partial run keeps its score"

finish
