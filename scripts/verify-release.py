"""Re-download a Suimyaku release and verify it against the local release and tag."""
import argparse
import filecmp
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]


def run(*args):
    subprocess.run(args, check=True)


def read(*args):
    return subprocess.check_output(args, text=True).strip()


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def verify_notices(metadata, notices):
    # Compare the packaged worker's actual modules to the generated notice headings.
    lines = metadata.splitlines()
    components = {"Go " + lines[0].rsplit(maxsplit=1)[-1]}
    for line in lines[1:]:
        fields = line.split()
        if fields[:1] == ["dep"]:
            require(len(fields) >= 3, "Missing module version in worker metadata")
            components.add(f"{fields[1]} {fields[2]}")
    require(len(components) > 1, "Missing worker dependencies")
    for component in sorted(components):
        require(f"\n{component}\nSource: " in notices, f"Missing license notice for {component}")


def verify_worker_revision(tag, commit, metadata):
    revisions = re.findall(r"^\s*build\s+vcs\.revision=(\S+)$", metadata, re.M)
    modified = re.findall(r"^\s*build\s+vcs\.modified=(\S+)$", metadata, re.M)
    require(len(revisions) == 1 and modified == ["false"], "Missing or dirty worker revision")
    revision = revisions[0]
    # The signed workers through v0.11.0 retain their original Git IDs.
    # Pin both IDs together so moving a tag or swapping a worker fails.
    pins = json.loads(Path(__file__).with_name("legacy-worker-revisions.json").read_text())
    if tag in pins:
        pair = hashlib.sha256(f"{commit} {revision}".encode()).hexdigest()
        require(pair == pins[tag], "Worker provenance differs from archived release")
    else:
        require(revision == commit, "Worker provenance differs from tag")


def verify_bundle(app, source, tag, commit, team, go):
    helper = app / "Contents/Helpers/SuimyakuWorker.app"
    worker = helper / "Contents/Helpers/suimyaku-worker"
    binaries = [app / "Contents/MacOS/Suimyaku", helper / "Contents/MacOS/WorkerLauncher", worker]
    for binary in binaries:
        require(read("lipo", "-archs", binary) == "arm64", "Unexpected architecture")
    for target, role in [(app, "Main"), (helper, "Worker"), (worker, "Inherit")]:
        verify_signature(target, team)
        ent = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", target],
                                      stderr=subprocess.DEVNULL)
        expected = (source / "app/Config" / (role + ".entitlements")).read_bytes()
        require(plistlib.loads(ent) == plistlib.loads(expected.replace(b"TEAM_ID", team.encode())),
                f"{role} entitlements differ")
    for target, original in [(app, "app/Info.plist"), (helper, "app/Config/WorkerInfo.plist")]:
        expected = plistlib.loads((source / original).read_bytes())
        info = plistlib.loads((target / "Contents/Info.plist").read_bytes())
        for key in ["CFBundleIdentifier", "CFBundleVersion", "CFBundleShortVersionString",
                    "LSMinimumSystemVersion"]:
            require(info[key] == expected[key], f"{key} differs")
        require(info["SuimyakuGroup"] == team + ".suimyaku", "Unexpected app group")
        print(info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"])
    run("xcrun", "stapler", "validate", app)
    run("spctl", "--assess", "--type", "execute", "--verbose=2", app)
    metadata = read(go, "version", "-m", worker)
    verify_worker_revision(tag, commit, metadata)
    resources = app / "Contents/Resources"
    notices = (resources / "ThirdPartyNotices.txt").read_text()
    require("Suimyaku modifies anacrolix/torrent" in notices, "Missing engine notices")
    # Tags through v0.10.0 predate the application license.
    if (source / "LICENSE").is_file():
        require(filecmp.cmp(source / "LICENSE", resources / "Suimyaku-LICENSE.txt", shallow=False),
                "Application license differs from tag")
        verify_notices(metadata, notices)
    expected_zip = source / "expected.zip"
    run(sys.executable, source / "scripts/worker-go.py", go, "source", expected_zip)
    require(filecmp.cmp(expected_zip, resources / "TorrentSource.zip", shallow=False),
            "Bundled engine differs from tagged source")


def verify_signature(path, team):
    requirement = ("anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists "
                   f'and certificate leaf[subject.OU] = "{team}"')
    run("codesign", "--verify", "--strict", "--deep", "-R=" + requirement, path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tag", help="Trusted local tag, for example v0.9.8")
    args = parser.parse_args()
    require(re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", args.tag), "Expected vX.Y.Z")
    os.chdir(ROOT)
    go = os.environ.get("GO", "go")
    commit = read("git", "rev-parse", "--verify", f"refs/tags/{args.tag}^{{commit}}")
    version = args.tag[1:]
    name = f"Suimyaku-{version}-macOS-arm64.dmg"
    local = ROOT / ".build/releases" / version
    # The developer's pre-publication copy is the trust anchor. Do not mount
    # anything unless both remote assets match the local ones byte for byte.
    identity = subprocess.check_output(["codesign", "-dv", "--verbose=2", local / name],
                                       stderr=subprocess.STDOUT, text=True)
    team = re.search(r"^TeamIdentifier=([A-Z0-9]{10})$", identity, re.M)
    require(team, "No local signing team")
    with TemporaryDirectory(dir=ROOT / ".build") as tmp:
        root = Path(tmp)
        source, mount = root / "source", root / "mount"
        source.mkdir()
        mount.mkdir()
        license_paths = read("git", "ls-tree", "--name-only", commit, "--", "LICENSE").splitlines()
        run("git", "archive", "--output", root / "tag.tar", commit, "app", "scripts", "worker", *license_paths)
        run("tar", "-xf", root / "tag.tar", "-C", source)
        run("gh", "release", "download", args.tag, "--repo", "lero003/suimyaku",
            "--pattern", name, "--pattern", "SHA256SUMS", "--dir", root)
        for asset in [name, "SHA256SUMS"]:
            require(filecmp.cmp(local / asset, root / asset, shallow=False), f"{asset} differs")
        dmg = root / name
        digest = hashlib.sha256(dmg.read_bytes()).hexdigest()
        require((root / "SHA256SUMS").read_text().split() == [digest, name], "SHA-256 differs")
        run("hdiutil", "verify", dmg)
        verify_signature(dmg, team[1])
        run("xcrun", "stapler", "validate", dmg)
        run("spctl", "--assess", "--type", "open", "--context", "context:primary-signature",
            "--verbose=2", dmg)
        run("hdiutil", "attach", "-readonly", "-nobrowse", "-mountpoint", mount, dmg)
        try:
            require(os.readlink(mount / "Applications") == "/Applications", "Unexpected install link")
            verify_bundle(mount / "Suimyaku.app", source, args.tag, commit, team[1], go)
        finally:
            run("hdiutil", "detach", mount)
        print("Verified", args.tag, commit, digest)


if __name__ == "__main__":
    main()
