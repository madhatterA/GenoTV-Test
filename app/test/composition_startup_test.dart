import 'dart:async';
import 'dart:io';

import 'package:cast/dart_cast.dart'
    show CastDevice, CastProtocol, CastService, DeviceDiscoveryProvider;
import 'package:core/core.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/composition.dart';
import 'package:video_player/route_checker.dart';

class _NoOpDiscoveryProvider implements DeviceDiscoveryProvider {
  @override
  CastProtocol get protocol => CastProtocol.chromecast;

  @override
  Stream<List<CastDevice>> startDiscovery({
    Duration timeout = const Duration(seconds: 10),
  }) => const Stream<List<CastDevice>>.empty();

  @override
  void stopDiscovery() {}

  @override
  void dispose() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('create() completes with a 2,000-file picture folder without listing it', () async {
    final root = Directory.systemTemp.createTempSync('startup_pictures_');
    addTearDown(() => root.deleteSync(recursive: true));
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (call) async => root.path);
    addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), null));
    messenger.setMockMethodCallHandler(
      const MethodChannel('platform_services'),
      (call) async => call.method.startsWith('display.')
          ? {
              'supported': true,
              'choices': {'': 'Default'},
              'selected': '',
            }
          : null,
    );

    // The folder the app will use, filled before it starts: 2,000 small pictures and two sparse 120 MB files,
    // which together pass the 200 MB limit. A trim at start-up (the old behaviour) would delete the oldest.
    final cache = await AppPaths(logger: MemoryLogger()).cache;
    final folder = Directory('${cache.path}/artwork')..createSync(recursive: true);
    for (var i = 0; i < 2000; i++) {
      File('${folder.path}/small$i').writeAsBytesSync([1, 2, 3]);
    }
    for (final name in ['big-old', 'big-new']) {
      final f = File('${folder.path}/$name')..createSync();
      final raf = f.openSync(mode: FileMode.write)..truncateSync(120 * 1024 * 1024);
      raf.closeSync();
    }
    File('${folder.path}/big-old').setLastModifiedSync(DateTime(2020));

    final composition = await AppComposition.create();
    addTearDown(composition.dispose);

    expect(folder.listSync(), hasLength(2002), reason: 'nothing was trimmed before the first frame');
    // No route check ran in create(): every route is still untested and routes.json was not written.
    final table = composition.routeChecker.table;
    expect(table.targets, containsAll(['meta', 'img']));
    for (final target in table.targets) {
      for (final route in table.routesFor(target)) {
        expect(table.stateOf(target, route).result, RouteResult.untested);
      }
    }
    final support = await AppPaths(logger: MemoryLogger()).support;
    expect(File('${support.path}/routes.json').existsSync(), isFalse);
  });

  testWidgets(
    'S34/S36: CastBridge, transport warm-up, probeSites, and TLS warmConnections fire 0 times before first frame and start cleanly after',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('startup_defer_');
      addTearDown(() => root.deleteSync(recursive: true));
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => root.path,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        ),
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('platform_services/events'),
        (call) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          const MethodChannel('platform_services/events'),
          null,
        ),
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('platform_services'),
        (call) async => call.method.startsWith('display.')
            ? {
                'supported': true,
                'choices': {'': 'Default'},
                'selected': '',
              }
            : null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          const MethodChannel('platform_services'),
          null,
        ),
      );

      var castStarts = 0;
      var transportWarms = 0;
      var probeSitesCalls = 0;
      final warmedEndpoints = <Uri>[];

      await tester.runAsync(() async {
        final composition = await AppComposition.create(
          castServiceFactory: () {
            castStarts++;
            return CastService(
              discoveryProviders: [_NoOpDiscoveryProvider()],
              sessionFactory: (_) => throw UnimplementedError(),
            );
          },
          onWarmTransport: () => transportWarms++,
          onProbeSites: () async => probeSitesCalls++,
          onWarmConnections: (endpoints) async =>
              warmedEndpoints.addAll(endpoints),
        );
        addTearDown(composition.dispose);

        // Before first frame: strictly 0 calls to every deferred service.
        expect(castStarts, 0);
        expect(transportWarms, 0);
        expect(probeSitesCalls, 0);
        expect(warmedEndpoints, isEmpty);

        // Register post-frame startup work, still 0 calls until first frame fires.
        composition.startAfterFirstFrame();
        expect(castStarts, 0);
        expect(transportWarms, 0);
        expect(probeSitesCalls, 0);
        expect(warmedEndpoints, isEmpty);

        // Paint the first frame so addPostFrameCallback fires.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        await composition.idleReadyForTesting;

        expect(transportWarms, 1);
        expect(castStarts, 1);
        expect(
          warmedEndpoints.map((u) => u.host),
          containsAll(<String>[
            'meta.genotv.net',
            'direct.genotv.net',
            'img.genotv.net',
            'proxy.genotv.net',
          ]),
        );
        // RouteChecker.start() schedules probes asynchronously; verify clean state.
        expect(composition.routeChecker.table.targets, contains('meta'));
      });
    },
  );

  test('RouteChecker defers resume and periodic checks while playback is active', () async {
    final dir = await Directory.systemTemp.createTemp('route_checker_pause_');
    addTearDown(() => dir.delete(recursive: true));
    var checksCalled = 0;
    var paused = true;
    final table = RouteTable();
    final checker = RouteChecker(
      table: table,
      file: File('${dir.path}/routes.json'),
      logger: const _NullLogger(),
      isPaused: () => paused,
      checks: () {
        checksCalled++;
        return const [];
      },
    );
    addTearDown(checker.dispose);

    checker.start();
    await Future<void>.delayed(Duration.zero);
    expect(checksCalled, 0);

    await checker.refreshOnResume(const Duration(minutes: 2));
    expect(checksCalled, 0);

    paused = false;
    await checker.refreshOnResume(const Duration(minutes: 2));
    expect(checksCalled, 1);
  });
}

class _NullLogger implements AppLogger {
  const _NullLogger();
  @override
  void debug(String message, {Object? data}) {}
  @override
  void info(String message, {Object? data}) {}
  @override
  void warn(String message, {Object? data, Object? error, StackTrace? stack}) {}
  @override
  void error(String message, {Object? data, Object? error, StackTrace? stack}) {}
  @override
  void failure(AppFailure failure) {}
  @override
  AppLogger scoped(String name) => this;
}
