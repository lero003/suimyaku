"""Record the versions displayed in About Suimyaku from the actual embedded worker."""

import json
import plistlib
import subprocess
import sys
from pathlib import Path


def main():
    go, worker, plist = sys.argv[1:]
    binary = json.loads(subprocess.check_output([go, "version", "-m", "-json", worker]))
    module = json.loads(subprocess.check_output([go, "mod", "edit", "-json", "worker/go.mod"]))
    direct = {item["Path"] for item in module["Require"] if not item.get("Indirect")}
    versions = {item["Path"]: item["Version"] for item in binary["Deps"]}

    path = Path(plist)
    info = plistlib.loads(path.read_bytes())
    info["SuimyakuGoVersion"] = binary["GoVersion"].removeprefix("go")
    info["SuimyakuTorrentVersion"] = versions["github.com/anacrolix/torrent"]
    info["SuimyakuGoDependencies"] = [
        f"{name} {versions[name]}" for name in sorted(direct & versions.keys())
    ]
    path.write_bytes(plistlib.dumps(info, sort_keys=False))


if __name__ == "__main__":
    main()
