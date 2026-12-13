#!/usr/bin/env python3
"""Frontier 4.5 Deep: Polyglot Zero-Copy Python 3 Reader for Enchant's /dev/shm Δ-Ring (ECDRNG01).

Demonstrates that any language (Python, Rust, C, Zig, CUDA) can attach Enchant's
live `/dev/shm` lock-free Δ-Ring using only stdlib `mmap` + `struct` — with
0 sockets, 0 JSON, and 0 C extensions.
"""
import mmap
import struct
import sys
import time

path = sys.argv[1] if len(sys.argv) > 1 else "/dev/shm/ec_deep_polyglot.ring"

t0 = time.perf_counter()
with open(path, "rb") as f:
    mm = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
    magic, version, capacity, write_seq = struct.unpack_from("<8sIIQ", mm, 0)
    assert magic == b"ECDRNG01", f"Bad magic: {magic}"
    assert version == 1, f"Bad version: {version}"
    slots = []
    count = min(write_seq, capacity)
    start = write_seq - count
    for seq in range(start, write_seq):
        off = 64 + (seq & (capacity - 1)) * 32
        eid, attr_hash, val_i64, flags = struct.unpack_from("<qQqQ", mm, off)
        slots.append((eid, attr_hash, val_i64, bool(flags & 1)))
    mm.close()
dt_us = (time.perf_counter() - t0) * 1e6

print(
    f"[PASS Python 3 Polyglot mmap Reader] read {len(slots)} live Enchant deltas "
    f"from {path} in {dt_us:.1f} us (seq={write_seq}, first_eid={slots[0][0]}, "
    f"first_val={slots[0][2]}, last_val={slots[-1][2]}) — 0 sockets, 0 JSON!"
)
