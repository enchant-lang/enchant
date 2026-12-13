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
extended = os.environ.get("DATOM_ROLLING") == "extended"
turns, writes, reads = (100, 10, 9) if extended else (6, 4, 1)
times, gaps = [], []
deadline_ms = 30000


def completed(start):
    now = time.monotonic()
    latency = (now - start) * 1000
    assert latency < deadline_ms, latency
    if times:
        gaps.append((now - times[-1][0]) * 1000)
    times.append((now, latency))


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
            start(node, 1 + i * writes)
        for turn in range(turns):
            down, left, right = nodes
            missed = []
            for offset in range(writes):
                n = 1 + turn * writes + offset
                command = f"write/{n}/{version}"
                begin = time.monotonic()
                if offset == 0:
                    call(down, command, lose=True)
                version = call(left, command)
                assert re.fullmatch("[0-9a-f]{64}", version)
                assert call(right, command) == version
                completed(begin)
                for j in range(reads):
                    begin = time.monotonic()
                    assert call(right if j % 2 == 0 else left, f"read/0/{version}") == str(n)
                    completed(begin)
                missed.append((command, version))
                left, right = right, left
            start(down, n + 2 * writes + 1)
            assert call(down, f"read/0/{version}") == "behind"
            assert call(down, f"read/0/{missed[0][1]}") == str(n - writes + 1)
            for command, expected in missed:
                assert call(down, command) == expected
            assert call(down, f"read/0/{version}") == str(n)
            nodes = nodes[1:] + nodes[:1]
            if (turn + 1) % 10 == 0:
                print("Replacements", turn + 1, "completed", len(times), flush=True)
    finally:
        for process in workers.values():
            process.kill()
            process.wait(timeout=10)
latencies = sorted(v for _, v in times)
assert len(times) == turns * writes * (1 + reads)
print(turns * writes, "two-copy writes,", turns * writes * reads, "reads,", turns,
      "lost replies, fenced stale reads and recovered peers passed")
print("p99_ms", latencies[int(.99 * (len(times) - 1))], "max_ms", max(latencies),
      "max_gap_including_restart_ms", max(gaps))
