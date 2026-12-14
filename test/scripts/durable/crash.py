"""Linux process-death matrix. Run from the checkout with a release ec and strace."""
import os
import pathlib
import signal
import subprocess
import tempfile
import time

command = ["./bin/ec", "run", "test/scripts/durable/fixture.ec"]

def run(root, phase, layout, injection=None, wal_only=False):
    env = dict(os.environ, STORE_DIR=str(root), PHASE=phase, LAYOUT=layout, WAL_ONLY="yes" if wal_only else "no")
    prefix = [] if not injection else [
        "strace", "-qq", "-o", str(root / "syscalls"), "-e", f"inject={injection}"
    ]
    result = subprocess.run(prefix + command, env=env, timeout=30)
    expected = -signal.SIGKILL if injection else 0
    if result.returncode != expected:
        raise RuntimeError(f"{phase} {injection} exited {result.returncode}, expected {expected}")

def fresh_recovery():
    fixture = ["./bin/ec", "run", "test/scripts/durable/fresh_crash.ec"]
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, STORE_DIR=tmp)
        ack = pathlib.Path(tmp) / "ack"
        with subprocess.Popen(fixture, env=dict(env, PHASE="append")) as writer:
            try:
                deadline = time.monotonic() + 20
                while not ack.exists() or ack.read_bytes() != b"ok":
                    if writer.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("fresh writer failed before acknowledgment")
                    time.sleep(.01)
            finally:
                writer.kill()
            if writer.wait(timeout=10) != -signal.SIGKILL:
                raise RuntimeError("fresh writer was not killed")
        subprocess.run(fixture, env=dict(env, PHASE="recover"), check=True, timeout=30)
        print("fresh counter, indexes and projections survived SIGKILL after ack", flush=True)


fresh_recovery()

for layout, phase, renames, syncs, data_syncs, wal_only in [
    ("ranges", "compact", 1, 7, 3, True),
    ("paged-ranges", "compact", 1, 7, 3, True),
    ("paged-ranges", "compact", 1, 6, 1, False),
    ("paged-ranges", "vacuum", 1, 6, 1, False),
    ("legacy", "compact", 3, 6, 1, False),
    ("ranges", "compact", 1, 6, 1, False),
    ("ranges", "vacuum", 1, 6, 1, False),
]:
    # Range publication also truncates the unpublished pack tail before appending.
    for syscall, calls in [("rename", renames), ("ftruncate", 1 if layout == "legacy" else 2),
                           ("fdatasync", data_syncs), ("fsync", syncs)]:
        for occurrence in range(1, calls + 1):
            with tempfile.TemporaryDirectory() as tmp:
                root = pathlib.Path(tmp)
                run(root, "seed", layout, wal_only=wal_only)
                run(root, phase, layout, f"{syscall}:signal=SIGKILL:when={occurrence}")
                run(root, "verify", layout)
                print("recovered", layout, "initial" if wal_only else phase, syscall, occurrence, flush=True)
