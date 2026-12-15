"""Discard one real TLS reply and substitute an older one in a private fixture."""
from contextlib import ExitStack
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import time

from query_crash import wait_for, worker


def run_peer(root, phase):
    return worker(root, phase, "lost-reply.ec")


def stop(child):
    if child.poll() is None:
        child.kill()
    child.wait(timeout=10)


def link(root, stack, endpoint):
    for name in ("east", "west"):
        subprocess.run(["openssl", "req", "-x509", "-newkey", "ed25519", "-noenc",
                        "-days", "1", "-subj", "/CN=" + name, "-addext", "subjectAltName=IP:127.0.0.1",
                        "-keyout", root / (name + ".key"), "-out", root / (name + ".crt")], check=True)
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    for role, name, peer, path in [("serve", "west", "east", "west.sock"),
                                   ("pull", "east", "west", "relay.sock")]:
        relay = subprocess.Popen([sys.executable, "scripts/datom-relay", role, "--edits",
                                  "--stream", endpoint, "--host", "127.0.0.1", "--port", str(port),
                                  "--socket", root / path, "--cert", root / (name + ".crt"),
                                  "--key", root / (name + ".key"), "--peer", root / (peer + ".crt")])
        stack.callback(stop, relay)
        if role == "pull":
            wait_for(root / path, relay)
        else:
            deadline = time.monotonic() + 10
            while True:
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=1):
                        break
                except ConnectionRefusedError:
                    if relay.poll() is not None or time.monotonic() > deadline:
                        raise
                    time.sleep(0.02)


def line(sock, limit):
    with sock.makefile("rb") as stream:
        data = stream.readline(limit)
    if not data.endswith(b"\n"):
        raise RuntimeError("Incomplete relay exchange")
    return data


def attempt(root, listener, phase, stale=None):
    # This proxy stands between East and its local relay. An injected
    # failure happens only after a full reply has crossed the TLS link.
    with run_peer(root, phase) as sender:
        with listener.accept()[0] as client, socket.socket(socket.AF_UNIX) as upstream:
            client.settimeout(20)
            upstream.settimeout(20)
            upstream.connect(str(root / "relay.sock"))
            request = line(client, 262144)
            upstream.sendall(request)
            reply = line(upstream, 512)
            if phase != "lost":
                client.sendall(stale if stale is not None else reply)
        if sender.wait(timeout=30):
            raise RuntimeError(f"Failed delivery check in {phase}")
        return request, reply


def run(root):
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket(socket.AF_UNIX))
        listener.bind(str(root / "sender.sock"))
        listener.settimeout(30)
        listener.listen(1)
        west = stack.enter_context(run_peer(root, "west-live"))
        wait_for(root / "west-live", west)
        endpoint = (root / "west-live").read_text()
        link(root, stack, endpoint)
        first = attempt(root, listener, "lost")
        wait_for(root / "busy", west)
        if first != attempt(root, listener, "busy-retry"):
            raise RuntimeError("First edit or receipt changed")
        second = attempt(root, listener, "stale", first[1])
        if first[0] == second[0] or first[1] == second[1]:
            raise RuntimeError("Expected distinct edits and receipts")
        wait_for(root / "persisted", west)
        stop(west)
        (root / "west.sock").unlink(missing_ok=True)
        with run_peer(root, "west-restart") as recovered:
            wait_for(root / "west-restart", recovered)
            if (root / "west-restart").read_text() != endpoint:
                raise RuntimeError("Wrong recovered endpoint")
            if second != attempt(root, listener, "restart-retry") or recovered.wait(timeout=30):
                raise RuntimeError("Failed to recover the second edit")
        print("Both histories contain exactly two edits and ten hours after lost and stale replies.")


if __name__ == "__main__":
    if not shutil.which("openssl"):
        print("Add OpenSSL 3 to PATH to run the lost-reply TLS example.", flush=True)
        sys.exit(1)
    with tempfile.TemporaryDirectory() as directory:
        run(Path(directory))
