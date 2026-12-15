"""Offline restore drill. The trusted inventory stays outside the synthetic backup."""
import hashlib
import os
from pathlib import Path
import shutil
import signal
import time
import subprocess
import tempfile


def inventory(root):
    result = {}
    for path in root.rglob("*"):
        if path.is_file():
            digest = hashlib.sha256()
            with path.open("rb") as stream:
                for chunk in iter(lambda: stream.read(65536), b""):
                    digest.update(chunk)
            result[path.relative_to(root)] = digest.digest()
    return result


def run(root, phase):
    subprocess.run(["./bin/ec", "run", "tests/scripts/durable/restore.ec"],
                   env=dict(os.environ, STORE_DIR=str(root / "db"), PHASE=phase),
                   timeout=60, check=True)


with tempfile.TemporaryDirectory() as tmp:
    source, backup, restored = (Path(tmp) / name for name in ("source", "backup", "restore"))
    source.mkdir()
    run(source, "seed")
    assert (source / "db/ec.snap").read_bytes()[:4] == b"ECR2"
    assert (source / "db/ec.wal").stat().st_size > 0
    expected = inventory(source)
    assert len([p for p in expected if p.parts[0] == "db.blobs"]) >= 2
    shutil.copytree(source, backup)
    shutil.rmtree(source)
    shutil.copytree(backup, restored)
    # Detect a torn copy before opening it. Normal WAL recovery can discard a short tail.
    for name in expected:
        path = restored / name
        path.unlink()
        assert inventory(restored) != expected, name
        shutil.copyfile(backup / name, path)
        if path.stat().st_size:
            with path.open("r+b") as stream:
                stream.truncate(path.stat().st_size - 1)
            assert inventory(restored) != expected, name
            shutil.copyfile(backup / name, path)
    assert inventory(restored) == expected
    run(restored, "verify")
    run(restored, "verify")
    assert inventory(backup) == expected
    print("Offline ECR2 restore, WAL, two blobs, audit and compacted reopen passed")

# Stop after the first page is durable but before the caller learns its cursor.
with tempfile.TemporaryDirectory() as tmp:
    cmd = ["./bin/ec", "run", "tests/scripts/durable/rebuild.ec"]
    env = dict(os.environ, STORE_DIR=tmp)
    synced = Path(tmp) / "synced"
    with subprocess.Popen(cmd, env=dict(env, PHASE="start")) as child:
        try:
            deadline = time.monotonic() + 30
            while not synced.exists() or synced.read_bytes() != b"ok":
                if child.poll() is not None or time.monotonic() >= deadline:
                    raise RuntimeError("Rebuild did not reach its first page sync")
                time.sleep(.02)
        finally:
            child.kill()
        assert child.wait(timeout=10) == -signal.SIGKILL
    subprocess.run(cmd, env=dict(env, PHASE="resume"), check=True, timeout=30)
    print("Paged rebuild resumed after SIGKILL before the first reply")
