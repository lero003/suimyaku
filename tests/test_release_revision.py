"""Offline checks for signed workers built before and after the history change."""
import hashlib
import json
from pathlib import Path
import runpy
import unittest
from unittest.mock import patch

verify = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/verify-release.py"))
check = verify["verify_worker_revision"]
commit = "a" * 40
original = "b" * 40


def metadata(revision):
    return f"\tbuild\tvcs.revision={revision}\n\tbuild\tvcs.modified=false\n"


class WorkerRevisionTests(unittest.TestCase):
    def test_archived_pair_is_bound_to_tag_and_both_ids(self):
        digest = hashlib.sha256(f"{commit} {original}".encode()).hexdigest()
        with patch.object(Path, "read_text", return_value=json.dumps({"v1.0.0": digest})):
            check("v1.0.0", commit, metadata(original))
            for tag, head, worker in [("v1.0.0", original, original),
                                      ("v1.0.0", commit, commit),
                                      ("v1.0.1", commit, original)]:
                with self.assertRaises(SystemExit):
                    check(tag, head, metadata(worker))

    def test_current_worker_requires_exact_match_and_clean_build(self):
        clean = metadata(commit)
        check("v99.0.0", commit, clean)
        for invalid in ["", clean + clean, metadata(commit + "1"), clean.replace("false", "true")]:
            with self.assertRaises(SystemExit):
                check("v99.0.0", commit, invalid)


if __name__ == "__main__":
    unittest.main()
