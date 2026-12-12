"""Compare a separately installed transmission-cli on run.py's private loopback fixture."""
import argparse
from contextlib import ExitStack
import json
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
import threading
import time

import run


def connect(peer, port):
    # Some clients ignore tracker-supplied loopback addresses. Initiate
    # the Wire protocol from our fixture to the client's loopback listener.
    peer.initiated = True
    for _ in range(120):
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=1) as conn:
                run.Peer(conn, conn.getpeername(), peer)
                if peer.sent:
                    return
        except OSError:
            pass
        time.sleep(0.1)


def trial(cli, sources):
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        fixtures, peers = run.swarm(stack, 1, ["--uncapped"], sources, inbound=True)
        (root / "test.torrent").write_bytes(fixtures[0])
        (root / "settings.json").write_text(json.dumps({
            "bind-address-ipv4": "127.0.0.1", "bind-address-ipv6": "::1",
            "dht-enabled": False, "pex-enabled": False, "lpd-enabled": False,
            "utp-enabled": False, "port-forwarding-enabled": False,
        }))
        done = root / "local.bin"
        with socket.socket() as local:
            local.bind(run.LOCAL)
            port = local.getsockname()[1]
        start = time.monotonic()
        with subprocess.Popen([cli, "-g", root, "-w", root, "-M", "-p", str(port), "-D", "-U",
                               "-et", root / "test.torrent"],
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as process:
            try:
                time.sleep(1)
                for peer in peers:
                    threading.Thread(target=connect, args=(peer, port), daemon=True).start()
                while time.monotonic() - start < 60 and process.poll() is None:
                    if done.exists() and sum(p.sent for p in peers) >= run.COUNT * run.MIB:
                        break
                    time.sleep(0.02)
                elapsed = time.monotonic() - start
                if not done.exists() or any(not p.sent for p in peers) or sum(p.sent for p in peers) < run.COUNT * run.MIB:
                    raise SystemExit(f"Missing completion or source participation: {[p.sent for p in peers]}")
            finally:
                if process.poll() is None:
                    process.send_signal(signal.SIGINT)
                    process.wait(timeout=75)
        with done.open("rb") as f:
            if any(f.read(run.MIB) != run.PIECE for _ in range(run.COUNT)) or f.read(1):
                raise SystemExit("Content mismatch")
        span = max(p.last for p in peers) - min(p.first for p in peers)
        print("sources", sources, "send span s", round(span, 3), "MiB/s", round(run.COUNT/span, 2),
              "launch to full send and output appearance s", round(elapsed, 3))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    parser.add_argument("--sources", choices=(1, 2, 4), type=int, default=1)
    args = parser.parse_args()
    trial(args.cli.resolve(), args.sources)
