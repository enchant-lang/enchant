"""Two durable writers, independent TLS identities, death inside a repair page."""
from contextlib import contextmanager, ExitStack
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import time


def wait_for(path, children):
    deadline = time.monotonic() + 30
    while not path.exists():
        if any(child.poll() is not None for child in children) or time.monotonic() > deadline:
            raise RuntimeError(f"failed waiting for {path.name}")
        time.sleep(0.025)


def worker(node, phase):
    return subprocess.Popen(["./bin/ec", "run", "test/scripts/durable/attribute_peer.ec"],
                            env=dict(os.environ, RELAY_DIR=str(root), NODE=node, PHASE=phase),
                            start_new_session=True)


def stop(proc):
    if proc.poll() is None:
        os.killpg(proc.pid, signal.SIGKILL)
    proc.wait(timeout=5)


def run(node, phase):
    proc = worker(node, phase)
    try:
        if proc.wait(timeout=30):
            raise RuntimeError(f"{node} failed {phase}")
    finally:
        stop(proc)


@contextmanager
def serving(node, phase):
    other = "A" if node == "B" else "B"
    with ExitStack() as stack:
        source = worker(node, phase)
        stack.callback(stop, source)
        ready = root / (node + ".ready")
        wait_for(ready, [source])
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            port = str(probe.getsockname()[1])
        for role, identity, pin, suffix in [("serve", node, other, ".out"), ("pull", other, node, ".pull")]:
            relay = subprocess.Popen([
                sys.executable, "scripts/datom-relay", role, "--attributes", "--stream", ready.read_text(),
                "--host", "127.0.0.1", "--port", port, "--socket", root / (node + suffix),
                "--cert", root / (identity + ".crt"), "--key", root / (identity + ".key"),
                "--peer", root / (pin + ".pin")], start_new_session=True)
            stack.callback(stop, relay)
            if role == "serve":
                # This readiness connection intentionally closes before TLS.
                deadline = time.monotonic() + 5
                while True:
                    try:
                        with socket.create_connection(("127.0.0.1", int(port)), timeout=1):
                            break
                    except ConnectionRefusedError:
                        if relay.poll() is not None or time.monotonic() > deadline:
                            raise
                        time.sleep(0.025)
            else:
                wait_for(root / (node + suffix), [source, relay])
        yield


with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    for name in ("A", "B", "C"):
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ed25519", "-noenc", "-days", "1",
                        "-subj", "/CN=" + name, "-addext", "subjectAltName=IP:127.0.0.1",
                        "-keyout", root / (name + ".key"), "-out", root / (name + ".crt")], check=True)
        (root / (name + ".pin")).write_bytes((root / (name + ".crt")).read_bytes())
    with serving("A", "write"):
        # Rotate the expected server certificate on an existing relay.
        (root / "A.pin").write_bytes((root / "C.crt").read_bytes())
        run("B", "wrong-pin")
        (root / "A.pin").write_bytes((root / "A.crt").read_bytes())
        child = worker("B", "interrupt")
        try:
            wait_for(root / "partial", [child])
        finally:
            stop(child)
        if child.returncode != -signal.SIGKILL:
            raise RuntimeError("expected interrupted page")
        run("B", "resume")
    # Reopen B as the source with its recovered store. A must have stopped first.
    with serving("B", "resend"):
        run("A", "return")
    for name in ("A", "B"):
        run(name, "reopen")
    print("Two TLS writers converged to 7 after a mid-page SIGKILL, reverse repair and reopen")
