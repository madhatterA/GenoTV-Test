#!/usr/bin/env python3
"""Create a legal local fixture and verify libtorrent magnet playback/seek."""
import argparse
import hashlib
import os
import signal
import sys
import tempfile
import threading
import time
import warnings
import socket
import libtorrent as lt
from urllib.parse import parse_qs, urlparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

warnings.filterwarnings("ignore", category=DeprecationWarning)


def bencode(value):
    if isinstance(value, int):
        return b"i" + str(value).encode() + b"e"
    if isinstance(value, bytes):
        return str(len(value)).encode() + b":" + value
    if isinstance(value, str):
        return bencode(value.encode())
    if isinstance(value, dict):
        return b"d" + b"".join(bencode(k) + bencode(v) for k, v in sorted(value.items())) + b"e"
    if isinstance(value, list):
        return b"l" + b"".join(bencode(item) for item in value) + b"e"
    raise TypeError(value)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--serve", action="store_true",
        help="Keep the verified seeder alive until caller input or termination.",
    )
    options = parser.parse_args()
    def terminate(_signal, _frame):
        # Unwind the existing temporary-directory owner on caller shutdown.
        # Abrupt default SIGTERM otherwise leaves every native fixture behind.
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, terminate)
    with tempfile.TemporaryDirectory(prefix="transport-torrent-") as root:
        downloader = seeder = tracker = tracker_thread = None
        handle = seeder_handle = None
        try:
            print(f"fixture_root={root}", flush=True)
            seed = os.path.join(root, "seed")
            out = os.path.join(root, "out")
            os.makedirs(seed)
            os.makedirs(out)
            payload = bytes((i % 251 for i in range(32 * 1024 * 1024)))
            media = os.path.join(seed, "fixture.bin")
            with open(media, "wb") as handle:
                handle.write(payload)

            announced = {}
            verifier_port = None
            verifier_stopped = threading.Event()
            class TrackerHandler(BaseHTTPRequestHandler):
                def do_GET(self):
                    if self.path == "/fixture.torrent":
                        with open(torrent_path, "rb") as torrent_file:
                            body = torrent_file.read()
                        self.send_response(200)
                        self.send_header("Content-Length", str(len(body)))
                        self.end_headers()
                        self.wfile.write(body)
                        return
                    query = parse_qs(urlparse(self.path).query)
                    peer_id = query.get("peer_id", [""])[0]
                    port = int(query.get("port", ["0"])[0])
                    # A real tracker never returns the announcing peer itself.
                    # Keeping this state avoids the self-connection rejection that
                    # made the old fixed peer list nondeterministic across reruns.
                    if query.get("event", [""])[0] == "stopped":
                        announced.pop(peer_id, None)
                    else:
                        announced[peer_id] = port
                    peers = b"".join(
                        b"\x7f\x00\x00\x01" + other_port.to_bytes(2, "big")
                        for other_id, other_port in announced.items()
                        # A re-added torrent announces again under a new peer id:
                        # never hand a client its own port back.
                        if other_id != peer_id and other_port > 0 and other_port != port
                    )
                    self.send_response(200)
                    body = bencode({"interval": 1, "peers": peers})
                    self.send_header("Content-Type", "text/plain")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                    if query.get("event", [""])[0] == "stopped" and port == verifier_port:
                        verifier_stopped.set()
                def log_message(self, *_args):
                    pass

            tracker = ThreadingHTTPServer(("127.0.0.1", 0), TrackerHandler)
            tracker_port = tracker.server_port
            tracker_thread = threading.Thread(target=tracker.serve_forever, daemon=True)
            tracker_thread.start()

            storage = lt.file_storage()
            lt.add_files(storage, seed)
            # Keep the fixture v1-only.  A hybrid v1/v2 torrent causes libtorrent
            # 2.1 to accept the TCP handshake but close before ut_metadata on this
            # local-only path, which makes the magnet test falsely look like a
            # discovery failure.  v1 is the protocol used by the magnet itself.
            creator = lt.create_torrent(storage, 16 * 1024, lt.create_torrent.v1_only)
            creator.add_tracker(f"http://127.0.0.1:{tracker_port}/announce")
            creator.set_comment("Part 03 local legal test fixture")
            lt.set_piece_hashes(creator, root)
            creator.generate()
            torrent_path = os.path.join(root, "fixture.torrent")
            with open(torrent_path, "wb") as handle:
                handle.write(lt.bencode(creator.generate()))
            info = lt.torrent_info(torrent_path)
            settings = {
                "listen_interfaces": "127.0.0.1:0",
                # The fixture runs its own checksum/seek verifier while the Dart
                # production client is downloading. Give both peers explicit
                # capacity; relying on libtorrent's default single upload slot
                # makes the legal local magnet nondeterministically starve one
                # downloader for the range-server timeout.
                "connections_limit": 100,
                "unchoke_slots_limit": 32,
                # Independent clients share loopback but have distinct endpoints.
                # IP-only peer deduplication would reject the external client
                # while the fixture's private verifier remains connected.
                "allow_multiple_connections_per_ip": True,
                # A temporary one-piece seek is not the verifier's completion.
                # Retain its seed connection across priority restoration instead
                # of classifying all currently wanted pieces as final completion.
                "close_redundant_connections": False,
                "enable_dht": False,
                "enable_lsd": False,
                "enable_upnp": False,
                "enable_natpmp": False,
                "enable_outgoing_utp": False,
                "enable_incoming_utp": False,
                "alert_mask": int(lt.alert.category_t.all_categories),
            }
            seeder = lt.session(settings)
            peer_port = seeder.listen_port()
            print("seeder port", peer_port, flush=True)
            seeder_handle = seeder.add_torrent({"ti": info, "save_path": root})
            # Keep the verifier and external production client independently
            # unchokeable; this is a real two-consumer fixture, not a serialized
            # single-peer shortcut.
            seeder_handle.set_max_uploads(32)
            seeder_handle.set_max_connections(100)
            seed_deadline = time.time() + 10
            while time.time() < seed_deadline and not seeder_handle.status().is_seeding:
                time.sleep(0.1)
            if not seeder_handle.status().is_seeding:
                raise RuntimeError(f"seeder not ready: {seeder_handle.status().state}")
            with socket.create_connection(("127.0.0.1", peer_port), timeout=2):
                pass
            # x.pe is an explicit BEP-9 peer hint.  It makes this hermetic fixture
            # independent of tracker scheduling while still exercising the normal
            # magnet metadata exchange; the tracker remains present for announce
            # coverage and peer-list validation.
            magnet = (
                lt.make_magnet_uri(info)
                + f"&x.pe=127.0.0.1%3A{peer_port}"
            )
            print(f"magnet={magnet}", flush=True)
            # Give an external production client a deterministic first announce
            # window before this fixture starts its own verifier downloader. The
            # verifier still runs concurrently (and exercises the same seeder),
            # but cannot win the initial connection race.
            time.sleep(1.0)
            downloader = lt.session({**settings, "listen_interfaces": "127.0.0.1:0"})
            verifier_port = downloader.listen_port()
            params = lt.parse_magnet_uri(magnet)
            params.save_path = out
            params.peers = [("127.0.0.1", peer_port)]
            handle = downloader.add_torrent(params)
            handle.resume()
            handle.connect_peer(("127.0.0.1", peer_port))
            deadline = time.time() + 90
            seek_requested = False
            seek_read_requested = False
            seek_proven = False
            target_piece = None
            seek_request_progress = None
            target_was_unbuffered = False
            seek_offset = None
            priorities_restored = False
            last_peer_retry = 0.0
            while time.time() < deadline:
                for alert in downloader.pop_alerts():
                    alert_name = type(alert).__name__
                    if alert_name in {
                        "peer_connect_alert",
                        "peer_disconnected_alert",
                        "metadata_received_alert",
                        "tracker_announce_alert",
                        "tracker_reply_alert",
                        "torrent_error_alert",
                    }:
                        print(f"{alert_name}: {alert}", flush=True)
                    if alert_name == "read_piece_alert" and target_piece is not None:
                        if alert.error.value() != 0:
                            # A read request can race the asynchronous piece write;
                            # keep the deadline and retry after the next status
                            # transition instead of converting that normal race to
                            # a flaky fixture failure.
                            print(f"magnet seek read retry: {alert.error.message()}", flush=True)
                            seek_read_requested = False
                            continue
                        piece_info = handle.torrent_file()
                        piece_start = target_piece * piece_info.piece_length()
                        expected = payload[piece_start : piece_start + alert.size]
                        if bytes(alert.buffer) != expected:
                            raise RuntimeError("magnet seek piece bytes mismatch")
                        if not seek_proven:
                            seek_proven = True
                            print(f"magnet seek passed: piece={target_piece} bytes={alert.size}", flush=True)
                for alert in seeder.pop_alerts():
                    alert_name = type(alert).__name__
                    if alert_name in {"peer_connect_alert", "peer_disconnected_alert", "torrent_error_alert"}:
                        print(f"seeder {alert_name}: {alert}", flush=True)
                status = handle.status()
                if status.has_metadata and not seek_requested:
                    piece_info = handle.torrent_file()
                    desired_piece = (24 * 1024 * 1024) // piece_info.piece_length()
                    target_piece = next(
                        candidate
                        for distance in range(piece_info.num_pieces())
                        for candidate in (desired_piece - distance, desired_piece + distance)
                        if 0 <= candidate < piece_info.num_pieces() and not handle.have_piece(candidate)
                    )
                    seek_offset = target_piece * piece_info.piece_length()
                    priorities = [0] * piece_info.num_pieces()
                    priorities[target_piece] = 7
                    handle.prioritize_pieces(priorities)
                    handle.set_piece_deadline(
                        target_piece,
                        0,
                        lt.deadline_flags_t.alert_when_available,
                    )
                    seek_requested = True
                    seek_request_progress = status.progress
                    target_was_unbuffered = not handle.have_piece(target_piece)
                    print(
                        f"magnet seek requested: offset={seek_offset} piece={target_piece} progress={status.progress} unbuffered={target_was_unbuffered}",
                        flush=True,
                    )
                if seek_requested and not seek_read_requested and handle.have_piece(target_piece):
                    handle.read_piece(target_piece)
                    seek_read_requested = True
                if seek_proven and not priorities_restored:
                    handle.prioritize_pieces([4] * handle.torrent_file().num_pieces())
                    handle.reset_piece_deadline(target_piece)
                    priorities_restored = True
                if (
                    status.has_metadata
                    and status.num_peers == 0
                    and time.time() >= last_peer_retry + 1
                ):
                    handle.connect_peer(("127.0.0.1", peer_port))
                    last_peer_retry = time.time()
                peers = handle.get_peer_info()
                if peers and int(time.time() * 10) % 10 == 0:
                    print("peer states", [(peer.ip, peer.flags, peer.local_connection, peer.down_speed) for peer in peers], flush=True)
                if status.has_metadata and status.is_seeding:
                    break
                time.sleep(0.1)
            status = handle.status()
            if not status.has_metadata or not status.is_seeding:
                raise RuntimeError(f"magnet fixture did not resolve metadata and complete: metadata={status.has_metadata} progress={status.progress} peers={status.num_peers} state={status.state} error={status.errc}")
            if not seek_proven:
                raise RuntimeError("magnet seek did not produce a verified piece read")
            if seek_request_progress is None or seek_request_progress >= 1.0 or not target_was_unbuffered:
                raise RuntimeError("magnet seek was not requested for an unbuffered piece")
            # Join the verifier's native disk work before its filesystem proof.
            # Piece/hash completion alone does not mean cached writes finished.
            downloader.remove_torrent(handle)
            if not verifier_stopped.wait(max(0, deadline - time.time())):
                raise RuntimeError("magnet fixture verifier stopped announce did not complete")
            handle = None
            downloader = None
            downloaded = os.path.join(out, "seed", "fixture.bin")
            with open(downloaded, "rb") as handle_file:
                actual = handle_file.read()
            if actual != payload:
                mismatch = next((i for i, (a, b) in enumerate(zip(actual, payload)) if a != b), None)
                raise RuntimeError(f"magnet fixture checksum mismatch: actual={len(actual)} expected={len(payload)} first_mismatch={mismatch}")
            # Seek proof: read an unbuffered region after completion and compare bytes.
            with open(downloaded, "rb") as handle_file:
                if seek_offset is None:
                    raise RuntimeError("magnet seek offset was not selected")
                handle_file.seek(seek_offset)
                if handle_file.read(4096) != payload[seek_offset : seek_offset + 4096]:
                    raise RuntimeError("magnet seek bytes mismatch")
            if options.serve:
                print("magnet fixture passed: metadata, completion, checksum, seek", flush=True)
                # The verifier finishing is not the external client's lifetime.
                sys.stdin.buffer.read(1)
            seeder.remove_torrent(seeder_handle)
            if not options.serve:
                print("magnet fixture passed: metadata, completion, checksum, seek")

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
                # A live Python tracker cannot reply while a native destructor
                # holds the GIL; close its endpoint before joining the sessions.
                handle = seeder_handle = None
                downloader = seeder = None


if __name__ == "__main__":
    main()
