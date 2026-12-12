"""One private v1 torrent, one IPv4 loopback peer. No external tracker, DNS or peer."""
import argparse
import base64
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import plistlib
import runpy
import socket
import socketserver
import struct
import subprocess
import statistics
import threading
import time

tools = runpy.run_path(str(Path(__file__).resolve().parents[1] / "observe-transfer.py"))
MIB = 1 << 20
PIECE = bytes(range(256)) * 4096
COUNT = 192
RATE = 6 * MIB
LOCAL = ("127.0.0.1", 0)


class Peer(socketserver.StreamRequestHandler):
    def piece(self, index):
        return PIECE

    def handle(self):
        self.connection.settimeout(15)
        hello = self.rfile.read(68)
        if len(hello) != 68 or hello[28:48] != self.server.infohash:
            return
        self.wfile.write(hello[:20] + bytes(8) + hello[28:48] + b"-SM0001-012345678901")
        self.wfile.write(struct.pack(">IB", 1 + COUNT // 8, 5) + b"\xff" * (COUNT // 8))
        self.wfile.write(struct.pack(">IB", 1, 1))
        sent = 0
        start = time.monotonic()
        while sent < COUNT * MIB:
            header = self.rfile.read(4)
            if not header:
                return
            size, = struct.unpack(">I", header)
            if size > 65536:
                return
            message = self.rfile.read(size)
            if not message.startswith(b"\x06") or len(message) != 13:
                continue
            index, offset, count = struct.unpack(">III", message[1:])
            if index >= COUNT or offset + count > MIB or count > 131072:
                return
            sent += count
            time.sleep(max(0, start + sent / RATE - time.monotonic()))
            self.wfile.write(struct.pack(">IBII", count + 9, 7, index, offset) + self.piece(index)[offset:offset+count])
            self.server.sent = sent
        # Let the client finish hashing before it tears down the peer socket.
        try:
            while self.rfile.read(1):
                pass
        except (TimeoutError, ConnectionResetError):
            pass


class Tracker(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        peers = b"".join(socket.inet_aton(LOCAL[0]) + struct.pack(">H", port) for port in self.server.peer_ports)
        payload = b"d8:intervali60e5:peers" + str(len(peers)).encode() + b":" + peers + b"e"
        self.send_response(200)
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)


def sample(app, data, peer, hidden):
    paths, lib, factor = tools["setup"](app)
    snapshots = []
    command = [app / "Contents/MacOS/Suimyaku", base64.b64encode(data)]
    if hidden:
        command.append("--hidden")
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as proc:
        try:
            start = time.monotonic()
            while proc.poll() is None and time.monotonic() < start + 115:
                time.sleep(0.5)
                if proc.poll() is not None:
                    break
                try:
                    groups = tools["snapshot"](paths, lib)
                except SystemExit:
                    proc.wait(timeout=3)
                    break
                t = time.monotonic()
                if len(groups["worker"]) == 1:
                    counts = tools["descriptors"](pid for group in groups.values() for pid, _ in group)
                    group = {**groups["main"], **groups["worker"]}
                    if all(pid in counts for pid, _ in group):
                        snapshots.append((t, group, sum(counts.values()), peer.sent))
            if proc.poll() is None:
                raise SystemExit("Trial timeout")
            output = proc.stdout.read()
            if proc.returncode:
                raise SystemExit(output)
        finally:
            if proc.poll() is None:
                proc.kill()
    marks = {line.split()[2]: float(line.split()[1]) for line in output.splitlines() if line.startswith("BENCH ")}
    if "done" not in marks or peer.sent != COUNT * MIB:
        raise SystemExit("Incomplete transfer")
    print("MiB/s (start to ready)", round(COUNT / (marks["ready"] - marks["start"]), 3),
          "export ms", round(1000 * (marks["published"] - marks["export"]), 2))
    print("phase s MiB main_cpu_pct worker_cpu_pct peak_MiB max_FDs pkg_idle_wakeups/s interrupt_wakeups/s cpu_s/100MiB"
          " main_median_MiB main_peak_MiB worker_median_MiB worker_peak_MiB total_median_MiB")
    middle = "hidden" if hidden else "minimized"
    if middle not in marks:
        raise SystemExit(f"Missing {middle} phase. Rebuild the benchmark app.")
    for phase, end in [("visible", middle), (middle, "closed"), ("closed", "ready"), ("start", "ready")]:
        rows = [r for r in snapshots if marks[phase] + 0.8 <= r[0] < marks[end] - 0.2]
        if len(rows) < 5 or any(row[1].keys() != rows[0][1].keys() for row in rows):
            raise SystemExit(f"Insufficient stable samples for {phase}")
        t, first, _, b = rows[0]
        u, last, _, c = rows[-1]
        elapsed = u - t
        mib = (c - b) / MIB
        if mib <= 0:
            raise SystemExit(f"No payload for {phase}")
        cpu = [(last[k].user + last[k].system - first[k].user - first[k].system) * factor for k in first]
        # The insertion order is main then worker. Sum concurrent samples before aggregation.
        footprints = [[row[1][key].footprint / MIB for row in rows] for key in first]
        totals = list(map(sum, zip(*footprints)))
        wakes = [sum(getattr(last[k], f) - getattr(first[k], f) for k in first) / elapsed
                 for f in ("idle_wakeups", "interrupt_wakeups")]
        values = [elapsed, mib, *(100 * x / elapsed for x in cpu), max(totals), max(r[2] for r in rows),
                  *wakes, sum(cpu)*100/mib]
        for role in footprints:
            values.extend((statistics.median(role), max(role)))
        values.append(statistics.median(totals))
        print(phase, *(round(v, 3) for v in values))


def run(app, hidden=False):
    with (app / "Contents/Info.plist").open("rb") as f:
        if plistlib.load(f)["CFBundleIdentifier"] != "dev.suimyaku.localbench":
            raise SystemExit("Use only the disposable trial build")
    with socketserver.ThreadingTCPServer(LOCAL, Peer) as peer, ThreadingHTTPServer(LOCAL, Tracker) as tracker:
        tracker.peer_ports = [peer.server_address[1]]
        announce = f"http://127.0.0.1:{tracker.server_address[1]}/announce".encode()
        info = (f"d6:lengthi{COUNT*MIB}e4:name9:local.bin12:piece lengthi{MIB}e6:pieces{20*COUNT}:".encode()
                + hashlib.sha1(PIECE).digest() * COUNT + b"7:privatei1ee")
        data = b"d8:announce" + str(len(announce)).encode() + b":" + announce + b"4:info" + info + b"e"
        peer.infohash = hashlib.sha1(info).digest()
        peer.sent = 0
        for server in (peer, tracker):
            threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            sample(app, data, peer, hidden)
        finally:
            tracker.shutdown()
            peer.shutdown()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--hidden", action="store_true", help="hide the window instead of minimizing it")
    args = parser.parse_args()
    run(args.app.resolve(), args.hidden)
