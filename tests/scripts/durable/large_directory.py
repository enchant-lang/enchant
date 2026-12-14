"""Populate real ECR2 directory pages at 64 KiB-per-page terabyte cardinality.

Data pages hold just one short row. The pack has a sparse gap before the
first directory and extends beyond 1 TiB. This measures directory scale,
not the cost of ingesting or reading a populated terabyte.
"""
import os
from pathlib import Path
from shutil import disk_usage
import struct
import subprocess
import tempfile
from zlib import crc32

N = 2**24
WIDTH = 128
ROOT = struct.Struct("<4sQQQQQI")
LINK = struct.Struct("<QIIQQ")
PAGE = struct.Struct("<QIIIII20s")
ROW = struct.Struct("<II10s10s")


def levels(pack, links, height):
    while len(links) > 1:
        parents = []
        for start in range(0, len(links), WIDTH):
            group = links[start:start + WIDTH]
            buf, total, stop = bytearray(), 0, 0
            for offset, length, check, size, count, fence in group:
                stop += count
                total += size
                buf.extend(LINK.pack(offset, length, check, size, stop))
                buf.extend(fence)
            parents.append((pack.tell(), len(buf), crc32(buf), total + len(buf),
                            stop, group[0][-1]))
            pack.write(buf)
        links = parents
        height += 1
    return height, links[0]


def generate(root):
    path = root / "ec.pages.1"
    leaves = []
    with path.open("wb", buffering=2**20) as pages:
        with path.open("r+b", buffering=2**20) as index:
            index.seek(2**40 + 37)
            for base in range(0, N, WIDTH):
                buf = bytearray()
                for i in range(base, base + WIDTH):
                    k = f"p{100000000+i}".encode()
                    row = ROW.pack(10, 10, k, k)
                    pages.write(row)
                    buf.extend(PAGE.pack(i * ROW.size, ROW.size, 1, crc32(row), 10, crc32(k), k))
                leaves.append((index.tell(), len(buf), crc32(buf), len(buf), WIDTH, buf[:48]))
                index.write(buf)
            height, top = levels(index, leaves, 0)
            header = ROOT.pack(b"ECR2", 1, index.tell(), N, N, N * ROW.size, height)
            body = header + LINK.pack(*top[:-1])
    # Keep fixture writeback out of the measured checkpoint sync.
    with path.open("r+b") as f:
        os.fsync(f.fileno())
    (root / "ec.snap").write_bytes(body + struct.pack("<I", crc32(body)))
    print(f"{N} real page descriptors, {top[3]} directory bytes, {N * ROW.size} row bytes, "
          f"{path.stat().st_size} logical pack bytes", flush=True)


with tempfile.TemporaryDirectory() as tmp:
    if disk_usage(tmp).free < 8 * 2**30:
        raise RuntimeError("insufficient free space for directory test")
    root = Path(tmp)
    generate(root)
    subprocess.run(["./bin/ec", "run", "tests/scripts/durable/large_directory.ec"],
                   check=True, env=dict(os.environ, STORE_DIR=tmp), timeout=90)
