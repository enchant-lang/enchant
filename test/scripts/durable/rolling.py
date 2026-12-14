"""Acknowledge each logical edit on two stores while replacing the third."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import signal
import socket
from statistics import median
import subprocess
import tempfile
import time

workers = {}
previous = os.environ.get("ROLLING_PREVIOUS")
probe = []
extended = os.environ.get("DATOM_ROLLING") == "extended"
turns, writes, reads = (100, 10, 9) if extended else (6, 4, 1)
times, gaps = [], []
by_kind = {kind: [] for kind in ('read', 'lost_reply_write', 'offline_write', 'catchup_write')}
deadline_ms = 30000


def completed(start, kind):
    now = time.monotonic()
    latency = (now - start) * 1000
    assert latency < deadline_ms, latency
    if times:
        gaps.append((now - times[-1][0]) * 1000)
    times.append((now, latency))
    by_kind[kind].append(latency)


def wait_for(node, name):
    deadline = time.monotonic() + 20
    while not (node / name).exists():
        if workers[node].poll() is not None or time.monotonic() >= deadline:
            raise RuntimeError(f"{node} failed waiting for {name}")
        time.sleep(.01)


def start(node, lose="", prior=False):
    node.mkdir(exist_ok=True)
    for name in ("sock", "ready", "synced"):
        (node / name).unlink(missing_ok=True)
    workers[node] = subprocess.Popen(
        ["./bin/ec", "run", "test/scripts/durable/rolling.ec"],
        cwd=previous if prior else None,
        env=dict(os.environ, ROLLING=str(node), LOSE_REPLY=str(lose),
                 ENCHANT_NATIVE_BIN=os.environ["ROLLING_PREVIOUS_BIN"] if prior
                 else os.environ.get("ENCHANT_NATIVE_BIN", "")))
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


def restart(node, lose, prior, first, version, first_n):
    start(node, lose, prior)
    assert call(node, f"read/0/{version}") == "behind"
    assert call(node, f"read/0/{first}") == str(first_n)


def catch_up(node, missed, version, n):
    # The last edit was acknowledged while this process was alive and stale.
    assert call(node, f"read/0/{version}") == "behind"
    for command, expected in missed:
        assert call(node, command) == expected
    assert call(node, f"read/0/{version}") == str(n)


def serve_until(recovery, left, version, n):
    while not recovery.done():
        begin = time.monotonic()
        assert call(left, f"read/0/{version}") == str(n)
        probe.append((time.monotonic() - begin) * 1000)
        assert probe[-1] < deadline_ms
        time.sleep(.01)
    recovery.result()


with tempfile.TemporaryDirectory() as root, ThreadPoolExecutor(max_workers=1) as pool:
    nodes = [Path(root) / str(i) for i in range(3)]
    version = "root"
    try:
        for i, node in enumerate(nodes):
            start(node, 1 + i * writes, bool(previous))
        for turn in range(turns):
            down, left, right = nodes
            missed = []
            first_n = 1 + turn * writes
            for offset in range(writes):
                n = first_n + offset
                if offset == writes - 1:
                    # Bring the stale peer online before the final two-copy write.
                    prior = bool(previous and turn >= turns // 2)
                    recovery = pool.submit(restart, down, first_n + len(nodes) * writes,
                                           prior, missed[0][1], version, first_n)
                    serve_until(recovery, left, version, n - 1)
                command = f"write/{n}/{version}"
                begin = time.monotonic()
                if offset == 0:
                    call(down, command, lose=True)
                version = call(left, command)
                assert re.fullmatch("[0-9a-f]{64}", version)
                assert call(right, command) == version
                kind = ("lost_reply_write" if offset == 0 else
                        "catchup_write" if offset == writes - 1 else "offline_write")
                completed(begin, kind)
                for j in range(reads):
                    begin = time.monotonic()
                    assert call(right if j % 2 == 0 else left, f"read/0/{version}") == str(n)
                    completed(begin, 'read')
                missed.append((command, version))
                left, right = right, left
            recovery = pool.submit(catch_up, down, missed, version, n)
            serve_until(recovery, left, version, n)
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
assert probe
print("During recovery", len(probe), "verified reads, maximum ms", max(probe),
      "upgrade and rollback", bool(previous))

assert len(by_kind["catchup_write"]) == turns
for kind, samples in by_kind.items():
    ordered = sorted(samples)
    print(kind, "count", len(samples), "median_ms", median(ordered),
          "p99_ms", ordered[int(.99 * (len(samples) - 1))], "max_ms", ordered[-1])
