#!/usr/bin/env python3
"""Interleaved wall-time & Peak RSS benchmark: GNU ls vs standalone els."""
import os
import statistics
import subprocess
import sys
import tempfile
import time

DIR = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.abspath(os.path.join(DIR, "..", ".."))
STD_EC = os.path.join(REPO, "priv", "std", "ec")

_RSS_PROBE_C = r"""
#include <fcntl.h>
#include <stdio.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>
int main(int argc, char **argv) {
    int devnull = open("/dev/null", O_WRONLY);
    pid_t p = vfork();
    if (p == 0) {
        dup2(devnull, 1); dup2(devnull, 2);
        execvp(argv[1], argv + 1);
        _exit(127);
    }
    close(devnull);
    int st; struct rusage ru;
    wait4(p, &st, 0, &ru);
    printf("%ld\n", ru.ru_maxrss);
    return 0;
}
"""


def run_interleaved(c_ls, c_els, runs=25, warmup=3, env=None):
    for _ in range(warmup):
        subprocess.run(c_ls, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, env=env)
        subprocess.run(c_els, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, env=env)
    t_ls, t_els = [], []
    for _ in range(runs):
        t0 = time.perf_counter()
        subprocess.run(c_ls, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, env=env)
        t_ls.append((time.perf_counter() - t0) * 1000.0)
        t0 = time.perf_counter()
        subprocess.run(c_els, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True, env=env)
        t_els.append((time.perf_counter() - t0) * 1000.0)
    return (statistics.median(t_ls), min(t_ls)), (statistics.median(t_els), min(t_els))


def main():
    if len(sys.argv) < 2:
        print("usage: bench.py <path-to-standalone-els>", file=sys.stderr)
        sys.exit(2)
    els_bin = os.path.abspath(sys.argv[1])
    env = os.environ.copy()
    env["LC_ALL"] = "C"

    ls_ver = subprocess.run(["ls", "--version"], capture_output=True, text=True).stdout.splitlines()[0]
    print(f"GNU ls     : {ls_ver}")
    print(f"Standalone : {els_bin}\n")

    med_dir = STD_EC if os.path.isdir(STD_EC) else REPO
    scenarios = [
        ("small plain (examples/els)", ["ls", DIR], [els_bin, DIR], 30),
        ("small -la (examples/els)", ["ls", "-la", DIR], [els_bin, "-la", DIR], 30),
        ("medium plain", ["ls", med_dir], [els_bin, med_dir], 25),
        ("medium -la", ["ls", "-la", med_dir], [els_bin, "-la", med_dir], 25),
        ("medium -laS", ["ls", "-laS", med_dir], [els_bin, "-laS", med_dir], 25),
        ("large plain (/usr/bin)", ["ls", "/usr/bin"], [els_bin, "/usr/bin"], 25),
        ("large -la (/usr/bin)", ["ls", "-la", "/usr/bin"], [els_bin, "-la", "/usr/bin"], 20),
        ("large -laS (/usr/bin)", ["ls", "-laS", "/usr/bin"], [els_bin, "-laS", "/usr/bin"], 20),
        ("large -lat (/usr/bin)", ["ls", "-lat", "/usr/bin"], [els_bin, "-lat", "/usr/bin"], 20),
    ]

    hdr = f"{'Scenario':28s} | {'GNU ls (med/min)':>17s} | {'els (med/min)':>17s} | {'Ratio':>12s}"
    print(hdr)
    print("-" * len(hdr))
    for label, c_ls, c_els, runs in scenarios:
        (lm, lmn), (em, emn) = run_interleaved(c_ls, c_els, runs=runs, env=env)
        if em <= lm:
            rel = f"{lm / em:.2f}x faster"
        else:
            rel = f"{em / lm:.2f}x"
        print(f"{label:28s} | {lm:6.2f} / {lmn:5.2f} ms | {em:6.2f} / {emn:5.2f} ms | {rel:>12s}")

    with tempfile.TemporaryDirectory() as d:
        src = os.path.join(d, "rss.c")
        exe = os.path.join(d, "rss")
        with open(src, "w") as f:
            f.write(_RSS_PROBE_C)
        if subprocess.run(["gcc", "-O2", "-o", exe, src], stderr=subprocess.DEVNULL).returncode == 0:
            print("\nPeak RSS:")
            for label, cmd in [
                ("GNU ls (small)", ["ls", DIR]),
                ("els (small)", [els_bin, DIR]),
                ("GNU ls -la /usr/bin", ["ls", "-la", "/usr/bin"]),
                ("els -la /usr/bin", [els_bin, "-la", "/usr/bin"]),
            ]:
                kb = int(subprocess.check_output([exe, *cmd], env=env).strip())
                print(f"  {label:24s}: {kb / 1024.0:6.2f} MB ({kb} KB)")


if __name__ == "__main__":
    main()
