"""Optional offline interop check. Supply libtorrent's Python bindings separately."""
import argparse
import base64
import hashlib
from urllib.parse import unquote_to_bytes
from http.server import BaseHTTPRequestHandler, HTTPServer
import os
import plistlib
import socket
import struct
import threading
from pathlib import Path
import subprocess
import sys
import tempfile
import time

import libtorrent as lt


def run_app(app, root, port):
    with (app / "Contents/Info.plist").open("rb") as info:
        if plistlib.load(info)["CFBundleIdentifier"] != "dev.suimyaku.interopbench":
            raise ValueError("Use only the disposable interop build")

    hybrid = lt.bdecode((root / "hybrid.torrent").read_bytes())[b"info"]
    v2 = hashlib.sha256(lt.bencode(hybrid)).digest()[:20]
    lookups = []

    class Tracker(BaseHTTPRequestHandler):
        def do_GET(self):
            peer = socket.inet_aton("127.0.0.1") + struct.pack(">H", port)
            path, _, query = self.path.partition("?")
            if path == "/announce/v2-only":
                hashes = [unquote_to_bytes(item[10:].replace("+", " ")) for item in query.split("&")
                          if item.startswith("info_hash=")]
                lookups.append(hashes)
                if hashes != [v2]:
                    peer = b""
            self.send_response(200)
            self.end_headers()
            self.wfile.write(lt.bencode({b"interval": 60, b"peers": peer}))

        def log_message(self, *args):
            pass

    with HTTPServer(("127.0.0.1", 0), Tracker) as tracker:
        thread = threading.Thread(target=tracker.serve_forever, daemon=True)
        thread.start()
        try:
            inputs = []
            for kind in ("v2", "hybrid"):
                data = lt.bdecode((root / (kind + ".torrent")).read_bytes())
                data[b"announce"] = f"http://127.0.0.1:{tracker.server_port}/announce".encode()
                inputs.append(base64.b64encode(lt.bencode(data)))
            subprocess.run([app / "Contents/MacOS/Suimyaku", *inputs], check=True, timeout=145)
        finally:
            tracker.shutdown()
            thread.join()
        if not hybrid.get(b"private") and (len(lookups) < 2 or any(h != [v2] for h in lookups)):
            raise RuntimeError("merged Magnet did not keep v2-only discovery")


def run(app, private=False):
    print("libtorrent", lt.version, flush=True)
    session = lt.session({
        "listen_interfaces": "127.0.0.1:0", "outgoing_interfaces": "127.0.0.1",
        "enable_dht": False, "enable_lsd": False, "enable_upnp": False,
        "enable_natpmp": False, "enable_outgoing_utp": False, "enable_incoming_utp": False,
        "dht_bootstrap_nodes": "", "allow_multiple_connections_per_ip": True,
    })
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        handles = []
        try:
            for kind, flags in (("hybrid", 0), ("v2", lt.create_torrent.v2_only)):
                folder = root / kind
                folder.mkdir()
                (folder / "a").write_bytes(b"abc")
                (folder / "b").write_bytes(bytes(range(256)) * 257 + b"end")
                # Two different paths may share one authenticated piece layer.
                (folder / "c").write_bytes((folder / "b").read_bytes())
                creator = lt.create_torrent(lt.list_files(str(folder)), 32768, flags)
                if private:
                    creator.set_priv(True)
                lt.set_piece_hashes(creator, tmp)
                metadata = lt.bencode(creator.generate())
                (root / (kind + ".torrent")).write_bytes(metadata)
                params = lt.add_torrent_params()
                params.ti = lt.torrent_info(metadata)
                params.save_path = tmp
                handles.append(session.add_torrent(params))
            for _ in range(200):
                if session.listen_port() and all(h.status().is_seeding for h in handles):
                    break
                time.sleep(0.05)
            else:
                raise RuntimeError("loopback seeds not ready")
            if app:
                return run_app(app, root, session.listen_port())
            subprocess.run([sys.executable, "scripts/worker-go.py", os.environ.get("GO", "go"),
                            "test", "-count=1", "-tags", "nowebtorrent suimyaku_probe",
                            "-run", "^TestLibtorrent$", "-v", "./cmd/suimyaku-worker"],
                           check=True, env=dict(os.environ, CGO_ENABLED="0", SUIMYAKU_INTEROP=tmp,
                                                SUIMYAKU_INTEROP_PORT=str(session.listen_port())))
        finally:
            for handle in handles:
                session.remove_torrent(handle)
            session.pause()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, help="bundle built by benchmark/build.py current --interop")
    app = parser.parse_args().app
    run(app)
    if app:
        run(app, private=True)
