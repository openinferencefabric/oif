#!/usr/bin/env python3
"""Carry keys the repo added into the cluster's own versions.env.

The cluster keeps its versions.env one level above bench/ - that is the file
oif-bench.sh reads - because its image pins differ from the repo's: the repo
pins gfx1100 builds, which are wrong for Instinct. So the cluster file cannot
simply be overwritten.

But when the repo ADDS a key, a new tool version, the cluster file does not
have it, and under `set -u` a missing key is not a default: it is a crash in
the middle of a run that waited hours for a node. This adds only the keys the
cluster file does not define yet and never touches one it does.

    merge_versions.py <cluster-versions.env> <repo-versions.env>
"""
from __future__ import annotations

import re
import sys

KEY = re.compile(r"\s*([A-Z_][A-Z0-9_]*)=")

# Keys that must NOT be carried over. The repo pins images for the lab's
# hardware - gfx1100 (W7900) and CUDA - and an Instinct node that silently
# picked one of those would run the wrong architecture's build instead of
# skipping the stack for want of an image. Image references and their digests
# belong to the cluster alone; tool versions are what we want to share.
SKIP = re.compile(r"(_IMAGE|_IMAGE_REPO|_SHA256|_REPO|_GIT|_REF|_BRANCH|_PRS|_ARCH)$")

# ... except these. The rule above is about *container images*, which are
# hardware-specific. A benchmark's dataset or source pin is not: it is the
# same everywhere, and it is the thing that makes a score comparable with a
# published one. These end in _GIT/_REF/_REPO only by naming, and without
# them `set -u` kills the job the moment oif-bench.sh reads one - the exact
# failure that cost campaign 10748 its quality half.
KEEP = re.compile(r"^(IFBENCH_|SCICODE_|AALCR_)")


def keys(path: str) -> dict[str, str]:
    out: dict[str, str] = {}
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                m = KEY.match(line)
                if m:
                    out[m.group(1)] = line.rstrip("\n")
    except OSError:
        pass
    return out


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__.strip().splitlines()[-1], file=sys.stderr)
        return 2
    cluster, repo = sys.argv[1], sys.argv[2]
    have, want = keys(cluster), keys(repo)
    missing = [
        k for k in want
        if k not in have and (KEEP.match(k) or not SKIP.search(k))
    ]
    if not missing:
        return 0
    with open(cluster, "a", encoding="utf-8") as f:
        f.write("\n# added from the repo versions.env by stage.sh sync\n")
        for k in missing:
            f.write(want[k] + "\n")
    print("   versions.env += " + ", ".join(missing))
    return 0


if __name__ == "__main__":
    sys.exit(main())
