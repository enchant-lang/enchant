"""Kill native Enchant on either side of activation and retry the same operation."""

import os
from pathlib import Path
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
BOOT = """
(ec.sys/add-load-path "examples")
(require '[continuity.native :as desk] '[dev.realm.service :as service] '[ec.data.history :as img])
(def svc (desk/boot! (ec.sys/env "CONTINUITY_ROOT")))
(def base (:revision (:receipt (service/inspect-receipt (service/image svc) :desk "disputed"))))
(def fix (desk/release desk/correct-price true))
(defn publish [] (service/publish! svc :desk :recover base fix {:schema 2 :protocol 2}))
"""
MARK = '(ec.io.files/write (ec.sys/env "READY_FILE") "ready") (ec.system.process/sleep 60000)'


def run(env, forms, kill=False, *, cwd=ROOT, boot=BOOT):
    marker = Path(env["READY_FILE"])
    marker.unlink(missing_ok=True)
    cmd = [str(ROOT / "bin/ec"), "eval", "(do " + boot + forms + (MARK if kill else "") + ")"]
    with subprocess.Popen(cmd, cwd=cwd, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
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

    # Interrupt a real multi-file source promotion between the two renames.
    project = Path(tmp) / "project"
    project.mkdir()
    for filename in ("a.ec", "b.ec"):
        (project / filename).write_text("(def version 1)\n")
    wb = "(require '[dev.source.transaction :as wb])"
    run(env, r"""
      (assert (:ok (ec.eval/eval-captured "dev.source.transaction"
        "(def original-install install-file!)
         (defn install-file! [e target]
           (original-install e target)
           (ec.io.files/write (ec.sys/env \"READY_FILE\") \"installed\")
           (ec.system.process/sleep 60000))")))
      (wb/commit-tx! (-> (wb/begin-tx "crash")
                         (wb/stage-write "a.ec" "(def version 2)")
                         (wb/stage-write "b.ec" "(def version 2)")))
    """, kill=True, cwd=project, boot=wb)
    assert (project / "a.ec").read_text() == "(def version 2)"
    assert (project / "b.ec").read_text() == "(def version 1)\n"
    run(env, '(assert (:sessions (realm/boot-project-realm! ".")))', cwd=project,
        boot="(require '[dev.realm.host :as realm])")
    assert all((project / f).read_text() == "(def version 1)\n" for f in ("a.ec", "b.ec"))
