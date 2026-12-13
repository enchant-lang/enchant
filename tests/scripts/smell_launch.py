"""Installed Enchant first-use and reviewed commit rehearsals."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


def exercise(ec, home):
    root = home / "demo"
    src = root / "src"
    src.mkdir(parents=True)
    env = dict(PATH=os.environ["PATH"], HOME=str(home), GIT_CONFIG_NOSYSTEM="1",
               GIT_CONFIG_GLOBAL=os.devnull, ENCHANT_CLI_NAME="ec")
    # A pre-cutover shell must not redirect the new binary to an obsolete SDK.
    retired = home / "retired/priv/boot/core.bl"
    retired.parent.mkdir(parents=True)
    retired.write_text('(throw "retired bootstrap")\n')
    env["ENCHANT_CORE_BL"] = str(retired)

    def run(*args, code=0, cwd=root):
        p = subprocess.run(args, cwd=cwd, env=env, capture_output=True, text=True)
        assert p.returncode == code, (args, p.returncode, p.stderr[:500], p.stdout[:500])
        return p

    def git(*args):
        return run("git", *args).stdout.strip()

    def review():
        return json.loads(run(ec, "migrate", "--json", cwd=src).stdout)

    program = src / "demo.ec"
    old = '(ns demo (:require [ec.fs :as fs]))\n(assert (fs/exists? "env.ec"))\n'
    program.write_text(old)
    other = src / "other [1].ec"
    other.write_text("(ns other (:require [ec.datom :as d]))\n")
    (root / "env.ec").write_text('{:paths ["src"]}\n')
    git("init", "-q")
    git("config", "user.name", "Smell rehearsal")
    git("config", "user.email", "rehearsal@example.invalid")
    git("add", "env.ec", "src")
    git("commit", "-qm", "Old project")
    base = git("rev-parse", "HEAD")
    run(ec, "--help")
    run(ec, "migrate", "--help")
    for args in [("run", "demo.ec"), ("eval", '(println "SHOULD NOT RUN")'), ("test",)]:
        notice = run(ec, "--json", *args, code=3, cwd=src)
        assert not notice.stdout
        signal = json.loads(notice.stderr)
        assert signal["code"] == "EC_MIGRATION_AVAILABLE" and signal["changed"] == 2
        assert signal["review"] == ["ec", "migrate"] and not signal["started"]
        assert "ec.fs" not in notice.stderr
    assert not git("status", "--short")
    plan = review()
    assert plan["changed"] == 2 and plan["version"] in run(ec, "--version").stdout
    assert plan["accept"] == ["ec", "migrate", "--commit", plan["plan"]]
    accept = [ec, *plan["accept"][1:], "--json"]
    run(ec, "migrate", "--commit", "wrong", code=2)
    marker = root / "untracked"
    marker.write_text("mine")
    assert "commit_blocked" in review()
    run(*accept, code=2)
    git("add", "untracked")
    run(*accept, code=2)
    assert git("diff", "--cached", "--name-only") == "untracked"
    git("restore", "--staged", "--", "untracked")
    marker.unlink()
    git("switch", "-qc", "different")
    run(*accept, code=2)
    git("switch", "-q", "-")
    link = src / "link.ec"
    link.symlink_to(program)
    assert "commit_blocked" in review()
    link.unlink()
    nested = src / "nested"
    nested.mkdir()
    (nested / ".git").mkdir()
    assert "commit_blocked" in review()
    (nested / ".git").rmdir()
    nested.rmdir()
    journal = root / ".git/smell-pending"
    journal.write_text("interrupted")
    run(*accept, code=2)
    assert journal.read_text() == "interrupted"
    journal.unlink()
    hook = root / ".git/hooks/pre-commit"
    hook.write_text("#!/bin/sh\nexit 1\n")
    hook.chmod(0o755)
    run(*accept, code=2)
    assert git("rev-parse", "HEAD") == base and not git("status", "--short")
    assert program.read_text() == old and not (root / ".git/smell-pending").exists()
    hook.unlink()
    racers = [subprocess.Popen(accept, cwd=src, env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE)
              for _ in range(2)]
    results = [p.communicate(timeout=30) for p in racers]
    assert sorted(p.returncode for p in racers) == [0, 2], results
    done = json.loads(next(out for p, (out, _) in zip(racers, results) if not p.returncode))
    assert done["commit"] == git("rev-parse", "HEAD")
    assert git("rev-parse", "HEAD^") == base
    assert git("diff", "--name-only", base) == "src/demo.ec\nsrc/other [1].ec"
    assert not git("status", "--short") and not (root / ".enchant").exists()
    assert review()["changed"] == 0
    run(*accept, code=2)
    run(ec, "run", "src/demo.ec")
    run(ec, "run", "src/demo.ec")
    assert not git("status", "--short")
    program.write_text(old)
    run(ec, "run", "src/demo.ec", code=3)
    assert "commit_blocked" in review()
    assert program.read_text() == old
    print("Launch, JSON, stale plan, dirty index, hook rollback, commit and cache passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        exercise(str(Path(sys.argv[1]).resolve()), Path(tmp))
