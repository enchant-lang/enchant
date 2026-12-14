"""Restart both sides of a private count transfer after a lost reply."""
from pathlib import Path
import signal
import sys

from query_crash import wait_for, worker


if __name__ == "__main__":
    root = Path(sys.argv[1]).resolve()
    # The KVM rehearsal replaces this private link with the pinned TLS relay.
    (root / "pull.sock").symlink_to("source.sock")
    (root / "restore.sock").symlink_to("checkpoint.sock")
    for phase in ("copy-counts", "recover-counts"):
        (root / "source.sock").unlink(missing_ok=True)
        (root / "checkpoint.sock").unlink(missing_ok=True)
        if phase == "recover-counts":
            with worker(root, "offline-counts", "recover-counts.ec") as offline:
                if offline.wait(timeout=90) != 0:
                    raise RuntimeError("Offline resume failed")
        with worker(root, "serve-counts", "recover-counts.ec") as source:
            wait_for(root / "source.sock", source)
            with worker(root, phase, "recover-counts.ec") as child:
                if phase == "copy-counts":
                    wait_for(root / "synced", source, child)
                    child.kill()
                    if child.wait(timeout=10) != -signal.SIGKILL:
                        raise RuntimeError("Expected SIGKILL after sync")
                    print("Stopped the copy before it acknowledged batch 10.", flush=True)
                elif child.wait(timeout=90) != 0:
                    raise RuntimeError("Count recovery failed")
            if phase == "recover-counts":
                with worker(root, "replace-counts", "recover-counts.ec") as fresh:
                    if fresh.wait(timeout=90) != 0:
                        raise RuntimeError("Checkpoint restore failed")

    (root / "window-peer.sock").symlink_to("window-voter.sock")
    with worker(root, "window-witness", "recover-counts.ec") as witness:
        wait_for(root / "window-id", witness)
        for stage in ("offer", "reserve", "cut", "pending", "retry", "finish"):
            with worker(root, f"window-{stage}", "recover-counts.ec") as host:
                if stage == "cut":
                    wait_for(root / "window-retired", host, witness)
                    host.kill()
                    if host.wait(timeout=10) != -signal.SIGKILL:
                        raise RuntimeError("Expected SIGKILL after retirement")
                elif host.wait(timeout=60) != 0:
                    raise RuntimeError(f"Count rotation failed at {stage}")
