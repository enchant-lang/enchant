"""Rehearse a gateway handoff using disposable, trusted Unix processes."""
from pathlib import Path
import os
import signal
import tempfile

from query_crash import wait_for, worker


def gateway(root, role):
    return worker(root, role, "gateways.ec")


def run(root):
    with gateway(root, "witness") as witness:
        wait_for(root / "ready", witness)
        with gateway(root, "east") as east:
            wait_for(root / "active", witness, east)
            with gateway(root, "west") as west, gateway(root, "reader") as reader:
                # Either stop after confirmed fencing, or kill before promotion.
                kill_point = "queued" if os.getenv("DATOM_GATEWAY_FAIL") == "1" else "fenced"
                wait_for(root / kill_point, witness, east, west, reader)
                east.kill()
                if east.wait(timeout=10) != -signal.SIGKILL:
                    raise RuntimeError("Expected SIGKILL")
                if kill_point == "fenced":
                    (root / "down").touch()
                if west.wait(timeout=90) != 0:
                    raise RuntimeError("Replacement failed")
                if reader.wait(timeout=15) != 0:
                    raise RuntimeError("Reader failed")
        with gateway(root, "reopen") as old:
            if old.wait(timeout=90) != 0:
                raise RuntimeError("Stale gateway recovery failed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        run(Path(directory).resolve())
