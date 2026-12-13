"""Run from the repository root. Textual leads only, including comments and prose."""

import collections
import pathlib
import re
import subprocess

project = "src packages/datom/src packages/auth/src packages/loom/src priv/boot priv/std priv/lib priv/enchant priv/compat examples".split()
roots = project + ["priv/host", "test/bl", "test/ec"]
paths = subprocess.check_output(["git", "ls-files", "-z", "--", *roots])
providers = collections.defaultdict(list)
declarations = collections.defaultdict(set)
signal = re.compile(r"\b(?:BeamLisp\.|erlang/|ets/|gen_server/|Elixir\.)")
namespace = re.compile(r"^\(ns\s+(?:\^:native\s+)?([\w.-]+)", re.M)
counts = {root: collections.Counter() for root in roots}

for path in paths.decode().split("\0"):
    match = re.search(r"\.(ec|bl)(?:\.org|\.md)?$", path)
    if not match:
        continue
    root = next(r for r in roots if path.startswith(r + "/"))
    src = pathlib.Path(path).read_text(errors="replace")
    counts[root][match[1]] += 1
    if signal.search(src):
        counts[root]["signal"] += 1
    if root in project:
        stem = path[len(root) + 1 : match.start()]
        providers[stem.replace("/", ".").replace("_", "-")].append(path)
        for ns in namespace.findall(src):
            declarations[ns].add(path)

print("Root ec bl signal")
for root, row in counts.items():
    print(root, row["ec"], row["bl"], row["signal"])

for label, group in [("stems", providers), ("declarations", declarations)]:
    duplicates = sorted(key for key, files in group.items() if len(files) > 1)
    print(label, len(group), "duplicates", len(duplicates))
    for key in duplicates:
        print(key, *sorted(group[key]))
