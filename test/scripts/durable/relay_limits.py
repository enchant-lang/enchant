"""Bounded protocol tests for the packaged relay. Run from the checkout root."""
import runpy
import socket
import time
from unittest import TestCase
from unittest.mock import Mock, patch

relay = runpy.run_path("scripts/datom-relay")
check = TestCase()


def check_connect_budget():
    addresses = [(socket.AF_INET6, socket.SOCK_STREAM, 6, "", ("::1", 4057, 0, 0)),
                 (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("127.0.0.1", 4057))]
    with patch.object(socket, "getaddrinfo", return_value=addresses) as resolve, \
            patch.object(socket, "socket") as create, \
            patch.object(time, "monotonic", return_value=0) as clock:
        def refused(address):
            clock.return_value = 0.75
            raise ConnectionRefusedError

        first, second = Mock(), Mock()
        first.connect.side_effect = refused
        create.side_effect = [first, second]
        check.assertIs(relay["connect_peer"]("source", 4057, 1), second)
        first.settimeout.assert_called_once_with(1)
        first.close.assert_called_once_with()
        second.settimeout.assert_called_once_with(0.25)
        second.connect.assert_called_once_with(addresses[1][-1])
        second.close.assert_not_called()

        clock.return_value = 0
        create.side_effect = [first]
        check.assertRaises(TimeoutError, relay["connect_peer"], "source", 4057, 0.75)
        check.assertEqual(first.close.call_count, 2)
        check.assertEqual(create.call_count, 3)

        def slow_lookup(*args, **kwargs):
            clock.return_value = 2
            return addresses

        resolve.side_effect = slow_lookup
        create.reset_mock()
        check.assertRaises(TimeoutError, relay["connect_peer"], "source", 4057, 1)
        create.assert_not_called()


check_connect_budget()


def incoming(body):
    writer, reader = socket.socketpair()
    with writer:
        writer.sendall(body)
    return reader


def parse(body):
    with incoming(body) as sock:
        return relay["request"](sock, b"desk", time.monotonic() + 1)


for body in (b"desk/0/1\n", b"desk/9223372036854775807/64\n"):
    check.assertEqual(parse(body), body)
for body in (b"other/1/1\n", b"desk/00/2\n", b"desk/-1/2\n", b"desk/0/0\n",
             b"desk/0/65\n", b"desk/9223372036854775808/2\n", b"desk/0/1",
             b"desk/0/1\r\n", b"x" * 161):
    check.assertRaises(ValueError, parse, body)

with incoming(b"a\n") as sock:
    check.assertRaises(TimeoutError, relay["receive"], sock, 2, time.monotonic() - 1)
with incoming(b"abc\n") as sock:
    check.assertEqual(relay["receive"](sock, 4, time.monotonic() + 1), b"abc\n")
with incoming(b"abcd\n") as sock:
    check.assertRaises(ValueError, relay["receive"], sock, 4, time.monotonic() + 1)


class Sender:
    """Supply deterministic chunks without relying on stream packet boundaries."""
    def __init__(self, chunks):
        self.chunks = iter(chunks)
        self.sent = []

    def sendall(self, data):
        self.sent.append(data)

    def settimeout(self, seconds):
        check.assertGreater(seconds, 0)

    def recv(self, size):
        data = next(self.chunks, b"")
        check.assertLessEqual(len(data), size)
        return data


for chunks in ([b"YW", b"Jj"], [b"YWJj\nYWJj\n"], [b"not-base64!\n"],
               [b"a" * 65536] * 16 + [b"\n"]):
    output = Sender([])
    check.assertRaises(ValueError, relay["exchange"], Sender(chunks), output, b"desk/0/1\n",
                       time.monotonic() + 2)
    check.assertEqual(output.sent, [])

output = Sender([])
relay["exchange"](Sender([b"YW", b"Jj", b"\n"]), output, b"desk/0/1\n", time.monotonic() + 2)
check.assertEqual(output.sent, [b"YWJj\n"])
print("Relay stream, position, size, timeout and incomplete response checks passed")

def fact(body):
    with incoming(body) as sock:
        return relay["request"](sock, b"desk", time.monotonic() + 1, relay["CONCURRENT"])


for body in (b"desk/heads\n", b"desk/" + b"0" * 64 + b"\n"):
    check.assertEqual(fact(body), body)
    check.assertRaises(ValueError, parse, body)
for body in (b"desk/0/1\n", b"other/heads\n", b"desk/heads\r\n", b"desk/" + b"a" * 63 + b"\n"):
    check.assertRaises(ValueError, fact, body)


def page(body):
    with incoming(body) as sock:
        return relay["request"](sock, b"a" * 64, time.monotonic() + 1, relay["ATTRIBUTES"])


prefix = b"a" * 64 + b"/"


def counts(body):
    with incoming(body) as sock:
        return relay["request"](sock, b"a" * 64, time.monotonic() + 1, relay["COUNTS"])


snapshot = prefix + b"snapshot\n"
check.assertEqual(counts(snapshot), snapshot)
check.assertRaises(ValueError, parse, snapshot)
for bad in (b"b" + snapshot[1:], prefix + b"snapshot\r\n", prefix + b"heads\n",
            prefix + b"snapshot", prefix + b"0/1\n", snapshot + b"x"):
    check.assertRaises(ValueError, counts, bad)

chain = b"b" * 64
valid = prefix + b"0/" + chain + b"/1/512\n"
check.assertEqual(page(valid), valid)
check.assertRaises(ValueError, fact, valid)
check.assertRaises(ValueError, parse, valid)
for bad in (b"c" + valid[1:], valid.replace(b"/0/", b"/00/"), valid.replace(chain, chain[:-1]),
            valid.replace(b"/0/", b"/100000001/"), valid.replace(b"/1/", b"/65/"),
            valid.replace(b"512", b"511"), valid.replace(b"512", b"1048577"), valid + b"x"):
    check.assertRaises(ValueError, page, bad)


def vote(body):
    with incoming(body) as sock:
        return relay["request"](sock, b"a" * 64, time.monotonic() + 1, relay["BALLOTS"])


ballot = prefix + b"YWJj\n"
check.assertEqual(vote(ballot), ballot)
check.assertRaises(ValueError, parse, ballot)
for bad in (b"c" + ballot[1:], prefix + b"\n", ballot + ballot, prefix + b"_\n",
            prefix + b"a" * 16384 + b"\n"):
    check.assertRaises(ValueError, vote, bad)
