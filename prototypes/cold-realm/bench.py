#!/usr/bin/env python3
"""Compare fresh VM requests and retain logs for publication and restoration."""

import argparse
import json
import os
import signal
from pathlib import Path
import subprocess
import tempfile
import threading
import time


WORKER = """
(let [spool (System/get_env "BL_COLD_REALM_SPOOL")]
  (File/write! (Path/join spool "ready") "")
  (println (pr-str (BeamLisp.AOT/drain_realm_unit_spool spool))))
"""


def command(sdk, project, env, log, args, timeout):
    start = time.monotonic()
    with log.open("w") as output:
        result = subprocess.run(
            [str(sdk / "bin/bl"), *args], cwd=project, env=env,
            stdout=output, stderr=subprocess.STDOUT, timeout=timeout,
        )
    seconds = round(time.monotonic() - start, 3)
    print(f"{log.stem} {seconds:.3f}s (exit {result.returncode})", flush=True)
    if result.returncode:
        raise RuntimeError(f"{log.stem} failed, see {log}")
    return seconds


def counts(log, namespaces):
    phases = {}
    for line in log.read_text(errors="replace").splitlines():
        fields = line.split()
        if fields[:1] != ["bl-realm-unit"] or len(fields) != 4:
            continue
        _, namespace, phase, duration = fields
        if namespaces and namespace not in namespaces:
            continue
        if not duration.endswith("us"):
            continue
        count, total = phases.get(phase, (0, 0))
        phases[phase] = count + 1, total + int(duration[:-2])
    return phases


def trial(sdk, project, args, root, prototype, timeout, namespaces, hold_publisher):
    root.mkdir(mode=0o700)
    # AF_UNIX paths are short even when the evidence directory is deeply nested.
    runtime = tempfile.TemporaryDirectory(prefix="blr-", dir="/tmp")
    env = {
        **os.environ, "XDG_RUNTIME_DIR": runtime.name, "XDG_STATE_HOME": str(root / "state"),
        "BEAM_LISP_AOT_CACHE_DIR": str(root / "aot"), "BL_REALM_UNIT_TIMES": "1",
    }
    for key in ("BL_COLD_REALM_PROTOTYPE", "BL_COLD_REALM_SPOOL", "BL_CHECKOUT_COLD"):
        env.pop(key, None)
    metrics = {}
    spool = root / "jobs"
    worker = None
    finished = []
    try:
        if prototype:
            spool.mkdir(mode=0o700)
            env.update(BL_COLD_REALM_PROTOTYPE="1", BL_COLD_REALM_SPOOL=str(spool))
            worker_start = time.monotonic()
            worker_env = {key: value for key, value in env.items() if key != "BL_COLD_REALM_PROTOTYPE"}
            with (root / "publisher.log").open("w") as output:
                worker = subprocess.Popen(
                    [str(sdk / "bin/bl-cold"), "--cold", "eval", WORKER],
                    cwd=spool, env=worker_env, stdin=subprocess.DEVNULL,
                    stdout=output, stderr=subprocess.STDOUT, start_new_session=True,
                )

            def observe_publication():
                worker.wait()
                finished.append(time.monotonic())

            observer = threading.Thread(target=observe_publication, daemon=True)
            observer.start()
            deadline = worker_start + timeout
            while not (spool / "ready").is_file():
                if finished or time.monotonic() > deadline:
                    raise RuntimeError(f"publisher failed to start, see {root / 'publisher.log'}")
                time.sleep(0.02)
            metrics["publisher_start_seconds"] = round(time.monotonic() - worker_start, 3)
            if hold_publisher:
                worker.send_signal(signal.SIGSTOP)
        start = time.monotonic()
        metrics["cold_empty"] = command(
            sdk, project, env, root / "cold-empty.log", ["--cold", *args], timeout,
        )
        if worker:
            cold_finished = time.monotonic()
            (spool / "closed").touch()
            if hold_publisher:
                assert list(spool.glob("*.job")), "cold exit produced no queued plans"
                worker.send_signal(signal.SIGCONT)
        metrics["warm_first"] = command(
            sdk, project, env, root / "warm-first.log", ["--warm-required", "--own-vm", *args], timeout,
        )
        if worker:
            observer.join(timeout=timeout)
            if not finished or worker.returncode:
                raise RuntimeError(f"publisher failed, see {root / 'publisher.log'}")
            lines = (root / "publisher.log").read_text().splitlines()
            metrics["publisher"] = next(line for line in lines if ":stored" in line and ":dropped" in line)
            metrics["cache_ready_seconds"] = round(finished[0] - start, 3)
            metrics["publication_after_cold_exit"] = round(finished[0] - cold_finished, 3)
        metrics["cold_populated"] = command(
            sdk, project, env, root / "cold-populated.log", ["--cold", *args], timeout,
        )
        metrics["phases"] = {log.stem: counts(log, namespaces) for log in root.glob("*.log")}
        return metrics
    finally:
        if worker and worker.poll() is None:
            if hold_publisher:
                worker.send_signal(signal.SIGCONT)
            worker.terminate()
            try:
                worker.wait(timeout=5)
            except subprocess.TimeoutExpired:
                worker.kill()
                worker.wait()
        try:
            subprocess.run(
                [str(sdk / "bin/bl"), "--own-vm", "realm", "stop"], cwd=project, env=env,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30, check=False,
            )
        finally:
            runtime.cleanup()


def fixture(project):
    (project / "env.bl").write_text('{:name "cold-realm-probe" :paths ["."] :warm "start"}')
    (project / "cold_perf").mkdir()
    (project / "cold_perf/macros.bl").write_text(
        '(ns cold-perf.macros)\n'
        '(defmacro answer [] (do (println "MACRO_EXPANDED") 41))\n'
    )
    (project / "cold_perf/callee.bl").write_text(
        '(ns cold-perf.callee (:require [cold-perf.macros :as m]))\n'
        '(def value (do (println "CALLEE_INIT") (m/answer)))\n'
        '(defn answer [] value)\n'
    )
    (project / "cold_perf/caller.bl").write_text(
        '(ns cold-perf.caller (:require [cold-perf.callee :as callee]))\n'
        '(defn deferred? [] (not (BeamLisp.Env/loaded_ns? "cold-perf.callee")))\n'
        '(defn answer [] (+ 1 (callee/answer)))\n'
    )
    (project / "entry.bl").write_text(
        '(ns cold-realm-entry (:require [cold-perf.caller :as caller]))\n'
        '(println (str "DEFERRED " (caller/deferred?)))\n'
        '(println (str "ANSWER " (caller/answer)))\n'
        '(println (str "REALM " (some? (BeamLisp.Loader/realm_context))))\n'
    )


def verify_fixture(root, variant):
    for label in ("cold-empty", "warm-first", "cold-populated"):
        output = (root / variant / f"{label}.log").read_text().splitlines()
        expected_realm = variant == "prototype" or label == "warm-first"
        assert f"REALM {str(expected_realm).lower()}" in output, (variant, label, output[-12:])
        assert "DEFERRED true" in output, (variant, label, output[-12:])
        assert "ANSWER 42" in output, (variant, label, output[-12:])
        assert output.count("CALLEE_INIT") == 1, (variant, label, output[-12:])
        if variant == "prototype":
            assert output.count("MACRO_EXPANDED") == (1 if label == "cold-empty" else 0), (
                variant, label, output[-12:],
            )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--sdk", type=Path, required=True)
    parser.add_argument("--baseline-sdk", type=Path)
    parser.add_argument("--project", type=Path)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--timeout", type=int, default=400)
    parser.add_argument("--hold-publisher", action="store_true",
                        help="suspend the publisher until the cold command has exited")
    parser.add_argument("command", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    root = options.output or Path(tempfile.mkdtemp(prefix="bl-cold-realm-bench-"))
    root = root.resolve()
    root.mkdir(mode=0o700, exist_ok=True)
    print(f"Logs in {root}", flush=True)
    args = options.command
    if args[:1] == ["--"]:
        args = args[1:]
    if options.project:
        project = options.project.resolve()
        if not args:
            parser.error("--project requires a command after --")
        namespaces = None
    else:
        project = root / "fixture"
        project.mkdir()
        fixture(project)
        args = ["-p", ".", "run", "entry.bl"]
        namespaces = {"cold-perf.caller", "cold-perf.callee"}
    results = {}
    for label, sdk in (("baseline", options.baseline_sdk), ("prototype", options.sdk)):
        if not sdk:
            continue
        try:
            results[label] = trial(sdk.resolve(), project, args, root / label, label == "prototype",
                                   options.timeout, namespaces, options.hold_publisher)
            if not options.project:
                verify_fixture(root, label)
                if label == "prototype":
                    phases = results[label]["phases"]
                    assert phases["cold-empty"]["evaluate"][0] == 2, phases
                    assert phases["cold-populated"]["restore"][0] == 2, phases
                    assert phases["warm-first"]["restore"][0] == 2, phases
        except (AssertionError, RuntimeError, subprocess.TimeoutExpired) as error:
            results.setdefault(label, {})["error"] = str(error)
    report = json.dumps(results, indent=2) + "\n"
    (root / "results.json").write_text(report)
    print(report, end="")
    if any("error" in result for result in results.values()):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
