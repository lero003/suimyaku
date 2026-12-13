"""Sample a running Suimyaku bundle on macOS. Local counters go only to stdout. No network or automatic uploads."""
import argparse
import csv
import ctypes as c
from pathlib import Path
import subprocess
import sys
import time


# sys/resource.h, RUSAGE_INFO_V2. CPU counters use Mach absolute time.
class Usage(c.Structure):
    _fields_ = [
        ("uuid", c.c_uint8 * 16),
        ("user", c.c_uint64), ("system", c.c_uint64),
        ("idle_wakeups", c.c_uint64), ("interrupt_wakeups", c.c_uint64),
        ("other", c.c_uint64 * 3),
        ("footprint", c.c_uint64), ("started", c.c_uint64),
        ("exit_and_children", c.c_uint64 * 7),
        ("read", c.c_uint64), ("written", c.c_uint64),
    ]


def snapshot(paths, lib):
    output = subprocess.check_output(["/bin/ps", "-axo", "pid=,comm="],
                                     text=True, errors="replace", timeout=10)
    result = {"main": {}, "worker": {}}
    for row in output.splitlines():
        fields = row.split(None, 1)
        if len(fields) != 2 or fields[1] not in paths:
            continue
        pid = int(fields[0])
        info = Usage()
        if lib.proc_pid_rusage(pid, 2, c.byref(info)) == 0:
            result[paths[fields[1]]][pid, info.started] = info
    if len(result["main"]) != 1:
        raise SystemExit("Expected one running Suimyaku main process. Check --app.")
    return result


def descriptors(pids):
    # -F pf requests process IDs and descriptor numbers only, without names or endpoints.
    result = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(map(str, pids)), "-F", "pf"],
                            capture_output=True, text=True, timeout=10)
    counts = {}
    for line in result.stdout.splitlines():
        if line.startswith("p") and line[1:].isdigit():
            pid = int(line[1:])
            counts[pid] = 0
        elif line.startswith("f") and line[1:].isdigit():
            counts[pid] += 1
    return counts


def setup(app):
    contents = app.resolve() / "Contents"
    paths = {
        str(contents / "MacOS/Suimyaku"): "main",
        str(contents / "Helpers/SuimyakuWorker.app/Contents/Helpers/suimyaku-worker"): "worker",
    }
    lib = c.CDLL("/usr/lib/libproc.dylib")
    ratio = (c.c_uint32 * 2)()
    if c.CDLL("/usr/lib/libSystem.B.dylib").mach_timebase_info(c.byref(ratio)) != 0:
        raise SystemExit("Cannot determine Mach timebase.")
    seconds_per_tick = ratio[0] / ratio[1] / 1e9
    return paths, lib, seconds_per_tick


def report(app):
    paths, lib, _ = setup(app)
    current = snapshot(paths, lib)
    pid, _ = next(iter(current["main"]))
    elapsed = subprocess.check_output(["/bin/ps", "-p", str(pid), "-o", "etime="], text=True).strip()
    counts = descriptors(pid for group in current.values() for pid, _ in group)
    days, _, clock = elapsed.rpartition("-")
    hours, minutes, seconds = ("0:" * (2 - clock.count(":")) + clock).split(":")
    duration = (f"{int(days)}日" if days else "") + f"{int(hours)}時間{int(minutes)}分{int(seconds)}秒"
    print("Suimyaku の稼働時間", duration)
    for role, name in [("main", "本体"), ("worker", "ワーカー合計")]:
        group = current[role]
        footprint = sum(v.footprint for v in group.values()) / 2**20
        fds = sum(counts[p] for p, _ in group) if all(p in counts for p, _ in group) else "取得不可"
        print(f"{name}  {len(group)}プロセス  メモリ {footprint:.1f} MiB  ファイル記述子 {fds}")


def observe(args):
    paths, lib, seconds_per_tick = setup(args.app)
    previous = snapshot(paths, lib)
    started = last = time.monotonic()
    writer = csv.writer(sys.stdout)
    writer.writerow(["seconds", "role", "processes", "cpu_pct", "footprint_mib", "fds",
                     "disk_read_mib_s", "disk_write_mib_s", "interval_s", "cpu_seconds",
                     "pkg_idle_wakeups_s", "interrupt_wakeups_s"])
    # Absolute targets avoid drift. Skip missed ticks and incomplete tail intervals.
    for offset in range(args.interval, args.seconds + 1, args.interval):
        delay = started + offset - time.monotonic()
        if delay <= 0 or started + offset - last < args.interval / 2:
            continue
        time.sleep(delay)
        current = snapshot(paths, lib)
        now = time.monotonic()
        elapsed = now - last
        counts = descriptors(pid for group in current.values() for pid, _ in group)
        for role, group in current.items():
            old = previous[role]
            cpu = read = written = cpu_seconds = idle = interrupts = ""
            # A worker switch invalidates deltas for one sample.
            if group and group.keys() == old.keys():
                ticks = sum(v.user + v.system - old[k].user - old[k].system for k, v in group.items())
                cpu_seconds = round(ticks * seconds_per_tick, 6)
                cpu = round(100 * ticks * seconds_per_tick / elapsed, 2)
                idle = round(sum(v.idle_wakeups - old[k].idle_wakeups for k, v in group.items()) / elapsed, 2)
                interrupts = round(sum(v.interrupt_wakeups - old[k].interrupt_wakeups for k, v in group.items()) / elapsed, 2)
                read = round(sum(v.read - old[k].read for k, v in group.items()) / 2**20 / elapsed, 3)
                written = round(sum(v.written - old[k].written for k, v in group.items()) / 2**20 / elapsed, 3)
            footprint = round(sum(v.footprint for v in group.values()) / 2**20, 2)
            fds = sum(counts[p] for p, _ in group) if all(p in counts for p, _ in group) else ""
            writer.writerow([round(now - started, 2), role, len(group), cpu, footprint, fds, read, written,
                             round(elapsed, 4), cpu_seconds, idle, interrupts])
        sys.stdout.flush()
        previous, last = current, now


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=Path("/Applications/Suimyaku.app"))
    parser.add_argument("--snapshot", action="store_true", help="Print a single local summary and exit")
    parser.add_argument("--seconds", type=int, default=60)
    parser.add_argument("--interval", type=int, default=2)
    options = parser.parse_args()
    if not (1 <= options.interval <= 60 and options.interval <= options.seconds <= 86400):
        parser.error("interval must be 1..60 and seconds must be interval..86400")
    if options.snapshot:
        report(options.app)
    else:
        observe(options)
