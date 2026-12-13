"""Kill a writer inside the effect callback. Reopen without a clean close."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

command = ["./bin/ec", "run", "test/scripts/durable/consent.ec"]
for kind in ("ec", "durable"):
    with tempfile.TemporaryDirectory() as directory:
        env = dict(os.environ, STORE_KIND=kind, STORE_DIR=directory)
        with subprocess.Popen(command, env=dict(env, PHASE="dispatch"),
                              start_new_session=True) as proc:
            try:
                deadline = time.monotonic() + 45
                while not (Path(directory) / "sent").exists():
                    if proc.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError(f"{kind} never entered the effect callback")
                    time.sleep(0.02)
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=10)
            if proc.returncode != -signal.SIGKILL:
                raise RuntimeError(f"unexpected writer exit {proc.returncode}")
        subprocess.run(command, env=dict(env, PHASE="recover"), check=True, timeout=45)
        print(kind, "spent decision survived SIGKILL")
