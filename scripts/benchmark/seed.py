"""Test a full download and reseed using two local peers and one private tracker."""
import base64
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
        self.wfile.write(hello[:20] + bytes(8) + hello[28:48] + b"-SM0002-012345678901")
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
        for index in reversed(range(run.COUNT)):
            received = bytearray()
            for offset in range(0, run.MIB, BLOCK):
                self.wfile.write(struct.pack(">IBIII", 13, 6, index, offset, BLOCK))
                msg = message()
                if msg[:9] != struct.pack(">BII", 7, index, offset) or len(msg) != BLOCK + 9:
                    return
                received.extend(msg[9:])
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
            self.server.peer_port = self.server.receiver_port
        super().do_GET()


def test(app):
    with (app / "Contents/Info.plist").open("rb") as f:
        if plistlib.load(f)["CFBundleIdentifier"] != "dev.suimyaku.seedbench":
            raise SystemExit("Expected the loopback-only seed trial")
    with socketserver.ThreadingTCPServer(run.LOCAL, Source) as source, \
            socketserver.ThreadingTCPServer(run.LOCAL, Receiver) as receiver, \
            run.ThreadingHTTPServer(run.LOCAL, Tracker) as tracker:
        tracker.peer_port = source.server_address[1]
        tracker.receiver_port = receiver.server_address[1]
        tracker.events = []
        announce = f"http://127.0.0.1:{tracker.server_address[1]}/announce".encode()
        info = (f"d6:lengthi{run.COUNT*run.MIB}e4:name9:local.bin12:piece lengthi{run.MIB}e6:pieces{20*run.COUNT}:".encode()
                + b"".join(hashlib.sha1(p).digest() for p in PIECES) + b"7:privatei1ee")
        raw = b"d8:announce" + str(len(announce)).encode() + b":" + announce + b"4:info" + info + b"e"
        source.infohash = receiver.infohash = hashlib.sha1(info).digest()
        source.sent = receiver.verified = 0
        servers = (source, receiver, tracker)
        for server in servers:
            threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            proc = subprocess.run([app / "Contents/MacOS/Suimyaku", base64.b64encode(raw)], timeout=65)
        finally:
            for server in servers:
                server.shutdown()
        expected = [("started", str(run.COUNT * run.MIB)), ("completed", "0"), ("stopped", "0"),
                    ("started", "0"), ("stopped", "0")]
        if (proc.returncode or source.sent != run.COUNT * run.MIB or receiver.verified != source.sent
                or tracker.events != expected):
            raise SystemExit(f"Transfer failed: {source.sent=} {receiver.verified=} {tracker.events=}")
        print("OK: second peer verified all 8 pieces in reverse order, one completed event")


if __name__ == "__main__":
    test(Path(sys.argv[1]).resolve())
