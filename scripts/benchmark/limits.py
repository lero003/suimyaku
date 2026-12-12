"""Loopback-only 1/3/8 worker bandwidth checks. Keep the numeric stdout as a trace."""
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


def check(output, jobs, direction):
    rows = [(float(t), event, int(i), int(b), int(rate))
            for d, t, event, i, b, rate in (line.split() for line in output.splitlines()) if d == direction]
    changes = [(t, rate) for t, event, _, _, rate in rows if event == "set"]
    if [rate for _, rate in changes] != [jobs * run.MIB, jobs * run.MIB // 2, 0]:
        raise SystemExit("Missing limit changes")
    # Bound useful bytes from phase start through the last pre-change
    # sample per worker. Each job has one bucket plus one read in flight.
    burst = run.MIB if direction == "up" else run.MIB // 8
    samples = [[(t, b, r) for t, _, i, b, r in rows if i == job] for job in range(jobs)]
    for group in samples:
        if not group or group[0][0] >= changes[1][0]:
            raise SystemExit("Missing worker samples")
        if any(t2 <= t1 or b2 < b1 for (t1, b1, _), (t2, b2, _) in zip(group, group[1:])):
            raise SystemExit("Non-monotonic worker counters")
    last = [max((t, b) for t, b, _ in group if t < changes[1][0]) for group in samples]
    total = sum(b for _, b in last)
    if total <= 0 or total > sum(t * run.MIB + burst + 16384 for t, _ in last):
        raise SystemExit("Initial payload budget exceeded or no progress")
    for (start, limit), (end, _) in zip(changes, changes[1:] + [(rows[-1][0], 0)]):
        # A rate change applies on the reply boundary. Ignore the transition
        # interval for throughput; the next stable window includes both ends.
        groups = []
        for group in samples:
            window = []
            for t, b, rate in group:
                if start <= t < end:
                    if rate * jobs == limit:
                        window.append((t, b))
                    elif window:
                        raise SystemExit("Confirmed limit changed during steady phase")
            groups.append(window)
        if any(len(g) < 2 for g in groups):
            raise SystemExit("Missing confirmed limits or insufficient samples")
        ack = max(g[0][0] for g in groups) - start
        volume = sum(g[-1][1] - g[0][1] for g in groups)
        seconds = sum(g[-1][0] - g[0][0] for g in groups) / jobs
        if volume <= 0 or (limit and volume > seconds * limit + jobs * (burst + 16384)):
            raise SystemExit("Payload budget exceeded or no progress")
        print(direction, "limit", limit, "last ack s", round(ack, 4),
              "aggregate MiB/s", round(volume / seconds / run.MIB, 3))
    if rows[-1][1] != "done" or any(g[-1][1] != 16 * run.MIB for g in samples):
        raise SystemExit("Incomplete transfer")


def trial(app, jobs):
    with (app / "Contents/Info.plist").open("rb") as f:
        if plistlib.load(f)["CFBundleIdentifier"] != "dev.suimyaku.limitsbench":
            raise SystemExit("Expected the isolated limits trial")
    import seed
    run.COUNT = 16
    seed.PIECES = [bytes([i]) * 16 + run.PIECE[16:] for i in range(run.COUNT)]
    pieces = b"".join(hashlib.sha1(p).digest() for p in seed.PIECES)
    with ExitStack() as stack:
        fixtures, receivers = [], []
        for i in range(jobs):
            source = stack.enter_context(socketserver.ThreadingTCPServer(run.LOCAL, seed.Source))
            receiver = stack.enter_context(socketserver.ThreadingTCPServer(run.LOCAL, seed.Receiver))
            tracker = stack.enter_context(run.ThreadingHTTPServer(run.LOCAL, seed.Tracker))
            tracker.peer_ports = [source.server_address[1]]
            tracker.receiver_ports = [receiver.server_address[1]]
            tracker.events = []
            announce = f"http://127.0.0.1:{tracker.server_address[1]}/announce".encode()
            info = (f"d6:lengthi{run.COUNT*run.MIB}e4:name7:trial-{i}12:piece lengthi{run.MIB}e6:pieces{len(pieces)}:".encode()
                    + pieces + b"7:privatei1ee")
            raw = b"d8:announce" + str(len(announce)).encode() + b":" + announce + b"4:info" + info + b"e"
            fixtures.append(base64.b64encode(raw))
            source.infohash = receiver.infohash = hashlib.sha1(info).digest()
            source.sent = source.rate = receiver.verified = receiver.rank = 0
            receiver.turns = [threading.Event()]
            receiver.turns[0].set()
            receivers.append(receiver)
            for server in (source, receiver, tracker):
                threading.Thread(target=server.serve_forever, args=(0.1,), daemon=True).start()
                stack.callback(server.shutdown)
        proc = subprocess.run([app / "Contents/MacOS/Suimyaku", *fixtures],
                              stdout=subprocess.PIPE, text=True, timeout=90)
        print(proc.stdout, end="")
        proc.check_returncode()
        if any(r.verified != run.COUNT * run.MIB for r in receivers):
            raise SystemExit("Unverified receiver data")
        for direction in ("down", "up"):
            check(proc.stdout, jobs, direction)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--jobs", type=int, choices=(1, 3, 8), required=True)
    args = parser.parse_args()
    trial(args.app.resolve(), args.jobs)
