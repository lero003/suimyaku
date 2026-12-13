"""Optional offline interop check. Supply libtorrent's Python bindings separately."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

import libtorrent as lt


def run():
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
                creator = lt.create_torrent(lt.list_files(str(folder)), 32768, flags)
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
    run()
