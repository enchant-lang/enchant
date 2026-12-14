#!/usr/bin/env python3
"""Interleaved release benchmark: pure-Enchant `els` (full -la parity) vs GNU `ls`."""
import argparse
import os
import shutil
import statistics
import subprocess
import tempfile
import time
from pathlib import Path


def run_interleaved(cmds, iters, warmup=8):
    for _ in range(warmup):
        for cmd in cmds:
            subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
    res = [[] for _ in cmds]
    for i in range(iters):
        order = [(i + j) % len(cmds) for j in range(len(cmds))]
        for idx in order:
            t0 = time.perf_counter_ns()
            subprocess.run(cmds[idx], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True)
            t1 = time.perf_counter_ns()
            res[idx].append((t1 - t0) / 1e6)
    return [statistics.median(s) for s in res]


def main():
    repo_root = Path(__file__).resolve().parent.parent
    ap = argparse.ArgumentParser()
    ap.add_argument(
        "--bin",
        default=str(repo_root / "runtime/target/release/enchant-native"),
        help="Path to release enchant-native binary",
    )
    ap.add_argument("--iters-small", type=int, default=80)
    ap.add_argument("--iters-large", type=int, default=50)
    args = ap.parse_args()

    bin_path = Path(args.bin)
    if not bin_path.exists():
        raise SystemExit(f"Binary not found: {bin_path} (build with: nix develop -c cargo build --release --bin enchant-native --manifest-path runtime/Cargo.toml)")

    ls_bin = shutil.which("ls")
    ls_ver = subprocess.check_output([ls_bin, "--version"], text=True).splitlines()[0]

    with tempfile.TemporaryDirectory(prefix="bench_els_") as td:
        td_path = Path(td)
        ecimg = td_path / "els.ecimg"
        standalone = td_path / "els-standalone"
        els_src = repo_root / "benchmarks/els.ec"

        print("Building shaken .ecimg & --standalone...")
        subprocess.run(
            [str(bin_path), "image", str(els_src), "-o", str(ecimg), "--shake", "--root=els/main"],
            cwd=str(repo_root),
            check=True,
        )
        subprocess.run(
            [str(bin_path), "image", str(els_src), "-o", str(standalone), "--shake", "--standalone", "--root=els/main"],
            cwd=str(repo_root),
            check=True,
        )
        standalone.chmod(0o755)

        small_dir = td_path / "small"
        small_dir.mkdir()
        for i in range(1, 12):
            (small_dir / f"file_{i:02d}.txt").write_text(f"sample file {i}\n")

        medium_dir = repo_root / "runtime/library/ec"
        large_dir = Path("/run/current-system/sw/bin")
        if not large_dir.is_dir():
            large_dir = Path("/usr/bin")

        n_small = len(os.listdir(small_dir))
        n_medium = len(os.listdir(medium_dir))
        n_large = len(os.listdir(large_dir))

        cases = [
            (f"Small ({n_small} files) plain", [], str(small_dir), args.iters_small),
            (f"Small ({n_small} files) -la", ["-la"], str(small_dir), args.iters_small),
            (f"Medium ({n_medium} files, runtime/library/ec) plain", [], str(medium_dir), args.iters_small),
            (f"Medium ({n_medium} files) -la", ["-la"], str(medium_dir), args.iters_small),
            (f"Medium ({n_medium} files) -laS", ["-laS"], str(medium_dir), args.iters_small),
            (f"Large ({n_large} files, {large_dir}) plain", [], str(large_dir), args.iters_large),
            (f"Large ({n_large} files) -la", ["-la"], str(large_dir), args.iters_large),
            (f"Large ({n_large} files) -laS", ["-laS"], str(large_dir), args.iters_large),
        ]

        print(f"\nBenchmarking against {ls_ver}\n")
        print(f"{'Case':<56} | {'GNU ls':>9} | {'exec-img':>9} | {'standalone':>10} | {'Ratio (standalone vs ls)':>24}")
        print("-" * 120)
        for label, flags, target, iters in cases:
            cmds = [
                [ls_bin, *flags, target],
                [str(bin_path), "exec-image", str(ecimg), "els/main", "--", *flags, target],
                [str(standalone), *flags, target],
            ]
            ls_m, ei_m, st_m = run_interleaved(cmds, iters)
            ratio = st_m / ls_m
            if ratio < 1.0:
                verdict = f"{1.0 / ratio:.2f}x FASTER ({st_m - ls_m:+.2f} ms)"
            else:
                verdict = f"{ratio:.2f}x ({st_m - ls_m:+.2f} ms)"
            print(f"{label:<56} | {ls_m:>6.2f} ms | {ei_m:>6.2f} ms | {st_m:>7.2f} ms | {verdict:>24}")


if __name__ == "__main__":
    main()
