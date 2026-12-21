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


# The judge the published v1.1 numbers were produced with. Anything else is a
# different measurement, however good it is.
PUBLISHED_JUDGE = "gpt-5.6-luna"

SELF_NOTE = ("self-judged: a regression signal between precisions, NOT comparable "
             "with published AA-LCR numbers")


def _norm(name: str) -> str:
    return "".join(c for c in name.lower() if c.isalnum())


def judge_label(mode: str, judge_model: str) -> tuple[bool, str]:
    """Return (comparable, note) for a run judged this way.

    "Comparable" is a claim about the published AA-LCR numbers, so it is true
    only when the judge IS the published judge. Supplying *a* judge is not the
    same thing: a local endpoint makes the score comparable between our own
    runs, which is a weaker and different statement, and the note has to say so
    or the caveat disappears exactly when someone does the sensible thing and
    stops the model grading itself.
    """
    if mode != "external":
        return False, SELF_NOTE
    if judge_model and _norm(judge_model) == _norm(PUBLISHED_JUDGE):
        return True, ""
    return False, (
        f"judged by {judge_model or 'an unnamed judge'}: comparable between runs judged "
        f"by the same model, NOT with published AA-LCR numbers (those use {PUBLISHED_JUDGE})"
    )


# Generation and judging are separate phases because they want different
# weights on the GPU. One MI350P holds the 120B model under test with ~18 GiB
# to spare; a judge cannot sit beside it, and the serving path deliberately
# allows one server per node (B-1a). So: generate every answer, stop the
# engine, start the judge on the same card, grade what was stored. One GPU
# under load at a time (ADR-009), and a re-judge costs nothing - which matters
# when generation is ~2 h and four of ten items time out inside it.
ANSWERS_FILE = "aalcr-answers.jsonl"
PHASES = ("generate", "judge", "both")


def _generate(endpoint: Endpoint, data_dir: Path, out_dir: Path, limit: int,
              max_tokens: int) -> dict[str, Any]:
    """Answer every question and store the answers. No judging, no score."""
    questions = load_questions(data_dir)
    if limit:
        questions = questions[:limit]
    root = _docs_root(data_dir)

    errors = skipped = answered = 0
    first_error = ""
    with (out_dir / ANSWERS_FILE).open("w", encoding="utf-8") as fh:
        for q in questions:
            qid = q.get("question_id")
            category = q.get("document_category") or q.get("parent_category") or ""
            set_id = q.get("document_set_id") or ""
            folder = _find_set(root, category, set_id)
            if folder is None:
                skipped += 1
                fh.write(json.dumps({"question_id": qid,
                                     "skipped": f"no document set {category}/{set_id}"}) + "\n")
                continue
            docs = []
            for name in q["data_source_filenames"]:
                f = folder / name.strip()
                if f.is_file():
                    docs.append(f.read_text(encoding="utf-8", errors="replace"))
            if not docs:
                skipped += 1
                fh.write(json.dumps({"question_id": qid, "skipped": "document set empty"}) + "\n")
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
                fh.write(json.dumps({"question_id": qid, "error": err}) + "\n")
                continue
            answered += 1
            fh.write(json.dumps({
                "question_id": qid, "question": question,
                "official": "; ".join(q["answer_criteria"]), "answer": answer,
            }) + "\n")

    return {"total": len(questions), "skipped": skipped, "errors": errors,
            "answered": answered, "first_error": first_error}


def _grade(grader: Endpoint, mode: str, judge_model: str, out_dir: Path) -> dict[str, Any]:
    """Judge stored answers. Reads no documents and asks the model nothing."""
    src = out_dir / ANSWERS_FILE
    if not src.is_file():
        raise RuntimeError(
            f"no stored answers at {src}. The judge phase grades what the generate "
            f"phase wrote; run `--phase generate` against the model under test first."
        )
    total = skipped = errors = correct = 0
    first_error = ""
    detail = (out_dir / "aalcr.jsonl").open("w", encoding="utf-8")
    for line in src.open(encoding="utf-8"):
        line = line.strip()
        if not line:
            continue
        rec = json.loads(line)
        total += 1
        if rec.get("skipped"):
            skipped += 1
            detail.write(line + "\n")
            continue
        if rec.get("error"):
            errors += 1
            first_error = first_error or rec["error"]
            detail.write(line + "\n")
            continue
        ok, jerr = _judge(grader, rec.get("question", ""), rec.get("official", ""),
                          rec.get("answer", ""))
        correct += ok
        detail.write(json.dumps({
            "question_id": rec.get("question_id"),
            "correct": ok, "judge_error": jerr, "judge_mode": mode, "judge": judge_model,
            "answer": str(rec.get("answer", ""))[:1500],
        }) + "\n")
    detail.close()

    scored = total - skipped
    comparable, note = judge_label(mode, judge_model)
    return {
        "task": "aalcr",
        "n_samples": scored,
        "generations": scored,
        "errors": errors,
        "first_error": first_error,
        "skipped": skipped,
        "judge_mode": mode,
        "judge": judge_model or "the model under test",
        "comparable": comparable,
        "scores": {"accuracy": round(correct / (scored or 1), 4)},
        "headline": "accuracy",
        "note": note,
    }


def run(endpoint: Endpoint, data_dir: Path, out_dir: Path, limit: int = 0,
        max_tokens: int = 4096, judge: Endpoint | None = None,
        phase: str = "both", **_: Any) -> dict[str, Any]:
    if phase not in PHASES:
        raise RuntimeError(f"unknown phase {phase!r}; expected one of {', '.join(PHASES)}")

    if phase == "judge":
        if judge is None:
            raise RuntimeError(
                "--phase judge needs --judge-url: the point of the split is that the "
                "judge is a different model on the card the engine just gave up."
            )
        return _grade(judge, "external", judge.model, out_dir)

    gen = _generate(endpoint, data_dir, out_dir, limit, max_tokens)

    if phase == "generate":
        # Deliberately no "scores" key. An answer nobody has graded is not a
        # result, and a row with an empty score reads as a zero three tables
        # downstream. suite.py keeps this out of results.jsonl entirely.
        return {
            "task": "aalcr",
            "phase": "generate",
            "deferred": True,
            "n_samples": gen["total"] - gen["skipped"],
            "generations": gen["total"] - gen["skipped"],
            "errors": gen["errors"],
            "first_error": gen["first_error"],
            "skipped": gen["skipped"],
            "answers": str(out_dir / ANSWERS_FILE),
            "note": (f"{gen['answered']} answers stored, not yet judged; "
                     f"run --phase judge with a judge endpoint"),
        }

    grader = judge or endpoint
    mode = "external" if judge else "self"
    return _grade(grader, mode, judge.model if judge else "", out_dir)
