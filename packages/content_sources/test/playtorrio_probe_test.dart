import 'dart:async';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:content_sources/src/playtorrio/models/stream_model.dart';
import 'package:content_sources/src/playtorrio/stream_scraper.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';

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

void main() {
  tearDown(() => ScraperManager.instance.deadSites = <String>{});

  test('shared content sources do not bake authentication headers', () async {
    final literalAuthHeader = RegExp(
      r'''(?is)['"](?:authorization|proxy-authorization|(?:c-)?api[-_]key|cookie)['"]\s*:\s*['"][^'"]{12,}['"]''',
    );
    await for (final entity in Directory('lib/src').list(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      expect(
        literalAuthHeader.hasMatch(await entity.readAsString()),
        isFalse,
        reason: entity.path,
      );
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

  test('every built-in site has an address to probe', () {
    PlaytorrioDirectProvider(logger: MemoryLogger());
    final ids = [for (final s in ScraperManager.instance.scrapers) s.providerId];
    expect(ids, hasLength(46));
    final provider = PlaytorrioDirectProvider(logger: MemoryLogger());
    expect(provider.siteAddresses.keys.toSet(), ids.toSet());
  });

  test('probe: no answer = skipped, any HTTP answer (even 404) = kept; 3 at a time', () async {
    HttpOverrides.global = null;
    var open = 0, peak = 0;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((r) async {
      open++;
      if (open > peak) peak = open;
      await Future<void>.delayed(const Duration(milliseconds: 40));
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

    PlaytorrioDirectProvider(logger: MemoryLogger());
    final ids = [for (final s in ScraperManager.instance.scrapers) s.providerId];
    final addresses = <String, String>{
      for (var i = 0; i < ids.length; i++)
        ids[i]: i < 10
            ? 'http://127.0.0.1:$deadPort/'
            : i < 20
            ? 'http://127.0.0.1:${server.port}/missing'
            : 'http://127.0.0.1:${server.port}/',
    };
    final probing = PlaytorrioDirectProvider(
      logger: MemoryLogger(),
      siteAddresses: addresses,
    );
    await probing.probeSites();
    expect(ScraperManager.instance.deadSites, ids.take(10).toSet());
    expect(peak, lessThanOrEqualTo(3));
  });
}
