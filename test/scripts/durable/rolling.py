"""Acknowledge each logical edit on two stores while replacing the third."""
import os
from pathlib import Path
import re
import signal
import socket
import subprocess
import tempfile
import time

workers = {}


def wait_for(node, name):
    deadline = time.monotonic() + 20
    while not (node / name).exists():
        if workers[node].poll() is not None or time.monotonic() >= deadline:
            raise RuntimeError(f"{node} failed waiting for {name}")
        time.sleep(.01)


def start(node, lose=""):
    node.mkdir(exist_ok=True)
    for name in ("sock", "ready", "synced"):
        (node / name).unlink(missing_ok=True)
    workers[node] = subprocess.Popen(
        ["./bin/ec", "run", "test/scripts/durable/rolling.ec"],
        env=dict(os.environ, ROLLING=str(node), LOSE_REPLY=str(lose)))
    wait_for(node, "ready")


def stop(node):
    process = workers.pop(node)
    process.kill()
    assert process.wait(timeout=10) == -signal.SIGKILL


def call(node, command, lose=False):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(10)
        s.connect(str(node / "sock"))
        s.sendall((command + "\n").encode())
        if lose:
            wait_for(node, "synced")
            stop(node)
            assert s.recv(1) == b""
            return
        with s.makefile("r") as response:
            return response.readline().strip()


with tempfile.TemporaryDirectory() as root:
    nodes = [Path(root) / str(i) for i in range(3)]
    version = "root"
    try:
        for i, node in enumerate(nodes):
            start(node, 1 + i * 4)
        for turn in range(6):
            down, left, right = nodes
            missed = []
            for offset in range(4):
                n = 1 + turn * 4 + offset
                command = f"write/{n}/{version}"
                if offset == 0:
                    call(down, command, lose=True)
                version = call(left, command)
                assert re.fullmatch("[0-9a-f]{64}", version)
                assert call(right, command) == version
                assert call(right, f"read/0/{version}") == str(n)
                missed.append((command, version))
                left, right = right, left
            start(down, n + 9)
            assert call(down, f"read/0/{version}") == "behind"
            assert call(down, f"read/0/{missed[0][1]}") == str(n - 3)
            for command, expected in missed:
                assert call(down, command) == expected
            assert call(down, f"read/0/{version}") == str(n)
            nodes = nodes[1:] + nodes[:1]
    finally:
        for process in workers.values():
            process.kill()
            process.wait(timeout=10)
print("24 two-copy writes and reads, 6 lost replies, fenced stale reads and recovered peers passed")
