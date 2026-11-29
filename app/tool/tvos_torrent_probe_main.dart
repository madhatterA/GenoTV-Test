import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:transport/transport.dart';
import 'package:video_player/composition.dart';

/// tvOS torrent transport (ch04 p02) against the local multi-file fixture seeder
/// (packages/transport/tool/libtorrent_multifile_fixture.py on the Mac, 127.0.0.1).
const _magnet = String.fromEnvironment('TORRENT_MAGNET');
const _sha10m = String.fromEnvironment('TORRENT_SHA10M');
const _movieOffset = int.fromEnvironment('TORRENT_MOVIE_OFFSET');

/// Standalone relaunch probe (no test harness): `simctl launch` twice, same container.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  {
    void line(String s) {
      debugPrint('TORRENT $s');
      File('/tmp/vp-p02/probe_log.txt').writeAsStringSync('TORRENT $s\n', mode: FileMode.append);
    }
    final app = await AppComposition.create();
    final cache = await app.paths.mediaCache;
    final before = cache.existsSync() ? cache.listSync(recursive: true).whereType<File>().length : 0;
    line('cache=${cache.path} filesBeforeOpen=$before');
    final spec = SourceSpec(kind: SourceKind.torrentMagnet, uri: Uri.parse(_magnet));
    Future<List<int>> get(Uri uri, int start, int end) async {
      final client = HttpClient();
      try {
        final r = await client.getUrl(uri);
        r.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
        final res = await r.close().timeout(const Duration(seconds: 60));
        return await res.fold<List<int>>(<int>[], (a, c) => a..addAll(c));
      } finally {
        client.close(force: true);
      }
    }

    for (var round = 1; round <= 2; round++) {
      final clock = Stopwatch()..start();
      final handle = await app.streamSource.open(spec).timeout(const Duration(seconds: 90));
      line('round=$round openMs=${clock.elapsedMilliseconds} uri=${handle.playbackUri.path}');
      clock.reset();
      final head = await get(handle.playbackUri, 0, 10 * 1024 * 1024 - 1);
      line('round=$round first10MiB ms=${clock.elapsedMilliseconds} sha256ok=${sha256.convert(head).toString() == _sha10m}');
      for (final mib in [90, 30, 60]) {
        clock.reset();
        final bytes = await get(handle.playbackUri, mib * 1024 * 1024, mib * 1024 * 1024 + 65535);
        line('round=$round seek=${mib}MiB bytes=${bytes.length} ms=${clock.elapsedMilliseconds}');
      }
      await handle.dispose();
    }
    final files = cache.listSync(recursive: true).whereType<File>().map((f) => '${f.path.split('/').last} ${f.lengthSync()}').toList();
    line('cacheFilesAfter=${files.length} ${files.take(4).join(' | ')}');
    line(jsonEncode({'movieOffset': _movieOffset}));
  }
  File('/tmp/vp-p02/probe_log.txt').writeAsStringSync('TORRENT_DONE\n', mode: FileMode.append);
}
