"""Build-local ECVM SDK. Only ecvmd owns guest processes and CIDs."""

import base64
import fcntl
import hashlib
import json
import re
import secrets
import socket
import subprocess as sp
import threading
import time
import urllib.request
from pathlib import Path

RELEASE = Path(__file__).resolve().parents[2]
VM = [
    str(RELEASE / "bin/enchant-native"), "exec-image",
    str(RELEASE / "share/ecvm.ecimg"), "(apply ecvm/-main *command-line-args*)", "--",
]
CACHE = Path.home() / ".cache/ecvm/disks"
CACHE.mkdir(mode=0o700, parents=True, exist_ok=True)


def digest(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def disk(key, build):
    dest = (Path.cwd() if key.startswith("tree-") else CACHE) / key
    with open(str(dest) + ".lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if dest.exists():
            return dest, True
        tmp = dest.with_suffix(".tmp")
        tmp.unlink(missing_ok=True)
        args = build()
        sp.run(
            VM + args + [":out", str(tmp)],
            cwd=RELEASE / "init",
            stdout=sp.DEVNULL,
            check=True,
            timeout=300,
        )
        if tmp.stat().st_size < 4096:
            raise RuntimeError("Empty image")
        tmp.replace(dest)
        return dest, False


def output(args):
    p = sp.run(args, capture_output=True, text=True, timeout=900)
    if p.returncode:
        raise ValueError(p.stderr[-800:])
    return p.stdout


# Pin the station registry resolution for the session and key all lookups by it.
PIN = next(
    line.split(" path:")[1]
    for line in output(["nix", "registry", "list"]).splitlines()
    if line.startswith("system flake:nixpkgs path:")
)


def profile(packages):
    if (
        not isinstance(packages, list)
        or len(packages) > 48
        or any(not re.fullmatch(r"[a-zA-Z0-9_][a-zA-Z0-9_.+-]*", a) for a in packages)
    ):
        raise ValueError("Expected nixpkgs attributes")
    names = list(dict.fromkeys(packages or ["python3Minimal"]))
    key = "pkg-" + digest([str(RELEASE), PIN, names])

    def build():
        # Evaluate the pinned store tree directly, avoiding a flake copy per miss.
        roots = CACHE / (key + "-roots")
        result = json.loads(
            output(["nix", "build", "--json", "--out-link", str(roots), "--file", PIN, *names])
        )
        paths = [p for item in result for p in item["outputs"].values()]
        return ["image", ":paths", " ".join(dict.fromkeys(paths))]

    return disk(key, build)


def lease(action, token, **data):
    config = Path.home() / ".config/ecvm"
    url = (config / "url").read_text().strip()
    key = (config / "key").read_text().strip()
    req = urllib.request.Request(
        url + "/api/lease",
        data=json.dumps(dict(action=action, token=token, **data)).encode(),
        headers={"x-ecvm-key": key, "x-ecvm-local": key, "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=10) as response:
        return json.load(response)


def console(cmd):
    # Neither command nor output can introduce a control record.
    encoded = base64.b64encode(cmd.encode()).decode()
    wire = (f"cd /work 2>/dev/null || :; echo {encoded} | base64 -d | sh >/tmp/.out 2>&1; "
            "r=$?; base64 /tmp/.out; exit $r")
    if len(wire) >= 3800:
        raise ValueError("Put longer commands in a project script")
    return wire


class Machine:
    def __init__(self):
        self.token = secrets.token_hex(32)
        self.lock = threading.Lock()
        self.lifecycle = threading.Lock()
        self.closed = threading.Event()
        self.seq = 0

    def renew(self):
        while not self.closed.wait(20):
            try:
                lease("renew", self.token)
            except OSError:
                # A transient outage can recover within the 90 second lease.
                continue

    def restore(self, snap, tree, packages):
        with self.lock:
            if self.closed.is_set():
                raise RuntimeError("Canceled")
            threading.Thread(target=self.renew, daemon=True).start()
            activate = (
                f"hostname vm-{secrets.token_hex(5)}; echo {secrets.token_hex(32)} > /dev/urandom; "
                "sh /store/guest/restore"
            )
            return self._request(
                activate, 30, dict(snap=str(snap), work=str(tree), profile=str(packages))
            )

    def run(self, cmd, timeout=30):
        with self.lock:
            try:
                return self._request(cmd, timeout)
            except OSError:
                # Ambiguous delivery. Never repeat the command or consume its
                # response as the result of a later command.
                self.close()
                raise

    def _request(self, cmd, timeout, disks=None):
        wire = console(cmd)
        end = time.monotonic() + timeout
        with self.lifecycle:
            if self.closed.is_set():
                raise RuntimeError("VM closed")
            if disks:
                lease("open", self.token, cmd=wire, **disks)
            else:
                lease("exec", self.token, cmd=wire, seq=self.seq)
        delay = .005
        while not self.closed.wait(delay) and time.monotonic() < end:
            r = lease("status", self.token, seq=self.seq)
            if r["state"] == "absent":
                if not disks or time.monotonic() > end - timeout + 2:
                    break
            elif r["state"] in ("lost", "overflow"):
                self.close()
                raise RuntimeError("ECVM " + r["state"])
            elif r.get("runs") == self.seq + 1:
                self.seq += 1
                self.cid = r["cid"]
                return dict(exit=r["exit"], output=base64.b64decode(r["output"]).decode(errors="replace"))
            delay = min(delay * 1.5, .2)
        self.close()
        raise RuntimeError("VM lost or deadline exceeded")

    def close(self):
        with self.lifecycle:
            if self.closed.is_set():
                return
            self.closed.set()
            try:
                lease("close", self.token)
            except OSError:
                pass  # ecvmd also reclaims abandoned leases.

    def connect(self, port, wait=5):
        if lease("status", self.token, seq=self.seq).get("cid") != self.cid:
            raise RuntimeError("ECVM lease lost")
        end = time.monotonic() + wait
        while not self.closed.is_set():
            s = socket.socket(socket.AF_VSOCK)
            try:
                s.settimeout(5)
                s.connect((self.cid, 5000))
                s.sendall(port.to_bytes(2, "big"))
                if s.recv(1) == b"+":
                    return s
            except OSError:
                pass
            s.close()
            if time.monotonic() >= end:
                break
            time.sleep(0.02)
        raise RuntimeError(f"Port {port} did not become ready")
