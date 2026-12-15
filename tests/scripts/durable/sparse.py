"""Build an ECR1 fixture independently. One live page past the 1 TiB mark."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile
from zlib import crc32

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    key = b"a-key-longer-than-twenty-bytes"
    payload = b"sentinel"
    page = struct.pack("<II", len(key), len(payload)) + key + payload
    offset = 2**40 + 37
    with (root / "ec.pages.1").open("wb") as pack:
        pack.seek(offset)
        pack.write(page)
    header = struct.pack("<4sQQQQQ", b"ECR1", 1, offset + len(page), 1, 1, len(page))
    descriptor = struct.pack("<QIIIII20s", offset, len(page), 1, crc32(page),
                             len(key), crc32(key), key[:20])
    body = header + descriptor
    (root / "ec.snap").write_bytes(body + struct.pack("<I", crc32(body)))
    subprocess.run(["./bin/ec", "run", "tests/scripts/durable/sparse.ec"],
                   env=dict(os.environ, STORE_DIR=directory), timeout=30, check=True)
    assert not (root / "ec.pages.1").exists()
    assert (root / "ec.pages.2").stat().st_size < 1024
    print("1 TiB sparse offset, append, pinned read, compaction and reopen passed")
