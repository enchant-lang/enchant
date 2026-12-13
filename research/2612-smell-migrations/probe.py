"""Reproduce the native-v1 baseline with an installed ec and disposable Git repo."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def probe(ec):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp) / "project"
        (root / "src").mkdir(parents=True)
        env = dict(PATH=os.environ["PATH"], HOME=tmp, XDG_CONFIG_HOME=tmp,
                   GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)

        def run(*args, expect=0):
            proc = subprocess.run(args, cwd=root, env=env, text=True, capture_output=True)
            if proc.returncode != expect:
                raise RuntimeError((args, proc.returncode, proc.stderr[:500]))
            return proc.stdout

        def check(count):
            report = json.loads(run(ec, "migrate", "--to", "native-v1", "--check",
                                    "--json", expect=int(count > 0)))
            assert report["changed"] == count and not report["applied"]

        source = root / "src/example.ec"
        original = b'(ns example (:require [ec.fs :as fs]))\n(assert (fs/exists? "env.ec"))\n'
        source.write_bytes(original)
        (root / "env.ec").write_text('{:paths ["src"]}\n')
        run("git", "init", "-q")
        run("git", "add", "--", "src/example.ec", "env.ec")
        run("git", "-c", "user.name=Probe", "-c", "user.email=probe@example.invalid",
            "commit", "-qm", "Seed old import")
        head = run("git", "rev-parse", "HEAD")
        print(run(ec, "--version").strip())
        run(ec, "run", "src/example.ec", expect=1)
        check(1)
        assert source.read_bytes() == original
        result = json.loads(run(ec, "migrate", "--to", "native-v1", "--apply", "--json"))
        assert result["changed"] == 1 and result["receipt"]
        check(0)
        run(ec, "run", "src/example.ec")
        assert run("git", "rev-parse", "HEAD") == head
        print("After apply, HEAD unchanged")
        print(run("git", "status", "--short"), end="")
        run(ec, "migrate", "--undo", result["receipt"])
        assert source.read_bytes() == original
        check(1)
        print("Undo restored the original bytes")


if __name__ == "__main__":
    probe(str(Path(sys.argv[1]).resolve(strict=True)))
