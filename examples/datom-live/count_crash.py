"""Stop the disposable count worker after sync and before acknowledgement."""
from pathlib import Path
import signal
import sys

from query_crash import wait_for, worker


if __name__ == "__main__":
    root = Path(sys.argv[1]).resolve()
    with worker(root, "copy-counts", "recover-counts.ec") as child:
        wait_for(root / "synced", child)
        child.kill()
        if child.wait(timeout=10) != -signal.SIGKILL:
            raise RuntimeError("Expected SIGKILL after sync")
    print("Stopped the copy process before it could acknowledge batch 10.")
