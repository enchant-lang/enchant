"""Linux process-death matrix. Run from the checkout with a release ec and strace."""
import os
import pathlib
import signal
import subprocess
import tempfile

command = ["./bin/ec", "run", "test/scripts/durable/fixture.ec"]

def run(root, phase, layout, injection=None):
    env = dict(os.environ, STORE_DIR=str(root), PHASE=phase, LAYOUT=layout)
    prefix = [] if not injection else [
        "strace", "-qq", "-o", str(root / "syscalls"), "-e", f"inject={injection}"
    ]
    result = subprocess.run(prefix + command, env=env, timeout=30)
    expected = -signal.SIGKILL if injection else 0
    if result.returncode != expected:
        raise RuntimeError(f"{phase} {injection} exited {result.returncode}, expected {expected}")

for layout, phase, renames, syncs in [
    ("legacy", "compact", 3, 6),
    ("ranges", "compact", 1, 6),
    ("ranges", "vacuum", 1, 6),
]:
    # Range publication also truncates the unpublished pack tail before appending.
    for syscall, calls in [("rename", renames), ("ftruncate", 1 if layout == "legacy" else 2),
                           ("fdatasync", 1), ("fsync", syncs)]:
        for occurrence in range(1, calls + 1):
            with tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                run(root, "seed", layout)
                run(root, phase, layout, f"{syscall}:signal=SIGKILL:when={occurrence}")
                run(root, "verify", layout)
                print("recovered", layout, phase, syscall, occurrence, flush=True)
