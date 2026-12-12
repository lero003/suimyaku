"""Sample only the local TransferChecks bundle. No peer data, paths or PIDs in the CSV."""
import argparse
import csv
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = ROOT / ".build/TransferChecks.app/Contents"
MAIN = BUNDLE / "MacOS/TransferChecks"
WORKER = BUNDLE / "Helpers/SuimyakuWorker.app/Contents/Helpers/suimyaku-worker"


def processes():
    rows = subprocess.check_output(["/bin/ps", "-axo", "pid=,rss=,%cpu=,comm="], text=True)
    for row in rows.splitlines():
        fields = row.split(None, 3)
        if len(fields) == 4 and fields[3] in (str(MAIN), str(WORKER)):
            yield fields


def descriptors(pids):
    # Request numeric descriptors only. A short-lived worker may exit during the sample.
    output = subprocess.run(
        ["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(pids), "-F", "pf"],
        text=True, stdout=subprocess.PIPE, timeout=10)
    counts = {}
    for line in output.stdout.splitlines():
        if line.startswith("p"):
            pid = line[1:]
            counts[pid] = 0
        elif line.startswith("f") and line[1:].isdigit():
            counts[pid] += 1
    return counts


def sleep_assertion(pid):
    data = subprocess.check_output(["/usr/bin/pmset", "-g", "assertions"], text=True, timeout=10)
    return int(any(re.search(rf"\bpid {pid}\(", line) and "Suimyaku transfer" in line
                   for line in data.splitlines()))


def run(csv_file, seconds, idle):
    if list(processes()):
        raise SystemExit("Another TransferChecks session is running. Run soak separately.")
    writer = csv.writer(csv_file)
    writer.writerow(["seconds", "cycle", "phase", "role", "rss_kib", "cpu_percent", "fds",
                     "sleep_assertion"])
    started = time.monotonic()
    with subprocess.Popen([MAIN, "--soak", str(seconds), str(idle)], stdout=subprocess.PIPE) as proc:
        try:
            os.set_blocking(proc.stdout.fileno(), False)
            cycle, phase = "0", "startup"
            sampled = set()
            idle_samples = {}
            idle_assertions = set()
            pending = bytearray()
            while proc.poll() is None:
                while chunk := proc.stdout.read(4096):
                    pending.extend(chunk)
                while b"\n" in pending:
                    line, _, pending = pending.partition(b"\n")
                    cycle, phase = line.decode().split()
                elapsed = round(time.monotonic() - started, 2)
                rows = list(processes())
                if rows:
                    counts = descriptors([row[0] for row in rows])
                    assertion = sleep_assertion(str(proc.pid))
                    # ps, lsof and pmset are separate snapshots. If the worker
                    # changed phase while sampling, keep the raw counters but
                    # do not attribute them to a stable receive or idle phase.
                    pending.extend(proc.stdout.read(4096) or b"")
                    observed = "transition" if pending else phase
                    for pid, rss, cpu, cmd in rows:
                        if pid == str(proc.pid):
                            role = "main"
                        elif cmd == str(WORKER):
                            role = "worker"
                        else:
                            raise RuntimeError("TransferChecks sessions overlapped")
                        if pid not in counts:
                            continue
                        if observed == "idle" and role == "main":
                            idle_samples[cycle] = (int(rss), float(cpu), counts[pid])
                            if assertion:
                                idle_assertions.add(cycle)
                        writer.writerow([elapsed, cycle, observed, role, rss, cpu, counts[pid],
                                         assertion if role == "main" else ""])
                        sampled.add((observed, role))
                    csv_file.flush()
                time.sleep(1)
            if proc.returncode:
                raise SystemExit(proc.returncode)
            if not {("receive", "worker"), ("idle", "main")} <= sampled:
                raise SystemExit("Incomplete sampling: worker or idle phase missing")
            print(f"Idle cycles sampled: {len(idle_samples)}. Last sample per cycle (min..max):")
            for field, values in zip(("RSS KiB", "CPU %", "FDs"), zip(*idle_samples.values())):
                print(f"  {field}: {min(values)}..{max(values)}")
            if idle_assertions:
                print(f"Check sleep assertions observed during {len(idle_assertions)} idle cycles.")
        finally:
            if proc.poll() is None:
                proc.terminate()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seconds", type=int, default=60, help="minimum duration, 10 to 86400")
    parser.add_argument("--idle", type=int, default=10, help="idle seconds per cycle, 2 to 300")
    args = parser.parse_args()
    if not 10 <= args.seconds <= 86400 or not 2 <= args.idle <= 300:
        parser.error("seconds or idle out of range")
    if not MAIN.is_file():
        parser.error("build the test bundle with make transfer-checks first")
    with tempfile.NamedTemporaryFile(mode="w", dir=ROOT / ".build", prefix="soak-", suffix=".csv",
                                     delete=False, newline="") as report:
        print(report.name, flush=True)
        run(report, args.seconds, args.idle)
    print("OK: local cycles completed. Inspect the CSV for trends.")
