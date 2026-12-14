"""Process supervisor for publication.ec. All Datom operations stay in Enchant."""
from contextlib import contextmanager
import os
from pathlib import Path
import subprocess
import tempfile
import time


@contextmanager
def worker(directory, phase, ready):
    env = dict(os.environ, DATOM_PUBLICATION_PHASE=phase, RELAY_DIR=str(directory))
    with subprocess.Popen(["./bin/ec", "run", "examples/datom-live/publication.ec"],
                          env=env) as child:
        try:
            deadline = time.monotonic() + 30
            while not (directory / ready).exists():
                if child.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError(f"{phase} did not reach {ready}")
                time.sleep(0.02)
            yield
        finally:
            child.kill()
            child.wait()


def recover(root):
    # Separate directories keep the old publisher's local files out of recovery.
    witness, old, new = (root / name for name in ("witness", "old", "new"))
    for directory in (witness, old, new):
        directory.mkdir()
    for directory in (old, new):
        (directory / "pub-peer.sock").symlink_to(witness / "pub-voter.sock")

    with worker(witness, "witness", "pub-id"):
        with worker(old, "old", "pub-cut"):
            print("Majority accepted. Killing publisher before its cache write.", flush=True)
    # Both processes are gone. Keep the witness store and drop stale readiness.
    (witness / "pub-voter.sock").unlink(missing_ok=True)
    (witness / "pub-id").unlink()
    with worker(witness, "witness", "pub-id"):
        env = dict(os.environ, DATOM_PUBLICATION_PHASE="new", RELAY_DIR=str(new))
        subprocess.run(["./bin/ec", "run", "examples/datom-live/publication.ec"],
                       env=env, check=True, timeout=30)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as scratch:
        recover(Path(scratch).resolve())
