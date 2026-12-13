#!/usr/bin/python3 -I
"""Local, opt-in backup of a stopped installation. Never launches or restores the app."""
import datetime
import fcntl
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile


def require_stopped():
    result = subprocess.run(["/usr/bin/pgrep", "-x", "-u", str(os.getuid()), "Suimyaku"],
                            stdout=subprocess.DEVNULL)
    if result.returncode != 1:
        raise SystemExit("Suimyakuの終了を確認できません。⌘Q で終了してから再実行してください。")


def copy_file(source, destination):
    with os.fdopen(os.open(source, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
        if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
            raise ValueError("unexpected file type")
        with destination.open("xb") as output:
            shutil.copyfileobj(stream, output)


def backup(library, app, target):
    root = library / "Application Support/Suimyaku/Transfers"
    preferences = library / "Preferences/dev.suimyaku.app.plist"
    with os.fdopen(os.open(root / "queue.lock", os.O_RDONLY | os.O_NOFOLLOW), "rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
        require_stopped()
        target.mkdir(mode=0o700, parents=True, exist_ok=True)
        if target.is_symlink() or target.stat().st_uid != os.getuid() or target.stat().st_mode & 0o077:
            raise ValueError("unsafe backup directory")
        with tempfile.TemporaryDirectory(dir=target) as temp:
            work = Path(temp)
            transfers = work / "Transfers"
            transfers.mkdir()
            copy_file(root / "queue.json", transfers / "queue.json")
            for item in root.iterdir():
                if item.name.endswith((".torrent", ".export.json")):
                    copy_file(item, transfers / item.name)
            try:
                copy_file(preferences, work / preferences.name)
            except FileNotFoundError:
                print("設定ファイルが見つからないため、アプリと転送記録のみを保存します。")
            archive = work / "Suimyaku.app.zip"
            subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", app, archive], check=True)
            subprocess.run(["/usr/bin/unzip", "-tq", archive], check=True, stdout=subprocess.DEVNULL)
            require_stopped()
            name = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
            destination = target / (name + "-" + work.name)
            work.rename(destination)
            return destination


if __name__ == "__main__":
    os.umask(0o077)
    require_stopped()
    library = Path.home() / "Library"
    try:
        output = backup(library / "Containers/dev.suimyaku.app/Data/Library",
                        Path("/Applications/Suimyaku.app"), library / "Application Support/Suimyaku Backups")
    except BlockingIOError:
        raise SystemExit("キューは使用中です。終了後に再実行してください。")
    except (OSError, ValueError, subprocess.CalledProcessError):
        raise SystemExit("バックアップできませんでした。上書き前にアプリの場所、アクセス権と空き容量を確認してください。")
    print("バックアップ完了", output)
    print("保存先のファイルと受信途中のデータは含みません。転送再開後は古いキューをそのまま戻さないでください。")
