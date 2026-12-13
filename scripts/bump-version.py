#!/usr/bin/env python3
"""Monotonically bump enchant-native's version on main.

Versioning policy:
  - MAJOR is maintained manually in enchant-native/Cargo.toml.
  - MINOR increments by 1 (and resets PATCH to 0) for each merged PR on main.
  - PATCH increments by 1 for each direct commit pushed to main without a PR.

In CI, PR association is resolved via GitHub's `/commits/{sha}/pulls` API
(covering merge commits, squash merges, and multi-commit rebase merges without
double-counting). Offline runs fall back to git commit-subject parsing.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path
from typing import Callable

BUMP_COMMIT_PREFIX = "chore(version): "
IGNORED_BOT_COMMIT_PREFIXES = (
    BUMP_COMMIT_PREFIX,
    "chore(nix): ",
)
PACKAGE_NAME = "enchant-native"
ZERO_SHA_RE = re.compile(r"^0+$")
VERSION_LINE_RE = re.compile(r'^(version\s*=\s*")(\d+)\.(\d+)\.(\d+)(".*)$')
MAN_HEADER_RE = re.compile(r'^(\.TH\s+"EC"\s+"1"\s+""\s+"Enchant\s+)(\d+\.\d+\.\d+)("\s+"Enchant User Manual")$')
MERGE_PR_RE = re.compile(r"^Merge pull request #(\d+)\b")
SQUASH_PR_RE = re.compile(r"\(#(\d+)\)$")


def parse_version(raw: str) -> tuple[int, int, int]:
    parts = raw.strip().split(".")
    if len(parts) != 3 or not all(p.isdigit() for p in parts):
        raise ValueError(f"invalid semver triple: {raw!r}")
    return (int(parts[0]), int(parts[1]), int(parts[2]))


def format_version(ver: tuple[int, int, int]) -> str:
    return f"{ver[0]}.{ver[1]}.{ver[2]}"


def read_cargo_toml_version(text: str) -> tuple[int, int, int]:
    in_package = False
    for line in text.splitlines():
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            in_package = stripped == "[package]"
            continue
        if in_package:
            m = VERSION_LINE_RE.match(stripped)
            if m:
                return (int(m.group(2)), int(m.group(3)), int(m.group(4)))
    raise ValueError("could not find [package] version in Cargo.toml")


def update_cargo_toml_version(text: str, new_version: str) -> str:
    parse_version(new_version)
    lines = text.splitlines(keepends=True)
    out: list[str] = []
    in_package = False
    replaced = False

    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            in_package = stripped == "[package]"
            out.append(line)
            continue
        if in_package and not replaced:
            newline = "\r\n" if line.endswith("\r\n") else ("\n" if line.endswith("\n") else "")
            body = line[:-len(newline)] if newline else line
            m = VERSION_LINE_RE.match(body)
            if m:
                out.append(f"{m.group(1)}{new_version}{m.group(5)}{newline}")
                replaced = True
                continue
        out.append(line)

    if not replaced:
        raise ValueError("could not update [package] version in Cargo.toml")
    return "".join(out)


def update_cargo_lock_version(text: str, package_name: str, new_version: str) -> str:
    parse_version(new_version)
    lines = text.splitlines(keepends=True)
    out: list[str] = []
    in_pkg = False
    matched_pkg = False
    replaced = False

    for line in lines:
        stripped = line.strip()
        if stripped == "[[package]]":
            in_pkg = True
            matched_pkg = False
            out.append(line)
            continue
        if in_pkg and stripped.startswith("[") and stripped != "[[package]]":
            in_pkg = False
            matched_pkg = False
            out.append(line)
            continue
        if in_pkg and stripped == f'name = "{package_name}"':
            matched_pkg = True
            out.append(line)
            continue
        if in_pkg and matched_pkg and not replaced:
            newline = "\r\n" if line.endswith("\r\n") else ("\n" if line.endswith("\n") else "")
            body = line[:-len(newline)] if newline else line
            m = VERSION_LINE_RE.match(body)
            if m:
                out.append(f"{m.group(1)}{new_version}{m.group(5)}{newline}")
                replaced = True
                continue
        out.append(line)

    if not replaced:
        raise ValueError(f"could not update package {package_name!r} version in Cargo.lock")
    return "".join(out)


def update_man_page_version(text: str, new_version: str) -> str:
    parse_version(new_version)
    lines = text.splitlines(keepends=True)
    if not lines:
        raise ValueError("empty man page")
    first = lines[0]
    newline = "\r\n" if first.endswith("\r\n") else ("\n" if first.endswith("\n") else "")
    body = first[:-len(newline)] if newline else first
    m = MAN_HEADER_RE.match(body)
    if not m:
        raise ValueError(f"unexpected ec.1 .TH header: {body!r}")
    lines[0] = f"{m.group(1)}{new_version}{m.group(3)}{newline}"
    return "".join(lines)


def classify_commit_subject(subject: str) -> list[int]:
    s = subject.strip()
    m = MERGE_PR_RE.match(s)
    if m:
        return [int(m.group(1))]
    m = SQUASH_PR_RE.search(s)
    if m:
        return [int(m.group(1))]
    return []


def query_github_commit_prs(
    repo: str,
    sha: str,
    token: str,
    base_branch: str,
    api_base: str = "https://api.github.com",
) -> list[int]:
    url = f"{api_base.rstrip('/')}/repos/{repo}/commits/{sha}/pulls"
    req = urllib.request.Request(
        url,
        headers={
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "enchant-bump-version",
        },
    )
    with urllib.request.urlopen(req, timeout=20) as resp:
        payload = json.loads(resp.read().decode("utf-8"))

    prs: set[int] = set()
    if isinstance(payload, list):
        for pr in payload:
            if not isinstance(pr, dict):
                continue
            if not pr.get("merged_at"):
                continue
            base = pr.get("base") or {}
            if base.get("ref") != base_branch:
                continue
            num = pr.get("number")
            if isinstance(num, int):
                prs.add(num)
    return sorted(prs)


def compute_next_version(
    current: tuple[int, int, int],
    commits: list[tuple[str, str]],
    pr_lookup: Callable[[str, str], list[int]],
) -> tuple[tuple[int, int, int], bool, int, int]:
    """Compute the next (major, minor, patch) for chronological first-parent commits."""
    if not commits:
        return (current, False, 0, 0)

    major, minor, patch = current
    seen_prs: set[int] = set()
    pr_bumps = 0
    direct_bumps = 0

    for sha, subject in commits:
        if subject.strip().startswith(IGNORED_BOT_COMMIT_PREFIXES):
            continue
        prs = pr_lookup(sha, subject)
        if prs:
            new_prs = [n for n in prs if n not in seen_prs]
            if new_prs:
                seen_prs.update(new_prs)
                minor += len(new_prs)
                patch = 0
                pr_bumps += len(new_prs)
        else:
            patch += 1
            direct_bumps += 1

    next_ver = (major, minor, patch)
    return (next_ver, next_ver != current, pr_bumps, direct_bumps)


def run_git(repo_root: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-C", str(repo_root), *args],
        text=True,
        capture_output=True,
        check=check,
    )


def last_accounted_commit(repo_root: Path, head: str) -> str:
    """The last pushed version records the head it actually counted."""
    marker = run_git(repo_root, "log", head, "--first-parent", "-1",
                     "--grep=^Version-Through: [0-9a-f]", "--format=%(trailers:key=Version-Through,valueonly)").stdout.strip()
    if marker:
        return marker
    # First installation starts at the merge introducing this workflow.
    install = run_git(repo_root, "log", head, "--first-parent", "--diff-filter=A", "-1",
                      "--format=%H", "--", ".github/workflows/bump-version.yml").stdout.strip()
    if not install:
        raise ValueError("version workflow installation commit unavailable")
    return f"{install}^1"


def list_pushed_commits(repo_root: Path, before: str | None, after: str) -> list[tuple[str, str]]:
    after_sha = run_git(repo_root, "rev-parse", "--verify", f"{after}^{{commit}}").stdout.strip()

    use_range = False
    if before and not ZERO_SHA_RE.match(before):
        check_before = run_git(repo_root, "cat-file", "-e", f"{before}^{{commit}}", check=False)
        if check_before.returncode == 0:
            anc = run_git(repo_root, "merge-base", "--is-ancestor", before, after_sha, check=False)
            if anc.returncode == 0:
                use_range = True

    if use_range:
        shas = run_git(
            repo_root, "rev-list", "--first-parent", "--reverse", f"{before}..{after_sha}"
        ).stdout.splitlines()
    else:
        shas = [after_sha]

    commits: list[tuple[str, str]] = []
    for sha in shas:
        sha = sha.strip()
        if not sha:
            continue
        subj = run_git(repo_root, "show", "-s", "--format=%s", sha).stdout.strip()
        commits.append((sha, subj))
    return commits


def write_github_output(path: Path, values: dict[str, str]) -> None:
    with path.open("a", encoding="utf-8") as fh:
        for k, v in values.items():
            fh.write(f"{k}={v}\n")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Bump enchant-native version monotonically.")
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parent.parent)
    parser.add_argument("--before", default="", help="Previous ref/SHA before push")
    parser.add_argument("--since-release", action="store_true", help="Count all main commits since the last recorded version")
    parser.add_argument("--after", default="HEAD", help="New ref/SHA after push")
    parser.add_argument("--base-branch", default="main", help="Base branch name for PR filtering")
    parser.add_argument(
        "--bump",
        choices=["auto", "minor", "patch"],
        default="auto",
        help="Bump mode: auto (inspect commits), minor, or patch",
    )
    parser.add_argument("--dry-run", action="store_true", help="Compute without writing files")
    parser.add_argument("--github-output", type=Path, default=None)
    args = parser.parse_args(argv)

    repo_root = args.repo_root.resolve()
    cargo_toml = repo_root / "enchant-native" / "Cargo.toml"
    cargo_lock = repo_root / "enchant-native" / "Cargo.lock"
    man_page = repo_root / "docs" / "man" / "man1" / "ec.1"

    toml_text = cargo_toml.read_text(encoding="utf-8")
    lock_text = cargo_lock.read_text(encoding="utf-8")
    man_text = man_page.read_text(encoding="utf-8") if man_page.is_file() else None
    current = read_cargo_toml_version(toml_text)

    if args.bump == "minor":
        next_ver = (current[0], current[1] + 1, 0)
        changed, pr_bumps, direct_bumps = True, 1, 0
    elif args.bump == "patch":
        next_ver = (current[0], current[1], current[2] + 1)
        changed, pr_bumps, direct_bumps = True, 0, 1
    else:
        before = last_accounted_commit(repo_root, args.after) if args.since_release else args.before.strip() or None
        commits = list_pushed_commits(repo_root, before, args.after)
        token = os.environ.get("GITHUB_TOKEN", "").strip()
        gh_repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
        api_base = os.environ.get("GITHUB_API_URL", "https://api.github.com").strip()

        def lookup(sha: str, subject: str) -> list[int]:
            if token and gh_repo:
                try:
                    return query_github_commit_prs(
                        gh_repo, sha, token, args.base_branch, api_base=api_base
                    )
                except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
                    print(
                        f"warning: GitHub PR lookup failed for {sha[:12]} ({exc}); falling back to subject",
                        file=sys.stderr,
                    )
            return classify_commit_subject(subject)

        next_ver, changed, pr_bumps, direct_bumps = compute_next_version(current, commits, lookup)

    old_str = format_version(current)
    new_str = format_version(next_ver)

    if changed and not args.dry_run:
        cargo_toml.write_text(update_cargo_toml_version(toml_text, new_str), encoding="utf-8")
        cargo_lock.write_text(
            update_cargo_lock_version(lock_text, PACKAGE_NAME, new_str), encoding="utf-8"
        )
        if man_text is not None:
            man_page.write_text(update_man_page_version(man_text, new_str), encoding="utf-8")

    summary = {
        "changed": "true" if changed else "false",
        "old_version": old_str,
        "new_version": new_str,
        "pr_bumps": str(pr_bumps),
        "direct_bumps": str(direct_bumps),
    }
    if args.github_output is not None:
        write_github_output(args.github_output, summary)

    print(json.dumps(summary))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
