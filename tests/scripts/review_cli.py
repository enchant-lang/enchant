"""Exercise the installed review command across process exits and stale decisions."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile

ec = Path(sys.argv[1]).resolve()
source = """* Fare
#+begin_src enchant :id fare
(defn fare [x] (inc (* x 2)))
#+end_src
* Check
#+begin_src enchant :id check
(= 7 (fare 3))
#+end_src
"""


def review(*args, ok=True, cwd=None):
    p = subprocess.run([ec, "review", *args, "--json"], cwd=cwd or root, capture_output=True, text=True)
    assert p.returncode == (0 if ok else 1), (args, p.stdout, p.stderr)
    return json.loads(p.stdout)


with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    (root / "env.ec").write_text('{:paths ["src"]}')
    (root / "src/dev").mkdir(parents=True)
    (root / "src/dev/review.ec").write_text('(ns dev.review) (throw "loaded project provider")')
    file = root / "fare.ec.org"
    file.write_text(source)
    menu = review("commands", file, "fare")
    assert [edit["op"] for edit in menu["options"]] == ["thread", "thread-last"]
    assert not (root / ".enchant/reviews").exists()
    assert review("show", "unknown", ok=False)["error"] == "unknown-review"
    assert review("run", "fare", file, "fare", "unknown", ok=False)["error"]
    first = review("run", "fare", file, "fare", "thread-last")
    assert first == review("show", "fare")
    assert first["status"] == "awaiting-approval" and file.read_text() == source
    assert review("answer", "fare", "approve", "--by", "me", ok=False)["error"] == "stale-decision"
    change = ["fare", "revise", "fare", "thread", "--at", first["token"]]
    prediction = review("preview", *change)
    assert review("show", "fare") == first
    assert review("answer", *change) == prediction
    question = review("run", "fare")
    assert question["digest"] != first["digest"]
    assert review("answer", *change, ok=False)["error"] == "stale-decision"
    at = ["--at", question["token"]]
    assert review("answer", "fare", "approve", *at, ok=False)["error"] == "approval-mismatch"
    assert review("answer", "fare", "approve", *at, "--by", "me", "--by", "you", ok=False)["error"]
    approve = ["fare", "approve", *at, "--by", "local"]
    assert review("preview", *approve) == review("answer", *approve)
    assert review("answer", *approve, ok=False)["error"] == "stale-decision"
    assert file.read_text() == source
    other = root / "other"
    other.mkdir()
    done = review("run", "fare", "--dir", root / ".enchant/reviews", cwd=other)
    assert (root / ".enchant-cache/workbench").exists()
    assert not (other / ".enchant-cache/workbench").exists()
    assert done["status"] == "published" and done == review("run", "fare")
    assert file.read_text() == source.replace("(inc (* x 2))", "(-> x (* 2) inc)")
    assert [event["event"] for event in done["events"]] == [
        "prepared", "passed", "verified", "revise", "prepared", "passed", "verified", "approve", "confirmed"
    ]
    q = review("run", "late", file, "fare", "unthread", "--dir", "separate")
    review("answer", "late", "approve", "--at", q["token"], "--by", "me", "--dir", "separate")
    file.write_text("External change\n" + source)
    assert review("run", "late", "--dir", "separate", ok=False)["error"] == "stale"
    assert file.read_text() == "External change\n" + source
    print("Installed review CLI passed.")
