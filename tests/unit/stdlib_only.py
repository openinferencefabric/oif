#!/usr/bin/env python3
"""Print the non-standard-library imports of a file, or nothing.

bench/*.py runs under the cluster's system interpreter, where nothing can be
installed, so a third-party import is a file that will not run where it has to.

Why this is a file and not three lines inlined in a test: it was inlined, it
used `sys.stdlib_module_names`, and the cluster runs Python 3.9 where that
attribute does not exist. The test sent stderr to /dev/null and compared the
(empty) stdout against "", so the assertion passed on every cluster run while
checking nothing at all - the same "a check that passes when nothing ran"
defect that the sandbox selftest was built to avoid, this time in the tests.

Resolving each name against the interpreter's own stdlib path works on 3.9 and
is strictly stronger: a module that exists only because something was pip
installed into site-packages is reported, where a name-list check would have
called it fine.
"""
import ast
import importlib.util
import sys
import sysconfig


def top_level_imports(path: str) -> set[str]:
    with open(path, encoding="utf-8") as fh:
        tree = ast.parse(fh.read())
    names = set()
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            names.update(a.name.split(".")[0] for a in node.names)
        elif isinstance(node, ast.ImportFrom) and node.level == 0 and node.module:
            names.add(node.module.split(".")[0])
    return names


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: stdlib_only.py FILE", file=sys.stderr)
        return 2
    stdlib = sysconfig.get_paths()["stdlib"]
    # site-packages lives INSIDE the stdlib path on both platforms
    # (.../Lib/site-packages, /usr/lib/python3.9/site-packages), so a
    # startswith(stdlib) test alone accepts every installed package - it did,
    # and reported a file importing numpy as clean. These are checked first.
    site = tuple(
        p for p in (sysconfig.get_paths().get("purelib"),
                    sysconfig.get_paths().get("platlib"))
        if p
    )
    # Python 3.10+ ships the authoritative list, and it is platform-independent:
    # `resource` is in it on Windows even though it cannot be imported there.
    # That matters, because sandbox.py imports `resource` behind a try/except
    # for exactly that reason, and resolving it on the staging host would
    # otherwise report a POSIX-only stdlib module as a third-party dependency.
    known = getattr(sys, "stdlib_module_names", frozenset())
    outside = []
    for name in sorted(top_level_imports(sys.argv[1])):
        if name in known or name in sys.builtin_module_names or name == "__future__":
            continue
        # 3.9 (the cluster) has no such list, so fall back to asking where the
        # module actually lives. Anything under the interpreter's own stdlib
        # path is fine; site-packages is not, and neither is unresolvable.
        try:
            spec = importlib.util.find_spec(name)
        except (ImportError, ValueError):
            spec = None
        if spec is None:
            outside.append(f"{name}(not found)")
            continue
        origin = spec.origin or ""
        if origin in ("built-in", "frozen"):
            continue
        if origin.startswith(site) or "site-packages" in origin or "dist-packages" in origin:
            outside.append(f"{name}({origin})")
            continue
        if origin.startswith(stdlib):
            continue
        outside.append(f"{name}({origin})")
    print(" ".join(outside))
    return 0


if __name__ == "__main__":
    sys.exit(main())
