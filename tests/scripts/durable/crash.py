"""Linux process-death matrix. Run from the checkout with a release ec and strace."""
import os
import pathlib
import signal
import subprocess
import tempfile

command = ["./bin/ec", "run", "tests/scripts/durable/fixture.ec"]

def run(root, phase, injection=None):
    env = dict(os.environ, STORE_DIR=str(root), PHASE=phase)
    prefix = [] if not injection else [
        "strace", "-qq", "-o", str(root / "syscalls"), "-e", f"inject={injection}"
    ]
    result = subprocess.run(prefix + command, env=env, timeout=30)
    expected = -signal.SIGKILL if injection else 0
    if result.returncode != expected:
        raise RuntimeError(f"{phase} {injection} exited {result.returncode}, expected {expected}")

for syscall, calls in [("rename", 3), ("ftruncate", 1), ("fdatasync", 1), ("fsync", 6)]:
    for occurrence in range(1, calls + 1):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            run(root, "seed")
            run(root, "compact", f"{syscall}:signal=SIGKILL:when={occurrence}")
            run(root, "verify")
            print("recovered", syscall, occurrence, flush=True)
