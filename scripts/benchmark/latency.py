"""Pipeline local TCP replies with a fixed minimum request delay and a per-peer rate."""
import argparse
from contextlib import ExitStack
from pathlib import Path
import plistlib
import queue
import socket
import struct
import threading
import time

import run


class DelayedPeer(run.Peer):
    def send_blocks(self):
        # Continue reading while previous replies are in flight. Sleeping once per
        # message in the read loop would incorrectly serialize the whole link.
        pending = queue.Queue(maxsize=1024)
        done = threading.Event()

        def receive():
            try:
                while True:
                    header = self.rfile.read(4)
                    if not header:
                        break
                    size, = struct.unpack(">I", header)
                    if size > 65536:
                        raise ValueError
                    msg = self.rfile.read(size)
                    if getattr(self.server, "watch_window", False):
                        if msg.startswith(b"\x04") and not hasattr(self.server, "first_have"):
                            self.server.first_have = time.monotonic()
                            if getattr(self.server, "unchoke_on_have", False):
                                if msg != struct.pack(">BI", 4, 0):
                                    raise ValueError
                                self.wfile.write(struct.pack(">IB", 1, 1))
                        if msg.startswith(b"\x06") and not hasattr(self.server, "first_request"):
                            self.server.first_request = time.monotonic()
                            if gate := getattr(self.server, "release", None):
                                gate.set()
                    if not msg.startswith(b"\x06"):
                        continue
                    index, offset, count = struct.unpack(">III", msg[1:])
                    if (index >= run.COUNT or not self.server.bits[index // 8] & (128 >> (index % 8))
                            or count != 16384 or offset % count or offset + count > run.MIB):
                        raise ValueError
                    pending.put_nowait((time.monotonic() + self.delay, index, offset, count))
            except (struct.error, queue.Full, ValueError):
                self.server.wrong.set()
            except OSError:
                pass
            finally:
                done.set()

        reader = threading.Thread(target=receive, daemon=True)
        reader.start()
        end = 0
        while not done.is_set() and not self.stop.is_set():
            try:
                due, index, offset, count = pending.get(timeout=0.1)
            except queue.Empty:
                continue
            end = max(due, end) + count / self.rate
            delay = end - time.monotonic()
            if delay > 0:
                time.sleep(delay)
            if not hasattr(self.server, "first"):
                self.server.first = time.monotonic()
            self.wfile.write(struct.pack(">IBII", count + 9, 7, index, offset) + self.piece(index)[offset:offset+count])
            with self.server.lock:
                self.server.blocks.setdefault(index, []).append((offset, offset + count))
                self.server.sent += count
                self.server.last = time.monotonic()
        try:
            self.connection.shutdown(socket.SHUT_RD)
        except OSError:
            pass
        reader.join(timeout=1)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--high", action="store_true")
    parser.add_argument("--delay-ms", type=int, default=50, choices=range(0, 151), metavar="MS")
    parser.add_argument("--rate", type=int, default=48, choices=range(4, 257), metavar="MIB/S")
    parser.add_argument("--sources", type=int, default=1, choices=(1, 2, 4, 16, 32, 64))
    parser.add_argument("--jobs", type=int, choices=(1, 3, 8), default=1,
                        help="concurrent 192 MiB downloads, each with its own sources")
    parser.add_argument("--window", action="store_true",
                        help="split at the 64 MiB request window and time the second peer's first request")
    parser.add_argument("--blocked", action="store_true",
                        help="one piece then 64 choked pieces and a ready tail (three peers)")
    parser.add_argument("--details", action="store_true", help="collect peer details in a current --inspector build")
    args = parser.parse_args()
    if args.blocked and (args.sources != 1 or args.jobs != 1 or args.window):
        parser.error("--blocked sets its own three sources for one job")
    if args.details and args.jobs != 1:
        parser.error("--details requires one job")
    if args.window and (args.sources != 2 or args.jobs != 1):
        parser.error("--window requires --sources 2 and --jobs 1")
    app = args.app.resolve()
    with (app / "Contents/Info.plist").open("rb") as f:
        if plistlib.load(f)["CFBundleIdentifier"] != "dev.suimyaku.localbench":
            raise SystemExit("Use only the disposable trial build")
    DelayedPeer.stop = threading.Event()
    DelayedPeer.delay, DelayedPeer.rate = args.delay_ms / 1000, args.rate * run.MIB
    options = ["--split", "--uncapped"] + (["--high"] if args.high else [])
    if args.details:
        options.append("--details")
    with ExitStack() as stack:
        fixtures, peers = run.swarm(stack, args.jobs, options, 3 if args.blocked else args.sources, peer_class=DelayedPeer)
        stack.callback(DelayedPeer.stop.set)
        if args.blocked:
            front, middle, back = peers
            for peer, indices in zip(peers, (range(1), range(1, 65), range(65, run.COUNT))):
                peer.bits = run.bitfield(indices)
            # Hold the tail until it sees the verified prefix. Hold the
            # middle until the worker has actually requested the tail.
            front.advertised_all = middle.advertised_all = back.advertised_all = threading.Barrier(3)
            back.unchoke_on_have = True
            middle.unchoke_after_request = back.release = threading.Event()
            stack.callback(back.release.set)
            back.watch_window = True
        if args.window:
            front, back = peers
            front.bits = b"\xff" * 8 + bytes(run.COUNT // 8 - 8)
            back.bits = bytes(8) + b"\xff" * (run.COUNT // 8 - 8)
            back.watch_window = True
        run.sample(app, fixtures, peers, True, options)
        if args.window or args.blocked:
            if (back.connections != 1 or not hasattr(back, "first_have")
                    or not hasattr(back, "first_request") or back.first_request < back.first_have):
                raise SystemExit("Tail peer was not waiting for verification")
            print("first HAVE to first request ms", round((back.first_request - back.first_have) * 1000, 3))
