import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/transport_options.dart';

SourceSpec _spec(SourceKind kind, String name) =>
    SourceSpec(kind: kind, uri: Uri.parse('https://example.com/$name'));

void main() {
  test('defaults map to an all-Auto TransportOptions', () {
    final options = transportOptionsFor(SettingsValues(MemorySettingsStore()));
    // Only the default tracker list is not "Auto": 30 public trackers.
    expect(options.trackers, hasLength(30));
    expect(
      options,
      const TransportOptions(verifyTls: false, trackers: [
        'udp://tracker.opentrackr.org:1337/announce',
        'udp://open.stealth.si:80/announce',
        'udp://open.demonii.com:1337/announce',
        'udp://exodus.desync.com:6969/announce',
        'udp://tracker.skynetcloud.site:6969/announce',
        'udp://tracker.qu.ax:6969/announce',
        'udp://tracker.ducks.party:1984/announce',
        'udp://explodie.org:6969/announce',
        'udp://tracker.nyaa.vc:6969/announce',
        'udp://tracker.corpscorp.online:80/announce',
        'udp://tracker.bittor.pw:1337/announce',
        'udp://tracker-udp.gbitt.info:80/announce',
        'udp://tracker2.dler.org:80/announce',
        'http://tracker.dler.com:6969/announce',
        'udp://tracker.dler.org:6969/announce',
        'udp://retracker01-msk-virt.corbina.net:80/announce',
        'udp://tracker.gmi.gd:6969/announce',
        'http://tracker.renfei.net:8080/announce',
        'udp://tracker.farted.net:6969/announce',
        'udp://tracker.peerfect.org:6969/announce',
        'udp://tracker.torrent.eu.org:451/announce',
        'https://tracker.opentrackr.org:443/announce',
        'http://tracker.opentrackr.org:1337/announce',
        'http://tracker.qu.ax:6969/announce',
        'http://tracker2.dler.org:80/announce',
        'http://tracker.dler.org:6969/announce',
        'udp://tracker.opentrackr.com:6969/announce',
        'udp://tracker.ilibr.org:6969/announce',
        'udp://mail.segso.net:6969/announce',
        'https://tracker.pmman.tech:443/announce',
      ]),
    );
  });

  test('every Streaming and Downloads choice reaches TransportOptions', () async {
    final values = SettingsValues(MemorySettingsStore());
    Future<void> set(String id, Object v) => values.write(settingById(id), v);
    await set('streaming.cacheSizeLimit', '5 GB');
    await set('streaming.quality', '4 Mbps');
    await set('downloads.bandwidthLimit', 500.0);
    await set('downloads.torrentDownLimit', 250.0);
    await set('downloads.torrentUpLimit', 100.0);
    await set('streaming.maxHttpConnections', 8.0);
    await set('streaming.connectionTimeout', 20.0);
    await set('streaming.retryCount', 3.0);
    await set('streaming.proxy', 'http://127.0.0.1:8118');
    await set('streaming.userAgent', 'Agent/1');
    await set('streaming.headers', 'X-A: 1\nbad line\n  X-B :  two words ');
    await set('streaming.tls', "Don't verify");
    await set('downloads.connectionLimit', 90.0);
    await set('downloads.peerLimit', 30.0);
    await set('downloads.seeding', 'ratio');
    await set('downloads.tracker', 'udp://t1/a\n\n http://t2/b ');
    await set('downloads.dht', false);
    await set('downloads.pex', false);
    expect(
      transportOptionsFor(values),
      const TransportOptions(
        cacheLimitBytes: 5 * 1024 * 1024 * 1024,
        streamDownloadBytesPerSecond: 500000,
        globalDownloadBytesPerSecond: 512000,
        torrentDownloadBytesPerSecond: 256000,
        torrentUploadBytesPerSecond: 102400,
        maxHttpConnections: 8,
        connectTimeoutSeconds: 20,
        retryCount: 3,
        proxy: 'http://127.0.0.1:8118',
        userAgent: 'Agent/1',
        headers: {'X-A': '1', 'X-B': 'two words'},
        verifyTls: false,
        connectionsLimit: 90,
        peerLimit: 30,
        seeding: SeedingMode.ratio,
        trackers: ['udp://t1/a', 'http://t2/b'],
        dht: false,
        pex: false,
      ),
    );
    await set('downloads.seeding', 'duration');
    expect(transportOptionsFor(values).seeding, SeedingMode.duration);
    await set('streaming.quality', 'Original');
    expect(transportOptionsFor(values).streamDownloadBytesPerSecond, 0);
  });

  test('protocol preference orders sources; Auto keeps the provider order', () {
    final http = _spec(SourceKind.httpUrl, 'a');
    final hls = _spec(SourceKind.hlsUrl, 'b');
    final magnet = _spec(SourceKind.torrentMagnet, 'c');
    final file = _spec(SourceKind.torrentFile, 'd');
    final mixed = [magnet, http, file, hls];
    expect(orderByProtocol(mixed, 'Auto'), mixed);
    expect(orderByProtocol(mixed, 'HTTP'), [http, hls, magnet, file]);
    expect(orderByProtocol(mixed, 'Torrent'), [magnet, file, http, hls]);
    expect(orderByProtocol([http, hls], 'Torrent'), [http, hls]);
  });

  test('the provider wrapper orders by the current setting', () async {
    final http = _spec(SourceKind.httpUrl, 'a');
    final magnet = _spec(SourceKind.torrentMagnet, 'c');
    var protocol = 'Auto';
    final provider = ProtocolOrderedProvider(
      _Provider([http, magnet]),
      () => protocol,
    );
    final item = MediaItem(id: 'x', title: 'x', kind: MediaKind.movie);
    expect(await provider.resolve(item), [http, magnet]);
    protocol = 'Torrent';
    expect(await provider.resolve(item), [magnet, http]);
  });
}

final class _Provider implements SourceProvider {
  _Provider(this.sources);
  final List<SourceSpec> sources;
  @override
  String get id => 'p';
  @override
  String get displayName => 'p';
  @override
  Future<MediaPage> browse(BrowseQuery query) => throw UnimplementedError();
  @override
  Future<MediaPage> search(String query, {int limit = 50}) =>
      throw UnimplementedError();
  @override
  Future<List<SourceSpec>> resolve(MediaItem item) async => sources;
  @override
  Future<void> dispose() async {}
}
