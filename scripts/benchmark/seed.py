"""Test a full download and reseed using one source, one or two receivers and one private tracker."""
import base64
from contextlib import ExitStack
import hashlib
from pathlib import Path
import plistlib
import socketserver
import struct
import subprocess
import sys
import threading
from urllib.parse import parse_qs, urlsplit

import run

run.COUNT = 8
BLOCK = 1 << 14
PIECES = [bytes([i]) * 16 + run.PIECE[16:] for i in range(run.COUNT)]


class Source(run.Peer):
    def piece(self, index):
        return PIECES[index]


class Receiver(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(10)
        hello = self.rfile.read(68)
        if len(hello) != 68 or hello[28:48] != self.server.infohash:
            return
        rank, turns = self.server.rank, self.server.turns
        peer_id = f"-SM0002-{rank:012}".encode()
        self.wfile.write(hello[:20] + bytes(8) + hello[28:48] + peer_id)
        self.wfile.write(struct.pack(">IB", 1, 2))  # interested

        def message():
            while True:
                header = self.rfile.read(4)
                if len(header) != 4:
                    raise EOFError
                size, = struct.unpack(">I", header)
                if size > 65536:
                    raise ValueError("unexpected frame")
                msg = self.rfile.read(size)
                if msg and msg[0] in (1, 7):
                    return msg

        if message() != b"\x01":
            return
        for index in range(run.COUNT - 1 - rank, -1, -len(turns)):
            received = bytearray()
            for offset in range(0, run.MIB, BLOCK):
                # Force different pieces to alternate at every 16 KiB block.
                if not turns[rank].wait(timeout=10):
                    raise TimeoutError("other receiver did not finish its block")
                turns[rank].clear()
                self.wfile.write(struct.pack(">IBIII", 13, 6, index, offset, BLOCK))
                msg = message()
                if msg[:9] != struct.pack(">BII", 7, index, offset) or len(msg) != BLOCK + 9:
                    return
                received.extend(msg[9:])
                turns[(rank + 1) % len(turns)].set()
            if received != PIECES[index]:
                return
            self.server.verified += len(received)


class Tracker(run.Tracker):
    def do_GET(self):
        query = parse_qs(urlsplit(self.path).query)
        event = query.get("event", [""])[0]
        left = query.get("left", [""])[0]
        self.server.events.append((event, left))
        if event == "started" and left == "0":
            self.server.peer_ports = self.server.receiver_ports
        super().do_GET()


def test(app, count):
    with (app / "Contents/Info.plist").open("rb") as f:
        if plistlib.load(f)["CFBundleIdentifier"] != "dev.suimyaku.seedbench":
            raise SystemExit("Expected the loopback-only seed trial")
    with ExitStack() as stack:
        source = stack.enter_context(socketserver.ThreadingTCPServer(run.LOCAL, Source))
        receivers = [stack.enter_context(socketserver.ThreadingTCPServer(run.LOCAL, Receiver)) for _ in range(count)]
        tracker = stack.enter_context(run.ThreadingHTTPServer(run.LOCAL, Tracker))
        tracker.peer_ports = [source.server_address[1]]
        tracker.receiver_ports = [receiver.server_address[1] for receiver in receivers]
        tracker.events = []
        announce = f"http://127.0.0.1:{tracker.server_address[1]}/announce".encode()
        info = (f"d6:lengthi{run.COUNT*run.MIB}e4:name9:local.bin12:piece lengthi{run.MIB}e6:pieces{20*run.COUNT}:".encode()
                + b"".join(hashlib.sha1(p).digest() for p in PIECES) + b"7:privatei1ee")
        raw = b"d8:announce" + str(len(announce)).encode() + b":" + announce + b"4:info" + info + b"e"
        source.infohash = hashlib.sha1(info).digest()
        source.sent = 0
        turns = [threading.Event() for _ in receivers]
        turns[0].set()
        for rank, receiver in enumerate(receivers):
            receiver.infohash = source.infohash
            receiver.rank, receiver.turns = rank, turns
            receiver.verified = 0
        servers = (source, *receivers, tracker)
        for server in servers:
            threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            proc = subprocess.run([app / "Contents/MacOS/Suimyaku", base64.b64encode(raw)], timeout=65)
        finally:
            for server in servers:
                server.shutdown()
        expected = [("started", str(run.COUNT * run.MIB)), ("completed", "0"), ("stopped", "0"),
                    ("started", "0"), ("stopped", "0")]
        verified = [r.verified for r in receivers]
        if (proc.returncode or source.sent != run.COUNT * run.MIB or verified != [source.sent // count] * count
                or tracker.events != expected):
            raise SystemExit(f"Transfer failed: {source.sent=} {verified=} {tracker.events=}")
        print(f"OK: {count} receiver(s) verified 8 pieces in reverse order, {verified=}, one completed event")


if __name__ == "__main__":
    test(Path(sys.argv[1]).resolve(), 2 if "--two-peers" in sys.argv[2:] else 1)
