"""Build an isolated, loopback-only benchmark app from a baseline or the working tree."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]


def replace(path, old, new):
    text = path.read_text()
    if old not in text:
        raise RuntimeError(f"benchmark hook missing in {path.name}")
    path.write_text(text.replace(old, new, 1))


def build(which):
    if which not in ("v0.6.0", "v0.8.0", "v0.9.0", "current", "seed"):
        raise SystemExit("Expected v0.6.0, v0.8.0, v0.9.0, current or seed")
    (ROOT / ".build").mkdir(exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix=f"trial-{which}-", dir=ROOT / ".build"))
    if which in ("current", "seed"):
        for name in ("app", "assets", "scripts", "worker"):
            shutil.copytree(ROOT / name, work / name)
        shutil.copy(ROOT / "Makefile", work)
    else:
        subprocess.run(["git", "archive", "--format=tar", "-o", work / "src.tar", which,
                        "app", "assets", "scripts", "worker", "Makefile"], cwd=ROOT, check=True)
        subprocess.run(["tar", "-xf", "src.tar"], cwd=work, check=True)
        (work / "src.tar").unlink()
    src = work / "app/Sources"
    if which == "seed":
        shutil.copy(Path(__file__).with_name("SeedTrial.swift"), src / "SuimyakuApp.swift")
    else:
        shutil.copy(Path(__file__).with_name("Trial.swift"), src)
        replace(src / "SuimyakuApp.swift", "    dockProgress.start(observing: queue)",
                """    dockProgress.start(observing: queue)
    Task {
      await runTrial(queue, commands)
      NSApp.terminate(nil)
    }""")
        replace(src / "TransferQueue.swift", '    if status.result == "ready" {',
                '    if status.result == "ready" {\n      markTrial("ready")')
        replace(src / "TransferQueue.swift", '      try VerifiedExport.run(',
                '      markTrial("export-\\(job.id)")\n      defer { markTrial("published-\\(job.id)") }\n      try VerifiedExport.run(')
        if which == "v0.6.0":
            replace(src / "Trial.swift", 'settings.reduceUpdates = reduced', 'if reduced { throw ProbeError.request }')
    makefile = work / "Makefile"
    bundle = "dev.suimyaku.seedbench" if which == "seed" else "dev.suimyaku.localbench"
    makefile.write_text(makefile.read_text().replace("dev.suimyaku.review", bundle))
    go = work / "worker/cmd/suimyaku-worker"
    test = (go / "download_test.go").read_text()
    fixture = test[test.index("type fixtureNetwork struct"):test.index("func TestPrivateTrackerTransfer")]
    (go / "local_trial.go").write_text('''package main
import ("context"; "net"; "net/netip"; "github.com/anacrolix/torrent/iplist")
''' + fixture)
    replace(go / "download.go", "policy, err := newPolicy()\n\tif err != nil {\n\t\treturn err\n\t}",
            "policy := fixtureNetwork{}")
    replace(go / "download.go", "if restricted {\n\t\tfor _, tier", """if !private || plan.Discovery || *plan.Socks5Port != 0 { return failed("invalid") }
    if restricted {
        for _, tier""")
    exe = shutil.which("go") or str(ROOT / ".build/dev-go/go/bin/go")
    with (work / "build.log").open("w") as log:
        result = subprocess.run(["make", "PROFILE=review", "build"], cwd=work, stdout=log,
                                stderr=subprocess.STDOUT, env={**os.environ, "GO": exe, "GOPROXY": "off"})
    if result.returncode:
        raise SystemExit(f"Build failed: {work}/build.log")
    print(work / ".build/review/Suimyaku.app")


if __name__ == "__main__":
    build(sys.argv[1])
