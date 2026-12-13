"""Exercise the update backup with a temporary library and a stub application."""
import fcntl
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch
import zipfile


script = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/backup-before-update.command"))


class BackupTests(unittest.TestCase):
    def test_refuses_running_or_unknown_state(self):
        with patch("subprocess.run") as runner:
            for code in (0, 2):
                runner.return_value.returncode = code
                with self.assertRaises(SystemExit):
                    script["require_stopped"]()

    def test_backup(self):
        with tempfile.TemporaryDirectory() as temp:
            library = Path(temp)
            app = library / "Suimyaku.app"
            app.mkdir()
            (app / "test").write_bytes(b"app")
            prefs = library / "Preferences/dev.suimyaku.app.plist"
            prefs.parent.mkdir()
            prefs.write_bytes(b"preferences")
            root = library / "Application Support/Suimyaku/Transfers"
            root.mkdir(parents=True)
            for name in ["queue.lock", "queue.json", "test.torrent", "test.export.json", "other"]:
                (root / name).write_bytes(name.encode())
            (root / "Staging").mkdir()
            target = library / "Backups"
            backup = script["backup"]
            with patch.dict(backup.__globals__, require_stopped=lambda: None):
                with (root / "queue.lock").open("rb") as lock:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    with self.assertRaises(BlockingIOError):
                        backup(library, app, target)
                link = root / "link.torrent"
                link.symlink_to(root / "queue.json")
                with self.assertRaises(OSError):
                    backup(library, app, target)
                link.unlink()
                self.assertFalse(list(target.iterdir()))
                for _ in range(2):
                    saved = backup(library, app, target)
                    self.assertEqual(saved.stat().st_mode & 0o777, 0o700)
                    self.assertEqual((saved / prefs.name).read_bytes(), b"preferences")
                    self.assertEqual(sorted(item.name for item in (saved / "Transfers").iterdir()),
                                     ["queue.json", "test.export.json", "test.torrent"])
                    with zipfile.ZipFile(saved / "Suimyaku.app.zip") as archive:
                        self.assertEqual(archive.read("Suimyaku.app/test"), b"app")
                self.assertEqual(len(list(target.iterdir())), 2)


if __name__ == "__main__":
    unittest.main()
