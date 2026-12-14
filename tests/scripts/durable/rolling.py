"""Acknowledge each logical edit on two stores while replacing the third."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import signal
import socket
from statistics import median
import subprocess
import tempfile
from threading import Barrier, Event, Lock
import time

workers = {}
previous = os.environ.get("ROLLING_PREVIOUS")
previous_bin = os.environ.get("ROLLING_PREVIOUS_BIN")
probe = []
overlap = []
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
    return now


def wait_for(node, name):
    deadline = time.monotonic() + 20
    while not (node / name).exists():
        if workers[node].poll() is not None or time.monotonic() >= deadline:
            raise RuntimeError(f"{node} failed waiting for {name}")
        time.sleep(.01)


def old_checkout(root):
    # Pin the libraries to the binary while using the same wire fixture on both.
    libraries = (Path(previous) if previous else
                 Path(previous_bin).resolve().parents[1] / "share/enchant-native")
    path = Path(root) / "prior"
    path.mkdir()
    compact = (libraries / "runtime/bootstrap/core.ec").exists()
    for name in (("packages", "runtime/bootstrap") if compact else ("packages", "priv", "src")):
        shutil.copytree(libraries / name, path / name)
    for name in ("bin/ec", "tests/scripts/durable/rolling.ec",
                 "tests/scripts/durable/fresh_crash.ec", "tests/scripts/durable/id_transition.ec"):
        (path / name).parent.mkdir(exist_ok=True, parents=True)
        shutil.copy2(name, path / name)
    if not compact:
        # The old executable resolves the legacy library roots and bootstrap.
        (path / "bin/ec").write_text(
            '#!/usr/bin/env bash\nexport ENCHANT_CORE_BL="$PWD/priv/boot/core.bl"\n'
            'exec "$ENCHANT_NATIVE_BIN" "$@"\n')
        (path / "env.ec").write_text(
            '{:paths ["src" "packages/datom/src" "priv/lib" "priv/std"]}\n')
        for file in (path / "tests/scripts/durable").glob("*.ec"):
            source = file.read_text()
            for current, legacy in (("datom.store.durable", "datom.store-durable"),
                                    ("datom.change.current", "datom.current"),
                                    ("datom.schema.basis", "datom.attr-basis"),
                                    ("ec.io.files/", "ec.io.fs/"),
                                    ("ec.system.process/", "ec.runtime.process/")):
                source = source.replace(current, legacy)
            file.write_text(source)
    return path


def fresh_recovery(old):
    fixture = ["./bin/ec", "run", "tests/scripts/durable/fresh_crash.ec"]
    with tempfile.TemporaryDirectory() as tmp:
        env = dict(os.environ, STORE_DIR=tmp)
        ack = Path(tmp) / "ack"
        with subprocess.Popen(fixture, env=dict(env, PHASE="append")) as writer:
            try:
                deadline = time.monotonic() + 20
                while not ack.exists() or ack.read_bytes() != b"ok":
                    if writer.poll() is not None or time.monotonic() >= deadline:
                        raise RuntimeError("fresh writer failed before acknowledgment")
                    time.sleep(.01)
            finally:
                writer.kill()
            if writer.wait(timeout=10) != -signal.SIGKILL:
                raise RuntimeError("fresh writer was not killed")
        # A rollback must read the new frame and write with the previous
        # libraries. Then upgrade again and advance past the older write.
        recovery = dict(env, PHASE="recover")
        if old:
            recovery["ENCHANT_NATIVE_BIN"] = previous_bin
        subprocess.run(fixture, cwd=old, env=recovery, check=True, timeout=30)
        subprocess.run(fixture, env=dict(env, PHASE="resume"), check=True, timeout=30)
        print("fresh counter, indexes and projections survived SIGKILL after ack", flush=True)


def start(node, lose="", prior=False):
    node.mkdir(exist_ok=True)
    for name in ("sock", "ready", "synced"):
        (node / name).unlink(missing_ok=True)
    workers[node] = subprocess.Popen(
        ["./bin/ec", "run", "tests/scripts/durable/rolling.ec"],
        cwd=old if prior else None,
        env=dict(os.environ, ROLLING=str(node), LOSE_REPLY=str(lose),
                 ENCHANT_NATIVE_BIN=previous_bin if prior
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


class Reader:
    """Continuously read the latest two-copy floor, including during conflict resolution."""

    def __init__(self):
        self.lock = Lock()
        self.done = Event()
        self.node = None
        self.floor = None
        self.last = None
        self.issued = 0
        self.samples = []
        self.gaps = []
        self.conflicts = 0

    def route(self, node):
        # Drain any in-flight request before killing its process. Switching
        # the target must not stall the reader during the subsequent restart.
        with self.lock:
            self.node = node

    def acknowledge(self, version, n):
        if self.floor is None:
            self.last = time.monotonic()
        self.floor = (version, n)

    def run(self):
        while not self.done.wait(.02):
            with self.lock:
                floor = self.floor
                if floor is None:
                    continue
                version, minimum = floor
                begin = time.monotonic()
                values = call(self.node, f"sample/0/{version}").split(",")
                end = time.monotonic()
            numbered = [int(v) for v in values if v.isdigit()]
            assert len(numbered) == 1 and minimum <= numbered[0] <= self.issued, (minimum, values)
            if len(values) > 1:
                assert len(values) == 2 and f"local-{1 + ((numbered[0] - 1) // writes) * writes}" in values
                self.conflicts += 1
            self.samples.append((end - begin) * 1000)
            self.gaps.append((end - self.last) * 1000)
            self.last = end

    def finish(self, task):
        self.done.set()
        task.result()
        self.gaps.append((time.monotonic() - self.last) * 1000)
        assert self.samples and max(self.gaps) < deadline_ms and max(self.samples) < deadline_ms
        ordered = sorted(self.samples)
        print("Continuous reader", len(ordered), "conflicts", self.conflicts,
              "p99_ms", ordered[int(.99 * (len(ordered) - 1))], "max_ms", ordered[-1],
              "max_gap_ms", max(self.gaps), flush=True)


def restart(node, lose, prior, first, version, first_n):
    start(node, lose, prior)
    assert call(node, f"read/0/{version}") == "behind"
    assert call(node, f"read/0/{first}") == str(first_n)


def replay_and_fork(node, missed, first_n, rendezvous):
    # Replay the lost reply and one unseen edit. This is the actual prefix
    # observed by this writer, which still lacks at least one other edit.
    for command, expected in missed[:2]:
        assert call(node, command) == expected
    parent = missed[1][1]
    assert call(node, f"read/0/{parent}") == str(first_n + 1)
    assert call(node, f"read/0/{missed[-1][1]}") == "behind"
    fork = f"write/local-{first_n}/{parent}"
    rendezvous.wait()
    start = time.monotonic()
    branch = call(node, fork)
    assert re.fullmatch("[0-9a-f]{64}", branch)
    for command, expected in missed[2:]:
        assert call(node, command) == expected
    return fork, branch, start, time.monotonic()


def reconcile(nodes, last, fork, branch, n, first_n):
    down, left, right = nodes
    command, latest = last
    assert call(down, f"read/0/{latest}") == "behind"
    assert call(down, command) == latest
    for node in (left, right):
        assert call(node, f"read/0/{branch}") == "behind"
        assert call(node, fork) == branch
    # Opposite arrival orders must agree on both hashes and both values.
    heads = ",".join(sorted([latest, branch]))
    expected = ",".join(sorted([str(n), f"local-{first_n}"]))
    for node in nodes:
        assert call(node, f"conflict/0/{heads}") == expected
    # Explicitly choose the numbered edit and include both observed parents.
    resolved = f"write/{n}/{heads}"
    merged = call(left, resolved)
    assert re.fullmatch("[0-9a-f]{64}", merged)
    for node in nodes:
        assert call(node, resolved) == merged
        assert call(node, fork) == branch
        assert call(node, f"read/0/{merged}") == str(n)
    return merged


def serve_until(recovery, left, version, n):
    while not recovery.done():
        begin = time.monotonic()
        assert call(left, f"read/0/{version}") == str(n)
        probe.append((time.monotonic() - begin) * 1000)
        assert probe[-1] < deadline_ms
        time.sleep(.01)
    return recovery.result()


with tempfile.TemporaryDirectory() as root, ThreadPoolExecutor(max_workers=2) as pool:
    old = old_checkout(root) if previous_bin else None
    if previous and not previous_bin:
        raise ValueError("ROLLING_PREVIOUS requires ROLLING_PREVIOUS_BIN")
    fresh_recovery(old)
    if old:
        # Only the current allocator may perform the jump. Once it is
        # durable the prior runtime must preserve the high-water mark.
        for phase in ("new", "previous", "resume"):
            env = dict(os.environ, PHASE=phase, STORE_DIR=str(Path(root) / "ids"))
            if phase == "previous":
                env["ENCHANT_NATIVE_BIN"] = previous_bin
            subprocess.run(["./bin/ec", "run", "tests/scripts/durable/id_transition.ec"],
                           cwd=old if phase == "previous" else None, env=env,
                           check=True, timeout=30)
    nodes = [Path(root) / str(i) for i in range(3)]
    version = "root"
    accepted = set()
    reader = Reader()
    try:
        for i, node in enumerate(nodes):
            start(node, 1 + i * writes, bool(old))
        monitor = pool.submit(reader.run)
        for turn in range(turns):
            down, left, right = nodes
            reader.route(left)
            if monitor.done():
                monitor.result()
            missed = []
            first_n = 1 + turn * writes
            for offset in range(writes):
                n = first_n + offset
                if offset == writes - 1:
                    # Bring the stale peer online before the final two-copy write.
                    prior = bool(old and turn >= turns // 2)
                    recovery = pool.submit(restart, down, first_n + len(nodes) * writes,
                                           prior, missed[0][1], version, first_n)
                    serve_until(recovery, left, version, n - 1)
                    rendezvous = Barrier(2, timeout=20)
                    recovery = pool.submit(replay_and_fork, down, tuple(missed), first_n, rendezvous)
                    rendezvous.wait()
                reader.issued = n
                command = f"write/{n}/{version}"
                begin = time.monotonic()
                if offset == 0:
                    call(down, command, lose=True)
                version = call(left, command)
                assert re.fullmatch("[0-9a-f]{64}", version)
                assert call(right, command) == version
                reader.acknowledge(version, n)
                accepted.add(version)
                kind = ("lost_reply_write" if offset == 0 else
                        "catchup_write" if offset == writes - 1 else "offline_write")
                written = completed(begin, kind)
                if offset == writes - 1:
                    write_start, write_end = begin, written
                for j in range(reads):
                    begin = time.monotonic()
                    assert call(right if j % 2 == 0 else left, f"read/0/{version}") == str(n)
                    completed(begin, 'read')
                missed.append((command, version))
                left, right = right, left
            fork, branch, start_time, end_time = serve_until(recovery, left, version, n)
            overlap.append(max(0, min(end_time, write_end) - max(start_time, write_start)))
            version = reconcile(nodes, missed[-1], fork, branch, n, first_n)
            reader.acknowledge(version, n)
            accepted.update([branch, version])
            nodes = nodes[1:] + nodes[:1]
            if (turn + 1) % 10 == 0:
                print("Replacements", turn + 1, "completed", len(times), flush=True)
        reader.finish(monitor)
        assert len(accepted) == turns * (writes + 2)
        history = sorted(accepted)
        # No later turn exercises the last merge. Reopen every store after
        # SIGKILL and prove the final resolution still covers both branches.
        for node in nodes:
            stop(node)
            start(node, prior=bool(old))
            for floor in (version, branch, missed[-1][1]):
                assert call(node, f"read/0/{floor}") == str(n)
            for i in range(0, len(history), 32):
                floor = ",".join(history[i:i + 32])
                assert call(node, f"history/0/{floor}") == str(n)
        print("Verified", len(history), "distinct edits on each reopened store", flush=True)
    finally:
        reader.done.set()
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
assert len(overlap) == turns and max(overlap) > 0
print("Conflicts reconciled", len(overlap), "overlapping request intervals",
      sum(t > 0 for t in overlap), "median overlap ms", median(overlap) * 1000)
print("During recovery", len(probe), "verified reads, maximum ms", max(probe),
      "upgrade and rollback", bool(old))

assert len(by_kind["catchup_write"]) == turns
for kind, samples in by_kind.items():
    ordered = sorted(samples)
    print(kind, "count", len(samples), "median_ms", median(ordered),
          "p99_ms", ordered[int(.99 * (len(samples) - 1))], "max_ms", ordered[-1])
