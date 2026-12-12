"""Single partial peer / two-worker limit handoff. Only run with build.py --limits."""
import argparse
import base64
from contextlib import ExitStack
import hashlib
from pathlib import Path
import plistlib
import socketserver
import subprocess
import threading

import run


def check_rebalance(rows):
    change, = [t for t, event, *_ in rows if event == "set"]
    applied = [None, None]
    decrease = increase = None
    early = False
    samples = []
    for t, event, job, total, limit in rows:
        if event == "set":
            if applied != [5, 5]:
                raise SystemExit("Missing initial fair shares")
            continue
        applied[job] = limit / run.MIB
        if None not in applied and (sum(applied) > 10 or min(applied) <= 0):
            raise SystemExit("Confirmed rates exceed budget")
        if t <= change:
            continue
        if job == 0 and applied[0] == 1 and decrease is None:
            decrease = t
        if job == 1:
            if decrease is None:
                early = True
            if applied[1] == 9:
                if increase is None:
                    increase = t
                samples.append((t, total))
            elif increase is not None:
                raise SystemExit("Lost confirmed share")
    if not early or decrease is None or increase is None or increase < decrease or len(samples) < 3:
        raise SystemExit("Missing early wake, handoff or stable samples")
    elapsed = samples[-1][0] - samples[0][0]
    volume = samples[-1][1] - samples[0][1]
    if elapsed <= 0 or not 0 < volume <= elapsed * 9 * run.MIB + run.MIB // 8 + 16384:
        raise SystemExit("Payload budget exceeded or no progress")
    print("set-to-1 ms", round((decrease-change)*1000, 2), "1-to-9 ms", round((increase-decrease)*1000, 2),
          "receiver MiB/s", round(volume / elapsed / run.MIB, 3))


def trial(app, mode):
    with (app / "Contents/Info.plist").open("rb") as f:
        if plistlib.load(f)["CFBundleIdentifier"] != "dev.suimyaku.limitsbench":
            raise SystemExit("Expected the isolated limits trial")
    split = mode != "rebalance"
    available = 512 if mode == "wide" else 256
    run.COUNT = available + 192 if split else 64
    layout = (f"5:filesld6:lengthi{available*run.MIB}e4:pathl1:aeed6:lengthi{192*run.MIB}e4:pathl1:beee"
              if split else f"6:lengthi{64*run.MIB}e")
    with ExitStack() as stack:
        fixtures = []
        for index in range(1 if split else 2):
            peer = stack.enter_context(socketserver.ThreadingTCPServer(run.LOCAL, run.Peer))
            tracker = stack.enter_context(run.ThreadingHTTPServer(run.LOCAL, run.Tracker))
            tracker.peer_ports = [peer.server_address[1]]
            announce = f"http://127.0.0.1:{tracker.server_address[1]}/announce".encode()
            info = (f"d{layout}4:name7:trial-{index}12:piece lengthi{run.MIB}e6:pieces{20*run.COUNT}:".encode()
                    + hashlib.sha1(run.PIECE).digest() * run.COUNT + b"7:privatei1ee")
            raw = b"d8:announce" + str(len(announce)).encode() + b":" + announce + b"4:info" + info + b"e"
            fixtures.append(base64.b64encode(raw))
            peer.infohash = hashlib.sha1(info).digest()
            peer.rate = peer.sent = peer.connections = 0
            if split:
                peer.trace = True
                peer.bits = bytes([255]) * (available // 8) + bytes(24)
                if mode == "back":
                    peer.bits = peer.bits[::-1]
                peer.lock, peer.wrong, peer.blocks = threading.Lock(), threading.Event(), {}
            for server in (peer, tracker):
                threading.Thread(target=server.serve_forever, args=(0.1,), daemon=True).start()
                stack.callback(server.shutdown)
        result = subprocess.run([app / "Contents/MacOS/Suimyaku", "--all" if mode == "back" else "--" + mode, *fixtures],
                                stdout=subprocess.PIPE, text=True, timeout=40)
        print(result.stdout, end="")
        result.check_returncode()
        rows = [(float(t), event, int(i), int(b), int(rate))
                for _, t, event, i, b, rate in (line.split() for line in result.stdout.splitlines())]
        if not split:
            return check_rebalance(rows)
        if peer.connections != 1 or not hasattr(peer, "advertised") or peer.wrong.is_set():
            raise SystemExit("Expected one connected peer with valid requests")
        for event in ("interested", "request"):
            print(event, "ms", round(1000*(getattr(peer, event) - peer.advertised), 2)
                  if hasattr(peer, event) else "missing")
        print("sent MiB", peer.sent / run.MIB)
        if rows[-1][1:4] != ("saved" if mode == "front" else "partial", 0, available * run.MIB):
            raise SystemExit("Did not obtain available pieces")
        if not hasattr(peer, "interested") or not hasattr(peer, "request") or peer.interested > peer.request:
            raise SystemExit("Missing or out-of-order wire events")
        if run.check_split([peer]) != (available * run.MIB, 0):
            raise SystemExit("Bad coverage or duplicates")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("mode", choices=("front", "all", "back", "wide", "rebalance"))
    args = parser.parse_args()
    trial(args.app.resolve(), args.mode)
