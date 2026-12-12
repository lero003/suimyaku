"""Observe the sandboxed worker during a stalled SOCKS5 connection. No forwarding."""
from contextlib import ExitStack
from pathlib import Path
import socket
import subprocess
import time

BUNDLE = Path(__file__).resolve().parents[1] / ".build/TransferChecks.app/Contents"
MAIN = BUNDLE / "MacOS/TransferChecks"
WORKER = BUNDLE / "Helpers/SuimyakuWorker.app/Contents/Helpers/suimyaku-worker"


def workers():
    rows = subprocess.check_output(["/bin/ps", "-axo", "pid=,comm="], text=True, timeout=5)
    return [row.split()[0] for row in rows.splitlines()
            if row.strip().split(None, 1)[1:] == [str(WORKER)]]


def sample(pid, port):
    output = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", pid, "-i", "-FPn"],
                            text=True, capture_output=True, timeout=5)
    if output.returncode == 1 and not output.stdout and not output.stderr:
        return 0
    output.check_returncode()
    endpoints = 0
    for field in output.stdout.splitlines():
        if field.startswith("P") and field != "PTCP":
            raise SystemExit("unexpected non-TCP socket")
        if field.startswith("n"):
            if not field.startswith("n127.0.0.1:") or not field.endswith(f"->127.0.0.1:{port}"):
                raise SystemExit("worker opened an unexpected socket")
            endpoints += 1
    return endpoints


def run():
    if workers():
        raise SystemExit("Run separately from other TransferChecks sessions.")
    with ExitStack() as stack:
        listener = stack.enter_context(socket.socket())
        listener.bind(("127.0.0.1", 0))
        listener.listen()
        listener.settimeout(10)
        port = listener.getsockname()[1]
        proc = stack.enter_context(subprocess.Popen([MAIN, "--socks5-trial", str(port)]))
        try:
            # Hold both DoH CONNECT requests open, then let them time out.
            for _ in range(2):
                conn = stack.enter_context(listener.accept()[0])
                conn.settimeout(3)
                stream = stack.enter_context(conn.makefile("rb"))
                if stream.read(3) != bytes.fromhex("05 01 00"):
                    raise SystemExit("expected unauthenticated SOCKS5")
                conn.sendall(bytes.fromhex("05 00"))
                if stream.read(10) != bytes.fromhex("05 01 00 01 01 01 01 01 01 bb"):
                    raise SystemExit("expected CONNECT 1.1.1.1:443")
            pid, = workers()
            observed = 0
            deadline = time.monotonic() + 12
            while proc.poll() is None and time.monotonic() < deadline:
                if sample(pid, port) >= 2:
                    observed += 1
                time.sleep(0.1)
            if proc.wait(timeout=2) or observed < 2:
                raise SystemExit("worker failed or insufficient socket samples")
            print(f"OK: {observed} samples with both DoH tunnels pending, only local proxy TCP observed")
        finally:
            if proc.poll() is None:
                proc.kill()


if __name__ == "__main__":
    run()
