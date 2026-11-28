#!/usr/bin/env python3
"""Compare the complete reports and timings of two deep-check engines."""

import argparse
import json
from pathlib import Path
import re
from subprocess import PIPE, Popen
from tempfile import TemporaryDirectory
from time import perf_counter

HERE = Path(__file__).resolve().parent
CHECKOUT = HERE.parent.parent
SOURCES = (
    "priv/std/bl/dev-source.bl",
    "priv/lib/system/summary.bl",
    "priv/lib/system/typecheck.bl",
    "priv/lib/system/analyze.bl",
    "priv/lib/system/undefined.bl",
    "priv/lib/lsp.bl",
    "priv/boot/anf.bl",
    "priv/lib/system/emission.bl",
    "test/bl/system/check_test.bl",
    "test/bl/system/undefined_test.bl",
    "test/bl/system/lsp_memo_test.bl",
    "test/bl/system/multi_clause_consumers_test.bl",
    "docs/tools/08-bl-lsp.bl.org",
    "examples/veritas/06-all-theories.bl",
)
FIXTURES = {
    "undefined-demo.bl": "(defn f [] (missing-reference))\n(defn g [] (let [map 1] (map inc [])))\n",
    "generated-demo.bl": "(ns demo.generation (:require [build-only.contract :as a]))\n(defn f [] (a/request))\n",
}


def prepare(directory, reference):
    for name in (".bl-check.edn", *SOURCES):
        infile = (reference / "image" if name.startswith("priv/") else CHECKOUT) / name
        target = directory / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(infile.read_bytes())
    for name, source in FIXTURES.items():
        (directory / name).write_text(source, encoding="utf-8")
    (directory / "control.bl").write_text("(defn f [x] (+ x 1))\n", encoding="utf-8")


def measure(directory, label, sdk, overlay=False):
    args = [HERE / "bl-check-deep", "--sdk", sdk, "--stream"]
    if overlay:
        args.append("--overlay")
    targets = sorted([*SOURCES, *FIXTURES])
    started = perf_counter()
    with Popen(args, cwd=directory, stdin=PIPE, stdout=PIPE, text=True, encoding="utf-8") as worker:
        timings, reports = [], []
        for paths in (["control.bl"], targets, targets):
            worker.stdin.write(json.dumps(paths) + "\n")
            worker.stdin.flush()
            report = json.loads(worker.stdout.readline())
            assert not report["pending"] and not report["baseline_pending"], report
            reports.append(report)
            now = perf_counter()
            timings.append(now - started)
            started = now
        worker.stdin.close()
        assert worker.wait() in (0, 1)
    for index, phase in enumerate(("startup + control", "fresh analysis", "repeat")):
        print(f"{label} {phase}: {timings[index]:.3f}s", flush=True)
    print(f"{label} repeat: {reports[-1]['cache_hits']}/{len(targets)} cached", flush=True)
    return reports[1]


def normalized(report):
    # Provider-missing errors print both the private worker directory and
    # installed SDK search roots. Other finding text is compared as-is.
    for file in report["files"]:
        error = file.get("analysis-error")
        if not error or error.get("stage") != "dependency":
            continue
        message = re.sub(r"/tmp/bl-check-deep-[a-z0-9_]+", "/tmp/worker", error["message"])
        error["message"] = re.sub(
            r"/nix/store/[a-z0-9]{32}-beam-lisp-sdk-image-[^/\\\"]+",
            "/nix/store/sdk-image",
            message,
        )
    return {field: report[field] for field in ("files", "metrics", "regressions", "ok")}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--reference", type=Path, required=True)
    parser.add_argument("--candidate", type=Path, help="prepared candidate SDK, or use the development overlay")
    args = parser.parse_args()
    reference = args.reference.resolve()
    candidate = args.candidate.resolve() if args.candidate else reference
    with TemporaryDirectory(prefix="bench-check-deep-") as folder:
        directory = Path(folder)
        prepare(directory, reference)
        expected = normalized(measure(directory, "reference", reference))
        actual = normalized(measure(directory, "candidate", candidate, overlay=args.candidate is None))
        for field in ("metrics", "regressions", "ok"):
            if expected[field] != actual[field]:
                raise SystemExit(f"Different {field}: {expected[field]} vs {actual[field]}")
        for before, after in zip(expected["files"], actual["files"], strict=True):
            changed = sorted(key for key in before.keys() | after.keys() if before.get(key) != after.get(key))
            if changed:
                raise SystemExit(f"{before['path']} differs in {', '.join(changed)}")
        print("Complete reports match.")


if __name__ == "__main__":
    main()
