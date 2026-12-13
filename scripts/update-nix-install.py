#!/usr/bin/env python3
"""Update nix/release.json and the generated Nix install section in README.md.

Intended to run from .github/workflows/update-nix-install.yml after a tagged
native release is published, or locally with --check to verify that README.md
matches nix/release.json.
"""

from __future__ import annotations

import argparse
import base64
import difflib
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

START_MARKER = "<!-- nix-install:start -->"
END_MARKER = "<!-- nix-install:end -->"

ASSET_SYSTEM_MAP: dict[str, str] = {
    "enchant-linux-x86_64.tar.gz": "x86_64-linux",
    "enchant-linux-aarch64.tar.gz": "aarch64-linux",
    "enchant-darwin-aarch64.tar.gz": "aarch64-darwin",
    "enchant-darwin-x86_64.tar.gz": "x86_64-darwin",
}

HEX_SHA256_RE = re.compile(r"^[0-9a-fA-F]{64}$")
SRI_SHA256_RE = re.compile(r"^sha256-[A-Za-z0-9+/]{43}=$")
GIT_SHA_RE = re.compile(r"^[0-9a-fA-F]{40}$")
VERSION_LINE_RE = re.compile(r'^version\s*=\s*"(\d+\.\d+\.\d+)"\s*$')


def hex_to_sri(digest: str) -> str:
    """Convert a 64-char hex SHA-256 digest (or validate an existing SRI hash)."""
    raw = digest.strip()
    if SRI_SHA256_RE.match(raw):
        return raw
    if not HEX_SHA256_RE.match(raw):
        raise ValueError(f"expected 64-char hex SHA-256 or sha256-... SRI hash, got {digest!r}")
    encoded = base64.b64encode(bytes.fromhex(raw.lower())).decode("ascii")
    return f"sha256-{encoded}"


def parse_sha256sums(text: str) -> dict[str, str]:
    """Parse sha256sum output into {basename: hex_digest}."""
    parsed: dict[str, str] = {}
    for lineno, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip()
        if not stripped:
            continue
        parts = stripped.split(maxsplit=1)
        if len(parts) != 2:
            raise ValueError(f"malformed SHA256SUMS line {lineno}: {line!r}")
        digest, name = parts[0], parts[1].lstrip("*").strip()
        if not HEX_SHA256_RE.match(digest):
            raise ValueError(f"invalid SHA-256 digest on line {lineno}: {digest!r}")
        parsed[Path(name).name] = digest.lower()
    return parsed


def read_cargo_version(text: str) -> str:
    """Extract [package].version from enchant-native/Cargo.toml."""
    in_package = False
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            in_package = stripped == "[package]"
            continue
        if in_package:
            m = VERSION_LINE_RE.match(stripped)
            if m:
                return m.group(1)
    raise ValueError("could not find [package] version in Cargo.toml")


def prefetch_source_nar_hash(url: str) -> str:
    """Prefetch an unpacked source tarball and return its Nix SRI SHA-256 hash."""
    nix32 = subprocess.check_output(
        ["nix-prefetch-url", "--unpack", "--type", "sha256", url],
        text=True,
    ).strip()
    sri = subprocess.check_output(
        ["nix", "hash", "convert", "--hash-algo", "sha256", "--from", "nix32", "--to", "sri", nix32],
        text=True,
    ).strip()
    return hex_to_sri(sri)


def parse_binary_override(spec: str) -> tuple[str, dict[str, str]]:
    """Parse SYSTEM=URL=HASH into (system, {'url': url, 'hash': sri})."""
    parts = spec.split("=", 2)
    if len(parts) != 3 or not all(parts):
        raise ValueError(f"invalid --binary spec (expected SYSTEM=URL=HASH): {spec!r}")
    system, url, digest = parts
    return system.strip(), {"url": url.strip(), "hash": hex_to_sri(digest)}


def build_manifest(
    *,
    repository: str,
    tag: str,
    version: str,
    rev: str,
    binaries: dict[str, dict[str, str]],
    source_nar_hash: str | None = None,
) -> dict[str, Any]:
    """Construct a canonical nix/release.json manifest."""
    if not tag.strip():
        raise ValueError("release tag must be non-empty")
    if tag.strip() == "latest":
        raise ValueError("refusing to pin mutable 'latest' tag in nix/release.json")
    if not GIT_SHA_RE.match(rev.strip()):
        raise ValueError(f"expected 40-char git revision SHA, got {rev!r}")
    if not binaries:
        raise ValueError("at least one binary artifact is required for a published release")

    normalized_binaries: dict[str, dict[str, str]] = {}
    for system in sorted(binaries):
        entry = binaries[system]
        normalized_binaries[system] = {
            "url": entry["url"],
            "hash": hex_to_sri(entry["hash"]),
        }

    source_entry: dict[str, str] | None = None
    if source_nar_hash:
        source_entry = {
            "url": f"https://github.com/{repository}/archive/refs/tags/{tag}.tar.gz",
            "narHash": hex_to_sri(source_nar_hash),
        }

    return {
        "schemaVersion": 1,
        "repository": repository,
        "tag": tag,
        "version": version,
        "rev": rev.lower(),
        "source": source_entry,
        "binaries": normalized_binaries,
    }


def render_install_markdown(manifest: dict[str, Any]) -> str:
    """Render the README.md Nix installation block from nix/release.json."""
    repo = manifest.get("repository") or "enchant-lang/enchant"
    tag = manifest.get("tag")
    version = manifest.get("version")
    rev = manifest.get("rev")
    source = manifest.get("source")
    binaries: dict[str, dict[str, str]] = manifest.get("binaries") or {}

    lines: list[str] = []

    if tag:
        short_rev = rev[:12] if isinstance(rev, str) and rev else ""
        header_bits = [f"Latest qualified Nix release: `{tag}`"]
        if version:
            header_bits.append(f"(Enchant `{version}`")
            if short_rev:
                header_bits[-1] += f", commit `{short_rev}`)"
            else:
                header_bits[-1] += ")"
        elif short_rev:
            header_bits.append(f"(commit `{short_rev}`)")
        lines.append(" ".join(header_bits) + ".")
        lines.append("")

        lines.append("```sh")
        if "x86_64-linux" in binaries:
            lines.append("# Prebuilt qualified binary (x86_64-linux, no local Rust build)")
            lines.append(f"nix profile install github:{repo}/{tag}#enchant-bin")
            lines.append("")
        lines.append("# Build from source via flake (Linux and macOS)")
        lines.append(f"nix profile install github:{repo}/{tag}")
        lines.append(f"nix run github:{repo}/{tag} -- --help")
        lines.append("```")
        lines.append("")

        flake_url = f"github:{repo}/{tag}"
    else:
        lines.append(
            "Install Enchant with Nix flakes (builds offline from source; prebuilt `#enchant-bin` "
            "and SHA-pinned tarball commands are populated automatically by CI after the next tagged native release)."
        )
        lines.append("")
        lines.append("```sh")
        lines.append(f"nix profile install github:{repo}")
        lines.append(f"nix run github:{repo} -- --help")
        lines.append("```")
        lines.append("")

        flake_url = f"github:{repo}"

    lines.append("Add Enchant as a flake input (NixOS, Home Manager, or project `devShell`):")
    lines.append("")
    lines.append("```nix")
    lines.append("{")
    lines.append(f'  inputs.enchant.url = "{flake_url}";')
    lines.append("  # Optional overlay: nixpkgs.overlays = [ inputs.enchant.overlays.default ];")
    lines.append("  # Package: inputs.enchant.packages.${system}.enchant")
    if binaries:
        lines.append("  # Prebuilt binary (x86_64-linux): inputs.enchant.packages.x86_64-linux.enchant-bin")
    lines.append("}")
    lines.append("```")

    if source and source.get("url") and source.get("narHash"):
        lines.append("")
        lines.append("Without flakes (classic `nix-env` / `fetchTarball`):")
        lines.append("")
        lines.append("```sh")
        lines.append(
            "nix-env -iA enchant -f "
            f'\'(builtins.fetchTarball {{ url = "{source["url"]}"; sha256 = "{source["narHash"]}"; }})'
            "'"
        )
        if "x86_64-linux" in binaries:
            lines.append(
                "# Or the prebuilt x86_64-linux binary:\n"
                "nix-env -iA enchant-bin -f "
                f'\'(builtins.fetchTarball {{ url = "{source["url"]}"; sha256 = "{source["narHash"]}"; }})'
                "'"
            )
        lines.append("```")
    else:
        lines.append("")
        lines.append("Without flakes (from a local checkout):")
        lines.append("")
        lines.append("```sh")
        lines.append("nix-env -if default.nix -A enchant")
        lines.append("```")

    if binaries:
        lines.append("")
        lines.append("| System | Release asset | Nix SRI SHA-256 (`nix/release.json`) |")
        lines.append("| --- | --- | --- |")
        for system in sorted(binaries):
            entry = binaries[system]
            asset_name = Path(entry["url"]).name
            lines.append(f'| `{system}` | [`{asset_name}`]({entry["url"]}) | `{entry["hash"]}` |')

    return "\n".join(lines)


def update_marked_section(document: str, rendered: str) -> str:
    """Replace content between START_MARKER and END_MARKER."""
    start_count = document.count(START_MARKER)
    end_count = document.count(END_MARKER)
    if start_count != 1 or end_count != 1:
        raise ValueError(
            f"expected exactly one {START_MARKER!r} and one {END_MARKER!r} marker "
            f"(found start={start_count}, end={end_count})"
        )
    start_idx = document.index(START_MARKER)
    end_idx = document.index(END_MARKER)
    if end_idx < start_idx:
        raise ValueError(f"{END_MARKER!r} appears before {START_MARKER!r}")

    prefix = document[: start_idx + len(START_MARKER)]
    suffix = document[end_idx:]
    return f"{prefix}\n{rendered.rstrip()}\n{suffix}"


def write_github_output(path: Path, values: dict[str, str]) -> None:
    with path.open("a", encoding="utf-8") as fh:
        for key, value in values.items():
            fh.write(f"{key}={value}\n")


def resolve_version_from_repo(repo_root: Path, rev: str | None, tag: str) -> str:
    """Resolve enchant-native version from Cargo.toml at rev, working tree, or tag."""
    if rev:
        proc = subprocess.run(
            ["git", "-C", str(repo_root), "show", f"{rev}:enchant-native/Cargo.toml"],
            text=True,
            capture_output=True,
            check=False,
        )
        if proc.returncode == 0:
            return read_cargo_version(proc.stdout)
    cargo_toml = repo_root / "enchant-native" / "Cargo.toml"
    if cargo_toml.is_file():
        return read_cargo_version(cargo_toml.read_text(encoding="utf-8"))
    return tag.lstrip("v")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Update nix/release.json and README.md Nix installation instructions."
    )
    parser.add_argument(
        "--repo-root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root directory",
    )
    parser.add_argument(
        "--repository",
        default="",
        help="GitHub owner/repo (defaults to nix/release.json repository)",
    )
    parser.add_argument("--tag", default="", help="Immutable release tag (e.g. v2026.14)")
    parser.add_argument("--version", default="", help="Enchant version (defaults to Cargo.toml)")
    parser.add_argument("--rev", default="", help="40-char git commit SHA for the release")
    parser.add_argument(
        "--revision-file",
        type=Path,
        default=None,
        help="Path to the release 'revision' asset containing the git SHA",
    )
    parser.add_argument(
        "--sha256sums",
        type=Path,
        default=None,
        help="Path to the release SHA256SUMS file",
    )
    parser.add_argument(
        "--binary",
        action="append",
        default=[],
        help="Explicit binary artifact SYSTEM=URL=HASH (may be repeated)",
    )
    parser.add_argument(
        "--source-nar-hash",
        default="",
        help="Unpacked source tarball Nix SRI SHA-256 hash",
    )
    parser.add_argument(
        "--prefetch-source",
        action="store_true",
        help="Compute source.narHash with nix-prefetch-url --unpack",
    )
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify README.md matches nix/release.json without writing files",
    )
    parser.add_argument(
        "--github-output",
        type=Path,
        default=None,
        help="Optional GitHub Actions output file",
    )
    args = parser.parse_args(argv)

    repo_root = args.repo_root.resolve()
    release_path = repo_root / "nix" / "release.json"
    readme_path = repo_root / "README.md"

    existing_release_text = release_path.read_text(encoding="utf-8")
    existing_manifest: dict[str, Any] = json.loads(existing_release_text)
    existing_readme_text = readme_path.read_text(encoding="utf-8")

    repository = args.repository.strip() or existing_manifest.get("repository") or "enchant-lang/enchant"

    if args.tag:
        rev = args.rev.strip()
        if not rev and args.revision_file is not None:
            rev = args.revision_file.read_text(encoding="utf-8").strip()
        if not rev:
            raise SystemExit("error: --rev or --revision-file is required with --tag")

        binaries: dict[str, dict[str, str]] = {}
        if args.sha256sums is not None:
            sums = parse_sha256sums(args.sha256sums.read_text(encoding="utf-8"))
            for asset_name, system in ASSET_SYSTEM_MAP.items():
                if asset_name in sums:
                    binaries[system] = {
                        "url": f"https://github.com/{repository}/releases/download/{args.tag}/{asset_name}",
                        "hash": hex_to_sri(sums[asset_name]),
                    }
        for spec in args.binary:
            system, entry = parse_binary_override(spec)
            binaries[system] = entry

        version = args.version.strip() or resolve_version_from_repo(repo_root, rev, args.tag)

        source_nar_hash: str | None = args.source_nar_hash.strip() or None
        if not source_nar_hash and args.prefetch_source:
            archive_url = f"https://github.com/{repository}/archive/refs/tags/{args.tag}.tar.gz"
            source_nar_hash = prefetch_source_nar_hash(archive_url)

        manifest = build_manifest(
            repository=repository,
            tag=args.tag.strip(),
            version=version,
            rev=rev,
            binaries=binaries,
            source_nar_hash=source_nar_hash,
        )
    else:
        manifest = existing_manifest

    new_release_text = json.dumps(manifest, indent=2) + "\n"
    rendered = render_install_markdown(manifest)
    new_readme_text = update_marked_section(existing_readme_text, rendered)

    release_changed = new_release_text != existing_release_text
    readme_changed = new_readme_text != existing_readme_text
    changed = release_changed or readme_changed

    if args.check:
        if changed:
            if release_changed:
                diff = difflib.unified_diff(
                    existing_release_text.splitlines(keepends=True),
                    new_release_text.splitlines(keepends=True),
                    fromfile="nix/release.json",
                    tofile="nix/release.json (expected)",
                )
                sys.stderr.writelines(diff)
            if readme_changed:
                diff = difflib.unified_diff(
                    existing_readme_text.splitlines(keepends=True),
                    new_readme_text.splitlines(keepends=True),
                    fromfile="README.md",
                    tofile="README.md (expected)",
                )
                sys.stderr.writelines(diff)
            return 1
        return 0

    if release_changed:
        release_path.write_text(new_release_text, encoding="utf-8")
    if readme_changed:
        readme_path.write_text(new_readme_text, encoding="utf-8")

    if args.github_output is not None:
        write_github_output(
            args.github_output,
            {
                "changed": "true" if changed else "false",
                "tag": str(manifest.get("tag") or ""),
                "version": str(manifest.get("version") or ""),
            },
        )

    print(
        json.dumps(
            {
                "changed": changed,
                "release_changed": release_changed,
                "readme_changed": readme_changed,
                "tag": manifest.get("tag"),
                "version": manifest.get("version"),
            }
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
