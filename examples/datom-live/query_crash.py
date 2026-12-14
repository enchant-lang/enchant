"""Supervise query-crash.ec. The controller never reads a Datom store."""
from contextlib import contextmanager
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time


@contextmanager
def worker(directory, phase, program="query-crash.ec"):
    env = dict(os.environ, DATOM_QUERY_DIR=str(directory), DATOM_QUERY_PHASE=phase)
    with subprocess.Popen(["./bin/ec", "run", f"examples/datom-live/{program}"],
                          env=env) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=10)


def wait_for(marker, *children):
    deadline = time.monotonic() + 90
    while not marker.exists():
        for child in children:
            if child.poll() is not None:
                raise RuntimeError(f"Worker exited before {marker.name} with {child.returncode}")
        if time.monotonic() >= deadline:
            raise TimeoutError(marker.name)
        time.sleep(0.025)


def run(root):
    east, west = root / "east", root / "west"
    for local, remote in ((east, west), (west, east)):
        local.mkdir()
        (local / "peer.sock").symlink_to(remote / "source.sock")
    with worker(east, "east") as live:
        wait_for(east / "listening", live)
        for n, phase in enumerate(("before", "after"), 2):
            with worker(west, phase) as victim:
                wait_for(west / phase, live, victim)
                victim.kill()
                if victim.wait(timeout=10) != -signal.SIGKILL:
                    raise RuntimeError("Expected SIGKILL")
            print(f"West stopped {phase} query commit", flush=True)
            (east / f"down-{n}").touch()
            wait_for(east / f"accepted-{n}", live)
        with worker(west, "west") as recovered:
            wait_for(west / "listening", live, recovered)
            (east / "pull").touch()
            for child in (live, recovered):
                if child.wait(timeout=90) != 0:
                    raise RuntimeError("Query verification failed")

    for directory in (east, west):
        with worker(directory, "verify") as child:
            if child.wait(timeout=90) != 0:
                raise RuntimeError("Reopen failed")
    if (east / "edits").read_bytes() != (west / "edits").read_bytes():
        raise RuntimeError("Replicas disagree on the edit set")
    if (east / "order").read_bytes() == (west / "order").read_bytes():
        raise RuntimeError("Expected independent commit orders")
    print("Fresh readers verified identical edits in different orders.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        run(Path(directory).resolve())
