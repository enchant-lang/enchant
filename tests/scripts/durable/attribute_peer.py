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


def worker(node, phase, chain=False):
    env = dict(os.environ, RELAY_DIR=str(root), NODE=node, PHASE=phase)
    env["DATOM_VM_SESSION"] = "chain" if chain else "independent"
    return subprocess.Popen(["./bin/ec", "run", "tests/scripts/durable/attribute_peer.ec"],
                            env=env,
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
def serving(node, phase, connected=True, chain=False):
    with ExitStack() as stack:
        # This fixture owns the directory. Reuse paths only after stop().
        for suffix in (".ready", ".control", ".out"):
            (root / (node + suffix)).unlink(missing_ok=True)
        source = worker(node, phase, chain)
        stack.callback(stop, source)
        ready = root / (node + ".ready")
        wait_for(ready, [source])
        if connected:
            stack.enter_context(link(node))
        yield source


@contextmanager
def link(node):
    other = "A" if node == "B" else "B"
    ready = root / (node + ".ready")
    with ExitStack() as stack:
        (root / (node + ".pull")).unlink(missing_ok=True)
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
                wait_for(root / (node + suffix), [relay])
        yield


def commands(**requests):
    # Send every command before reading any reply, including cyclic pulls.
    with ExitStack() as stack:
        sockets = {}
        for node, cmd in requests.items():
            sock = stack.enter_context(socket.socket(socket.AF_UNIX))
            sock.settimeout(25)
            sock.connect(str(root / (node + ".control")))
            sock.sendall((cmd + "\n").encode())
            sockets[node] = sock
        answers = []
        for node, sock in sockets.items():
            with sock.makefile("rb") as stream:
                reply = stream.readline(128)
                if not reply.endswith(b"\n"):
                    raise RuntimeError(f"lost {node} reply to {requests[node]}")
                answers.append(reply.decode().strip())
        return answers


def both(cmd):
    return commands(A=cmd, B=cmd)


def expect(actual, expected):
    if actual != expected:
        raise RuntimeError(f"expected {expected}, got {actual}")


def converge(check):
    # Each accepted edit also extends the receiver's local history.
    # Require another complete round after both report zero sampled lag.
    quiet = False
    for _ in range(12):
        done = both("pull") == ["0", "0"]
        if done and quiet:
            a, b = both(check)
            expect(a, b)
            expect(len(a), 64)
            return a
        quiet = done
    raise RuntimeError("bounded repair failed to quiesce")


def rolling(chain):
    with serving("A", "live", connected=False, chain=chain) as first:
        with serving("B", "live", connected=False, chain=chain):
            commands(A="seed")
            with link("A"):
                expect(commands(B="pull"), ["0"])
            both("branch")
            expect(both("offline"), ["offline", "offline"])
            expect(both("read"), ["1", "2"])
            if chain:
                # Kill B after staging but before delivery, as in the VM drill.
                queued, = commands(B="queue")
                expect(len(queued), 64)
                expect(commands(B="pending"), ["1"])
        # B was killed without closing. A continues to take writes.
        expect(commands(A="4"), ["5"])
        with serving("B", "live", connected=False, chain=chain):
            expect(commands(B="read"), ["2"])
            if chain:
                expect(commands(B="pending"), ["1"])
            expect(commands(B="8"), ["10"])
            if chain:
                expect(commands(B="tip"), [queued])
                expect(commands(B="pending"), ["0"])
                expect(commands(B="8"), ["10"])
            with link("A"), link("B"):
                both("pull")
                commands(A="16", B="32")
                converge("conflict")
                commands(B="resolve")
                final = converge("verified")
                if chain:
                    tip, = commands(A="tip")
                    expect(len(tip), 64)
                stop(first)
                expect(commands(B="read"), ["63"])
                with serving("A", "live", connected=False, chain=chain):
                    if chain:
                        expect(commands(A="tip"), [tip])
                    expect(both("verified"), [final, final])
                    expect(both("pull"), ["0", "0"])
    mode = "causal with queued retry" if chain else "independent"
    print(f"Bidirectional TLS ({mode}), partition writes, two replacements, conflict resolution and signed replay passed")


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
    for chain in (False, True):
        root = Path(directory) / ("causal" if chain else "rolling")
        root.mkdir(mode=0o700)
        for name in ("A", "B"):
            for ext in (".crt", ".key", ".pin"):
                (root / (name + ext)).hardlink_to(root.parent / (name + ext))
        rolling(chain)
