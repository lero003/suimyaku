"""Exercise the benchmark peer without opening a socket."""
import io
import struct
import threading
from types import SimpleNamespace
import unittest

import run


class SplitTests(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
