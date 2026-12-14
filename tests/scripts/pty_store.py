"""Round trip a terminal through service-manager activation and FDSTORE.

Run with the path to the packaged ec executable. No systemd unit is needed.
"""
import array
import os
import select
from pathlib import Path
import socket
import subprocess
import sys
import tempfile


def check(binary):
    with tempfile.TemporaryDirectory() as tmp, socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as listener:
        address = str(Path(tmp) / "notify")
        listener.bind(address)
        listener.settimeout(4)
        master, slave = os.openpty()
        try:
            expr = """(let [input (first (ec.sd/listen-fds))
                          id (ec.pty/adopt (:fd input) 0)]
                      (assert (= "sample" (:name input)))
                      (assert (empty? (ec.sd/listen-fds)))
                      (assert (try (ec.pty/adopt (:fd input) 0) false (catch _ true)))
                      (assert (ec.sd/notify "FDSTORE=1" [id])))"""
            # exec preserves the PID checked by LISTEN_PID.
            bootstrap = """import os, sys
os.dup2(int(sys.argv[1]), 3, inheritable=True)
os.environ['LISTEN_PID'] = str(os.getpid())
os.execv(sys.argv[2], sys.argv[2:])"""
            subprocess.run([sys.executable, "-c", bootstrap, str(master), binary, "eval", expr],
                           env=dict(HOME=tmp, PATH=os.environ["PATH"], LISTEN_FDS="1",
                                    LISTEN_FDNAMES="sample", NOTIFY_SOCKET=address),
                           pass_fds=(master,), cwd=tmp, timeout=12, check=True)
            ids = array.array("i")
            data, control, _, _ = listener.recvmsg(128, socket.CMSG_SPACE(ids.itemsize))
            assert data == b"FDSTORE=1"
            [(level, kind, payload)] = control
            assert (level, kind) == (socket.SOL_SOCKET, socket.SCM_RIGHTS)
            ids.frombytes(payload)
            [received] = ids
            try:
                assert os.isatty(received)
                os.write(slave, b"proof")
                assert select.select([received], [], [], 2)[0]
                assert os.read(received, 5) == b"proof"
            finally:
                os.close(received)
        finally:
            os.close(master)
            os.close(slave)


if __name__ == "__main__":
    check(str(Path(sys.argv[1]).resolve()))
    print("PASS inherited terminal and descriptor transfer")
