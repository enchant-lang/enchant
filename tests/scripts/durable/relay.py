"""Drive real Enchant cluster frames through an isolated process and disk relay."""
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import time

command = ["./bin/ec", "run", "tests/scripts/durable/relay.ec"]
with tempfile.TemporaryDirectory() as root:
    env = dict(os.environ, RELAY_DIR=root)
    subprocess.run(command, env=dict(env, PHASE="source"), timeout=60, check=True)
    # Delivery must be possible solely from captured messages.
    shutil.rmtree(Path(root) / "source")
    with subprocess.Popen(command, env=dict(env, PHASE="partial"), start_new_session=True) as child:
        try:
            deadline = time.monotonic() + 30
            while not (Path(root) / "partial").exists():
                if child.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("follower never committed the first three patches")
                time.sleep(0.02)
        finally:
            if child.poll() is None:
                os.killpg(child.pid, signal.SIGKILL)
            child.wait(timeout=10)
        if child.returncode != -signal.SIGKILL:
            raise RuntimeError(f"unexpected follower exit {child.returncode}")
    for phase in ("retry", "finish"):
        subprocess.run(command, env=dict(env, PHASE=phase), timeout=60, check=True)
    print("Cluster frames, interrupted delivery, replay, move and retraction passed")
