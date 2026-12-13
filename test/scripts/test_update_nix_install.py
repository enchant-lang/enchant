#!/usr/bin/env python3
"""Unit tests for scripts/update-nix-install.py and the Nix install workflow."""

from __future__ import annotations

import base64
import hashlib
import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parents[2] / "scripts" / "update-nix-install.py"
SPEC = importlib.util.spec_from_file_location("update_nix_install", SCRIPT_PATH)
assert SPEC and SPEC.loader
mod = importlib.util.module_from_spec(SPEC)
sys.modules["update_nix_install"] = mod
SPEC.loader.exec_module(mod)

SAMPLE_HEX = hashlib.sha256(b"enchant-release-payload").hexdigest()
SAMPLE_SRI = "sha256-" + base64.b64encode(bytes.fromhex(SAMPLE_HEX)).decode("ascii")
SOURCE_HEX = hashlib.sha256(b"enchant-source-tree").hexdigest()
SOURCE_SRI = "sha256-" + base64.b64encode(bytes.fromhex(SOURCE_HEX)).decode("ascii")
SAMPLE_REV = "a" * 40


class UpdateNixInstallTest(unittest.TestCase):
    def test_workflow_is_parseable(self) -> None:
        import yaml

        workflow = SCRIPT_PATH.parents[1] / ".github/workflows/update-nix-install.yml"
        parsed = yaml.safe_load(workflow.read_text(encoding="utf-8"))
        self.assertIn("update-nix-install", parsed["jobs"])

    def test_hex_to_sri_and_validation(self) -> None:
        self.assertEqual(mod.hex_to_sri(SAMPLE_HEX), SAMPLE_SRI)
        self.assertEqual(mod.hex_to_sri(SAMPLE_HEX.upper()), SAMPLE_SRI)
        self.assertEqual(mod.hex_to_sri(SAMPLE_SRI), SAMPLE_SRI)
        with self.assertRaises(ValueError):
            mod.hex_to_sri("not-a-hash")

    def test_parse_sha256sums(self) -> None:
        sums = mod.parse_sha256sums(
            f"{SAMPLE_HEX}  enchant-linux-x86_64.tar.gz\n"
            f"{SOURCE_HEX} *./revision\n"
        )
        self.assertEqual(sums["enchant-linux-x86_64.tar.gz"], SAMPLE_HEX)
        self.assertEqual(sums["revision"], SOURCE_HEX)

    def test_rejects_mutable_latest_tag(self) -> None:
        with self.assertRaises(ValueError):
            mod.build_manifest(
                repository="enchant-lang/enchant",
                tag="latest",
                version="0.61.11",
                rev=SAMPLE_REV,
                binaries={
                    "x86_64-linux": {
                        "url": "https://example.invalid/enchant.tar.gz",
                        "hash": SAMPLE_HEX,
                    }
                },
            )

    def test_end_to_end_update_and_check_mode(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "nix").mkdir()
            (root / "enchant-native").mkdir()
            (root / "enchant-native" / "Cargo.toml").write_text(
                '[package]\nname = "enchant-native"\nversion = "0.62.0"\n',
                encoding="utf-8",
            )
            (root / "nix" / "release.json").write_text(
                json.dumps(
                    {
                        "schemaVersion": 1,
                        "repository": "enchant-lang/enchant",
                        "tag": None,
                        "version": None,
                        "rev": None,
                        "source": None,
                        "binaries": {},
                    },
                    indent=2,
                )
                + "\n",
                encoding="utf-8",
            )
            (root / "README.md").write_text(
                "# Enchant\n\n## Install with Nix\n\n"
                f"{mod.START_MARKER}\nstale\n{mod.END_MARKER}\n\n## More\n",
                encoding="utf-8",
            )

            # Stale README fails --check.
            self.assertEqual(mod.main(["--repo-root", str(root), "--check"]), 1)

            sums_path = root / "SHA256SUMS"
            sums_path.write_text(
                f"{SAMPLE_HEX}  enchant-linux-x86_64.tar.gz\n",
                encoding="utf-8",
            )
            rev_path = root / "revision"
            rev_path.write_text(f"{SAMPLE_REV}\n", encoding="utf-8")
            gh_out = root / "github_output.txt"

            rc = mod.main(
                [
                    "--repo-root",
                    str(root),
                    "--tag",
                    "v2026.14",
                    "--revision-file",
                    str(rev_path),
                    "--sha256sums",
                    str(sums_path),
                    "--source-nar-hash",
                    SOURCE_SRI,
                    "--github-output",
                    str(gh_out),
                ]
            )
            self.assertEqual(rc, 0)

            manifest = json.loads((root / "nix" / "release.json").read_text(encoding="utf-8"))
            self.assertEqual(manifest["tag"], "v2026.14")
            self.assertEqual(manifest["version"], "0.62.0")
            self.assertEqual(manifest["rev"], SAMPLE_REV)
            self.assertEqual(
                manifest["binaries"]["x86_64-linux"],
                {
                    "url": "https://github.com/enchant-lang/enchant/releases/download/v2026.14/enchant-linux-x86_64.tar.gz",
                    "hash": SAMPLE_SRI,
                },
            )
            self.assertEqual(
                manifest["source"],
                {
                    "url": "https://github.com/enchant-lang/enchant/archive/refs/tags/v2026.14.tar.gz",
                    "narHash": SOURCE_SRI,
                },
            )

            readme = (root / "README.md").read_text(encoding="utf-8")
            self.assertIn("nix profile install github:enchant-lang/enchant/v2026.14#enchant-bin", readme)
            self.assertIn(SAMPLE_SRI, readme)
            self.assertIn(SOURCE_SRI, readme)
            self.assertIn("## More", readme)

            # Now --check passes cleanly.
            self.assertEqual(mod.main(["--repo-root", str(root), "--check"]), 0)
            self.assertIn("changed=true\n", gh_out.read_text(encoding="utf-8"))

    def test_repo_readme_matches_release_json(self) -> None:
        repo_root = SCRIPT_PATH.parents[1]
        self.assertEqual(mod.main(["--repo-root", str(repo_root), "--check"]), 0)


if __name__ == "__main__":
    unittest.main()
