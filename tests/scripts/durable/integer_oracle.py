"""Independent format-2 integer key and value oracle for the native checkout."""
from pathlib import Path
import random
import struct
import subprocess
import tempfile


def magnitude(n):
    return abs(n).to_bytes((abs(n).bit_length() + 7) // 8, "big")


def key(n):
    # Numeric tag, sortable IEEE prefix, relation to that rounded value.
    rounded = float(n)
    bits = int.from_bytes(struct.pack(">d", rounded), "big")
    bits ^= (2**64 - 1 if n < 0 else 2**63)
    prefix = bytes([48]) + bits.to_bytes(8, "big")
    if n == rounded:
        return prefix + bytes([1])
    digits = magnitude(n)
    suffix = len(digits).to_bytes(4, "big") + digits
    if n < 0:
        suffix = bytes(255 - b for b in suffix)
    return prefix + bytes([0 if n < rounded else 2, int(n >= 0)]) + suffix


def slot(n):
    if -(2**63) <= n < 2**63:
        return bytes([1]) + struct.pack("<q", n)
    digits = magnitude(n)[::-1]
    size = len(digits)
    header = bytes([110, size]) if size < 256 else bytes([111]) + size.to_bytes(4, "big")
    return bytes([255, 131]) + header + bytes([int(n < 0)]) + digits


def check():
    rng = random.Random(3216)
    values = {0}
    for width in [1, 8, 31, 32, 52, 53, 54, 62, 63, 64, 65, 95, 96, 127, 128,
                  129, 191, 255, 256, 511, 1023, 2039, 2040, 2048]:
        base = 1 << width
        half = base >> 53
        for n in [base - 1, base, base + 1, base + half - 1, base + half,
                  base + half + 1, rng.getrandbits(width)]:
            values.update([n, -n])
    rows = []
    for n in sorted(values):
        # Values with a nonfinite floating prefix only exercise the payload.
        k = f'"{key(n).hex()}"' if abs(n).bit_length() <= 1024 else "nil"
        rows.append(f'[{n} {k} "{slot(n).hex()}"]')
    with tempfile.TemporaryDirectory() as tmp:
        script = Path(tmp) / "oracle.ec"
        script.write_text("""
(require '[datom.codec :as k] '[datom.codec.value :as v])
(defn hex [b] (String/downcase (binary/encode_hex b)))
(doseq [[n expected-key expected-slot] [
""" + "\n".join(rows) + """
]]
  (let [wire (v/encode-slot n)]
    (when-not (and (= expected-slot (hex wire)) (= n (v/decode-slot wire)))
      (throw (ex-info "payload differs" {:n n :actual (hex wire) :expected expected-slot :decoded (v/decode-slot wire)}))))
  (when (and expected-key (not= expected-key (hex (k/encode-value n))))
    (throw (ex-info "key differs" {:n n :actual (hex (k/encode-value n)) :expected expected-key}))))
""")
        subprocess.run(["./bin/ec", "run", script], check=True, timeout=45)
    print(f"Independent integer oracle passed for {len(rows)} values")


if __name__ == "__main__":
    check()
