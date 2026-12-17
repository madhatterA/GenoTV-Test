import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:content_sources/src/playtorrio/models/stream_model.dart';
import 'package:content_sources/src/playtorrio/sites/vidsrc.dart';
import 'package:content_sources/src/playtorrio/stream_scraper.dart';
import 'package:core/core.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Site extends StreamScraper {
  _Site(this.id);
  final String id;
  int asked = 0;
  @override
  String get name => id;
  @override
  String get providerId => id;
  @override
  Stream<StreamSource> scrapeStream({
    required String type,
    required String title,
    int? year,
    int? season,
    int? episode,
    String? imdbId,
  }) async* {
    asked++;
  }
}

class _HangingSite extends StreamScraper {
  _HangingSite(this.id);
  final String id;
  @override
  String get name => id;
  @override
  String get providerId => id;
  @override
  Stream<StreamSource> scrapeStream({
    required String type,
    required String title,
    int? year,
    int? season,
    int? episode,
    String? imdbId,
  }) => Stream<StreamSource>.fromFuture(Completer<StreamSource>().future);
}

void main() {
  tearDown(() => ScraperManager.instance.deadSites = <String>{});

  test('only approved public client headers are literal', () async {
    // Pin each public website client value to its owning source and header.
    const approved = {
      'lib/src/thirtynama_provider.dart:c-api-key':
          '06a07b7251021e2121306bf6a1dd0437281afa07c8b5bb9c8bc6bcb80197df30',
      'lib/src/moviejavan_account.dart:api-key':
          'c4e3bfee608395866ef969ed038db67e99999b4052b81a89bb0de2938ef20392',
      'lib/src/moviejavan_account.dart:authorization':
          '6a0f3916038c438fd23dde6509ab4d51907cf7cce29451a5401ae4420070d67c',
    };
    final literalAuthHeader = RegExp(
      r'''['"](authorization|proxy-authorization|(?:c-)?api[-_]key|cookie)['"]\s*:\s*['"]([^'"]{12,})['"]''',
      caseSensitive: false,
    );
    expect(
      literalAuthHeader.hasMatch("'Cookie': 'unexpected-literal'"),
      isTrue,
    );
    await for (final entity in Directory('lib/src').list(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      final path = entity.path.replaceAll('\\', '/');
      for (final match in literalAuthHeader.allMatches(
        await entity.readAsString(),
      )) {
        final key = '$path:${match[1]!.toLowerCase()}';
        final value = match[2]!;
        if (value.startsWith(r'Bearer $')) continue;
        expect(
          sha256.convert(utf8.encode(value)).toString(),
          approved[key],
          reason: key,
        );
      }
    }
  });

  test('5 of 10 sites dead: resolve asks only the 5 that answer', () async {
    final manager = ScraperManager.separate();
    final sites = [for (var i = 0; i < 10; i++) _Site('s$i')];
    sites.forEach(manager.registerScraper);
    manager.deadSites = {for (var i = 0; i < 5; i++) 's$i'};
    await manager.scrapeAll(type: 'movie', title: 't').toList();
    expect([for (final s in sites) s.asked], [0, 0, 0, 0, 0, 1, 1, 1, 1, 1]);
  });

  test('when every site looks dead (no network) all are asked', () async {
    final manager = ScraperManager.separate();
    final sites = [for (var i = 0; i < 3; i++) _Site('s$i')];
    sites.forEach(manager.registerScraper);
    manager.deadSites = {'s0', 's1', 's2'};
    await manager.scrapeAll(type: 'movie', title: 't').toList();
    expect([for (final s in sites) s.asked], [1, 1, 1]);
  });

  test('individual hung scraper is bounded by scraperTimeout', () async {
    final manager = ScraperManager.separate();
    final fast = _Site('fast');
    final hung = _HangingSite('hung');
    manager
      ..registerScraper(fast)
      ..registerScraper(hung);
    final watch = Stopwatch()..start();
    await manager
        .scrapeAll(
          type: 'movie',
          title: 't',
          scraperTimeout: const Duration(milliseconds: 120),
        )
        .toList();
    expect(fast.asked, 1);
    expect(watch.elapsedMilliseconds, lessThan(1000));
    expect(
      ScraperManager.defaultScraperTimeout,
      lessThanOrEqualTo(const Duration(seconds: 5)),
    );
  });

  test(
    'every active built-in site has an address and confirmed dead sites are pruned',
    () {
      PlaytorrioDirectProvider(logger: MemoryLogger());
      final ids = [
        for (final s in ScraperManager.instance.scrapers) s.providerId,
      ];
      const prunedDeadSites = {
        'peestream',
        'bcine',
        'frame',
        'vadapav',
        'downloadeverything',
        'vidgod',
        'zxcstream',
        'cinejoy',
      };
      expect(ids, hasLength(38));
      expect(ids.toSet().intersection(prunedDeadSites), isEmpty);
      final provider = PlaytorrioDirectProvider(logger: MemoryLogger());
      expect(provider.siteAddresses.keys.toSet(), ids.toSet());
      expect(
        provider.probeTimeout,
        lessThanOrEqualTo(const Duration(seconds: 5)),
      );
      expect(
        provider.scraperTimeout,
        lessThanOrEqualTo(const Duration(seconds: 5)),
      );
    },
  );

  test(
    'VidSrcScraper guards JSON decoding against HTML error bodies with no FormatException',
    () async {
      expect(
        VidSrcScraper.tryDecodeJsonObject('<html><body>502 Bad Gateway</body></html>'),
        isNull,
      );
      expect(
        VidSrcScraper.tryDecodeJsonObject('<!DOCTYPE html><title>Blocked</title>'),
        isNull,
      );
      expect(
        VidSrcScraper.tryDecodeJsonObject('{"status_code":200,"data":{}}'),
        isA<Map<String, dynamic>>(),
      );

      TmdbHelper.metadataGet = (_) async => {
        'media': [
          {'tmdb_id': 27205, 'imdb_id': 'tt1375666'},
        ],
      };
      addTearDown(() => TmdbHelper.metadataGet = null);

      final scraper = VidSrcScraper();
      final streams = await http.runWithClient(
        () => scraper.scrape(
          type: 'movie',
          title: 'Inception',
          year: 2010,
          imdbId: 'tt1375666',
        ),
        () => MockClient((request) async {
          return http.Response(
            '<html><body>Cloudflare challenge</body></html>',
            200,
            headers: {'content-type': 'text/html'},
          );
        }),
      );
      expect(streams, isEmpty);
    },
  );

  test(
    'probe: no answer = skipped, any HTTP answer (even 404) = kept; 3 at a time; persists verdicts with 8h TTL',
    () async {
      HttpOverrides.global = null;
      var open = 0, peak = 0, totalHits = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((r) async {
        totalHits++;
        open++;
        if (open > peak) peak = open;
        await Future<void>.delayed(const Duration(milliseconds: 25));
        open--;
        r.response
          ..statusCode = r.uri.path == '/missing' ? 404 : 200
          ..write('x');
        await r.response.close();
      });
      // A port nothing listens on: connection refused.
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = closed.port;
      await closed.close();

      final dir = Directory.systemTemp.createTempSync('playtorrio_probe_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final log = MemoryLogger();
      final cache = JsonDiskCache(dir, log, maxBytes: 1 << 20);
      var clock = DateTime.utc(2026, 12, 16, 12);

      PlaytorrioDirectProvider(logger: log);
      final ids = [
        for (final s in ScraperManager.instance.scrapers) s.providerId,
      ];
      final addresses = <String, String>{
        for (var i = 0; i < ids.length; i++)
          ids[i]: i < 10
              ? 'http://127.0.0.1:$deadPort/'
              : i < 20
              ? 'http://127.0.0.1:${server.port}/missing'
              : 'http://127.0.0.1:${server.port}/',
      };
      final probing = PlaytorrioDirectProvider(
        logger: log,
        siteAddresses: addresses,
        probeCache: cache,
        now: () => clock,
      );
      await probing.probeSites();
      expect(ScraperManager.instance.deadSites, ids.take(10).toSet());
      expect(peak, lessThanOrEqualTo(3));
      final hitsAfterFirst = totalHits;
      expect(hitsAfterFirst, ids.length - 10);

      // Fresh provider (simulating restart) inside 8h TTL skips network probes.
      ScraperManager.instance.deadSites = <String>{};
      clock = clock.add(const Duration(hours: 6));
      final restarted = PlaytorrioDirectProvider(
        logger: log,
        siteAddresses: addresses,
        probeCache: cache,
        now: () => clock,
      );
      await restarted.probeSites();
      expect(ScraperManager.instance.deadSites, ids.take(10).toSet());
      expect(totalHits, hitsAfterFirst);

      // Past 8h TTL: re-probes sites.
      clock = clock.add(const Duration(hours: 3));
      final expired = PlaytorrioDirectProvider(
        logger: log,
        siteAddresses: addresses,
        probeCache: cache,
        now: () => clock,
      );
      await expired.probeSites();
      expect(totalHits, hitsAfterFirst * 2);
    },
  );
}
