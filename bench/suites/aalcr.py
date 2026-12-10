#!/usr/bin/env python3
"""AA-LCR v1.1: long-context reasoning over real document sets (B-8).

100 questions, each over a document set averaging ~100k tokens, with answers
that cannot be retrieved from one place and have to be reasoned across several
documents. It is the long-context column of docs/BENCHMARK.md.

No sandbox: nothing is executed. It is here because it is one of the pending
benchmarks, and because it is the one that will actually exercise the served
context length - a 100k-token prompt against a model served with a 4k context
window fails as a serving-configuration error, which is worth finding.

The honest caveat, stated in the result and in the report rather than buried:
AA-LCR is scored by an LLM equality checker, and Artificial Analysis publish
numbers judged by GPT-5.6 Luna (medium). A Slurm allocation has no network, so
that judge is not available. Two options, and the result records which ran:

  judge_mode="external"  a second OpenAI-compatible endpoint (--judge-url).
                         Comparable to published numbers only if the judge is.
  judge_mode="self"      the model under test grades its own answers. This is
                         the default when no judge is given, and its number is
                         NOT comparable with the leaderboard - a model that
                         misreads a document will cheerfully agree with itself.
                         It is a regression signal between precisions, nothing
                         more, and it is labelled that way everywhere.

Prompt and judge prompts are verbatim from the dataset card for v1.1.
"""
from __future__ import annotations

import csv
import json
import zipfile
from pathlib import Path
from typing import Any

from .common import Endpoint

PROMPT = """BEGIN INPUT DOCUMENTS
{documents_text}
END INPUT DOCUMENTS

Answer the following question using the input documents provided above.

START QUESTION
{question}
END QUESTION
"""

JUDGE_SYSTEM = """Decide whether the CANDIDATE ANSWER is correct or incorrect against the OFFICIAL ANSWER.

Note the following points when assessing correctness:
- Numbers should still match when they are the same value written differently, e.g., a
percentage, a count of percentage points, and the equivalent decimal fraction are the same
value: 0.675, "67.5%" and "67.5 percentage points" all match. So do different scales
(thousand, million, bn) and different notations (thousands separators, currency symbols,
LaTeX markup, and numbers written as words).
- Where the question asks for a particular format (e.g., a percentage, a number of decimal
places, a unit, a rounding, or an ordering) the CANDIDATE ANSWER must meet it. If the
question asks for no particular format, accept any equivalent form.
- In cases where the question asks for an ordered list, a title, honorific or article added
to an entry in the CANDIDATE ANSWER can change where that entry sorts. Accept the ordering
if it is correct either with those additions or without them.
- Grade the value the CANDIDATE ANSWER finally commits to, and it must commit to one. Values
reached while working, and alternatives it considers and sets aside, do not count. If it
offers several values without selecting one, it is incorrect even if one of them is right.
Hedging is fine as long as one clearly definitive answer is given."""

JUDGE_USER = """Assess whether the following CANDIDATE ANSWER is CORRECT or INCORRECT.
For the CANDIDATE ANSWER to be correct, it must be consistent with the OFFICIAL ANSWER.

The question, for reference only: START QUESTION {question}
END QUESTION

The OFFICIAL ANSWER: {official_answer}
END OFFICIAL ANSWER

BEGIN CANDIDATE ANSWER TO ASSESS
{candidate_answer}
END CANDIDATE ANSWER TO ASSESS

Reply as JSON, with a verdict of CORRECT or INCORRECT."""


def _docs_root(data_dir: Path) -> Path:
    """Extract the document archive once, beside the csv."""
    root = data_dir / "aalcr" / "documents"
    if root.is_dir() and any(root.iterdir()):
        return root
    archive = data_dir / "aalcr" / "AA-LCR_extracted-text.zip"
    if not archive.is_file():
        raise RuntimeError(
            f"AA-LCR documents not found at {archive}.\n"
            f"  fetch:  python3 bench/fetch_data.py {data_dir} --suites aalcr"
        )
    root.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive) as z:
        z.extractall(root)  # noqa: S202 - our own pinned dataset archive
    return root


def _find_set(root: Path, category: str, set_id: str) -> Path | None:
    """The archive nests as lcr/lcr/{category}/{set_id}; be tolerant of depth."""
    direct = root / category / set_id
    if direct.is_dir():
        return direct
    for candidate in root.rglob(set_id):
        if candidate.is_dir() and candidate.parent.name == category:
            return candidate
    return None


def load_questions(data_dir: Path) -> list[dict[str, Any]]:
    csv_path = data_dir / "aalcr" / "AA-LCR_Dataset.csv"
    if not csv_path.is_file():
        raise RuntimeError(
            f"AA-LCR questions not found at {csv_path}.\n"
            f"  fetch:  python3 bench/fetch_data.py {data_dir} --suites aalcr"
        )
    rows = []
    with csv_path.open(encoding="utf-8") as fh:
        for row in csv.DictReader(fh):
            row["data_source_filenames"] = (row.get("data_source_filenames") or "").split(";")
            row["answer_criteria"] = (row.get("answer") or "").split(";")
            rows.append(row)
    return rows


def _judge(judge: Endpoint, question: str, official: str, candidate: str) -> tuple[bool, str]:
    answer, _r, err = judge.chat(
        [{"role": "system", "content": JUDGE_SYSTEM},
         {"role": "user", "content": JUDGE_USER.format(
             question=question, official_answer=official, candidate_answer=candidate)}],
        max_tokens=512,
    )
    if err:
        return False, err
    text = answer.upper()
    try:
        verdict = str(json.loads(answer.strip().strip("`")).get("verdict", "")).upper()
        if verdict:
            text = verdict
    except (ValueError, AttributeError):
        pass
    # "INCORRECT" contains "CORRECT": test the negative first
    return ("INCORRECT" not in text and "CORRECT" in text), ""


def run(endpoint: Endpoint, data_dir: Path, out_dir: Path, limit: int = 0,
        max_tokens: int = 4096, judge: Endpoint | None = None,
        **_: Any) -> dict[str, Any]:
    questions = load_questions(data_dir)
    if limit:
        questions = questions[:limit]
    root = _docs_root(data_dir)
    grader = judge or endpoint
    mode = "external" if judge else "self"

    correct = errors = skipped = 0
    first_error = ""
    detail = (out_dir / "aalcr.jsonl").open("w", encoding="utf-8")
    for q in questions:
        category = q.get("document_category") or q.get("parent_category") or ""
        set_id = q.get("document_set_id") or ""
        folder = _find_set(root, category, set_id)
        if folder is None:
            skipped += 1
            detail.write(json.dumps({"question_id": q.get("question_id"),
                                     "skipped": f"no document set {category}/{set_id}"}) + "\n")
            continue
        docs = []
        for name in q["data_source_filenames"]:
            p = folder / name.strip()
            if p.is_file():
                docs.append(p.read_text(encoding="utf-8", errors="replace"))
        if not docs:
            skipped += 1
            detail.write(json.dumps({"question_id": q.get("question_id"),
                                     "skipped": "document set empty"}) + "\n")
            continue

        documents_text = "\n\n".join(
            f"BEGIN DOCUMENT {i + 1}:\n{d}\nEND DOCUMENT {i + 1}" for i, d in enumerate(docs)
        )
        question = q.get("question", "")
        answer, _reasoning, err = endpoint.chat(
            [{"role": "user", "content": PROMPT.format(
                documents_text=documents_text, question=question)}],
            max_tokens=max_tokens,
        )
        if err:
            errors += 1
            first_error = first_error or err
            detail.write(json.dumps({"question_id": q.get("question_id"), "error": err}) + "\n")
            continue
        official = "; ".join(q["answer_criteria"])
        ok, jerr = _judge(grader, question, official, answer)
        correct += ok
        detail.write(json.dumps({
            "question_id": q.get("question_id"),
            "correct": ok, "judge_error": jerr, "judge_mode": mode,
            "answer": answer[:1500],
        }) + "\n")
    detail.close()

    scored = len(questions) - skipped
    return {
        "task": "aalcr",
        "n_samples": scored,
        "generations": scored,
        "errors": errors,
        "first_error": first_error,
        "skipped": skipped,
        "judge_mode": mode,
        "comparable": mode == "external",
        "scores": {"accuracy": round(correct / (scored or 1), 4)},
        "headline": "accuracy",
        "note": (
            "self-judged: a regression signal between precisions, NOT comparable "
            "with published AA-LCR numbers"
        ) if mode == "self" else "",
    }
