#!/usr/bin/env python3
"""SciCode: research coding, scored by running the code (B-8).

80 main problems decomposed into 338 subproblems from physics, maths,
materials, biology and chemistry. The model writes one function per
subproblem, with the previously generated functions in its context, and each
is scored by executing scientist-written test cases against reference outputs
in test_data.h5.

This is the benchmark the sandbox exists for. Every subproblem runs arbitrary
model-written numerical code - loops, allocations, scipy calls - on a shared
compute node. `bench/sandbox.py` gives it no network, a read-only root, a
writable scratch directory, a memory cap and a timeout, and the harness
refuses to run at all if it cannot.

Method is the upstream one, ported rather than invented, because the value of
a SciCode number is that it compares with the leaderboard:

  * the "without background" prompt template from eval/data, verbatim;
  * cumulative context - step N sees the model's own code for steps 1..N-1,
    not the gold code, which is what makes the main-problem rate so low;
  * three subproblems whose code upstream supplies rather than generates
    (problem 13 step 6, 62 step 1, 76 step 3) are skipped, as upstream skips
    them, and are excluded from both denominators;
  * a subproblem is correct when its test script exits 0; a main problem is
    correct when every one of its subproblems is.

`process_hdf5_to_tuple` is a verbatim port of scicode.parse.parse, inlined
into each test script so the sandbox needs h5py, numpy and scipy but not the
scicode package itself.

Validated against upstream's own gold solutions (the dev split carries
`ground_truth_code`; the test split holds it back to limit contamination):
48 of 50 subproblems pass. The two that do not are upstream disagreements
between the gold code and the stored reference outputs, not harness defects -
78.3 fails all three of its test cases on a shape mismatch, (10001, 2) against
a stored (2, 2), and 70.8 fails one assertion of four. Running those two steps
without their predecessors fails with NameError instead, which is what
confirms the cumulative assembly is doing its job. Treat 48/50 as the gold
baseline: a future run that scores gold lower has a harness regression, and
one that scores it higher has had its data change underneath it.
"""
from __future__ import annotations

import json
from pathlib import Path
from typing import Any

from ..sandbox import Sandbox
from .common import Endpoint, fenced_code

# eval/data/background_comment_template.txt, upstream.
PROMPT_TEMPLATE = """PROBLEM DESCRIPTION:
You will be provided with the main description of the problem, previous steps, and the next step. Your task will be to generate the disciplinary knowledge necessary for solving the next step and then develop a Python solution focused on this step.

PREVIOUS STEPS DESCRIPTION:
{problem_steps_str}

NEXT STEP - PROBLEM DESCRIPTION AND FUNCTION HEADER:
This part will describe the next step in the problem-solving process. First, provide the necessary scientific background knowledge as a comment at the beginning of your response, starting with 'Background: '. Then, a function header will be provided, and your task is to develop the Python code for this next step based on the provided description and function header.

{next_step_str}

DEPENDENCIES:
Use only the following dependencies in your solution. Do not include these dependencies at the beginning of your code.

{dependencies}

RESPONSE GUIDELINES:
1. Start with the scientific background required for the next step, formatted as a comment.
2. Then write the complete and executable Python program for the next step in a single block.
3. Your response should focus exclusively on implementing the solution for the next step, adhering closely to the specified function header and the context provided by the initial steps.
4. DO NOT include previous function code, example usage or test code in your response.
5. Ensure your response is in the format of ```python``` and includes the necessary background as a comment at the top.

Example:
```python
# Background: [Here, insert the necessary scientific knowledge required for the next step.]

[Insert the Python code here based on the provided function header and dependencies.]
```
"""

# Upstream supplies the code for these rather than generating it, so they are
# neither prompted nor scored. (problem_id, zero-based step index)
SUPPLIED = {("13", 5), ("62", 0), ("76", 2)}

# verbatim from scicode/parse/parse.py; the sandbox has no scicode package
HDF5_READER = '''
import h5py, scipy, numpy as np
def _p_list(group):
    return [group[k][()] for k in group.keys()]
def _p_sparse(group):
    data = group['data'][()]; shape = tuple(group['shape'][()])
    if 'row' in group and 'col' in group:
        return scipy.sparse.coo_matrix((data, (group['row'][()], group['col'][()])), shape=shape)
    if 'blocksize' in group:
        return scipy.sparse.bsr_matrix((data, group['indices'][()], group['indptr'][()]),
                                       shape=shape, blocksize=tuple(group['blocksize'][()]))
    return scipy.sparse.csr_matrix((data, group['indices'][()], group['indptr'][()]), shape=shape)
def _p_dict(group):
    out = {}
    for key, obj in group.items():
        if isinstance(obj, h5py.Group):
            out[key] = _p_sparse(obj['sparse_matrix'])
        elif isinstance(obj[()], bytes):
            out[key] = obj[()].decode('utf-8', errors='strict')
        else:
            try:
                out[float(key)] = obj[()]
            except ValueError:
                out[key] = obj[()]
    return out
def _p_datagroup(group):
    for key in group.keys():
        if key == "list":
            return _p_list(group[key])
        if key == "sparse_matrix":
            return _p_sparse(group[key])
        return _p_dict(group)
def process_hdf5_to_tuple(step_id, test_num, h5py_file):
    data_lst = []
    with h5py.File(h5py_file, 'r') as f:
        for test_id in range(test_num):
            group = f[f'{step_id}/test{test_id + 1}']
            keys = list(group.keys())
            if len(keys) == 1:
                sub = group[keys[0]]
                if isinstance(sub, h5py.Dataset):
                    v = sub[()]
                    data_lst.append(v.decode('utf-8', errors='strict') if isinstance(v, bytes) else v)
                else:
                    data_lst.append(_p_datagroup(sub))
            else:
                var_lst = []
                for key in keys:
                    sub = group[key]
                    if isinstance(sub, h5py.Dataset):
                        v = sub[()]
                        var_lst.append(v.decode('utf-8', errors='strict') if isinstance(v, bytes) else v)
                    else:
                        var_lst.append(_p_datagroup(sub))
                data_lst.append(tuple(var_lst))
    return data_lst
'''


# 96 of the test cases do `from scicode.compare.cmp import cmp_tuple_or_list`
# (90) or `are_dicts_close` (6). Verbatim from scicode/compare/cmp.py: these
# define what "the answer matches" means - sparse matrices densified, sympy
# symbols stringified, np.allclose tolerances - and reimplementing them would
# silently change every score. Registered in sys.modules rather than written to
# disk, because the sandbox runs the script with -I and cwd is not importable.
CMP_MODULE = '''
import sys, types
import numpy as np
import scipy.sparse
import sympy

def process_symbol_in_dict(dict):
    new_dict = {}
    for key, value in dict.items():
        new_dict[key] = value
        if isinstance(value, sympy.Symbol):
            new_dict[key] = str(value)
        if isinstance(key, sympy.Symbol):
            new_dict[str(key)] = dict[key]
            new_dict.pop(key)
    return new_dict

def are_dicts_close(dict1, dict2, atol=1e-8, rtol=1e-5):
    dict1 = process_symbol_in_dict(dict1)
    dict2 = process_symbol_in_dict(dict2)
    if dict1.keys() != dict2.keys():
        return False
    for key in dict1:
        value1 = dict1[key]; value2 = dict2[key]
        if isinstance(value1, (sympy.Symbol, str)):
            if not value1 == value2:
                return False
        elif isinstance(value1, (scipy.sparse.csr_matrix, scipy.sparse.csc_matrix,
                                 scipy.sparse.bsr_matrix, scipy.sparse.coo_matrix)):
            if not np.allclose(value1.toarray(), value2.toarray(), atol=atol, rtol=rtol):
                return False
        else:
            try:
                if not np.allclose(value1, value2, atol=atol, rtol=rtol):
                    return False
            except ValueError:
                if not value1 == value2:
                    return False
    return True

def are_csc_matrix_close(matrix1, matrix2):
    return np.allclose(matrix1.toarray(), matrix2.toarray())

def cmp_tuple_or_list(var1, var2):
    if len(var1) != len(var2):
        return False
    for v1, v2 in zip(var1, var2):
        if isinstance(v1, dict):
            if not are_dicts_close(v1, v2):
                return False
        elif isinstance(v1, (scipy.sparse.csr_matrix, scipy.sparse.csc_matrix)):
            if not are_csc_matrix_close(v1, v2):
                return False
        elif isinstance(v1, bool):
            if not v1 == v2:
                return False
        else:
            try:
                if not np.allclose(v1, v2):
                    return False
            except ValueError as e:
                print(e)
                if not v1 == v2:
                    return False
    return True

_pkg = types.ModuleType("scicode"); _pkg.__path__ = []
_sub = types.ModuleType("scicode.compare"); _sub.__path__ = []
_cmp = types.ModuleType("scicode.compare.cmp")
for _n in ("cmp_tuple_or_list", "are_dicts_close", "are_csc_matrix_close",
           "process_symbol_in_dict"):
    setattr(_cmp, _n, globals()[_n])
_sub.cmp = _cmp; _pkg.compare = _sub
sys.modules["scicode"] = _pkg
sys.modules["scicode.compare"] = _sub
sys.modules["scicode.compare.cmp"] = _cmp
'''


def load_problems(data_dir: Path) -> list[dict[str, Any]]:
    for name in ("problems_all.jsonl", "problems_test.jsonl", "problems_dev.jsonl"):
        p = data_dir / "scicode" / name
        if p.is_file():
            return [json.loads(x) for x in p.read_text(encoding="utf-8").splitlines() if x.strip()]
    raise RuntimeError(
        f"no SciCode problems under {data_dir / 'scicode'}.\n"
        f"  fetch:  python3 bench/fetch_data.py {data_dir} --suites scicode"
    )


def _prompt(problem: dict[str, Any], step: int, generated: list[str | None]) -> tuple[str, str]:
    """(prompt, previous_code). `step` is zero-based."""
    steps = problem["sub_steps"]
    lines: list[str] = []
    previous: list[str] = []
    for i in range(step):
        lines.append(steps[i]["step_description_prompt"])
        lines.append(generated[i] or "")
        previous.append(generated[i] or "")
        lines.append("------")
    nxt = (
        f'{steps[step]["step_description_prompt"]}\n\n'
        f'{steps[step]["function_header"]}\n\n{steps[step]["return_line"]}'
    )
    deps = problem["required_dependencies"]
    prompt = PROMPT_TEMPLATE.format(
        problem_steps_str="\n\n".join(lines[:-1]),
        next_step_str=nxt,
        dependencies=deps,
    )
    return prompt, f"{deps}\n" + "\n".join(previous) + "\n"


def _test_script(previous_code: str, code: str, step_id: str, tests: list[str],
                 h5: Path) -> str:
    body = [previous_code, code, HDF5_READER, CMP_MODULE,
            f"targets = process_hdf5_to_tuple({step_id!r}, {len(tests)}, {str(h5)!r})"]
    for i, t in enumerate(tests):
        body.append(f"target = targets[{i}]\n{t}")
    return "\n\n".join(body) + "\n"


def run(endpoint: Endpoint, data_dir: Path, out_dir: Path, limit: int = 0,
        python: str | None = None, timeout_s: int = 300, mem_mb: int = 8192,
        max_tokens: int = 4096, **_: Any) -> dict[str, Any]:
    import sys  # noqa: PLC0415

    problems = load_problems(data_dir)
    if limit:
        problems = problems[:limit]
    h5 = (data_dir / "scicode" / "test_data.h5").resolve()
    if not h5.is_file():
        raise RuntimeError(
            f"SciCode needs the reference outputs at {h5}.\n"
            f"  fetch:  python3 bench/fetch_data.py {data_dir} --suites scicode"
        )

    py = python or sys.executable
    sub_correct = sub_total = prob_correct = 0
    gen_errors = gens = 0
    first_error = ""
    detail = (out_dir / "scicode.jsonl").open("w", encoding="utf-8")

    for problem in problems:
        pid = str(problem["problem_id"])
        steps = problem["sub_steps"]
        generated: list[str | None] = [None] * len(steps)
        this_correct = this_total = 0

        for idx in range(len(steps)):
            if (pid, idx) in SUPPLIED:
                continue
            prompt, previous_code = _prompt(problem, idx, generated)
            answer, _reasoning, err = endpoint.chat(
                [{"role": "user", "content": prompt}], max_tokens=max_tokens
            )
            code = fenced_code(answer)
            generated[idx] = code
            gens += 1
            if err:
                gen_errors += 1
                first_error = first_error or err

            step_id = steps[idx]["step_number"]
            tests = steps[idx]["test_cases"]
            script = _test_script(previous_code, code, step_id, tests, h5)
            box = Sandbox(
                workdir=out_dir / "work" / pid / str(idx),
                ro_binds=[h5],
                timeout_s=timeout_s,
                mem_mb=mem_mb,
            )
            res = box.run_python(script, python=py)
            this_total += 1
            this_correct += res.ok
            detail.write(json.dumps({
                "problem_id": pid, "step_id": step_id,
                "passed": res.ok, "timed_out": res.timed_out,
                "sandboxed": res.sandboxed,
                "gen_error": err,
                "stderr": res.stderr[-800:],
            }) + "\n")

        sub_correct += this_correct
        sub_total += this_total
        prob_correct += this_total > 0 and this_correct == this_total

    detail.close()
    return {
        "task": "scicode",
        "n_samples": len(problems),
        # not n_samples: SciCode generates once per *subproblem*, so the
        # denominator the error count is measured against is not the problem
        # count. suite.py uses this one.
        "generations": gens,
        "errors": gen_errors,
        "first_error": first_error,
        "scores": {
            "main_problem_resolve_rate": round(prob_correct / (len(problems) or 1), 4),
            "subproblem_resolve_rate": round(sub_correct / (sub_total or 1), 4),
            "subproblems_scored": sub_total,
        },
        "headline": "main_problem_resolve_rate",
    }
