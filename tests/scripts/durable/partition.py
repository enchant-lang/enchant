"""Send private partition frames across fresh runtimes and retry lost work."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time

command = ["./bin/ec", "run", "tests/scripts/durable/partition.ec"]
with tempfile.TemporaryDirectory() as root:
    def environment(role, slot=0, interrupt="no"):
        return dict(os.environ, JOBS=root, ROLE=role, SLOT=str(slot), INTERRUPT=interrupt)

    def run(role, slot=0):
        subprocess.run(command, check=True, timeout=30, env=environment(role, slot))

    run("source")
    with subprocess.Popen(command, env=environment("worker", 1, "yes")) as worker:
        try:
            run("worker", 2)
            deadline = time.monotonic() + 20
            while not (Path(root) / "ready").exists():
                if worker.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError("worker did not finish computing its partition")
                time.sleep(0.02)
        finally:
            worker.kill()
            worker.wait(timeout=10)
        assert worker.returncode == -signal.SIGKILL
    assert not (Path(root) / "output-1").exists()
    run("worker", 0)
    run("worker", 1)
    run("merge")
    print("Partition crash, retry, duplicate, conflict and repartition passed")
