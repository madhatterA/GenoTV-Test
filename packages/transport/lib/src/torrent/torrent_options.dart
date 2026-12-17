import 'package:contracts/contracts.dart';

import 'lt_ffi_session.dart';
import 'torrent_fetch.dart';

// Every peer is a socket. A GUI app on macOS starts with a soft limit of 256
// descriptors for the whole process, and libtorrent's default of 200 peers
// exhausted it mid-playback (EMFILE took out logging, mpv and range reads).
const int _defaultConnections = 200;
const int _defaultMaxQueuedDiskBytes = 8 * 1024 * 1024;
const int _socks5 = 2;
const int _socks5Auth = 3;

int _lowest(int a, int b) => a <= 0 ? b : (b <= 0 ? a : (a < b ? a : b));

/// Applies the session-wide settings to the libtorrent session
/// (`settings_pack` names). [defaultUserAgent] is the session's own, restored
/// when the setting is empty.
void applyTorrentSessionOptions(
  LtFfiSession session,
  TransportOptions o,
  String defaultUserAgent, {
  int maxQueuedDiskBytes = _defaultMaxQueuedDiskBytes,
}) {
  final proxy = _torrentProxy(o.proxy);
  session.applySettings({
    'download_rate_limit':
        '${_lowest(o.globalDownloadBytesPerSecond, o.torrentDownloadBytesPerSecond)}',
    'upload_rate_limit': '${o.torrentUploadBytesPerSecond}',
    'connections_limit':
        '${o.connectionsLimit > 0 ? o.connectionsLimit : _defaultConnections}',
    // Cap libtorrent's in-flight partial-piece write RAM at 8-16 MiB so large
    // 30 GiB streams stay flat in memory on 2 GiB RAM devices.
    'max_queued_disk_bytes':
        '${maxQueuedDiskBytes.clamp(8 * 1024 * 1024, 16 * 1024 * 1024)}',
    'enable_dht': o.dht ? '1' : '0',
    'dht_bootstrap_nodes':
        'dht.libtorrent.org:25401,router.bittorrent.com:6881,router.utorrent.com:6881,dht.transmissionbt.com:6881',
    // The shim creates the session TCP-only (uTP off); most NATed swarm peers
    // only accept uTP, which capped a 3,000-seed torrent at ~8 peers.
    // Behind a proxy (xray) peers stay on TCP: UDP does not pass tunnels well.
    'enable_outgoing_utp': proxy.type == 0 ? '1' : '0',
    'enable_incoming_utp': proxy.type == 0 ? '1' : '0',
    // One tracker at a time (the default) walks the list in order, 10 s per
    // dead UDP tracker; where UDP is blackholed that never reaches the HTTP
    // trackers inside the metadata timeout.
    'announce_to_all_trackers': '1',
    'announce_to_all_tiers': '1',
    'user_agent': o.userAgent.isEmpty ? defaultUserAgent : o.userAgent,
    'proxy_type': '${proxy.type}',
    'proxy_hostname': proxy.host,
    'proxy_port': '${proxy.port}',
    'proxy_username': proxy.user,
    'proxy_password': proxy.password,
    'proxy_peer_connections': proxy.type == _socks5 || proxy.type == _socks5Auth
        ? '1'
        : '0',
    'proxy_tracker_connections': '1',
    // Names resolve at the proxy: under fake-IP/DNS tricks a local lookup is useless.
    'proxy_hostnames': '1',
  });
}

/// Applies the per-torrent limits, peer cap, PEX and extra trackers.
void configureTorrent(LtTorrent torrent, TransportOptions o) {
  torrent.applyOptions({
    'download_limit': '${o.streamDownloadBytesPerSecond}',
    'max_connections': '${o.peerLimit > 0 ? o.peerLimit : -1}',
    'pex': o.pex ? '1' : '0',
  });
  // The http list also reaches torrents opened from a .torrent file (a magnet already has it).
  torrent.addTrackers([...o.trackers, ...httpTrackers]);
}

({int type, String host, int port, String user, String password}) _torrentProxy(
  String url,
) {
  if (url.isEmpty) return (type: 0, host: '', port: 0, user: '', password: '');
  final uri = Uri.tryParse(url);
  if (uri == null ||
      uri.host.isEmpty ||
      !const {'http', 'https', 'socks5'}.contains(uri.scheme)) {
    throw ArgumentError('proxy "$url" must be an http, https or socks5 URL');
  }
  final parts = uri.userInfo.split(':');
  final user = uri.userInfo.isEmpty ? '' : Uri.decodeComponent(parts.first);
  final password = Uri.decodeComponent(parts.skip(1).join(':'));
  final socks = uri.scheme == 'socks5';
  return (
    type: user.isEmpty ? (socks ? 2 : 4) : (socks ? 3 : 5),
    host: uri.host,
    port: uri.hasPort ? uri.port : (socks ? 1080 : 8080),
    user: user,
    password: password,
  );
}
