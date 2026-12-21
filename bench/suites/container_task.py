#!/usr/bin/env python3
"""What a per-task container run may claim about its score (ADR-035).

This is not a suite. It is the piece every container-per-task suite shares,
and it exists because of the objection ADR-034 raised and ADR-035 had to
answer: *a substituted runtime can produce numbers that no longer compare with
the leaderboards these benchmarks exist for.*

Isolation was the easy half of that. The hard half is arithmetic. If 61 of a
benchmark's 80 tasks will run under Apptainer and 19 need root or the Docker
API, then "resolve rate 0.34" is a different quantity from the published
"resolve rate 0.34", and nothing downstream can tell them apart once it reaches
a table. Two rules follow, and they are the whole module:

  1. A task that cannot run is `unsupported`, with its reason - never a wrong
     answer. Scoring it zero would blame the model for a property of our
     cluster, which is the confusion `suite.py --list` exists to prevent.
  2. A score over a subset is not spelled the same as the published metric.
     When every task ran, the key is `resolve_rate`; when 61 of 80 ran, it is
     `resolve_rate_subset`, and `comparable` is false. A reader who compares
     the wrong pair has to do it on purpose.

The same rule already governs a floor (a failed generation counts as wrong, so
the number is a floor and the reader is told by how much) and AA-LCR's judge
(`judge_label`: "comparable" is a claim about *which* judge). This is that rule
for a third case.
"""
from __future__ import annotations

from dataclasses import dataclass
from typing import Any

#: Why a task image may be unrunnable here. These are properties of the
#: cluster, not of the model, and each one has to survive into the result.
UNSUPPORTED_REASONS = {
    "needs_root": "the task runs as root inside its container; Apptainer maps the "
                  "calling user and cannot grant it",
    "needs_docker_api": "the task drives the Docker daemon itself (docker-in-docker, "
                        "or a harness that creates containers per step)",
    "needs_network": "the task reaches a network service at run time; an allocation "
                     "has no network",
    "image_missing": "no converted image for this task; run bench/images.py convert "
                     "on the login node",
    "image_unpinned": "the task's image is not digest-pinned, so a score against it "
                      "compares with nothing (docs/RULES.md)",
}


@dataclass
class TaskOutcome:
    """One task: either it ran and was scored, or it could not run and why."""

    task_id: str
    #: "scored" or "unsupported"
    status: str
    #: set when status == "scored"
    passed: bool | None = None
    #: a key of UNSUPPORTED_REASONS, set when status == "unsupported"
    reason: str = ""
    seconds: float = 0.0
    detail: str = ""

    def __post_init__(self) -> None:
        if self.status not in ("scored", "unsupported"):
            raise ValueError(f"status must be scored or unsupported, not {self.status!r}")
        if self.status == "scored" and self.passed is None:
            raise ValueError(f"{self.task_id}: a scored task must say whether it passed")
        if self.status == "unsupported":
            if self.reason not in UNSUPPORTED_REASONS:
                raise ValueError(
                    f"{self.task_id}: unsupported needs a known reason, got {self.reason!r}. "
                    f"Known: {', '.join(sorted(UNSUPPORTED_REASONS))}")
            if self.passed is not None:
                # The single most important invariant in this file. A task that
                # could not run has no verdict, and a False here would travel
                # downstream as a failed task - which is exactly the lie.
                raise ValueError(
                    f"{self.task_id}: an unsupported task has no pass/fail verdict")

    def as_dict(self) -> dict[str, Any]:
        row: dict[str, Any] = {"task_id": self.task_id, "status": self.status,
                               "seconds": round(self.seconds, 2)}
        if self.status == "scored":
            row["passed"] = self.passed
        else:
            row["reason"] = self.reason
            row["why"] = UNSUPPORTED_REASONS[self.reason]
        if self.detail:
            row["detail"] = self.detail[:500]
        return row


def coverage_label(executable: int, total: int, suite: str) -> tuple[bool, str]:
    """Return (comparable, note) for a run that executed `executable` of `total`.

    Comparable means one thing only: comparable with the benchmark's published
    aggregate. A subset score is still perfectly comparable *between our own
    runs* - which is the question this suite exists to answer - and the note
    says so, because a reader who is told only "not comparable" will throw away
    a number that was fit for their purpose.
    """
    if total <= 0:
        return False, f"{suite}: no tasks were attempted"
    if executable == total:
        return True, ""
    return False, (
        f"{executable}/{total} tasks were executable under Apptainer on this cluster; "
        f"the rest could not run and are reported unsupported, not failed. This score "
        f"is over that subset: comparable between runs on the same subset, NOT with "
        f"published {suite} numbers."
    )


def summarise(outcomes: list[TaskOutcome], suite: str, metric: str = "resolve_rate",
              published: str = "") -> dict[str, Any]:
    """Turn per-task outcomes into the row a suite returns.

    `metric` is the benchmark's own name for its headline number. It is spelled
    exactly that way only when every task ran; otherwise it gains a `_subset`
    suffix, so a table cannot place the two in one column by accident.
    """
    total = len(outcomes)
    scored = [o for o in outcomes if o.status == "scored"]
    unsupported = [o for o in outcomes if o.status == "unsupported"]
    passed = sum(1 for o in scored if o.passed)
    comparable, note = coverage_label(len(scored), total, published or suite)

    key = metric if comparable else f"{metric}_subset"
    rate = round(passed / len(scored), 4) if scored else 0.0

    by_reason: dict[str, int] = {}
    for o in unsupported:
        by_reason[o.reason] = by_reason.get(o.reason, 0) + 1

    return {
        "task": suite,
        "sandbox": "apptainer",
        "tasks_total": total,
        "tasks_executable": len(scored),
        "tasks_unsupported": len(unsupported),
        "unsupported_by_reason": dict(sorted(by_reason.items())),
        "n_samples": len(scored),
        "scores": {key: rate, "tasks_passed": passed},
        "headline": key,
        "comparable": comparable,
        "note": note,
        "tasks": [o.as_dict() for o in outcomes],
    }


def classify(task_id: str, spec: dict[str, Any], image_ready: bool,
             image_pinned: bool = True) -> TaskOutcome | None:
    """Decide, before running anything, whether a task can run here.

    Returns an unsupported outcome, or None when the task should be attempted.
    Checking first matters: a task that needs the Docker API fails inside the
    container with a connection error that reads exactly like a flaky test.
    """
    if not image_pinned:
        return TaskOutcome(task_id, "unsupported", reason="image_unpinned")
    if not image_ready:
        return TaskOutcome(task_id, "unsupported", reason="image_missing")
    if spec.get("requires_root") or spec.get("user") in ("root", "0"):
        return TaskOutcome(task_id, "unsupported", reason="needs_root")
    if spec.get("requires_docker") or spec.get("docker_in_docker"):
        return TaskOutcome(task_id, "unsupported", reason="needs_docker_api")
    if spec.get("requires_network"):
        return TaskOutcome(task_id, "unsupported", reason="needs_network")
    return None
