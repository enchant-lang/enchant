"""Check simulated disk failures on the synthetic range store from the Enchant root."""
import os
import subprocess
import tempfile
from pathlib import Path
from itertools import product

command = ["./bin/ec", "run", "tests/scripts/durable/fixture.ec"]
for layout in ("legacy", "ranges", "paged-ranges"):
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, STORE_DIR=tmp, LAYOUT=layout)
        trace = Path(tmp) / "sync-trace"
        subprocess.run(["strace", "-qq", "-o", str(trace), "-e", "trace=fdatasync",
                        "-e", "inject=fdatasync:error=EIO:when=2", *command],
                       env=dict(env, PHASE="sync-error"), check=True, timeout=30)
        assert "INJECTED" in trace.read_text()
        subprocess.run(command, env=dict(env, PHASE="sync-reopen"), check=True, timeout=30)
        print(layout, "failed sync fenced and reopened")

cases = [("pwrite64", "ENOSPC", 1), ("rename", "ENOSPC", 1),
         *(("fsync", "EIO", i) for i in range(3, 7)),
         ("ftruncate", "EIO", 2), ("fdatasync", "EIO", 1)]
for layout, phase in product(("ranges", "paged-ranges"), ("compact", "vacuum")):
    for call, error, occurrence in cases:
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, STORE_DIR=tmp, LAYOUT=layout)
            subprocess.run(command, env=dict(env, PHASE="seed"), check=True, timeout=30)
            trace = Path(tmp) / "trace"
            fault = f"inject={call}:error={error}:when={occurrence}"
            r = subprocess.run(["strace", "-qq", "-o", str(trace), "-e", fault, *command],
                               env=dict(env, PHASE=phase), capture_output=True, timeout=30)
            if r.returncode != 1 or "INJECTED" not in trace.read_text():
                raise RuntimeError((layout, phase, fault, r.returncode, r.stderr))
            subprocess.run(command, env=dict(env, PHASE="verify"), check=True, timeout=30)
            print(layout, phase, fault, "reported and recovered")
