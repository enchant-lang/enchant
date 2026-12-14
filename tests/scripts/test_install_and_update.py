#!/usr/bin/env python3
"""End-to-end hermetic tests for install.sh and `ec update` (self-update & version detection)."""

from __future__ import annotations

import hashlib
import http.server
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
INSTALL_SH = REPO_ROOT / "install.sh"
PACKAGE_SCRIPT = REPO_ROOT / "scripts" / "package-enchant"
DEFAULT_BIN = REPO_ROOT / "runtime" / "target" / "release" / "enchant-native"


def platform_archive_name() -> str:
    sys_os = platform.system().lower()
    if sys_os == "darwin":
        os_name = "darwin"
    elif sys_os == "linux":
        os_name = "linux"
    else:
        raise RuntimeError(f"unsupported OS for test: {sys_os}")

    mach = platform.machine().lower()
    if mach in ("x86_64", "amd64"):
        arch = "x86_64"
    elif mach in ("aarch64", "arm64"):
        arch = "aarch64"
    else:
        raise RuntimeError(f"unsupported arch for test: {mach}")

    return f"enchant-{os_name}-{arch}.tar.gz"


def build_tarball(staged_prefix: Path, out_tar: Path) -> bytes:
    with tarfile.open(out_tar, "w:gz") as tf:
        tf.add(staged_prefix, arcname="enchant")
    return out_tar.read_bytes()


def sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class MockReleaseState:
    def __init__(self) -> None:
        self.latest_tag = "v2026.50"
        self.releases: dict[str, dict] = {}
        self.files: dict[tuple[str, str], bytes] = {}
        self.api_enabled = True

    def publish(
        self,
        tag: str,
        archive_name: str,
        archive_bytes: bytes,
        rev: str,
        *,
        prerelease: bool = False,
        corrupt_sums: bool = False,
        include_asset: bool = True,
    ) -> None:
        rev_bytes = f"{rev}\n".encode()
        arch_hash = "0" * 64 if corrupt_sums else sha256_hex(archive_bytes)
        rev_hash = sha256_hex(rev_bytes)
        sums_lines = []
        if include_asset:
            sums_lines.append(f"{arch_hash}  {archive_name}")
        sums_lines.append(f"{rev_hash}  revision")
        sums_bytes = ("\n".join(sums_lines) + "\n").encode()

        self.files[(tag, "SHA256SUMS")] = sums_bytes
        self.files[(tag, "revision")] = rev_bytes
        if include_asset:
            self.files[(tag, archive_name)] = archive_bytes

        self.releases[tag] = {
            "tag_name": tag,
            "name": tag,
            "prerelease": prerelease,
            "published_at": "2026-12-14T18:00:00Z",
            "assets_list": [
                n for n in ([archive_name] if include_asset else []) + ["SHA256SUMS", "revision"]
            ],
        }
        if not prerelease:
            self.latest_tag = tag


def start_mock_server(state: MockReleaseState) -> tuple[http.server.ThreadingHTTPServer, str]:
    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: object) -> None:
            pass

        def _base_url(self) -> str:
            host, port = self.server.server_address[:2]
            return f"http://{host}:{port}"

        def _send_json(self, code: int, obj: dict) -> None:
            body = json.dumps(obj).encode()
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def _release_payload(self, tag: str) -> dict:
            rel = state.releases[tag]
            base = self._base_url()
            return {
                "tag_name": rel["tag_name"],
                "name": rel["name"],
                "prerelease": rel["prerelease"],
                "published_at": rel["published_at"],
                "html_url": f"{base}/releases/tag/{tag}",
                "assets": [
                    {
                        "name": name,
                        "browser_download_url": f"{base}/releases/download/{tag}/{name}",
                    }
                    for name in rel["assets_list"]
                ],
            }

        def do_GET(self) -> None:
            path = self.path.split("?", 1)[0]
            if path == "/releases/latest":
                self.send_response(302)
                self.send_header("Location", f"{self._base_url()}/releases/tag/{state.latest_tag}")
                self.end_headers()
                return
            if path.startswith("/releases/tag/"):
                body = b"<html>release page</html>"
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            if path == "/api/releases/latest":
                if not state.api_enabled:
                    self.send_response(403)
                    self.end_headers()
                    return
                self._send_json(200, self._release_payload(state.latest_tag))
                return
            if path.startswith("/api/releases/tags/"):
                tag = path.removeprefix("/api/releases/tags/")
                if not state.api_enabled:
                    self.send_response(403)
                    self.end_headers()
                    return
                if tag not in state.releases:
                    self.send_response(404)
                    self.end_headers()
                    return
                self._send_json(200, self._release_payload(tag))
                return
            if path.startswith("/releases/download/"):
                rest = path.removeprefix("/releases/download/")
                parts = rest.split("/", 1)
                if len(parts) == 2 and (parts[0], parts[1]) in state.files:
                    data = state.files[(parts[0], parts[1])]
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return
            self.send_response(404)
            self.end_headers()

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    host, port = server.server_address[:2]
    return server, f"http://{host}:{port}"


class InstallAndSelfUpdateTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.ec_bin = Path(os.environ.get("ENCHANT_NATIVE_BIN") or DEFAULT_BIN)
        if not cls.ec_bin.is_file():
            raise RuntimeError(f"enchant-native binary missing at {cls.ec_bin}")
        cls.archive_name = platform_archive_name()
        cls.tmp_root = Path(tempfile.mkdtemp(prefix="ec-install-update-test-"))
        cls.staged = cls.tmp_root / "staged"
        subprocess.run(
            [str(PACKAGE_SCRIPT), str(cls.ec_bin), str(cls.staged)],
            cwd=REPO_ROOT,
            check=True,
        )
        cls.tar_v1 = build_tarball(cls.staged, cls.tmp_root / "v1.tar.gz")
        # Add a harmless marker file in v2 share tree so we can verify share tree replacement.
        marker = cls.staged / "share" / "enchant-native" / "update_marker.txt"
        marker.write_text("v2-updated\n")
        cls.tar_v2 = build_tarball(cls.staged, cls.tmp_root / "v2.tar.gz")

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls.tmp_root, ignore_errors=True)

    def _clean_env(self, home: Path, base_url: str) -> dict[str, str]:
        env = {
            "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
            "HOME": str(home),
            "XDG_CACHE_HOME": str(home / "cache"),
            "XDG_STATE_HOME": str(home / "state"),
            "XDG_DATA_HOME": str(home / "data"),
            "XDG_BIN_HOME": str(home / "bin"),
            "ENCHANT_RELEASE_BASE_URL": base_url,
            "ENCHANT_API_BASE_URL": f"{base_url}/api",
            "ENCHANT_NO_UPDATE_CHECK": "1",
        }
        return env

    def test_install_sh_and_self_update_lifecycle(self) -> None:
        state = MockReleaseState()
        rev1 = "1" * 40
        rev2 = "2" * 40
        rev_nightly = "9" * 40
        state.publish("v2026.50", self.archive_name, self.tar_v1, rev1)
        state.publish("latest", self.archive_name, self.tar_v2, rev_nightly, prerelease=True)

        server, base_url = start_mock_server(state)
        try:
            with tempfile.TemporaryDirectory(prefix="ec-user-home-") as td:
                home = Path(td)
                prefix = home / "prefix"
                env = self._clean_env(home, base_url)

                # 1. Install via POSIX `sh install.sh --prefix ...`
                inst = subprocess.run(
                    ["sh", str(INSTALL_SH), "--prefix", str(prefix)],
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(inst.returncode, 0, inst.stdout + inst.stderr)
                self.assertIn("Verified SHA-256 checksum", inst.stdout)
                ec_bin = prefix / "bin" / "ec"
                self.assertTrue(ec_bin.is_symlink())
                self.assertTrue((prefix / "bin" / "enchant-native").is_file())
                self.assertTrue((prefix / "share" / "enchant-native" / ".release.json").is_file())
                self.assertTrue((prefix / "share" / "man" / "man1" / "ec.1").is_file())

                # Installed binary executes cleanly outside the checkout
                ev = subprocess.run(
                    [str(ec_bin), "eval", "(+ 40 2)"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(ev.stdout.strip(), "42")

                # 2. Check against same release -> already up to date
                # Note: the compiled binary has the repo's real git rev, whereas .release.json has rev1/v2026.50.
                # To ensure comparison uses the installed tag when revs differ, publish v2026.50 with same tag & rev1.
                chk1 = subprocess.run(
                    [str(ec_bin), "update", "--check", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                data1 = json.loads(chk1.stdout)
                self.assertTrue(data1["ok"])
                self.assertEqual(data1["status"], "up-to-date")
                self.assertFalse(data1["update_available"])
                self.assertEqual(data1["latest_tag"], "v2026.50")

                # 3. Publish v2026.51 -> detect new version!
                state.publish("v2026.51", self.archive_name, self.tar_v2, rev2)
                chk2 = subprocess.run(
                    [str(ec_bin), "update", "--check", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                data2 = json.loads(chk2.stdout)
                self.assertTrue(data2["ok"])
                self.assertEqual(data2["status"], "update-available")
                self.assertTrue(data2["update_available"])
                self.assertEqual(data2["latest_tag"], "v2026.51")

                # Verify update cache was populated
                cache_file = home / "cache" / "enchant" / "update-check.json"
                self.assertTrue(cache_file.is_file())
                cache_data = json.loads(cache_file.read_text())
                self.assertTrue(cache_data["update_available"])
                self.assertEqual(cache_data["latest_tag"], "v2026.51")

                # 3b. Agents are told proactively (without running `ec update --check`)!
                agent_env = dict(env)
                agent_env.pop("ENCHANT_NO_UPDATE_CHECK", None)

                # Non-TTY `ec --version --json` includes structured `update_available` + stderr notice
                ver_j = subprocess.run(
                    [str(ec_bin), "--version", "--json"],
                    cwd=home,
                    env=agent_env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                vj = json.loads(ver_j.stdout)
                self.assertEqual(vj["update_available"]["latest_tag"], "v2026.51")
                self.assertEqual(vj["update_available"]["command"], "ec update")
                self.assertIn("v2026.51", ver_j.stderr)

                # Non-TTY `ec help --json` includes structured `update_available` + stderr notice
                help_j = subprocess.run(
                    [str(ec_bin), "help", "--json"],
                    cwd=home,
                    env=agent_env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                hj = json.loads(help_j.stdout)
                self.assertEqual(hj["update_available"]["latest_tag"], "v2026.51")
                self.assertIn("v2026.51", help_j.stderr)

                # Non-TTY dev CLI command (`ec ask modules --json`) keeps stdout valid JSON and notifies on stderr
                ask_j = subprocess.run(
                    [str(ec_bin), "ask", "modules", "--json"],
                    cwd=home,
                    env=agent_env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertTrue(json.loads(ask_j.stdout)["ok"])
                self.assertIn("v2026.51", ask_j.stderr)

                # User code execution (`ec eval`) does NOT pollute stderr
                ev_quiet = subprocess.run(
                    [str(ec_bin), "eval", "(+ 40 2)"],
                    cwd=home,
                    env=agent_env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(ev_quiet.stdout.strip(), "42")
                self.assertNotIn("v2026.51", ev_quiet.stderr)

                # MCP (`ec mcp`) proactively injects notice into `initialize.instructions` and `enchant_repl_status`
                mcp_reqs = (
                    json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 1,
                            "method": "initialize",
                            "params": {"protocolVersion": "2024-11-05"},
                        }
                    )
                    + "\n"
                    + json.dumps(
                        {
                            "jsonrpc": "2.0",
                            "id": 2,
                            "method": "tools/call",
                            "params": {"name": "enchant_repl_status", "arguments": {}},
                        }
                    )
                    + "\n"
                )
                mcp_run = subprocess.run(
                    [str(ec_bin), "mcp", "--root", str(home)],
                    cwd=home,
                    env=agent_env,
                    input=mcp_reqs,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                mcp_lines = [json.loads(line) for line in mcp_run.stdout.splitlines() if line.strip()]
                self.assertGreaterEqual(len(mcp_lines), 2)
                self.assertIn("v2026.51", mcp_lines[0]["result"]["instructions"])
                status_payload = json.loads(mcp_lines[1]["result"]["content"][0]["text"])
                self.assertEqual(status_payload["update_available"]["latest_tag"], "v2026.51")

                # Legacy MCP (`ec mcp --legacy`) also injects notice into `initialize.instructions`
                legacy_mcp = subprocess.run(
                    [str(ec_bin), "mcp", "--legacy", "--root", str(home)],
                    cwd=home,
                    env=agent_env,
                    input=mcp_reqs.splitlines()[0] + "\n",
                    capture_output=True,
                    text=True,
                    check=True,
                )
                legacy_init = json.loads(legacy_mcp.stdout.strip())
                self.assertIn("v2026.51", legacy_init["result"]["instructions"])

                # Opt-out (`ENCHANT_NO_UPDATE_CHECK=1`) suppresses notices cleanly
                ver_optout = subprocess.run(
                    [str(ec_bin), "--version", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertNotIn("update_available", json.loads(ver_optout.stdout))
                self.assertEqual(ver_optout.stderr.strip(), "")

                # 4. Self-update in place!
                upd = subprocess.run(
                    [str(ec_bin), "update", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                upd_data = json.loads(upd.stdout)
                self.assertTrue(upd_data["ok"])
                self.assertTrue(upd_data["updated"])
                self.assertEqual(upd_data["tag"], "v2026.51")
                self.assertTrue(
                    (prefix / "share" / "enchant-native" / "update_marker.txt").is_file()
                )
                receipt = json.loads(
                    (prefix / "share" / "enchant-native" / ".release.json").read_text()
                )
                self.assertEqual(receipt["tag"], "v2026.51")
                self.assertEqual(receipt["rev"], rev2)

                # Cache now reflects up-to-date
                cache_after = json.loads(cache_file.read_text())
                self.assertFalse(cache_after["update_available"])

                # 5. Subsequent check reports up-to-date
                chk3 = subprocess.run(
                    [str(ec_bin), "update", "--check", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                data3 = json.loads(chk3.stdout)
                self.assertEqual(data3["status"], "up-to-date")
                self.assertFalse(data3["update_available"])

                # 6. API rate-limit (403) gracefully falls back to /releases/latest redirect!
                state.api_enabled = False
                chk_fallback = subprocess.run(
                    [str(ec_bin), "update", "--check", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertEqual(json.loads(chk_fallback.stdout)["latest_tag"], "v2026.51")
                state.api_enabled = True

                # 7. Corrupt SHA-256 checksum fails closed and preserves working install!
                state.publish(
                    "v2026.99", self.archive_name, self.tar_v1, "3" * 40, corrupt_sums=True
                )
                bad = subprocess.run(
                    [str(ec_bin), "update", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(bad.returncode, 0)
                self.assertIn("SHA-256", bad.stdout + bad.stderr)
                # Existing installation untouched
                self.assertTrue(
                    (prefix / "share" / "enchant-native" / "update_marker.txt").is_file()
                )

                # 8. install.sh also fails closed on corrupt SHA-256
                bad_sh = subprocess.run(
                    ["sh", str(INSTALL_SH), "--prefix", str(home / "corrupt")],
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(bad_sh.returncode, 0)
                self.assertIn("SHA-256 mismatch", bad_sh.stderr)
                self.assertFalse((home / "corrupt" / "bin" / "ec").exists())

                # 9. Nightly channel resolves `latest` prerelease
                chk_nightly = subprocess.run(
                    [str(ec_bin), "update", "--check", "--channel", "nightly", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                dn = json.loads(chk_nightly.stdout)
                self.assertEqual(dn["latest_tag"], "latest")
                self.assertEqual(dn["channel"], "nightly")
                self.assertTrue(dn["update_available"])

                # 10. Cargo build binary refuses in-place overwrite without --prefix
                cargo_refuse = subprocess.run(
                    [str(self.ec_bin), "update", "--json"],
                    cwd=home,
                    env=env,
                    capture_output=True,
                    text=True,
                )
                self.assertNotEqual(cargo_refuse.returncode, 0)
                self.assertIn("Cargo build", cargo_refuse.stdout + cargo_refuse.stderr)
        finally:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    unittest.main()
