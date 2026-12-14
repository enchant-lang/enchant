"""Rehearse a gateway handoff using disposable, trusted Unix processes."""
import os
import signal
import subprocess
from contextlib import contextmanager
from pathlib import Path
import tempfile

from query_crash import wait_for, worker


def gateway(root, role):
    return worker(root, role, "gateways.ec")


@contextmanager
def browser(root, reader):
    if os.getenv("DATOM_BROWSER_TEST") != "1":
        yield
        return
    path = root / "browser.sock"
    wait_for(path, reader)
    with subprocess.Popen(["node", "examples/datom-live/counts.cjs", "--live", str(path)]) as child:
        try:
            yield
            if child.wait(timeout=15) != 0:
                raise RuntimeError("Browser worker failed")
        finally:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()


def reopen(root):
    with gateway(root, "reopen") as old:
        if old.wait(timeout=90) != 0:
            raise RuntimeError("Stale gateway recovery failed")


def run(root):
    with gateway(root, "witness") as witness:
        wait_for(root / "ready", witness)
        with gateway(root, "east") as east:
            wait_for(root / "active", witness, east)
            with gateway(root, "west") as west, gateway(root, "reader") as reader, browser(root, reader):
                # Either stop after confirmed fencing, or kill before promotion.
                fault = os.getenv("DATOM_GATEWAY_FAIL")
                reopen_during_handoff = fault in ("recover-grant", "approved")
                kill_point = "queued" if reopen_during_handoff or fault in ("1", "move", "revoke") else "fenced"
                if fault == "slow":
                    kill_point = "confirmed"
                wait_for(root / kill_point, witness, east, west, reader)
                east.kill()
                if east.wait(timeout=10) != -signal.SIGKILL:
                    raise RuntimeError("Expected SIGKILL")
                # The reader can distinguish a reaped process from a broken
                # socket. Only this disposable run can see the marker.
                if kill_point == "fenced" or (fault == "1" and os.getenv("DATOM_GATEWAY_UNCONFIRMED") != "1"):
                    (root / "down").touch()
                if reopen_during_handoff:
                    wait_for(root / "answered", witness, west, reader)
                    if fault == "approved":
                        with gateway(root, "isolated") as isolated:
                            wait_for(root / "intent", witness, west, reader, isolated)
                            isolated.kill()
                            if isolated.wait(timeout=10) != -signal.SIGKILL:
                                raise RuntimeError("Expected SIGKILL after durable intent")
                    reopen(root)
                if west.wait(timeout=90) != 0:
                    raise RuntimeError("Replacement failed")
                if reader.wait(timeout=15) != 0:
                    raise RuntimeError("Reader failed")
        if not reopen_during_handoff:
            reopen(root)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        run(Path(directory).resolve())
