"""Kill native Enchant on either side of activation and retry the same operation."""

import os
from pathlib import Path
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
BOOT = """
(ec.sys/add-load-path "examples")
(require '[continuity.native :as desk] '[ec.live-service :as service] '[ec.image :as img])
(def svc (desk/boot! (ec.sys/env "CONTINUITY_ROOT")))
(def base (:revision (:receipt (service/inspect-receipt (service/image svc) :desk "disputed"))))
(def fix (desk/release desk/correct-price true))
(defn publish [] (service/publish! svc :desk :recover base fix {:schema 2 :protocol 2}))
"""
MARK = '(ec.fs/write (ec.sys/env "READY_FILE") "ready") (ec.proc/sleep 60000)'


def run(env, forms, kill=False):
    marker = Path(env["READY_FILE"])
    marker.unlink(missing_ok=True)
    cmd = [str(ROOT / "bin/ec"), "eval", "(do " + BOOT + forms + (MARK if kill else "") + ")"]
    with subprocess.Popen(cmd, cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            if kill:
                deadline = time.monotonic() + 10
                while not marker.exists() and proc.poll() is None and time.monotonic() < deadline:
                    time.sleep(0.01)
                if not marker.exists():
                    raise AssertionError("native process did not reach crash boundary")
                proc.kill()
            out, err = proc.communicate(timeout=10)
            if proc.returncode != (-9 if kill else 0):
                raise AssertionError((out + err).decode())
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()


with tempfile.TemporaryDirectory() as tmp:
    env = dict(os.environ, CONTINUITY_ROOT=str(Path(tmp) / "db"), READY_FILE=str(Path(tmp) / "ready"))
    run(env, '(assert (= 18 (:reply (service/request! svc :desk "during" 17 :counter))))', kill=True)
    run(env, """
      (assert (= base (get-in (img/current-world (service/image svc)) [[:service :desk] :value :revision])))
      (assert (:ok (publish)))
    """, kill=True)
    run(env, """
      (def head (img/latest-tx (service/image svc)))
      (assert (= head (:tx (publish))))
      (assert (= head (img/latest-tx (service/image svc))))
      (assert (= {:charge 1501} (:reply (service/replay (service/image svc) :desk "disputed"))))
      (assert (= 18 (:reply (service/request! svc :desk "during" 17 :counter))))
      (assert (= 17 (:reply (service/request! svc :desk "after" 17 :counter))))
      (assert (= 1500 (:result (service/drain! svc :desk :invoice))))
      (service/close! svc)
    """)
