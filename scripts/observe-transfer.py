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


def snapshot(paths, lib, missing=None):
    result = {"main": {}, "worker": {}}
    try:
        output = subprocess.check_output(["/bin/ps", "-axo", "pid=,comm="],
                                         text=True, errors="replace", timeout=10)
    except (OSError, subprocess.SubprocessError):
        if missing is None:
            raise
        # A failed enumeration has no process count, including for an idle worker group.
        missing.update(main=None, worker=None)
        return result
    for row in output.splitlines():
        fields = row.split(None, 1)
        if len(fields) != 2 or fields[1] not in paths:
            continue
        pid = int(fields[0])
        info = Usage()
        role = paths[fields[1]]
        if lib.proc_pid_rusage(pid, 2, c.byref(info)) == 0:
            result[role][pid, info.started] = info
        elif missing is not None:
            missing[role] += 1
    if len(result["main"]) > 1 or (missing is None and not result["main"]):
        raise SystemExit("Expected one running Suimyaku main process. Check --app.")
    return result


def descriptors(pids):
    # -F pf requests process IDs and descriptor numbers only, without names or endpoints.
    selection = ",".join(map(str, pids))
    if not selection:
        return {}
    try:
        result = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", selection, "-F", "pf"],
                                capture_output=True, text=True, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return {}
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
    missing = {"main": 0, "worker": 0}
    current = snapshot(paths, lib, missing)
    if not current["main"] or any(missing.values()):
        raise SystemExit("Incomplete process snapshot. Check --app and retry.")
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


def interval_row(role, old, group, prior_missing, missing, counts, elapsed, seconds_per_tick):
    # PID reuse is a new process. Never attribute its lifetime counters to this interval.
    common = old.keys() & group.keys()
    added, lost = len(group) - len(common), len(old) - len(common)
    if missing != 0 or prior_missing != 0:
        coverage = "unavailable"
    elif added or lost:
        coverage = "changed"
    elif not group:
        coverage = "absent"
    else:
        coverage = "stable"
    delta = [""] * 5
    if common:
        def diff(field):
            return sum(getattr(group[k], field) - getattr(old[k], field) for k in common)
        delta = [(diff("user") + diff("system")) * seconds_per_tick,
                 diff("read"), diff("written"), diff("idle_wakeups"), diff("interrupt_wakeups")]
    # Keep the original columns strict. Append partial sums in raw units so a
    # process change never hides work by peers that were present at both ends.
    cpu = read = written = cpu_seconds = idle = interrupts = ""
    if coverage == "stable":
        cpu_seconds = round(delta[0], 6)
        cpu = round(100 * delta[0] / elapsed, 2)
        read, written = (round(n / 2**20 / elapsed, 3) for n in delta[1:3])
        idle, interrupts = (round(n / elapsed, 2) for n in delta[3:])
    footprint = fds = ""
    if group and not missing:
        footprint = round(sum(v.footprint for v in group.values()) / 2**20, 2)
        if all(pid in counts for pid, _ in group):
            fds = sum(counts[pid] for pid, _ in group)
    if missing is None or prior_missing is None:
        added = lost = None
    processes = len(group) + missing if missing is not None else None
    return [role, processes, cpu, footprint, fds, read, written,
            round(elapsed, 4), cpu_seconds, idle, interrupts, coverage, len(common),
            added, lost, prior_missing, missing, *delta]


def observe(args):
    paths, lib, seconds_per_tick = setup(args.app)
    prior_missing = {"main": 0, "worker": 0}
    previous = snapshot(paths, lib, prior_missing)
    if not previous["main"]:
        raise SystemExit("Expected one running Suimyaku main process. Check --app.")
    started = last = time.monotonic()
    writer = csv.writer(sys.stdout)
    writer.writerow(["seconds", "role", "processes", "cpu_pct", "footprint_mib", "fds",
                     "disk_read_mib_s", "disk_write_mib_s", "interval_s", "cpu_seconds",
                     "pkg_idle_wakeups_s", "interrupt_wakeups_s", "coverage", "matched",
                     "new_keys", "lost_keys", "missing_start", "missing_end",
                     "matched_cpu_seconds", "matched_disk_read_bytes", "matched_disk_write_bytes",
                     "matched_pkg_idle_wakeups", "matched_interrupt_wakeups"])
    # Absolute targets avoid drift. interval_s includes any skipped ticks.
    for offset in range(args.interval, args.seconds + 1, args.interval):
        delay = started + offset - time.monotonic()
        if delay <= 0 or started + offset - last < args.interval / 2:
            continue
        time.sleep(delay)
        missing = {"main": 0, "worker": 0}
        current = snapshot(paths, lib, missing)
        now = time.monotonic()
        counts = descriptors(pid for group in current.values() for pid, _ in group)
        for role, group in current.items():
            row = interval_row(role, previous[role], group, prior_missing[role], missing[role],
                               counts, now - last, seconds_per_tick)
            writer.writerow([round(now - started, 2), *row])
        sys.stdout.flush()
        if not current["main"] and missing["main"] == 0:
            # Report the final gap, then avoid following a different application session.
            break
        previous, prior_missing, last = current, missing, now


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
