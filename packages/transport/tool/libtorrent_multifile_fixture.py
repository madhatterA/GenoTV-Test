#!/usr/bin/env python3
"""Serve a deterministic local multi-file torrent until terminated."""
import base64
import hashlib
import json
import os
import signal
import sys
import tempfile
import threading
import time
import warnings
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import libtorrent as lt

warnings.filterwarnings("ignore", category=DeprecationWarning)


def bencode(value):
    if isinstance(value, int): return b"i" + str(value).encode() + b"e"
    if isinstance(value, bytes): return str(len(value)).encode() + b":" + value
    if isinstance(value, str): return bencode(value.encode())
    if isinstance(value, dict): return b"d" + b"".join(bencode(k) + bencode(v) for k, v in sorted(value.items())) + b"e"
    if isinstance(value, list): return b"l" + b"".join(bencode(item) for item in value) + b"e"
    raise TypeError(value)


def write_pattern(path, size):
    digest = hashlib.sha256()
    with open(path, "wb") as output:
        for offset in range(0, size, 1024 * 1024):
            count = min(1024 * 1024, size - offset)
            chunk = bytes((offset + i) % 251 for i in range(count))
            output.write(chunk)
            if offset < 10 * 1024 * 1024:
                digest.update(chunk[: min(count, 10 * 1024 * 1024 - offset)])
    return digest.hexdigest()


def main():
    # Optional first argv: piece length in bytes (default 1 MiB, matching the
    # original fixed fixture). A smaller piece length over the same ~101 MiB
    # movie file produces proportionally more pieces/alerts without changing
    # the total bytes served -- used by the native-alert-burst proof, which
    # needs real alert volume, not a bigger download.
    piece_length = int(sys.argv[1]) if len(sys.argv) > 1 else 1024 * 1024
    def terminate(_signal, _frame):
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, terminate)
    signal.signal(signal.SIGINT, terminate)
    root = tempfile.TemporaryDirectory(prefix="transport-multifile-")
    session = handle = tracker = tracker_thread = None
    try:
        seed = os.path.join(root.name, "fixture")
        os.makedirs(os.path.join(seed, "Sample"))
        with open(os.path.join(seed, "00-note.txt"), "wb") as output: output.write(b"offset-prefix" * 11)
        movie = os.path.join(seed, "Movie.mkv")
        checksum = write_pattern(movie, 101 * 1024 * 1024)
        write_pattern(os.path.join(seed, "Sample", "sample.mkv"), 1024 * 1024)
        with open(os.path.join(seed, "README.txt"), "w") as output: output.write("fixture")
        with open(os.path.join(seed, "poster.jpg"), "wb") as output: output.write(b"jpeg")

        announced = {}
        class Tracker(BaseHTTPRequestHandler):
            def do_GET(self):
                query = parse_qs(urlparse(self.path).query)
                peer_id, port = query.get("peer_id", [""])[0], int(query.get("port", ["0"])[0])
                if query.get("event", [""])[0] == "stopped":
                    announced.pop(peer_id, None)
                else:
                    announced[peer_id] = port
                peers = b"".join(
                    b"\x7f\x00\x00\x01" + p.to_bytes(2, "big")
                    for i, p in announced.items()
                    if i != peer_id and p > 0 and p != port
                )
                body = bencode({"interval": 1, "peers": peers})
                self.send_response(200); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
            def log_message(self, *_args): pass

        tracker = ThreadingHTTPServer(("127.0.0.1", 0), Tracker)
        tracker_thread = threading.Thread(target=tracker.serve_forever, daemon=True)
        tracker_thread.start()
        storage = lt.file_storage(); lt.add_files(storage, seed)
        creator = lt.create_torrent(storage, piece_length, lt.create_torrent.v1_only)
        creator.add_tracker(f"http://127.0.0.1:{tracker.server_port}/announce")
        lt.set_piece_hashes(creator, root.name)
        torrent = os.path.join(root.name, "fixture.torrent")
        with open(torrent, "wb") as output: output.write(lt.bencode(creator.generate()))
        info = lt.torrent_info(torrent)
        session = lt.session({
            "listen_interfaces": "127.0.0.1:0",
            "connections_limit": 100,
            "unchoke_slots_limit": 32,
            "allow_multiple_connections_per_ip": True,
            "close_redundant_connections": False,
            "enable_dht": False,
            "enable_lsd": False,
            "enable_upnp": False,
            "enable_natpmp": False,
            "enable_outgoing_utp": False,
            "enable_incoming_utp": False,
        })
        handle = session.add_torrent({"ti": info, "save_path": root.name})
        deadline = time.time() + 10
        while not handle.status().is_seeding and time.time() < deadline: time.sleep(0.05)
        if not handle.status().is_seeding: raise RuntimeError("seeder not ready")
        magnet = lt.make_magnet_uri(info) + f"&x.pe=127.0.0.1%3A{session.listen_port()}"
        files = info.files()
        movie_index = next(i for i in range(files.num_files()) if files.file_path(i).endswith("Movie.mkv"))
        with open(torrent, "rb") as torrent_file:
            torrent_b64 = base64.b64encode(torrent_file.read()).decode("ascii")
        print(json.dumps({
            "magnet": magnet,
            "movie_sha256_10m": checksum,
            "movie_offset": files.file_offset(movie_index),
            "piece_length": info.piece_length(),
            # Raw .torrent bytes, base64 -- lets a Dart-side consumer use
            # addTorrent() instead of addMagnet(). addTorrent() has metadata
            # available the instant it returns (no metadata-exchange handshake
            # with the seeder), which removes the race window during which
            # libtorrent's default (nonzero) piece priorities can start
            # downloading before a Dart-side FFI call gets a chance to zero them
            # out -- needed for deterministic real-fixture boundary/exclusion
            # proofs, see bug_history.md.
            "torrent_b64": torrent_b64,
        }), flush=True)
        stop = threading.Event()
        while not stop.wait(0.2): session.pop_alerts()


    finally:
        try:
            if tracker is not None:
                try:
                    if tracker_thread is not None and tracker_thread.is_alive():
                        tracker.shutdown()
                        tracker_thread.join()
                finally:
                    tracker.server_close()
        finally:
            # Join native work before removing its backing files.
            handle = None
            session = None
            root.cleanup()


if __name__ == "__main__": main()
