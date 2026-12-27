import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';
import 'package:video_player/route_checker.dart';

RouteCheck _check(String target, {String route = 'direct'}) => RouteCheck(
  target: target,
  route: route,
  url: Uri.parse('https://$target/'),
  rule: (_) => true,
);

void main() {
  test('the page data: names, labels, results and the route in use', () {
    final when = DateTime.utc(2026, 11, 15, 9);
    final table = RouteTable(now: () => when)
      ..define(metaTarget, ['https://p.example', 'https://q.example'])
      ..define('hostinnegar.com', ['direct', 'proxy'])
      ..define('windowsdiba.info', ['direct', 'proxy'])
      ..define('other.example', ['direct', 'proxy'])
      ..record(metaTarget, 'https://p.example', RouteResult.blocked)
      ..record(metaTarget, 'https://q.example', RouteResult.working, ms: 90)
      ..record('hostinnegar.com', 'direct', RouteResult.working, ms: 40);

    final targets = networkRoutes(
      table,
      {'source-a': {'hostinnegar.com', 'windowsdiba.info'}},
      {'source-a': 'Source A'},
    );
    final byId = {for (final t in targets) t.id: t};

    final meta = byId[metaTarget]!;
    expect([for (final r in meta.rows) r.label], ['q.example', 'p.example']);
    expect(meta.rows.first.inUse, isTrue);
    expect(meta.rows.first.ms, 90);
    expect(meta.rows.last.result, UiRouteResult.blocked);
    expect(meta.rows.last.inUse, isFalse);

    expect(byId['hostinnegar.com']!.name, 'Source A · hostinnegar.com');
    expect(byId['windowsdiba.info']!.name, 'Source A · windowsdiba.info');
    expect(byId['other.example']!.name, 'other.example');
    expect(byId['other.example']!.rows.first.result, UiRouteResult.untested);
    expect(byId['hostinnegar.com']!.rows.first.checkedAt, when);
  });

  test('nothing is in use when every route of a target is blocked', () {
    final table = RouteTable()
      ..define('h', ['direct', 'proxy'])
      ..record('h', 'direct', RouteResult.blocked)
      ..record('h', 'proxy', RouteResult.noAnswer);
    final rows = networkRoutes(table, {}, {}).single.rows;
    expect(rows.where((r) => r.inUse), isEmpty);
  });

  test(
    'includes only logged-in providers and immediately drops a provider on logout',
    () {
      final table = RouteTable()
        ..define(metaTarget, ['https://meta.genotv.net'])
        ..define(imgTarget, ['https://img.genotv.net'])
        ..define('a.example', ['direct', 'proxy'])
        ..define('b.example', ['direct', 'proxy'])
        ..define('c.example', ['direct', 'proxy'])
        ..define('d.example', ['direct', 'proxy'])
        ..define('stale.example', ['direct', 'proxy'])
        ..record('a.example', 'direct', RouteResult.working, ms: 35)
        ..record('c.example', 'direct', RouteResult.working, ms: 42);

      final loggedIn = {'a', 'b'};
      final invoked = <String>[];
      final checksByProvider = <String, List<RouteCheck> Function()>{
        'a': () {
          invoked.add('a');
          return [_check('a.example')];
        },
        'b': () {
          invoked.add('b');
          return [_check('b.example')];
        },
        'c': () {
          invoked.add('c');
          return [_check('c.example')];
        },
        'd': () {
          invoked.add('d');
          return [_check('d.example')];
        },
      };
      const names = {
        'a': 'Provider A',
        'b': 'Provider B',
        'c': 'Provider C',
        'd': 'Provider D',
      };

      List<UiRouteTarget> load() {
        final active = activeProviderChecks(
          checksByProvider,
          loggedIn.contains,
        );
        return networkRoutes(
          table,
          {
            for (final entry in active.entries)
              entry.key: entry.value.map((c) => c.target).toSet(),
          },
          names,
          includeOtherTargets: false,
        );
      }

      final first = load();
      expect(invoked, ['a', 'b']);
      expect(first.map((t) => t.id), [
        metaTarget,
        imgTarget,
        'a.example',
        'b.example',
      ]);

      // Logging out of A immediately removes A even though table still has it.
      invoked.clear();
      loggedIn.remove('a');
      final afterLogout = load();
      expect(invoked, ['b']);
      expect(afterLogout.map((t) => t.id), [
        metaTarget,
        imgTarget,
        'b.example',
      ]);
    },
  );

  test(
    'newly logged-in provider not yet in RouteTable displays fallback routes as untested',
    () {
      final table = RouteTable()
        ..define(metaTarget, ['https://meta.genotv.net'])
        ..define(imgTarget, ['https://img.genotv.net']);

      final targets = networkRoutes(
        table,
        {'newprov': {'new.example'}},
        {'newprov': 'New Provider'},
        includeOtherTargets: false,
        fallbackRoutes: const {
          'new.example': ['direct', 'proxy'],
        },
      );
      final added = targets.singleWhere((t) => t.id == 'new.example');
      expect(added.name, 'New Provider');
      expect(added.rows.map((r) => r.label), ['direct', 'proxy']);
      expect(
        added.rows.every((r) => r.result == UiRouteResult.untested),
        isTrue,
      );
    },
  );

  test(
    'account providers expose lightweight routeChecks respecting domain overrides',
    () {
      final logger = MemoryLogger();
      final http = ProviderHttp();

      final movieJavan = MovieJavanProvider(
        http: http,
        logger: logger,
        domain: () => Uri.parse('https://mj.custom.example'),
      );
      expect(
        movieJavan.routeChecks().map((c) => c.target).toSet(),
        {'mj.custom.example'},
      );

      final thirtyNama = ThirtyNamaProvider(
        http: http,
        logger: logger,
        domain: () => Uri.parse('https://action.custom.example'),
      );
      expect(
        thirtyNama.routeChecks().map((c) => c.target).toSet(),
        {'stg-ciera.webpanel.systems', 'action.custom.example'},
      );

      final digiMoviez = DigiMoviezProvider(
        http: http,
        logger: logger,
        domain: () => Uri.parse('https://dm.custom.example'),
      );
      expect(
        digiMoviez.routeChecks().map((c) => c.target).toSet(),
        {'dm.custom.example'},
      );

      final film2Media = Film2MediaProvider(
        account: Film2MediaAccount(
          http: http,
          domain: () => Uri.parse('https://f2m.custom.example'),
        ),
        logger: logger,
      );
      expect(
        film2Media.routeChecks().map((c) => c.target).toSet(),
        {'f2m.custom.example'},
      );

      final valaMovie = ValaMovieProvider(
        account: ValaMovieAccount(
          http: http,
          domain: () => Uri.parse('https://vala.custom.example'),
        ),
        logger: logger,
      );
      expect(
        valaMovie.routeChecks().map((c) => c.target).toSet(),
        {'vala.custom.example'},
      );

      final zarFilm = ZarFilmProvider(
        account: ZarFilmAccount(
          http: http,
          domain: () => Uri.parse('https://zar.custom.example'),
        ),
        logger: logger,
      );
      expect(
        zarFilm.routeChecks().map((c) => c.target).toSet(),
        {'zar.custom.example'},
      );
    },
  );

  test(
    'subtitle accounts only include logged-in services in routeChecks and activeRouteTargetsSync',
    () async {
      final dir = await Directory.systemTemp.createTemp('sub-routes-test-');
      addTearDown(() => dir.delete(recursive: true));
      final logger = MemoryLogger();
      final accounts = SubtitleAccounts(
        http: ProviderHttp(),
        logger: logger,
        dir: dir,
        consumerKey: 'app-consumer-key',
      );

      expect(accounts.activeRouteTargetsSync(), isEmpty);
      expect(await accounts.routeChecks(), isEmpty);

      await File('${dir.path}/.subdl-session.json').writeAsString(
        '{"token":"secret-subdl"}',
      );
      expect(accounts.activeRouteTargetsSync(), {
        SubtitleAccounts.subdl: {'api.subdl.com'},
      });
      expect(
        (await accounts.routeChecks()).map((c) => c.target).toSet(),
        {'api.subdl.com'},
      );

      await File('${dir.path}/.opensubtitles-session.json').writeAsString(
        '{"token":"jwt-os"}',
      );
      expect(accounts.activeRouteTargetsSync(), {
        SubtitleAccounts.openSubtitles: {'api.opensubtitles.com'},
        SubtitleAccounts.subdl: {'api.subdl.com'},
      });
      expect(
        (await accounts.routeChecks()).map((c) => c.target).toSet(),
        {'api.opensubtitles.com', 'api.subdl.com'},
      );

      await accounts.signOut(SubtitleAccounts.subdl);
      expect(accounts.activeRouteTargetsSync(), {
        SubtitleAccounts.openSubtitles: {'api.opensubtitles.com'},
      });
    },
  );

  test('proxy routes are defined only for allowlisted proxy hosts', () {
    for (final host in [
      'interface.30nama.com',
      'stg-ciera.webpanel.systems',
      'digimoviez.com',
      'server-hi-speed-iran.info',
      'hostinnegar.com',
      'windowsdiba.info',
    ]) {
      expect(usesBackupProxy(host), isTrue, reason: host);
      expect(
        defaultRoutesForTarget(host),
        const ['direct', 'proxy', 'directProxy'],
        reason: host,
      );
    }
    for (final host in [
      'www.honaryab.top',
      'sabznama.top',
      'zarfilm.com',
      'cdntmp.dnstmp10.q5eapp.ir',
      'api.opensubtitles.com',
      'api.subdl.com',
      'api.subsource.net',
    ]) {
      expect(usesBackupProxy(host), isFalse, reason: host);
      expect(defaultRoutesForTarget(host), const ['direct'], reason: host);
    }

    final table = RouteTable()
      ..define('www.honaryab.top', const ['direct', 'proxy', 'directProxy'])
      ..define('interface.30nama.com', const ['direct', 'proxy', 'directProxy']);
    final targets = networkRoutes(
      table,
      const {
        'film2media': {'www.honaryab.top'},
        'thirtynama': {'interface.30nama.com'},
      },
      const {'film2media': 'Film2Media', 'thirtynama': '30nama'},
      includeOtherTargets: false,
      allowRoute: (target, route) =>
          target == metaTarget ||
          target == imgTarget ||
          route == 'direct' ||
          usesBackupProxy(target),
    );
    final byId = {for (final t in targets) t.id: t};
    expect(byId['www.honaryab.top']!.rows.map((r) => r.label), ['direct']);
    expect(
      byId['interface.30nama.com']!.rows.map((r) => r.label),
      ['direct', 'proxy', 'directProxy'],
    );
  });
}
