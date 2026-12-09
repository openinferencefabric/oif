#!/usr/bin/env python3
"""Fetch and pin the datasets the sandboxed suites score against (B-8).

Separate from the suites themselves because of where each half runs. The
compute node has no network - the sandbox takes its namespace away, and the
allocation may not have one to begin with - so every byte a suite needs must
already be on shared storage before the job starts. This runs on the login
node, once, and writes into a directory the job then binds read-only.

Every source is pinned to a revision, for the same reason versions.env pins
image digests: a benchmark whose dataset moved under it is not the benchmark
whose published numbers you are comparing against.

Standard library only (no huggingface_hub): the login node's interpreter is
3.9 and installing into it is not ours to do.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path

HF = "https://huggingface.co"


@dataclass(frozen=True)
class Asset:
    suite: str
    repo: str
    filename: str
    revision: str
    repo_type: str = "datasets"
    #: SciCode's numeric reference outputs are 1.05 GB; the rest are small
    note: str = ""

    def url(self) -> str:
        kind = f"{self.repo_type}/" if self.repo_type != "models" else ""
        return f"{HF}/{kind}{self.repo}/resolve/{self.revision}/{self.filename}"

    def dest(self, root: Path) -> Path:
        return root / self.suite / Path(self.filename).name


# Pinned sources. Where a benchmark's own distribution is not scriptable, the
# mirror is named here with the reason, rather than hidden in a download step.
ASSETS = [
    # IFBench ships its test jsonl inside the wheel (ifbench.data_path()), so
    # only the prompts that are not bundled are fetched here. Nothing: the
    # package is the dataset. Listed for the record.
    Asset(
        suite="scicode",
        repo="SciCode1/SciCode",
        filename="problems_all.jsonl",
        revision="main",
        note="80 main problems / 338 subproblems",
    ),
    Asset(
        suite="scicode",
        repo="arcee-train/scicode-test-data",
        filename="test_data.h5",
        revision="ce6a5cb782c96a699301df0f5a94e2231ad140d2",
        note="1.05 GB of reference outputs. Upstream ships this via a Google "
        "Drive folder, which is not scriptable and rate-limits; this is the "
        "mirror inspect_evals moved to for the same reason.",
    ),
    Asset(
        suite="aalcr",
        repo="ArtificialAnalysis/AA-LCR",
        filename="AA-LCR_Dataset.csv",
        revision="main",
        note="100 questions",
    ),
    Asset(
        suite="aalcr",
        repo="ArtificialAnalysis/AA-LCR",
        filename="extracted_text/AA-LCR_extracted-text.zip",
        revision="main",
        note="the document sets, ~100k tokens each",
    ),
]

# SciCode's problem file is published per split rather than as one file on
# some revisions; try these in order before giving up.
FALLBACKS = {
    "problems_all.jsonl": ["problems_test.jsonl", "problems_dev.jsonl"],
}


def download(url: str, dest: Path, token: str | None) -> tuple[bool, str]:
    dest.parent.mkdir(parents=True, exist_ok=True)
    req = urllib.request.Request(url, headers={"User-Agent": "oif-bench"})
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    tmp = dest.with_suffix(dest.suffix + ".part")
    try:
        with urllib.request.urlopen(req, timeout=120) as r:  # noqa: S310 - pinned https
            total = 0
            h = hashlib.sha256()
            with tmp.open("wb") as fh:
                while chunk := r.read(1 << 20):
                    fh.write(chunk)
                    h.update(chunk)
                    total += len(chunk)
        tmp.replace(dest)
        return True, f"{total / 1e6:.1f} MB  sha256:{h.hexdigest()[:16]}"
    except urllib.error.HTTPError as e:
        tmp.unlink(missing_ok=True)
        return False, f"HTTP {e.code}"
    except OSError as e:
        tmp.unlink(missing_ok=True)
        return False, str(e)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("root", help="directory to fill (shared storage, not node-local)")
    ap.add_argument("--suites", default="", help="comma-separated; default all")
    ap.add_argument("--token", default=None, help="HF token for gated repos")
    ap.add_argument("--force", action="store_true", help="re-download what is present")
    args = ap.parse_args()

    root = Path(args.root).resolve()
    want = {s.strip() for s in args.suites.split(",") if s.strip()}
    assets = [a for a in ASSETS if not want or a.suite in want]
    if not assets:
        print(f"no assets for suites {sorted(want)}", file=sys.stderr)
        return 2

    manifest: list[dict[str, object]] = []
    failed = 0
    for a in assets:
        dest = a.dest(root)
        if dest.exists() and not args.force:
            print(f"  {a.suite:<8} {dest.name:<24} present ({dest.stat().st_size / 1e6:.1f} MB)")
            manifest.append({"suite": a.suite, "file": str(dest), "revision": a.revision})
            continue
        names = [a.filename, *FALLBACKS.get(Path(a.filename).name, [])]
        for name in names:
            url = a.url().replace(a.filename, name)
            ok, detail = download(url, a.dest(root).with_name(Path(name).name), args.token)
            print(f"  {a.suite:<8} {Path(name).name:<24} {'ok' if ok else 'FAIL'}  {detail}")
            if ok:
                manifest.append(
                    {"suite": a.suite, "file": name, "revision": a.revision, "detail": detail}
                )
                break
        else:
            failed += 1
            print(f"  {a.suite:<8} {'':<24} none of {names} could be fetched")

    (root / "manifest.json").write_text(json.dumps(manifest, indent=2), encoding="utf-8")
    print(f"\n{len(manifest)} assets in {root}; {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
