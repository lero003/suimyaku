"""Exercise the benchmark peer without opening a socket."""
from contextlib import redirect_stdout
import io
import struct
import threading
from types import SimpleNamespace
import unittest

import limits
import run
import window


class SplitTests(unittest.TestCase):
    def test_disjoint_sources_across_byte_boundaries(self):
        for n in (2, 4, 16):
            fields = [run.bitfield(range(rank, run.COUNT, n)) for rank in range(n)]
            for i in range(run.COUNT):
                self.assertEqual([rank for rank, bits in enumerate(fields)
                                  if bits[i // 8] & (128 >> (i % 8))], [i % n])

    def test_per_worker_timings(self):
        keys = [(7, 10), (8, 20)]
        report = "POLL 8 5 2.5 9.9\nPOLL 7 4 1.5 4.4"
        self.assertEqual(run.poll_timings(report, keys), {7: (4, 1.5, 4.4), 8: (5, 2.5, 9.9)})
        self.assertEqual(run.poll_timings("", keys), {})  # Older trial build.
        for ambiguous in (keys[:1], [(7, 10), (7, 20)], [(7, 10), (9, 20)]):
            with self.assertRaises(SystemExit):
                run.poll_timings(report, ambiguous)
        with self.assertRaises(SystemExit):
            run.poll_timings(report + "\n" + report, keys)

    def test_required_timings_separate_ready(self):
        keys = [(7, 10), (8, 20)]
        first = "POLL2 7 101 0.1 0.7 0.4 0.6 150"
        last = "POLL2 8 0 0 0 0 0 90"
        for missing in ("", first, "POLL 7 1 1 1\nPOLL 8 2 2 2", first + "\nPOLL2 8 2 1 1 1 1"):
            with self.assertRaises(SystemExit):
                run.poll_timings(missing, keys, required=True)
        self.assertEqual(run.poll_timings(first + "\n" + last, keys, required=True),
                         {7: (101, 0.1, 0.7, 0.4, 0.6, 150), 8: (0, 0, 0, 0, 0, 90)})

    def setUp(self):
        self.source = SimpleNamespace(
            server_address=run.LOCAL, infohash=bytes(20), rate=0, sent=0,
            bits=b"\x88" * (run.COUNT // 8), blocks={},
            wrong=threading.Event(), lock=threading.Lock())

    def request(self, index, offset=0, length=16384):
        peer = run.Peer.__new__(run.Peer)
        peer.connection = SimpleNamespace(settimeout=lambda _: None)
        peer.server = self.source
        hello = b"\x13BitTorrent protocol" + bytes(48)
        peer.rfile = io.BytesIO(hello + struct.pack(">IBIII", 13, 6, index, offset, length))
        peer.wfile = io.BytesIO()
        peer.serve()
        return peer.wfile.getvalue()

    def test_unadvertised_request_fails_even_with_full_coverage(self):
        reply = self.request(1)
        self.assertEqual(len(reply), 68 + 5 + len(self.source.bits) + 5)  # No piece message.
        self.assertEqual(self.source.sent, 0)
        self.assertFalse(self.source.blocks)
        self.source.blocks = {i: [(0, run.MIB)] for i in range(0, run.COUNT, 4)}
        with self.assertRaisesRegex(SystemExit, "outside advertised"):
            run.check_split([self.source])

    def test_duplicate_bytes_do_not_fill_a_gap(self):
        self.request(8)
        self.request(8)
        self.source.blocks.update({i: [(0, run.MIB)] for i in range(0, run.COUNT, 4) if i != 8})
        self.source.sent += (run.COUNT // 4 - 1) * run.MIB
        self.source.blocks[8].append((32768, run.MIB))
        self.source.sent += run.MIB - 32768
        with self.assertRaisesRegex(SystemExit, "Gap"):
            run.check_split([self.source])
        self.request(8, 16384)
        self.assertEqual(run.check_split([self.source]), (run.COUNT // 4 * run.MIB, 16384))


class LimitsTests(unittest.TestCase):
    def test_handoff_needs_early_wake_and_confirmed_reduction(self):
        def row(t, job, rate, mib=0):
            return (t, "receiving", job, mib * run.MIB, rate * run.MIB)

        before = [row(0, 0, 5), row(0, 1, 5), (3, "set", 0, 0, run.MIB)]
        after = [row(3.2, 1, 9), row(4.2, 1, 9, 9), row(5.2, 1, 9, 18)]
        early = row(3.05, 1, 5)
        confirmed = row(3.1, 0, 1)
        with redirect_stdout(io.StringIO()):
            window.check_rebalance(before + [early, confirmed] + after)
        with self.assertRaisesRegex(SystemExit, "Missing early"):
            window.check_rebalance(before + [confirmed] + after)
        with self.assertRaisesRegex(SystemExit, "exceed budget"):
            window.check_rebalance(before + [early] + after)
        with self.assertRaisesRegex(SystemExit, "Payload budget"):
            window.check_rebalance(before + [early, confirmed] + after[:-1] + [row(5.2, 1, 9, 19)])

    trace = """down 0 set -1 0 1048576
down 0.2 receiving 0 0 1048576
down 5.2 receiving 0 5242880 1048576
down 6 set -1 0 524288
down 6.1 receiving 0 6291456 524288
down 10.1 receiving 0 8388608 524288
down 10.5 set -1 0 0
down 10.6 receiving 0 8650752 0
down 11.4 ready 0 16777216 0
down 11.6 done -1 16777216 0"""

    def check(self, trace):
        with redirect_stdout(io.StringIO()):
            limits.check(trace, 1, "down")

    def test_ack_and_payload(self):
        self.check(self.trace)
        for before, after, reason in (
            ("8388608", "8640000", "budget exceeded"),
            ("8388608 524288", "8388608 0", "Confirmed limit changed"),
            ("16777216 0", "16777215 0", "Incomplete transfer"),
            ("6291456", "0", "Non-monotonic"),
        ):
            with self.subTest(reason=reason), self.assertRaisesRegex(SystemExit, reason):
                self.check(self.trace.replace(before, after))


if __name__ == "__main__":
    unittest.main()
