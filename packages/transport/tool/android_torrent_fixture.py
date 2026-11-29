#!/usr/bin/env python3
"""Local legal video seeder for the Android process-restart proof."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import signal
import subprocess
import threading
from urllib.parse import parse_qs, urlparse

import libtorrent as lt


def tracker_peers(port, seed_port):
    if port == seed_port:
        return b''
    return b'\x0a\x00\x02\x02' + seed_port.to_bytes(2, 'big')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('directory', type=Path)
    args = parser.parse_args()
    directory = args.directory.resolve()
    directory.mkdir(parents=True, exist_ok=True)
    source = Path(__file__).resolve().parents[3] / 'app/assets/Butterfly-209.mp4'
    clip = directory / 'clip.mp4'
    subprocess.run(['ffmpeg', '-v', 'error', '-y', '-stream_loop', '-1',
                    '-i', str(source), '-t', '30', '-vf', 'scale=1280:720',
                    '-c:v', 'libx264', '-threads', '1', '-preset', 'ultrafast',
                    '-pix_fmt', 'yuv420p', '-g', '25', '-c:a', 'aac',
                    '-movflags', '+faststart', str(clip)], check=True, timeout=30)
    # The app proof's fixed cache budget keeps this video partially downloaded.
    config = directory / 'fixture.json'
    ports = json.loads(config.read_text()) if config.exists() else {}
    peer = lt.session({'listen_interfaces': f"127.0.0.1:{ports.get('peerPort', 0)}", 'enable_dht': False,
                       'enable_lsd': False, 'enable_upnp': False, 'enable_natpmp': False,
                       'enable_outgoing_utp': False, 'enable_incoming_utp': False,
                       'in_enc_policy': int(lt.enc_policy.pe_disabled),
                       'out_enc_policy': int(lt.enc_policy.pe_disabled)})
    torrent_bytes = b''

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            path = urlparse(self.path).path
            if path == '/announce':
                query = parse_qs(urlparse(self.path).query)
                port = int(query.get('port', ['0'])[0])
                compact_peer = tracker_peers(port, peer.listen_port())
                body = lt.bencode({'interval': 1, 'peers': compact_peer})
            elif path == '/fixture.torrent':
                body = torrent_bytes
            elif path == '/capture':
                adb = Path.home() / 'Library/Android/sdk/platform-tools/adb'
                stage = (directory / 'stage').read_text().strip()
                with (directory / f'playback-stage-{stage}.png').open('wb') as output:
                    subprocess.run([str(adb), '-s', 'emulator-5554', 'exec-out',
                                    'screencap', '-p'], stdout=output, check=True, timeout=10)
                body = b'captured'
            elif path == '/styled.ass':
                body = (directory / 'styled.ass').read_bytes()
            elif path == '/stage':
                body = (directory / 'stage').read_bytes()
            else:
                self.send_error(404)
                return
            self.send_response(200)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = ThreadingHTTPServer(('127.0.0.1', ports.get('httpPort', 0)), Handler)
    storage = lt.file_storage()
    lt.add_files(storage, str(clip))
    creator = lt.create_torrent(storage, 64 * 1024, lt.create_torrent.v1_only)
    creator.add_tracker(f'http://127.0.0.1:{server.server_port}/announce')
    lt.set_piece_hashes(creator, str(directory))
    torrent_bytes = lt.bencode(creator.generate())
    (directory / 'fixture.torrent').write_bytes(torrent_bytes)
    peer.add_torrent({'ti': lt.torrent_info(creator.generate()), 'save_path': str(directory),
                      'flags': lt.torrent_flags.seed_mode})
    (directory / 'stage').write_text('1')
    (directory / 'fixture.json').write_text(json.dumps({
        'origin': f'http://127.0.0.1:{server.server_port}',
        'httpPort': server.server_port, 'peerPort': peer.listen_port(),
        'bytes': clip.stat().st_size,
    }, indent=2))
    stop = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop.set())
    signal.signal(signal.SIGINT, lambda *_: stop.set())
    thread = threading.Thread(target=server.serve_forever)
    thread.start()
    try:
        stop.wait()
    finally:
        server.shutdown()
        thread.join()
        server.server_close()


if __name__ == '__main__':
    main()
