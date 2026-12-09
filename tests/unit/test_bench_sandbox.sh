#!/bin/bash
# B-8: the execution sandbox. This is the component that stands between a shared compute node and whatever a language
# model decided to write, so the properties it claims are asserted here rather than trusted: no network, a read-only
# root, a writable scratch directory, a memory cap, a timeout - and, above all, that it REFUSES to run at all when it
# cannot isolate. A sandbox that silently degrades to running the code anyway produces results that look identical to
# sandboxed ones, which is the worst failure available to it.
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

PY=
for c in python3 python; do
  command -v "$c" >/dev/null 2>&1 || continue
  "$c" -c "import sys; sys.exit(0)" >/dev/null 2>&1 && { PY=$(command -v "$c"); break; }
done
[ -n "$PY" ] || { echo "      SKIP: no working python"; finish; }

SB=$ROOT/bench/sandbox.py

# ---------------------------------------------------------------- always true
# These hold with or without bwrap, because they are about the harness refusing
# to lie, not about the isolation itself.

# it must not import anything outside the standard library: it runs under the
# cluster's system interpreter, where nothing can be installed
mods=$("$PY" -c "
import ast, sys
src = open('$SB', encoding='utf-8').read()
names = set()
for n in ast.walk(ast.parse(src)):
    if isinstance(n, ast.Import):
        names.update(a.name.split('.')[0] for a in n.names)
    elif isinstance(n, ast.ImportFrom) and n.level == 0 and n.module:
        names.add(n.module.split('.')[0])
print(' '.join(sorted(names - set(sys.stdlib_module_names))))
" 2>/dev/null)
eq "$mods" "" "sandbox.py must be standard library only"

# without bwrap and without the explicit override, it raises rather than running
out=$(PATH=/nonexistent "$PY" "$SB" --selftest 2>&1)
rc=$?
[ "$rc" = 0 ] && fail "selftest must not pass with no sandbox available"
# On Linux the reason is "no bwrap, and here is the override"; on the laptop
# that stages the run it is "no POSIX resource limits". Either way it must
# refuse and say why - never fall through to running the code.
grep -qE "OIF_SANDBOX_UNSAFE|no POSIX resource limits" <<< "$out" ||
  fail "refusal must name the reason: $out"

if ! command -v bwrap >/dev/null 2>&1; then
  echo "      SKIP: bwrap not installed; isolation assertions need a Linux host with bubblewrap"
  echo "      (the refusal path above was still checked)"
  finish
fi

# ------------------------------------------------------- the isolation itself
out=$("$PY" "$SB" --selftest --python "$PY" 2>&1)
eq "$?" "0" "selftest should pass where bwrap is available: $out"
for check in runs no_network no_dns home_readonly scratch_writable timeout_enforced memory_capped; do
  grep -qE "^ +$check +pass" <<< "$out" || fail "$check must pass: $out"
done

# a run reports what actually isolated it, so a result can never be mistaken
# for a sandboxed one after the fact
cat > "$SANDBOX/hello.py" <<'EOF'
print("ran")
EOF
out=$("$PY" "$SB" --run "$SANDBOX/hello.py" --python "$PY" --workdir "$SANDBOX/w1" 2>&1)
grep -q '"sandboxed": true' <<< "$out" || fail "a bwrap run must record sandboxed=true: $out"
grep -q '"backend": "bwrap"' <<< "$out" || fail "a bwrap run must record its backend: $out"
grep -q '"rc": 0' <<< "$out" || fail "hello.py should exit 0: $out"

# network really is gone, not merely firewalled
cat > "$SANDBOX/net.py" <<'EOF'
import socket
try:
    socket.create_connection(("1.1.1.1", 53), timeout=5)
    print("REACHED")
except OSError as e:
    print("blocked", type(e).__name__)
EOF
out=$("$PY" "$SB" --run "$SANDBOX/net.py" --python "$PY" --workdir "$SANDBOX/w2" 2>&1)
grep -q REACHED <<< "$out" && fail "sandboxed code reached the network: $out"

# an infinite loop is killed, and says so rather than looking like a crash
cat > "$SANDBOX/spin.py" <<'EOF'
while True:
    pass
EOF
out=$("$PY" "$SB" --run "$SANDBOX/spin.py" --python "$PY" --workdir "$SANDBOX/w3" --timeout 5 2>&1)
grep -q '"timed_out": true' <<< "$out" || fail "a spinning program must be recorded as timed out: $out"

# writes land in the scratch directory and nowhere else
cat > "$SANDBOX/write.py" <<'EOF'
open("inside.txt", "w").write("x")
try:
    open("/etc/oif-escape", "w").close()
    print("ESCAPED")
except OSError:
    print("contained")
EOF
out=$("$PY" "$SB" --run "$SANDBOX/write.py" --python "$PY" --workdir "$SANDBOX/w4" 2>&1)
grep -q ESCAPED <<< "$out" && fail "sandboxed code wrote outside its scratch directory: $out"
[ -f "$SANDBOX/w4/inside.txt" ] || fail "the scratch directory must be writable and must persist"

finish
