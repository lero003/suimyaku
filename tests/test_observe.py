"""Synthetic counters only. Never sample a user's app in the regression suite."""
from pathlib import Path
import runpy
import unittest

tools = runpy.run_path(str(Path(__file__).resolve().parents[1] / "scripts/observe-transfer.py"))
Usage = tools["Usage"]


def row(old, new, start=0, end=0):
    return tools["interval_row"]("worker", old, new, start, end, {1: 6}, 2, 0.25)


class ObserveTests(unittest.TestCase):
    def setUp(self):
        self.old = {(1, 10): Usage(user=2, written=8)}
        self.new = {(1, 10): Usage(user=4, system=2, written=10, read=2**21,
                                   idle_wakeups=6, interrupt_wakeups=4, footprint=2**20)}

    def test_stable(self):
        self.assertEqual(row(self.old, self.new)[2:13],
                         [50, 1, 6, 1, 0, 2, 1, 3, 2, "stable", 1])

    def test_churn_preserves_only_survivors(self):
        self.old[2, 20] = Usage(user=999)
        self.new[2, 30] = Usage(user=123)
        result = row(self.old, self.new)
        self.assertEqual(result[8:15], ["", "", "", "changed", 1, 1, 1])
        self.assertEqual(result[17:], [1, 2**21, 2, 6, 4])
        self.assertEqual(result[4], "")  # missing FD count

    def test_no_overlap(self):
        for old, new in [(self.old, {}), ({}, self.new), ({}, {}),
                         (self.old, {(1, 30): Usage()})]:
            result = row(old, new)
            self.assertEqual(result[17:], [""] * 5)
            self.assertNotEqual(result[11], "stable")

    def test_missing_inventory(self):
        result = row(self.old, {}, end=None)
        self.assertIsNone(result[1])
        self.assertEqual(result[11], "unavailable")
        self.assertEqual(result[13:15], [None, None])
        self.assertEqual(result[17:], [""] * 5)
        self.assertEqual(row({}, self.new, start=None)[11], "unavailable")

    def test_missing_rusage(self):
        result = row(self.old, self.new, end=1)
        self.assertEqual(result[1:7], [2, "", "", "", "", ""])
        self.assertEqual(result[11], "unavailable")
        self.assertEqual(result[17], 1)
        self.assertEqual(row(self.old, self.new, start=1)[8], "")


if __name__ == "__main__":
    unittest.main()
