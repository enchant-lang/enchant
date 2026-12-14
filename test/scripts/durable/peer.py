"""Private KVM fixture for mutual TLS transfer of one fixed synthetic stream."""
from pathlib import Path
import socket
import ssl
import sys

LIMIT = 1024 * 1024
PAGES = {b"relay.1/0": "page-0", b"relay.1/8": "page-8", b"relay.1/16": "page-16"}


def context(server, identity):
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER if server else ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.load_cert_chain(identity + ".pem", identity + ".key")
    ctx.load_verify_locations("peer.pem")
    return ctx


def check(sock):
    if sock.getpeercert(binary_form=True) != ssl.PEM_cert_to_DER_cert(Path("peer.pem").read_text()):
        raise ssl.SSLError("unexpected identity")


def serve(identity, port, truncate):
    ctx = context(True, identity)
    with socket.create_server(("0.0.0.0", port)) as listener:
        while True:
            client, _ = listener.accept()
            with client:
                client.settimeout(5)
                try:
                    with ctx.wrap_socket(client, server_side=True) as sock:
                        check(sock)
                        request = sock.makefile("rb").readline(64)
                        page = PAGES.get(request.removesuffix(b"\n"))
                        if page and request.endswith(b"\n"):
                            data = Path(page).read_bytes()
                            assert 0 < len(data) <= LIMIT
                            body = data[:len(data) // 2] if truncate else data
                            sock.sendall(len(data).to_bytes(4, "big") + body)
                except OSError:
                    continue


def fetch(identity, port, request):
    ctx = context(False, identity)
    with socket.create_connection(("source", port), timeout=5) as client:
        with ctx.wrap_socket(client, server_hostname="source") as sock:
            check(sock)
            sock.sendall(request + b"\n")
            with sock.makefile("rb") as stream:
                header = stream.read(4)
                size = int.from_bytes(header, "big")
                if len(header) != 4 or not 0 < size <= LIMIT:
                    raise ValueError("page refused")
                data = stream.read(size)
                if len(data) != size:
                    raise ValueError("short page")
    output = Path(PAGES[request])
    pending = output.with_suffix(".tmp")
    pending.write_bytes(data)
    pending.replace(output)


if __name__ == "__main__":
    action, identity, port, *args = sys.argv[1:]
    if action == "command":
        assert identity in ("A", "B", "east", "west")
        with socket.socket(socket.AF_UNIX) as sock:
            sock.settimeout(30)
            sock.connect(identity + ".control")
            sock.sendall((port + "\n").encode())
            with sock.makefile("rb") as stream:
                reply = stream.readline(128)
                assert reply.endswith(b"\n")
                print(reply.decode().strip())
    elif action in ("serve", "truncate"):
        serve(identity, int(port), action == "truncate")
    elif action == "reject":
        try:
            fetch(identity, int(port), args[0].encode())
        except ssl.SSLError:
            print("peer rejected by TLS")
        else:
            raise AssertionError("expected TLS rejection")
    elif action in ("deny", "partial"):
        try:
            fetch(identity, int(port), args[0].encode())
        except ValueError as error:
            assert str(error) == ("page refused" if action == "deny" else "short page")
        else:
            raise AssertionError("expected stream refusal")
    elif action == "fetch":
        fetch(identity, int(port), args[0].encode())
    else:
        raise ValueError(action)
