"""Kill a writer at the handoff. Reopen without a clean close."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

command = ["./bin/ec", "run", "tests/scripts/durable/consent.ec"]


def check(kind, scenario):
    with tempfile.TemporaryDirectory() as directory:
        env = dict(os.environ, SCENARIO=scenario, STORE_KIND=kind, STORE_DIR=directory)
        with subprocess.Popen(command, env=dict(env, PHASE="dispatch"),
                              start_new_session=True) as proc:
            try:
                deadline = time.monotonic() + 45
                while not (Path(directory) / "sent").exists():
                    if proc.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError(f"{kind} never reached the handoff")
                    time.sleep(0.02)
            finally:
                if proc.poll() is None:
                    os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=10)
            if proc.returncode != -signal.SIGKILL:
                raise RuntimeError(f"unexpected writer exit {proc.returncode}")
        subprocess.run(command, env=dict(env, PHASE="recover"), check=True, timeout=45)
        if (Path(directory) / "verified").read_text() != scenario:
            raise RuntimeError("missing recovery receipt")
        print(kind, scenario, "survived SIGKILL")


for adapter in ("ec", "durable", "ranges", "paged-ranges"):
    for case in ("spend", "refresh", "replica", "handoff"):
        check(adapter, case)
