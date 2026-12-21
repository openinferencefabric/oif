#!/usr/bin/env python3
"""Convert per-task benchmark images to Apptainer, from pinned digests (ADR-035).

Four benchmarks score a model by running each task in its own container. Two
facts about this cluster decide how that has to work:

  * a compute node has no network, so nothing can be pulled inside an
    allocation. Conversion happens HERE, on the login node, beforehand.
  * nothing may be pinned by tag (docs/RULES.md). `ghcr.io/x/y:latest` is a
    different image next week, and a score against it is a score against an
    unknown. Every entry in the manifest is `repo@sha256:...`.

So the flow is three steps, and only the middle one needs the internet:

    python3 bench/images.py resolve --suite <s> --ref <tag-ref> [...]   # tag -> digest
    python3 bench/images.py convert --suite <s>                        # digest -> SIF
    python3 bench/images.py status  --suite <s>                        # what is ready

`verify` is the one that runs in CI: it fails if any entry is not digest-pinned.

A note on formats. `--format sif` produces the single-file image this cluster
already uses. It cannot be *executed* on the login node - that needs either a
setuid Apptainer or squashfuse, and this site has neither - but it converts and
it runs inside an allocation, which is where tasks run anyway. `--format
sandbox` produces an extracted directory, which needs no squashfs and therefore
runs anywhere, at the cost of disk and inodes. If a compute node ever reports
"squashfuse not found" too, that is the escape hatch.

Standard library only, so it runs under the cluster's system interpreter.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "bench" / "task-images.json"
DEFAULT_IMAGE_DIR = Path(os.environ.get("OIF_IMAGE_DIR", Path.home() / "oifbench" / "images"))

#: a reference that is safe to score against: a repository and a content digest
PINNED = re.compile(r"^(?P<repo>[a-z0-9][a-z0-9._/-]*(?::[0-9]+)?[a-z0-9._/-]*)"
                    r"@sha256:(?P<digest>[0-9a-f]{64})$")

#: no personal details go to a public registry; this is what it is told instead
USER_AGENT = "oif-bench/1.0 (+benchmark image resolver)"


class ImageError(RuntimeError):
    """Something about an image reference or its conversion is wrong."""


# ------------------------------------------------------------------- manifest

def load() -> dict:
    if not MANIFEST.is_file():
        return {"suites": {}}
    with MANIFEST.open(encoding="utf-8") as fh:
        return json.load(fh)


def save(data: dict) -> None:
    MANIFEST.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def suite_entry(data: dict, suite: str, create: bool = False) -> dict:
    suites = data.setdefault("suites", {})
    if suite not in suites:
        if not create:
            raise ImageError(
                f"no suite {suite!r} in {MANIFEST.name}. Known: "
                f"{', '.join(sorted(suites)) or '(none yet)'}")
        suites[suite] = {"harness": "", "images": {}}
    return suites[suite]


def sif_name(ref: str) -> str:
    """The on-disk name of a converted image, carrying its digest.

    The digest is in the filename on purpose: it is the only way to look at an
    images directory and know what is in it. This matches the name B-7 already
    gives the engine image.
    """
    m = PINNED.match(ref)
    if not m:
        raise ImageError(f"not digest-pinned, refusing to name a file for it: {ref}")
    repo = m.group("repo").replace("/", "_").replace(":", "-")
    return f"{repo}@sha256_{m.group('digest')}"


# ------------------------------------------------------------ digest resolver

def _registry_and_repo(ref: str) -> tuple[str, str, str]:
    """Split `[registry/]repo[:tag]` the way a registry client does."""
    name, _, tag = ref.partition(":")
    if "/" in tag:  # the colon belonged to a registry port, not a tag
        name, tag = ref, ""
    tag = tag or "latest"
    head, _, rest = name.partition("/")
    if rest and ("." in head or ":" in head or head == "localhost"):
        return head, rest, tag
    # Docker Hub, where a bare name means the `library` namespace
    return "registry-1.docker.io", name if "/" in name else f"library/{name}", tag


def _get(url: str, headers: dict[str, str]) -> tuple[int, dict, bytes]:
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, **headers})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:  # noqa: S310 - https registry
            return resp.status, dict(resp.headers), resp.read()
    except urllib.error.HTTPError as e:
        return e.code, dict(e.headers or {}), e.read()


def resolve_digest(ref: str) -> str:
    """Ask the registry what `ref` points at right now, and pin that.

    Anonymous pull tokens only. This runs on the login node, by hand, and the
    answer is written into the manifest - so the network is needed exactly
    once per image, never during a scored run.
    """
    if PINNED.match(ref):
        return ref
    registry, repo, tag = _registry_and_repo(ref)
    accept = ", ".join((
        "application/vnd.oci.image.index.v1+json",
        "application/vnd.oci.image.manifest.v1+json",
        "application/vnd.docker.distribution.manifest.list.v2+json",
        "application/vnd.docker.distribution.manifest.v2+json",
    ))
    url = f"https://{registry}/v2/{repo}/manifests/{tag}"
    status, headers, body = _get(url, {"Accept": accept})
    if status == 401:
        challenge = headers.get("Www-Authenticate", "") or headers.get("WWW-Authenticate", "")
        realm = re.search(r'realm="([^"]+)"', challenge)
        service = re.search(r'service="([^"]+)"', challenge)
        if not realm:
            raise ImageError(f"{ref}: registry wants auth and offered no realm: {challenge}")
        token_url = f"{realm.group(1)}?scope=repository:{repo}:pull"
        if service:
            token_url += f"&service={service.group(1)}"
        tstatus, _th, tbody = _get(token_url, {})
        if tstatus != 200:
            raise ImageError(f"{ref}: anonymous pull token refused ({tstatus})")
        token = json.loads(tbody).get("token") or json.loads(tbody).get("access_token")
        status, headers, body = _get(url, {"Accept": accept, "Authorization": f"Bearer {token}"})
    if status != 200:
        raise ImageError(f"{ref}: registry returned {status}: {body[:200].decode(errors='replace')}")
    digest = headers.get("Docker-Content-Digest") or headers.get("docker-content-digest")
    if not digest:
        raise ImageError(f"{ref}: registry returned no Docker-Content-Digest header")
    # keep the reference as the caller wrote it, minus its tag, plus the digest
    base = ref.split("@")[0]
    if ":" in base.rsplit("/", 1)[-1]:  # a tag, not a registry port
        base = base.rsplit(":", 1)[0]
    return f"{base}@{digest}"


# ------------------------------------------------------------------ conversion

def convert_one(ref: str, image_dir: Path, fmt: str = "sif", force: bool = False) -> Path:
    if not PINNED.match(ref):
        raise ImageError(
            f"refusing to convert an unpinned reference: {ref}\n"
            f"  resolve it first: python3 bench/images.py resolve --ref {ref}")
    image_dir.mkdir(parents=True, exist_ok=True)
    name = sif_name(ref)
    out = image_dir / (f"{name}.sif" if fmt == "sif" else name)
    if out.exists() and not force:
        return out
    argv = ["apptainer", "build"]
    if fmt == "sandbox":
        argv.append("--sandbox")
    argv += [str(out), f"docker://{ref}"]
    env = {
        **os.environ,
        "APPTAINER_CACHEDIR": os.environ.get(
            "APPTAINER_CACHEDIR", str(Path.home() / ".apptainer" / "cache")),
        "APPTAINER_TMPDIR": os.environ.get(
            "APPTAINER_TMPDIR", str(Path.home() / ".apptainer" / "tmp")),
    }
    proc = subprocess.run(argv, env=env, check=False)  # noqa: S603 - argv built here
    if proc.returncode != 0:
        raise ImageError(
            f"apptainer build failed for {ref} (rc={proc.returncode}).\n"
            "  This step needs the network, so it belongs on the LOGIN node;\n"
            "  inside an allocation there is nothing to pull from.")
    return out


def image_path(ref: str, image_dir: Path) -> Path | None:
    """Where a converted image would be, if it has been converted."""
    name = sif_name(ref)
    for candidate in (image_dir / f"{name}.sif", image_dir / name):
        if candidate.exists():
            return candidate
    return None


# ------------------------------------------------------------------- commands

def cmd_verify(_args: argparse.Namespace) -> int:
    data = load()
    bad = []
    total = 0
    for suite, entry in sorted(data.get("suites", {}).items()):
        for task, ref in sorted(entry.get("images", {}).items()):
            total += 1
            if not PINNED.match(ref):
                bad.append(f"{suite}/{task}: {ref}")
    for line in bad:
        print(f"  NOT PINNED  {line}")
    print(f"task images: {total - len(bad)}/{total} digest-pinned")
    if bad:
        print("  docs/RULES.md: every image tag is pinned; a tag is a different\n"
              "  image next week and a score against it compares with nothing.")
    return 1 if bad else 0


def cmd_status(args: argparse.Namespace) -> int:
    data = load()
    image_dir = Path(args.image_dir)
    suites = [args.suite] if args.suite else sorted(data.get("suites", {}))
    missing = ready = 0
    for suite in suites:
        entry = suite_entry(data, suite)
        images = entry.get("images", {})
        print(f"\n{suite}  ({entry.get('harness') or 'harness not recorded'})  "
              f"{len(images)} task image(s)")
        if not images:
            print("  none recorded yet - run `resolve` against the harness's task list")
        for task, ref in sorted(images.items()):
            here = image_path(ref, image_dir)
            ready += bool(here)
            missing += not here
            print(f"  {task:<34} {'ready' if here else 'MISSING':<8} {ref}")
    print(f"\n{ready} ready, {missing} to convert, in {image_dir}")
    return 0


def cmd_resolve(args: argparse.Namespace) -> int:
    data = load()
    entry = suite_entry(data, args.suite, create=True)
    if args.harness:
        entry["harness"] = args.harness
    refs = list(args.ref)
    if args.refs_file:
        for line in Path(args.refs_file).read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                refs.append(line)
    if not refs:
        raise ImageError("give --ref REF (repeatable) or --refs-file FILE")
    rc = 0
    for item in refs:
        task, _, ref = item.partition("=")
        if not ref:
            task, ref = item.split("/")[-1].split(":")[0].split("@")[0], item
        try:
            pinned = resolve_digest(ref)
        except (ImageError, OSError) as e:
            print(f"  {task:<34} FAILED   {e}")
            rc = 1
            continue
        entry.setdefault("images", {})[task] = pinned
        print(f"  {task:<34} pinned   {pinned}")
    save(data)
    print(f"wrote {MANIFEST}")
    return rc


def cmd_convert(args: argparse.Namespace) -> int:
    data = load()
    entry = suite_entry(data, args.suite)
    images = entry.get("images", {})
    if not images:
        print(f"{args.suite}: nothing to convert - no images recorded. Run `resolve` first.")
        return 1
    image_dir = Path(args.image_dir)
    rc = 0
    todo = sorted(images.items())[: args.limit or None]
    for i, (task, ref) in enumerate(todo, 1):
        print(f"== [{i}/{len(todo)}] {task}  {ref}")
        try:
            out = convert_one(ref, image_dir, fmt=args.format, force=args.force)
        except ImageError as e:
            print(f"   FAILED: {e}")
            rc = 1
            continue
        size = out.stat().st_size if out.is_file() else -1
        print(f"   {out}  {size >> 20 if size >= 0 else '?'} MiB")
    return rc


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd")

    p = sub.add_parser("verify", help="every entry is digest-pinned (CI)")
    p.set_defaults(fn=cmd_verify)

    p = sub.add_parser("status", help="which task images are converted")
    p.add_argument("--suite")
    p.add_argument("--image-dir", default=str(DEFAULT_IMAGE_DIR))
    p.set_defaults(fn=cmd_status)

    p = sub.add_parser("resolve", help="tag -> digest, on the login node (needs network)")
    p.add_argument("--suite", required=True)
    p.add_argument("--harness", default="")
    p.add_argument("--ref", action="append", default=[],
                   help="REF or TASK=REF; repeatable")
    p.add_argument("--refs-file", default="")
    p.set_defaults(fn=cmd_resolve)

    p = sub.add_parser("convert", help="digest -> SIF, on the login node (needs network)")
    p.add_argument("--suite", required=True)
    p.add_argument("--image-dir", default=str(DEFAULT_IMAGE_DIR))
    p.add_argument("--format", default="sif", choices=["sif", "sandbox"])
    p.add_argument("--limit", type=int, default=0)
    p.add_argument("--force", action="store_true")
    p.set_defaults(fn=cmd_convert)

    args = ap.parse_args()
    if not args.cmd:
        ap.print_help()
        return 2
    try:
        return args.fn(args)
    except ImageError as e:
        print(f"images: {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
