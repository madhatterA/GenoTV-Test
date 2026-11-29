#!/usr/bin/env python3
"""Seed one local file over 127.0.0.1; write its .torrent and print its magnet.
Usage: link_seeder.py FILE TORRENT_OUT"""
import os
import sys
import threading
import time
import warnings
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import libtorrent as lt

warnings.filterwarnings("ignore", category=DeprecationWarning)


def bencode(v):
    if isinstance(v, int):
        return b"i%de" % v
    if isinstance(v, bytes):
        return b"%d:%s" % (len(v), v)
    if isinstance(v, dict):
        return b"d" + b"".join(bencode(k) + bencode(x) for k, x in sorted(v.items())) + b"e"
    raise TypeError(v)


announced = {}


class Tracker(BaseHTTPRequestHandler):
    def do_GET(self):
        q = parse_qs(urlparse(self.path).query)
        pid = q.get("peer_id", [""])[0]
        port = int(q.get("port", ["0"])[0])
        announced[pid] = port
        # A re-added torrent announces again; never hand a client its own port back.
        peers = b"".join(b"\x7f\x00\x00\x01" + p.to_bytes(2, "big") for i, p in announced.items() if i != pid and p > 0 and p != port)
        body = bencode({b"interval": 1, b"peers": peers})
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *_):
        pass


def main():
    media = os.path.abspath(sys.argv[1])
    tracker = ThreadingHTTPServer(("127.0.0.1", 0), Tracker)
    threading.Thread(target=tracker.serve_forever, daemon=True).start()
    storage = lt.file_storage()
    lt.add_files(storage, media)
    creator = lt.create_torrent(storage, 1024 * 1024, lt.create_torrent.v1_only)
    creator.add_tracker(f"http://127.0.0.1:{tracker.server_port}/announce")
    lt.set_piece_hashes(creator, os.path.dirname(media))
    info = lt.torrent_info(lt.bencode(creator.generate()))
    seeder = lt.session({
        "listen_interfaces": "127.0.0.1:0", "connections_limit": 100, "unchoke_slots_limit": 32,
        "enable_dht": False, "enable_lsd": False, "enable_upnp": False, "enable_natpmp": False,
        "enable_outgoing_utp": False, "enable_incoming_utp": False,
    })
    with open(sys.argv[2], "wb") as out:
        out.write(lt.bencode(creator.generate()))
    handle = seeder.add_torrent({"ti": info, "save_path": os.path.dirname(media), "flags": lt.torrent_flags.seed_mode})
    handle.set_max_uploads(32)
    port = seeder.listen_port()
    print(f"magnet={lt.make_magnet_uri(info)}&x.pe=127.0.0.1%3A{port}", flush=True)
    while True:
        time.sleep(1)


main()
