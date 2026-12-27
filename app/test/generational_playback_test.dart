import 'dart:io';

import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:playback/playback.dart';
import 'package:transport/transport.dart';
// ignore: implementation_imports
import 'package:transport/src/cache/http_playback_budget.dart';
// ignore: implementation_imports
import 'package:transport/src/server/hls_proxy.dart';
import 'package:video_player/audio_device_keep_alive.dart';
import 'package:video_player/engine_cache_lease.dart';
import 'package:video_player/playback_session.dart';

const _mib = 1024 * 1024;
const _gib = 1024 * _mib;

class _FakeEngineOwner implements EngineCacheOwner {
  _FakeEngineOwner(this._create);
  final EngineCacheOwner Function() _create;
  EngineCacheOwner? _inner;

  @override
  int reserve({required bool transport, required int requested}) =>
      (_inner ??= _create()).reserve(transport: transport, requested: requested);

  void releaseForIdle() {
    final inner = _inner;
    _inner = null;
    inner?.close();
  }

  @override
  void close() {
    final inner = _inner;
    _inner = null;
    inner?.close();
  }
}

class _LoadedController extends FakePlaybackController {
  _LoadedController({required this.owner}) {
    setDuration(const Duration(minutes: 2));
  }

  final _FakeEngineOwner owner;
  int stopCalls = 0;
  bool disposed = false;

  @override
  Future<void> open(
    Uri uri, {
    Map<String, String> headers = const {},
    Duration? startAt,
    Map<String, String> engineOptions = const {},
  }) async {
    owner.reserve(transport: true, requested: 64 * _mib);
    await super.open(
      uri,
      headers: headers,
      startAt: startAt,
      engineOptions: engineOptions,
    );
    setDuration(const Duration(minutes: 2));
  }

  @override
  Future<void> pause() async {}

  @override
  Future<void> dispose() async {
    disposed = true;
    owner.close();
    await super.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    HttpOverrides.global = null;
  });

  tearDown(PlaybackSession.debugForgetClosing);

  test(
    'handing an engine to AudioDeviceKeepAlive stops media and releases 100% of cache leases immediately',
    () async {
      final ledger = PlaybackLedger();
      final settings = SettingsValues(MemorySettingsStore());
      await settings.write(settingById('audio.deviceKeepAlive'), true);
      final owners = <PlaybackController, _FakeEngineOwner>{};
      final events = <String>[];

      final pool = AudioDeviceKeepAlive(
        settings: settings,
        hdrPolicy: () => HdrPolicy.auto,
        logger: MemoryLogger(),
        ledger: ledger,
        create: (_) {
          final owner = _FakeEngineOwner(
            () => EngineCacheLease(
              ledger,
              totalRam: 4 * _gib,
              rss: () => 256 * _mib,
            ),
          );
          final controller = _LoadedController(owner: owner);
          owners[controller] = owner;
          return controller;
        },
        stopMedia: (controller) async {
          events.add('stop');
          (controller as _LoadedController).stopCalls++;
        },
        releaseIdleLease: (controller) {
          events.add('releaseLease');
          owners[controller]?.releaseForIdle();
        },
        onControllerDisposed: owners.remove,
      );
      addTearDown(() async {
        await pool.dispose();
        settings.dispose();
      });

      final controller = pool.acquire() as _LoadedController;
      await controller.open(Uri.parse('http://127.0.0.1:12345/stream.m3u8'));
      expect(ledger.promisedRam, 16 * _mib);

      await pool.release(controller);
      expect(pool.hasRetainedEngine, isTrue);
      expect(controller.disposed, isFalse);
      expect(controller.stopCalls, 1);
      expect(events, ['stop', 'releaseLease']);
      // Hard invariant: 0 bytes promised while idle in keep-alive.
      expect(ledger.promisedRam, 0);

      // Re-acquiring allocates a fresh inner lease cleanly on next open.
      final reused = pool.acquire() as _LoadedController;
      expect(identical(reused, controller), isTrue);
      await reused.open(Uri.parse('http://127.0.0.1:12345/next.mp4'));
      expect(ledger.promisedRam, 16 * _mib);
      await pool.release(reused);
      expect(ledger.promisedRam, 0);
    },
  );

  test(
    'rapid HLS -> HTTP -> HLS PlaybackSession switches within 1s never hit transport.memory.insufficient',
    () async {
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      final payload = List<int>.filled(128 * 1024, 7);
      origin.listen((req) async {
        if (req.uri.path == '/master.m3u8') {
          req.response
            ..statusCode = HttpStatus.ok
            ..write('#EXTM3U\n#EXTINF:1,\nseg.ts\n#EXT-X-ENDLIST\n');
          await req.response.close();
          return;
        }
        final range = req.headers.value(HttpHeaders.rangeHeader);
        if (range != null) {
          final match = RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(range)!;
          final start = int.parse(match.group(1)!);
          final end = match.group(2)!.isEmpty
              ? payload.length - 1
              : int.parse(match.group(2)!).clamp(start, payload.length - 1);
          req.response
            ..statusCode = HttpStatus.partialContent
            ..headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${payload.length}',
            )
            ..contentLength = end - start + 1
            ..add(payload.sublist(start, end + 1));
          await req.response.close();
          return;
        }
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.set(HttpHeaders.acceptRangesHeader, 'bytes')
          ..contentLength = payload.length
          ..add(payload);
        await req.response.close();
      });

      final cacheDir = await Directory.systemTemp.createTemp('gen-session-');
      addTearDown(() async {
        if (await cacheDir.exists()) await cacheDir.delete(recursive: true);
      });
      final ledger = PlaybackLedger();
      final settings = SettingsValues(MemorySettingsStore());
      await settings.write(settingById('audio.deviceKeepAlive'), true);
      final streamSource = StreamSourceImpl(
        logger: MemoryLogger(),
        cacheDir: cacheDir,
        playbackGrants: ledger,
        residentBytes: () => 256 * _mib,
        measureDiskSpeed: false,
      );
      final owners = <PlaybackController, _FakeEngineOwner>{};
      final pool = AudioDeviceKeepAlive(
        settings: settings,
        hdrPolicy: () => HdrPolicy.auto,
        logger: MemoryLogger(),
        ledger: ledger,
        create: (_) {
          final owner = _FakeEngineOwner(
            () => EngineCacheLease(
              ledger,
              totalRam: 4 * _gib,
              rss: () => 256 * _mib,
            ),
          );
          final controller = _LoadedController(owner: owner);
          owners[controller] = owner;
          return controller;
        },
        stopMedia: (controller) async {
          (controller as _LoadedController).stopCalls++;
        },
        releaseIdleLease: (controller) =>
            owners[controller]?.releaseForIdle(),
        onControllerDisposed: owners.remove,
      );
      addTearDown(() async {
        await pool.dispose();
        await streamSource.dispose();
        settings.dispose();
      });

      final hlsSource = SourceSpec(
        kind: SourceKind.hlsUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/master.m3u8'),
      );
      final httpSource = SourceSpec(
        kind: SourceKind.httpUrl,
        uri: Uri.parse('http://127.0.0.1:${origin.port}/video.mp4'),
      );
      final appSettings = AppSettings(MemorySettingsStore());
      await appSettings.values.write(settingById('playback.cachePreset'), 'Low latency');

      final watch = Stopwatch()..start();
      var previousGen = 0;
      for (final spec in [hlsSource, httpSource, hlsSource]) {
        final session = PlaybackSession(
          media: const MediaItem(
            id: 'test-item',
            title: 'Test',
            kind: MediaKind.movie,
          ),
          streamSource: streamSource,
          source: spec,
          controllerFactory: pool.acquire,
          releaseController: pool.release,
          reclaimIdleEngine: pool.discardIdle,
          isReusedController: pool.isReused,
          playbackLedger: ledger,
          settings: appSettings,
          warmUpController: (_) async {},
          captureTransportWatermark: () => (
            hlsGeneration: HlsProxy.currentMaxGeneration,
            httpGeneration: HttpPlaybackBudget.currentGeneration(ledger),
          ),
          revokeTransportGeneration: ({
            required int hlsGeneration,
            required int httpGeneration,
          }) {
            if (httpGeneration > 0) {
              HttpPlaybackBudget.revokeThrough(ledger, httpGeneration);
            }
            if (hlsGeneration > 0) {
              HlsProxy.revokeAllThrough(hlsGeneration);
            }
          },
        );
        await session.start();
        expect(session.transportGeneration, greaterThan(previousGen));
        previousGen = session.transportGeneration;
        expect(ledger.promisedRam, greaterThan(0));
        await session.dispose();
        expect(ledger.promisedRam, 0);
      }
      watch.stop();
      expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
      appSettings.values.dispose();
    },
  );
}
