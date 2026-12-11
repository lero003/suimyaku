"""Kill the controller after a real transfer, then check the exact worker disappears."""
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import time
import uuid

job = str(uuid.uuid4())
staging = Path.home() / "Library/SuimyakuStaging"
private = Path.home() / "Library/Containers/dev.suimyaku.probe/Data/Library/Application Support/Suimyaku"
pid = None
with subprocess.Popen([sys.argv[1], "--check-disconnect", job],
                      stdin=subprocess.PIPE, stdout=subprocess.PIPE) as main:
    try:
        if not select.select([main.stdout], [], [], 50)[0]:
            raise RuntimeError("controller did not reach the post-transfer barrier")
        message = main.stdout.readline().split()
        if len(message) != 2 or message[0] != b"worker":
            raise RuntimeError("missing authenticated worker PID")
        pid = int(message[1])
        if pid <= 1 or main.poll() is not None:
            raise RuntimeError("invalid process at barrier")
        os.kill(pid, 0)
        main.kill()
        main.wait(timeout=3)
        deadline = time.monotonic() + 4
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            time.sleep(0.025)
        else:
            raise RuntimeError("worker remained after controller SIGKILL")
        print("OK: controller SIGKILL, worker exited on IPC disconnect")
    finally:
        if main.poll() is None:
            main.kill()
            main.wait(timeout=3)
        for directory in (staging / job, private / job):
            if directory.is_dir():
                shutil.rmtree(directory)
        if pid is not None:
            (staging / f"ipc-{pid}").unlink(missing_ok=True)
