"""Build and independently read ECR2 including ordinal links and key fences."""
import os
from pathlib import Path
import struct
import subprocess
import tempfile
from zlib import crc32

ROOT = struct.Struct("<4sQQQQQI")
LINK = struct.Struct("<QIIQQ")
PAGE = struct.Struct("<QIIIII20s")
COUNT = 4097
PREFIX = b"shared-prefix-longer-than-twenty/"


def key(i):
    return PREFIX + str(100000 + i).encode()


def fixture(root):
    pack = bytearray()
    entries = []
    for i in range(COUNT):
        k, v = key(i), str(i).encode()
        data = struct.pack("<II", len(k), len(v)) + k + v
        entries.append((PAGE.pack(len(pack), len(data), 1, crc32(data), len(k),
                                  crc32(k), k[:20]), 0, 1))
        pack.extend(data)
    live = len(pack)
    level = 0
    # Deliberately use a different packing density from the writer.
    while True:
        links = []
        for start in range(0, len(entries), 16):
            group = entries[start:start + 16]
            body, end, size = bytearray(), 0, 0
            for entry, subtree, pages in group:
                end += pages
                size += subtree
                body.extend(entry[:24] + struct.pack("<Q", end) + entry[32:] if level else entry)
            size += len(body)
            head = LINK.pack(len(pack), len(body), crc32(body), size, end)
            links.append((head + group[0][0][-48:], size, end))
            pack.extend(body)
        if len(links) == 1:
            break
        entries = links
        level += 1
    body = ROOT.pack(b"ECR2", 1, len(pack), COUNT, COUNT, live, level) + head
    (root / "ec.pages.1").write_bytes(pack)
    (root / "ec.snap").write_bytes(body + struct.pack("<I", crc32(body)))
    return live


def read(root):
    data = (root / "ec.snap").read_bytes()
    assert len(data) == 84 and crc32(data[:-4]) == int.from_bytes(data[-4:], "little")
    magic, gen, end, blocks, count, live, height = ROOT.unpack_from(data)
    assert magic == b"ECR2" and height <= 32
    pack = (root / f"ec.pages.{gen}").read_bytes()
    assert len(pack) == end
    rows = []
    seen = set()

    def walk(link, level, limit, expected, first):
        at, size, crc, total, _ = LINK.unpack(link)
        assert at not in seen and at + size <= limit
        seen.add(at)
        body = pack[at:at + size]
        stride = 80 if level else 48
        assert crc32(body) == crc and 0 < size <= 128 * stride and size % stride == 0
        n, used, payload = 0, size, 0
        for pos in range(0, size, stride):
            desc = body[pos + stride - 48:pos + stride]
            if pos == 0 and first is not None:
                assert first == desc
            if level:
                ref = body[pos:pos + 32]
                stop = LINK.unpack(ref)[-1]
                assert stop > n
                child, values = walk(ref, level - 1, at, stop - n, desc)
                used += child
                payload += values
                n = stop
            else:
                off, length, records, check, kl, kc, inline = PAGE.unpack(desc)
                page = pack[off:off + length]
                assert off + length <= at and crc32(page) == check
                k = page[8:8 + kl]
                assert crc32(k) == kc and k[:20] == inline[:min(20, kl)]
                p = 0
                for _ in range(records):
                    a, b = struct.unpack_from("<II", page, p)
                    p += 8
                    rows.append((page[p:p+a], page[p+a:p+a+b]))
                    p += a + b
                assert p == length
                payload += length
                n += 1
        assert (expected, total) == (n, used)
        return used, payload

    assert walk(data[48:80], height, end, blocks, None)[1] == live
    assert len(rows) == count
    return rows


with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    leaf = fixture(root)
    env = dict(os.environ, STORE_DIR=tmp, LEAF=str(leaf))
    subprocess.run(["./bin/ec", "run", "tests/scripts/durable/directory.ec"],
                   env=env, check=True, timeout=90)
    expected = {key(i): str(i).encode() for i in range(COUNT)}
    for i in range(120, 640):
        del expected[key(i)]
    expected.update({b"": b"first", key(2100): b"middle", b"z": b"last"})
    assert read(root) == sorted(expected.items())
    print("Independent ECR2 directory, corruption, subtree reuse and row comparison passed")
