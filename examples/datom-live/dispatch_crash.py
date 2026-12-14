"""Supervise dispatch.ec. Only markers cross the controller boundary."""
from pathlib import Path
import signal
import tempfile

from query_crash import wait_for, worker


def dispatch(directory, phase):
    return worker(directory, phase, "dispatch.ec")


def run(root):
    east, west = root / "east", root / "west"
    east.mkdir()
    west.mkdir()
    (east / "peer.sock").symlink_to(west / "source.sock")
    with dispatch(west, "writer") as live:
        wait_for(west / "listening", live)
        for phase in ("saved", "revoked"):
            with dispatch(east, phase) as victim:
                wait_for(east / phase, live, victim)
                victim.kill()
                if victim.wait(timeout=10) != -signal.SIGKILL:
                    raise RuntimeError("Expected SIGKILL")
            (west / f"down-{phase}").touch()
            wait_for(west / f"accepted-{phase}", live)
        with dispatch(east, "verify") as reader:
            for child in (reader, live):
                if child.wait(timeout=90) != 0:
                    raise RuntimeError("Dispatch verification failed")
    print("Both interruptions verified in fresh processes.")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        run(Path(directory).resolve())
