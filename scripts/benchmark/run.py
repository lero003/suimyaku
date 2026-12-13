"""IPv4 loopback peers per private v1 torrent. No external tracker, DNS or peer."""
import argparse
import base64
from contextlib import ExitStack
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
        try:
            self.serve()
        except (ConnectionResetError, BrokenPipeError, TimeoutError):
            return  # Completion and source byte counts are checked by sample().

    def serve(self):
        self.connection.settimeout(90 if hasattr(self.server, "bits") else 15)
        identity = f"-SM0001-{self.server.server_address[1]:012}".encode()
        initiated = getattr(self.server, "initiated", False)
        if initiated:
            self.wfile.write(b"\x13BitTorrent protocol" + bytes(8) + self.server.infohash + identity)
        hello = self.rfile.read(68)
        if len(hello) != 68 or hello[28:48] != self.server.infohash:
            return
        if hasattr(self.server, "connections"):
            self.server.connections += 1
        if not initiated:
            self.wfile.write(hello[:20] + bytes(8) + hello[28:48] + identity)
        # Do not advertise the tail while blocking it on prefix traffic.
        # The engine may fill its request window with those choked pieces
        # before the prefix peer even has a chance to send a first block.
        if hasattr(self.server, "prefix"):
            if not self.server.prefix.finished.wait(30):
                return
            time.sleep(9)
        self.wfile.write(struct.pack(">IB", 1 + COUNT // 8, 5) + getattr(self.server, "bits", b"\xff" * (COUNT // 8)))
        if getattr(self.server, "trace", False):
            self.server.advertised = time.monotonic()
        # Stay choked until the 60-second graph contains only idle samples.
        if stop := getattr(self.server, "stop_waiting", None):
            self.server.wait_start = time.monotonic()
            if stop.wait(75):
                return
        if barrier := getattr(self.server, "advertised_all", None):
            try:
                barrier.wait(10)
            except threading.BrokenBarrierError:
                self.server.wrong.set()
                return
        if gate := getattr(self.server, "unchoke_after_request", None):
            if not gate.wait(20):
                self.server.wrong.set()
                return
        if getattr(self.server, "delayed", False):
            time.sleep(14)
        if not getattr(self.server, "unchoke_on_have", False):
            self.wfile.write(struct.pack(">IB", 1, 1))
        self.send_blocks()

    def send_blocks(self):
        sent = 0
        start = time.monotonic()
        while hasattr(self.server, "bits") or sent < COUNT * MIB:
            header = self.rfile.read(4)
            if not header:
                return
            size, = struct.unpack(">I", header)
            if size > 65536:
                return
            message = self.rfile.read(size)
            if getattr(self.server, "trace", False):
                if message == b"\x02" and not hasattr(self.server, "interested"):
                    self.server.interested = time.monotonic()
                if message.startswith(b"\x06") and not hasattr(self.server, "request"):
                    self.server.request = time.monotonic()
            if not message.startswith(b"\x06") or len(message) != 13:
                continue
            index, offset, count = struct.unpack(">III", message[1:])
            if hasattr(self.server, "bits") and (
                    index >= COUNT or not self.server.bits[index // 8] & (128 >> (index % 8))):
                self.server.wrong.set()
                return
            if index >= COUNT or offset + count > MIB or count > 131072:
                return
            sent += count
            rate = getattr(self.server, "rate", RATE)
            if rate and (not getattr(self.server, "slow", False) or time.monotonic() - start < 14):
                time.sleep(max(0, start + sent / rate - time.monotonic()))
            if not hasattr(self.server, "first"):
                self.server.first = time.monotonic()
            self.wfile.write(struct.pack(">IBII", count + 9, 7, index, offset) + self.piece(index)[offset:offset+count])
            if hasattr(self.server, "bits"):
                with self.server.lock:
                    self.server.blocks.setdefault(index, []).append((offset, offset + count))
                    self.server.sent += count
            else:
                self.server.sent += count
            self.server.last = time.monotonic()
            if hasattr(self.server, "finished") and self.server.sent >= 256 * MIB:
                self.server.finished.set()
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


def check_split(peers):
    """Count each byte once even for retried or overlapping block requests."""
    covered = 0
    for peer in peers:
        if peer.wrong.is_set():
            raise SystemExit("Request outside advertised bitfield")
        with peer.lock:
            expected = {i for i in range(COUNT) if peer.bits[i // 8] & (128 >> (i % 8))}
            if peer.blocks.keys() != expected:
                raise SystemExit("Wrong split piece set")
            for blocks in peer.blocks.values():
                end = 0
                for start, stop in sorted(blocks):
                    if start > end:
                        raise SystemExit("Gap in split piece")
                    end = max(end, stop)
                if end != MIB:
                    raise SystemExit("Incomplete split piece")
                covered += end
    return covered, sum(p.sent for p in peers) - covered


def poll_timings(output, keys, *, required=False):
    """Join the private trial pipe to process samples, rejecting ambiguous PID reuse."""
    results = {}
    for line in output.splitlines():
        if line.startswith(("POLL ", "POLL2 ")):
            kind, pid, count, *values = line.split()
            if required and kind != "POLL2" or len(values) != (5 if kind == "POLL2" else 2):
                raise SystemExit("Unexpected worker timing format")
            if int(pid) in results:
                raise SystemExit("Repeated worker timing")
            results[int(pid)] = (int(count), *map(float, values))
    if required and not results:
        raise SystemExit("Missing worker timings")
    if results and (len(results) != len(keys) or set(results) != {pid for pid, _ in keys}):
        raise SystemExit("Incomplete worker timings")
    return results


def sample(app, fixtures, peers, hidden, options):
    with (app / "Contents/Info.plist").open("rb") as f:
        require_timings = plistlib.load(f).get("SuimyakuPollTiming", False)
    steady = "--steady" in options
    fast = steady or "--uncapped" in options or "--sharing" in options
    jobs = len(fixtures)
    paths, lib, factor = tools["setup"](app)
    snapshots = []
    fd_samples = []
    worker_fds = {}
    memory = []
    payload = []
    next_tail_sample = 5
    command = [app / "Contents/MacOS/Suimyaku", *map(base64.b64encode, fixtures), *options]
    if hidden:
        command.append("--hidden")
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as proc:
        try:
            start = time.monotonic()
            timeout = COUNT // 4 + 120 if steady else (195 if "--wait" in options else 115)
            while proc.poll() is None and time.monotonic() < start + timeout:
                time.sleep(0.1 if fast and not steady else 0.5)
                if proc.poll() is not None:
                    break
                try:
                    groups = tools["snapshot"](paths, lib)
                except SystemExit:
                    proc.wait(timeout=3)
                    break
                t = time.monotonic()
                main = next(iter(groups["main"].values())).footprint / MIB
                memory.append((t, main, main + sum(v.footprint for v in groups["worker"].values()) / MIB))
                if "--tail" in options and t - start >= next_tail_sample:
                    print("sample", next_tail_sample, "s, sent MiB per source",
                          *(round(p.sent / MIB, 2) for p in peers), flush=True)
                    next_tail_sample += 5
                if steady:
                    payload.append((t, peers[0].sent))
                if "--many" in options or "--split" in options:
                    counts = tools["descriptors"](pid for group in groups.values() for pid, _ in group)
                    if len(counts) == len(groups["worker"]) + 1 and groups["worker"]:
                        fd_samples.append((sum(counts.values()), len(groups["worker"])))
                        for key in groups["worker"]:
                            worker_fds[key] = max(worker_fds.get(key, 0), counts[key[0]])
                if fast:
                    for key, v in groups["worker"].items():
                        snapshots.append((t, key, v.footprint / MIB, (v.user + v.system) * factor, v.interrupt_wakeups))
                elif len(groups["worker"]) == jobs:
                    counts = tools["descriptors"](pid for group in groups.values() for pid, _ in group)
                    group = {**groups["main"], **groups["worker"]}
                    if all(pid in counts for pid, _ in group):
                        snapshots.append((t, group, sum(counts.values()), sum(p.sent for p in peers)))
            if proc.poll() is None:
                raise SystemExit("Trial timeout")
            output = proc.stdout.read()
            if proc.returncode:
                print("source connections", *(p.connections for p in peers))
                print("per-source MiB", *(round(p.sent / MIB, 2) for p in peers))
                raise SystemExit("Trial failed" if "failed timeout" not in output else "Trial deadline reached")
        finally:
            if proc.poll() is None:
                proc.kill()
    marks = {line.split()[2]: float(line.split()[1]) for line in output.splitlines() if line.startswith("BENCH ")}
    starts = {k.removeprefix("export-"): v for k, v in marks.items() if k.startswith("export-")}
    ends = {k.removeprefix("published-"): v for k, v in marks.items() if k.startswith("published-")}
    if (not {"start", "ready", "done"} <= marks.keys() or starts.keys() != ends.keys()
            or len(starts) != jobs or any(not p.sent for p in peers) or sum(p.sent for p in peers) < jobs * COUNT * MIB):
        raise SystemExit("Incomplete transfer")
    windows = [line.split()[1:] for line in output.splitlines() if line.startswith("WINDOW ")]
    if windows or "--details" in options:
        if len(windows) != 1:
            raise SystemExit("Expected one --inspector worker")
        count, wait = map(int, windows[0])
        if count < 0 or wait < 0 or (count > 0) != ("--details" in options):
            raise SystemExit("Unexpected inspector state")
        print("window snapshots", count, "read lock wait ns", wait)
    if "--split" in options:
        covered, duplicates = check_split(peers)
        if covered != jobs * COUNT * MIB:
            raise SystemExit("Wrong split coverage")
        for peer in peers:
            if hasattr(peer, "prefix") and peer.first < peer.prefix.last:
                raise SystemExit("Tail sent before full prefix coverage")
        print("sources", len(peers), "unique bytes", covered, "duplicate bytes", duplicates)
        refresh = [list(map(int, line.split()[1:])) for line in output.splitlines() if line.startswith("REFRESH ")]
        if refresh:
            if len(refresh) != jobs or not fd_samples:
                raise SystemExit("Incomplete refresh diagnostics")
            print("refreshes lock_wait_us", *map(sum, zip(*refresh)), "max_fds", max(fd_samples)[0])
    if "--many" in options:
        counters = [list(map(int, line.split()[1:])) for line in output.splitlines() if line.startswith("IO ")]
        if len(counters) != jobs or not fd_samples:
            raise SystemExit(f"Missing diagnostics ({len(counters)} workers, {len(fd_samples)} FD samples). Use build.py --io")
        print("hits misses broker_us lock_us state_us queue_us", *map(sum, zip(*counters)),
              "max_fds", max(fd_samples)[0], "workers_at_peak", max(fd_samples)[1])
    exports = [ends[k] - starts[k] for k in starts]
    print("MiB/s (start to ready)", round(COUNT * jobs / (marks["ready"] - marks["start"]), 3),
          "median export ms", round(1000 * statistics.median(exports), 2),
          "export span ms", round(1000 * (max(ends.values()) - min(starts.values())), 2),
          "start to done s", round(marks["done"] - marks["start"], 3))
    print("sampled peak MiB through cleanup", round(max(total for t, _, total in memory if marks["start"] <= t <= marks["done"]), 2),
          "idle main MiB", round(statistics.median(main for t, main, _ in memory if t > marks["done"] + 1), 2))
    if fast:
        if "--many" in options:
            print("active median MiB", round(statistics.median(total for t, _, total in memory
                                                              if marks["start"] <= t <= marks["done"]), 2))
        if steady:
            for phase, left, right in [("early", 0.05, 0.25), ("late", 0.75, 0.95)]:
                rows = [(t, b) for t, b in payload if left * COUNT * MIB <= b <= right * COUNT * MIB]
                if len(rows) < 5:
                    raise SystemExit("Missing steady samples")
                print(phase, "MiB/s", round((rows[-1][1] - rows[0][1]) / MIB / (rows[-1][0] - rows[0][0]), 3))
        if "--sharing" in options:
            print("first job s", round(marks["first-job"] - marks["start"], 3))
        print("per-source MiB", *(round(p.sent / MIB, 2) for p in peers))
        if "--split" in options:
            print("start to first send s", round(min(p.first for p in peers) - marks["start"], 3),
                  "last send to ready s", round(marks["ready"] - max(p.last for p in peers), 3))
        span = max(p.last for p in peers) - min(p.first for p in peers)
        print("source send span s", round(span, 3), "aggregate MiB/s", round(COUNT * jobs / span, 2),
              "start to last publish s", round(max(ends.values()) - marks["start"], 3))
        keys = sorted(set(row[1] for row in snapshots))
        if len(keys) != jobs:
            raise SystemExit("Missing worker samples")
        timings = poll_timings(output, keys, required=require_timings)
        for i, key in enumerate(keys):
            rows = [row for row in snapshots if row[1] == key]
            print("worker", i, "sampled peak MiB", round(max(r[2] for r in rows), 2),
                  "sampled CPU s", round(rows[-1][3] - rows[0][3], 3) if len(rows) > 1 else "unmeasured",
                  "interrupt wakeups", rows[-1][4] - rows[0][4] if len(rows) > 1 else "unmeasured")
            if timings:
                count, median, peak, *extra = timings[key[0]]
                print("worker", i, "receiving polls" if extra else "status polls", count,
                      "median ms", round(median, 3) if count else "unmeasured",
                      "max ms", round(peak, 3) if count else "unmeasured",
                      "sampled max FDs", worker_fds.get(key, "unmeasured"))
                if extra:
                    p95, p99, ready = extra
                    print("worker", i, "ready ms", round(ready, 3))
                    if count >= 100:
                        print("worker", i, "receiving p95 ms", round(p95, 3), "p99 ms", round(p99, 3))
        return
    if require_timings:
        keys = {key for _, group, _, _ in snapshots for key in group["worker"]}
        if len(keys) != jobs:
            raise SystemExit("Missing worker samples")
        poll_timings(output, keys, required=True)
    print("phase s MiB main_cpu_pct worker_cpu_pct peak_MiB max_FDs pkg_idle_wakeups/s interrupt_wakeups/s cpu_s/100MiB"
          " main_median_MiB main_peak_MiB worker_median_MiB worker_peak_MiB total_median_MiB")
    middle = "hidden" if hidden else "minimized"
    if middle not in marks:
        raise SystemExit(f"Missing {middle} phase. Rebuild the benchmark app.")
    phases = [("visible", middle), (middle, "closed"), ("closed", "ready"), ("start", "ready")]
    if "--wait" in options:
        if "shown" not in marks:
            raise SystemExit("Missing wait phase. Rebuild the benchmark app.")
        marks["waiting"] = max(marks["shown"] + 2, max(p.wait_start for p in peers) + 63)
        marks["unchoke"] = min(p.wait_start for p in peers) + 75
        phases.insert(0, ("waiting", "unchoke"))
    for phase, end in phases:
        rows = [r for r in snapshots if marks[phase] + 0.8 <= r[0] < marks[end] - 0.2]
        if len(rows) < 5 or any(row[1].keys() != rows[0][1].keys() for row in rows):
            raise SystemExit(f"Insufficient stable samples for {phase}")
        t, first, _, b = rows[0]
        u, last, _, c = rows[-1]
        elapsed = u - t
        mib = (c - b) / MIB
        if phase == "waiting" and c != 0:
            raise SystemExit("Unexpected payload during wait")
        if phase != "waiting" and mib <= 0:
            raise SystemExit(f"No payload for {phase}")
        cpu = [(last[k].user + last[k].system - first[k].user - first[k].system) * factor for k in first]
        # The insertion order is main then worker. Sum concurrent samples before aggregation.
        footprints = [[row[1][key].footprint / MIB for row in rows] for key in first]
        totals = list(map(sum, zip(*footprints)))
        wakes = [sum(getattr(last[k], f) - getattr(first[k], f) for k in first) / elapsed
                 for f in ("idle_wakeups", "interrupt_wakeups")]
        values = [elapsed, mib, 100 * cpu[0] / elapsed, 100 * sum(cpu[1:]) / elapsed, max(totals), max(r[2] for r in rows),
                  *wakes, sum(cpu)*100/mib if mib else float("nan")]
        for role in (footprints[0], list(map(sum, zip(*footprints[1:])))):
            values.extend((statistics.median(role), max(role)))
        values.append(statistics.median(totals))
        print(phase, *(round(v, 3) for v in values))


def run(app, hidden=False, jobs=1, options=(), sources=1):
    with (app / "Contents/Info.plist").open("rb") as f:
        if plistlib.load(f)["CFBundleIdentifier"] != "dev.suimyaku.localbench":
            raise SystemExit("Use only the disposable trial build")
    with ExitStack() as stack:
        fixtures, peers = swarm(stack, jobs, options, sources)
        sample(app, fixtures, peers, hidden, options)


def bitfield(indices):
    bits = bytearray(COUNT // 8)
    for i in indices:
        bits[i // 8] |= 128 >> (i % 8)
    return bytes(bits)


def swarm(stack, jobs, options, sources, inbound=False, peer_class=Peer):
    fixtures, peers = [], []
    for index in range(jobs):
        group = [stack.enter_context(socketserver.ThreadingTCPServer(LOCAL, peer_class)) for _ in range(sources)]
        if "--tail" in options:
            prefix = stack.enter_context(socketserver.ThreadingTCPServer(LOCAL, Peer))
            prefix.finished = threading.Event()
            group.append(prefix)
        tracker = stack.enter_context(ThreadingHTTPServer(LOCAL, Tracker))
        tracker.peer_ports = [] if inbound else [p.server_address[1] for p in group]
        announce = f"http://127.0.0.1:{tracker.server_address[1]}/announce".encode()
        name = f"local-{index}.bin" if index else "local.bin"
        layout = f"6:lengthi{COUNT*MIB}e"
        if "--many" in options:
            layout = "5:filesl" + "".join(f"d6:lengthi{MIB}e4:pathl4:{i:04}ee" for i in range(COUNT)) + "e"
        info = (f"d{layout}4:name{len(name)}:{name}12:piece lengthi{MIB}e6:pieces{20*COUNT}:".encode()
                + hashlib.sha1(PIECE).digest() * COUNT + b"7:privatei1ee")
        fixtures.append(b"d8:announce" + str(len(announce)).encode() + b":" + announce + b"4:info" + info + b"e")
        for rank, peer in enumerate(group):
            peer.infohash = hashlib.sha1(info).digest()
            peer.sent = 0
            peer.connections = 0
            peer.rate = 0 if "--uncapped" in options else RATE
            if "--split" in options:
                peer.blocks = {}
                peer.wrong = threading.Event()
                peer.lock = threading.Lock()
                peer.bits = bitfield(range(rank, COUNT, sources))
            if "--tail" in options:
                if peer is prefix:
                    peer.bits = bytes([255]) * 32 + bytes((COUNT - 256) // 8)
                else:
                    peer.prefix = prefix
                    peer.bits = bytes(32) + peer.bits[32:]
            if "--sharing" in options:
                peer.slow, peer.delayed = index == 1, index == 2
                peer.rate = 2 * MIB if peer.slow else 0
            if "--wait" in options:
                peer.stop_waiting = threading.Event()
                stack.callback(peer.stop_waiting.set)
            peers.append(peer)
        for server in (*group, tracker):
            threading.Thread(target=server.serve_forever, args=(0.1,), daemon=True).start()
            stack.callback(server.shutdown)
    return fixtures, peers


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--high", action="store_true", help="high connection load in supported builds")
    parser.add_argument("--hidden", action="store_true", help="hide the window instead of minimizing it")
    parser.add_argument("--jobs", type=int, choices=(1, 3, 8), default=1, help="concurrent 192 MiB downloads")
    parser.add_argument("--list", action="store_true", help="leave the inspector closed")
    parser.add_argument("--reduced", action="store_true", help="reduce display updates (v0.8.0 or newer)")
    parser.add_argument("--wait", action="store_true", help="measure 75 s of data wait before unchoking")
    parser.add_argument("--uncapped", action="store_true", help="no sender sleep, fixed visibility")
    parser.add_argument("--sources", type=int, choices=(1, 2, 4), default=1)
    parser.add_argument("--sharing", action="store_true", help="30 MiB/s global, fast/slow/waiting for 14 s")
    parser.add_argument("--many", action="store_true", help="192 files per job with --io build")
    parser.add_argument("--tail", type=int, choices=(48, 192), metavar="MIB",
                        help="256 MiB prefix, then a 9 s pause before split peers advertise 48 or 192 MiB")
    parser.add_argument("--split", action="store_true", help="disjoint piece sets across sources")
    parser.add_argument("--steady", type=int, choices=range(64, 1537, 2), metavar="SECONDS",
                        help="single source at 4 MiB/s, 64–1536 s (even), up to 6 GiB")
    args = parser.parse_args()
    if args.tail:
        if not args.split or args.many:
            parser.error("--tail requires --split without --many")
        COUNT = 256 + args.tail
    if args.many and not args.uncapped:
        parser.error("--many requires --uncapped")
    if args.steady:
        if args.wait or args.sharing or args.uncapped or args.jobs != 1 or args.sources != 1:
            parser.error("--steady requires one job and one source without other timing modes")
        COUNT, RATE = args.steady * 4, 4 * MIB
    if args.sharing and (args.wait or args.uncapped or args.jobs != 3 or args.sources != 1):
        parser.error("--sharing requires --jobs 3, one source each and no --wait or --uncapped")
    if args.split and args.sources < 2:
        parser.error("--split requires multiple sources")
    if args.uncapped and args.wait or args.sources > 1 and not args.uncapped:
        parser.error("multiple sources require --uncapped, incompatible with --wait")
    options = [flag for flag in ("--high", "--list", "--reduced", "--wait", "--uncapped", "--sharing", "--split", "--steady", "--many", "--tail") if getattr(args, flag[2:])]
    run(args.app.resolve(), args.hidden, args.jobs, options, args.sources)
