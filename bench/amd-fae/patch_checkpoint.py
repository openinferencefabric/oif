#!/usr/bin/env python3
"""Declared, reversible fixes to a cached checkpoint's config (B-5/B-8).

Sometimes a published checkpoint will not load, not because anything is wrong
with its weights but because the engine resolves a module under a different
name than the checkpoint's metadata uses. Editing a checkpoint by hand to get
past that is how a benchmark number stops being reproducible: the next person
has a different file and no idea why their score differs.

So every fix lives in OVERRIDES below, with the symptom it cures and the
evidence that it changes no numerics. Applying one is idempotent, keeps the
original beside the patched file, and prints exactly what changed.

    python3 bench/amd-fae/patch_checkpoint.py --list
    python3 bench/amd-fae/patch_checkpoint.py --repo <hf-repo> [--hf-home DIR]
    python3 bench/amd-fae/patch_checkpoint.py --repo <hf-repo> --revert

A note on the HF cache: `snapshots/<rev>/config.json` is normally a SYMLINK
into `blobs/<sha256>`, which is content-addressed and may be shared. Writing
through that symlink would silently corrupt the blob for every revision
pointing at it, so the symlink is replaced with a real file instead. Getting
this wrong is not a small mistake, which is why it is handled here once rather
than in whatever shell command someone reaches for next.

Standard library only.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
from pathlib import Path

#: repo -> what to change, why, and why it is safe.
OVERRIDES: dict[str, dict] = {
    "RedHatAI/NVIDIA-Nemotron-3.5-Super-VL-120B-A12B-FP8": {
        "symptom": (
            "ValueError: compressed-tensors embeddings only support weight-only INT "
            "group/channel (WNA16) quantization, got: num_bits=8 type='float' ... "
            "raised from VocabParallelEmbedding while building nemotron_h"
        ),
        "cause": (
            "the checkpoint's compressed-tensors `ignore` list exempts the embedding as "
            "`re:.*backbone\\.embeddings$`, which is the name the TENSOR has. vLLM's "
            "nemotron_h.py builds that module as `...backbone.embed_tokens` and matches "
            "`ignore` against the MODULE prefix, so the exemption never fires. The "
            "catch-all group `re:^(?!.*mtp\\.).+$` then claims the embedding and hands "
            "VocabParallelEmbedding an FP8 scheme it does not implement."
        ),
        "evidence_it_changes_no_numerics": (
            "language_model.backbone.embeddings.weight is BF16 [131072, 4096] in the "
            "safetensors index and has NO weight_scale companion, while genuinely "
            "quantized layers are F8_E4M3 plus a *_scale. The embedding is unquantized "
            "on disk either way; this only lets vLLM resolve it as the BF16 layer it is."
        ),
        "why_not_upgrade_vllm": (
            "the precision comparison is against campaign 10916, which ran NVFP4 on this "
            "exact image. Changing the engine version to fix a name match would change "
            "the thing being compared."
        ),
        "add_ignore": ["re:.*embed_tokens$"],
    },
}

BACKUP_SUFFIX = ".oif-original"
MARKER = "_oif_patched"


def snapshot_config(repo: str, hf_home: Path) -> Path:
    cache = hf_home / "hub" / ("models--" + repo.replace("/", "--"))
    snaps = sorted((cache / "snapshots").glob("*"))
    if not snaps:
        raise SystemExit(f"no snapshot for {repo} under {cache}")
    cfg = snaps[-1] / "config.json"
    if not cfg.exists():
        raise SystemExit(f"no config.json at {cfg}")
    return cfg


def _materialise(cfg: Path) -> None:
    """Turn a symlink-into-blobs into a real file, so blobs stay untouched."""
    if cfg.is_symlink():
        real = cfg.resolve()
        cfg.unlink()
        shutil.copy2(real, cfg)
        print(f"   detached from the shared blob ({real.name}); edits stay local")


def _ignore_lists(cfg_data: dict) -> list[list]:
    """Every quantization_config.ignore in the file, at any nesting depth.

    This model nests one copy under `language_model` and keeps another at the
    top level, and vLLM reads the nested one. Patching only the first found
    would look like it worked and change nothing.
    """
    found = []

    def walk(node):
        if isinstance(node, dict):
            q = node.get("quantization_config")
            if isinstance(q, dict) and isinstance(q.get("ignore"), list):
                found.append(q["ignore"])
            for v in node.values():
                walk(v)
        elif isinstance(node, list):
            for v in node:
                walk(v)

    walk(cfg_data)
    return found


def apply(repo: str, hf_home: Path, revert: bool = False) -> int:
    spec = OVERRIDES.get(repo)
    if spec is None:
        print(f"no declared override for {repo}; nothing to do")
        return 0
    cfg = snapshot_config(repo, hf_home)
    backup = cfg.with_name(cfg.name + BACKUP_SUFFIX)

    if revert:
        if not backup.is_file():
            print(f"no backup at {backup}; nothing to revert")
            return 1
        shutil.copy2(backup, cfg)
        print(f"reverted {cfg} from {backup.name}")
        return 0

    if not backup.exists():
        _materialise(cfg)
        shutil.copy2(cfg, backup)
        print(f"   original kept at {backup.name}")
    else:
        _materialise(cfg)

    data = json.loads(cfg.read_text(encoding="utf-8"))
    lists = _ignore_lists(data)
    if not lists:
        print("   no quantization_config.ignore found - checkpoint changed shape?")
        return 1
    added = 0
    for lst in lists:
        for pat in spec["add_ignore"]:
            if pat not in lst:
                lst.append(pat)
                added += 1
    data[MARKER] = {"repo": repo, "added_ignore": spec["add_ignore"],
                    "cause": spec["cause"]}
    cfg.write_text(json.dumps(data, indent=2) + "\n", encoding="utf-8")
    print(f"   {len(lists)} ignore list(s) in the config; added {added} pattern(s)")
    print(f"   {cfg}")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--repo")
    ap.add_argument("--hf-home", default=os.environ.get(
        "HF_HOME", str(Path.home() / "oifbench" / "hf")))
    ap.add_argument("--revert", action="store_true")
    ap.add_argument("--list", action="store_true")
    args = ap.parse_args()
    if args.list or not args.repo:
        for repo, spec in OVERRIDES.items():
            print(f"\n{repo}")
            print(f"  symptom : {spec['symptom'][:100]}...")
            print(f"  cause   : {spec['cause'][:100]}...")
            print(f"  adds    : {spec['add_ignore']}")
        return 0
    return apply(args.repo, Path(args.hf_home), revert=args.revert)


if __name__ == "__main__":
    sys.exit(main())
