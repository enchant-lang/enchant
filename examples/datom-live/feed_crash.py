"""Supervise only the private workers started by feed-crash.ec."""
from pathlib import Path
import signal
from tempfile import TemporaryDirectory

from query_crash import wait_for, worker


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        root = Path(directory)
        with worker(root, "hold", "feed-crash.ec") as child:
            wait_for(root / "held", child)
            child.kill()
            if child.wait(timeout=10) != -signal.SIGKILL:
                raise RuntimeError("Expected SIGKILL between pages")
            print("Stopped the mirror while waiting for page two.", flush=True)
        for phase in ("recover", "verify"):
            with worker(root, phase, "feed-crash.ec") as child:
                if child.wait(timeout=90) != 0:
                    raise RuntimeError(f"Mirror {phase} failed")
