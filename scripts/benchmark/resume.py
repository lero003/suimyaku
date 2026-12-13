"""Alternate the same delayed-window TCP fixture on v0.9.6 and a candidate commit or working tree."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import shutil
import statistics
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
BASE = "v0.9.6"
FIXTURE = Path("worker/cmd/suimyaku-worker/resume_test.go")


def build(root, binary, go, env):
    command = [sys.executable, "scripts/worker-go.py", go, "test", "-tags", "nowebtorrent suimyaku_probe",
               "-c", "-o", binary, "./cmd/suimyaku-worker"]
    subprocess.run(command, cwd=root, env=env, check=True)
    print(binary.name, "test SHA-256", hashlib.sha256(binary.read_bytes()).hexdigest(), flush=True)


def extract(revision, target):
    commit = subprocess.check_output(["git", "rev-parse", "--verify", "--end-of-options",
                                      revision + "^{commit}"], cwd=ROOT, text=True).strip()
    print(target.name, commit, flush=True)
    target.mkdir()
    archive = target.with_suffix(".tar")
    subprocess.run(["git", "archive", "-o", archive, commit, "scripts", "worker"], cwd=ROOT, check=True)
    subprocess.run(["tar", "-xf", archive], cwd=target, check=True)
    return target


def compare(rounds, revision):
    go = os.getenv("GO") or shutil.which("go") or str(ROOT / ".build/dev-go/go/bin/go")
    if "/" in go:
        go = str(Path(go).resolve())
    env = dict(os.environ, GOPROXY="off", GOTOOLCHAIN="local", CGO_ENABLED="0", SUIMYAKU_THROUGHPUT="1")
    (ROOT / ".build").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="resume-", dir=ROOT / ".build") as directory:
        work = Path(directory)
        old = extract(BASE, work / "old")
        candidate = extract(revision, work / "new") if revision else ROOT
        shutil.copyfile(candidate / FIXTURE, old / FIXTURE)
        binaries = [work / "baseline", work / "candidate"]
        build(old, binaries[0], go, env)
        build(candidate, binaries[1], go, env)
        samples = {path: [] for path in binaries}
        for i in range(rounds):
            for path in (binaries if i % 2 == 0 else reversed(binaries)):
                result = subprocess.run([path, "-test.run=^TestChokedWindowAfterProgress$", "-test.v"],
                                        cwd=work, env=env, timeout=30, text=True, stdout=subprocess.PIPE)
                rows = re.findall(r"blocked tail to request ([0-9.]+) ms \(poll (\d+)\)", result.stdout)
                if result.returncode or len(rows) != 1:
                    raise SystemExit(result.stdout or "Missing recovery timing")
                ms, tick = rows[0]
                samples[path].append(float(ms))
                print(i + 1, path.name, "ms", ms, "poll", tick, flush=True)
        for path, values in samples.items():
            print(path.name, "median ms", round(statistics.median(values), 3), "max ms", max(values))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rounds", type=int, default=10, choices=range(1, 101), metavar="1..100")
    parser.add_argument("--candidate", help="build from this commit instead of the working tree")
    args = parser.parse_args()
    compare(args.rounds, args.candidate)
