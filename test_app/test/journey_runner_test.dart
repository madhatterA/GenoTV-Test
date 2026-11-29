import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/journey_core.dart';
import 'package:genotv_test/journey/catalog.dart';
import 'package:genotv_test/journey/journey_report.dart';
import 'package:genotv_test/journey/journey_runner.dart';
import 'package:genotv_test/journey/state_snapshot.dart';

class _Driver extends Fake implements JourneyDriver {
  @override
  String get kind => 'desktop';
  @override
  double get timeFactor => 1;
}

class _Favourites extends Fake implements FavouritesRepository {
  final ids = <String>{};
  @override
  Future<List<String>> all() async => ids.toList();
  @override
  Future<void> setFavourite(String mediaId, bool value) async =>
      value ? ids.add(mediaId) : ids.remove(mediaId);
}

JourneyStep _step(
  String id,
  Future<String?> Function(JourneyContext) run, {
  List<String> needs = const [],
}) => JourneyStep(
  id: id,
  section: 'G', // a failed G step does not navigate Home
  title: id,
  action: 'a',
  expectation: 'e',
  run: run,
  needs: needs,
);

JourneyContext _context(FrameWatch watch) =>
    JourneyContext(driver: _Driver(), frames: FrameRecorder(), watch: watch);

void main() {
  test(
    'only routed artwork timeouts are treated as handled Flutter errors',
    () {
      final artworkStack = StackTrace.fromString(
        '#0 RoutedNetworkImage.fetchTmdb (package:ui/routed_network_image.dart:99)',
      );
      expect(
        isHandledArtworkTimeout(
          TimeoutException('request timed out'),
          artworkStack,
        ),
        isTrue,
      );
      expect(
        isHandledArtworkTimeout(StateError('unexpected'), artworkStack),
        isFalse,
      );
      expect(
        isHandledArtworkTimeout(
          TimeoutException('request timed out'),
          StackTrace.fromString('#0 unrelated request'),
        ),
        isFalse,
      );
    },
  );

  test('device journey excludes provider-account checks and keeps torrent coverage', () {
    final steps = stepsFor('all');
    final ids = steps.map((step) => step.id).toSet();
    expect(ids, isNot(contains('F2')));
    expect(ids, isNot(contains('F2b')));
    expect(ids, isNot(contains('I3')));
    expect(ids, contains('F6'));
    expect(ids, contains('F6d'));
    expect(ids, contains('I3b'));
  });

  test('a step whose prerequisite failed is NOT RUN, blocked', () async {
    final watch = FrameWatch(nextFrame: () async {});
    var ran = false;
    final results = await runSteps(_context(watch), [
      _step('G0-web', (_) async => throw StepFail('no video')),
      _step('G1-web', (_) async {
        ran = true;
        return 'ran';
      }, needs: ['G0-web']),
    ]);
    expect(results[0].verdict, Verdict.fail);
    expect(results[1].verdict, Verdict.notRun);
    expect(results[1].detail, 'blocked: G0-web fail');
    expect(ran, isFalse);
  });

  test(
    'a failure while no frame was drawn is NOT RUN, window not drawing',
    () async {
      var now = Duration.zero;
      final watch = FrameWatch(
        clock: () => now,
        frameScheduled: () => true,
        nextFrame: () async {},
        lifecycleState: () => 'hidden',
      );
      final results = await runSteps(_context(watch), [
        _step('G1', (_) async {
          now += const Duration(seconds: 3);
          watch.check();
          throw StepFail('timeout waiting for the player');
        }),
        _step('G2', (_) async {
          watch.markFrame();
          throw StepFail('real failure');
        }),
      ]);
      expect(results[0].verdict, Verdict.notRun);
      expect(results[0].detail, startsWith('window not drawing'));
      expect(results[0].detail, contains('lifecycle=hidden'));
      expect(results[1].verdict, Verdict.fail);
    },
  );

  test(
    'a hidden window that schedules no frames counts as not drawing (TEST-09)',
    () async {
      var now = Duration.zero;
      final watch = FrameWatch(
        clock: () => now,
        frameScheduled: () => false,
        nextFrame: () async {},
        lifecycleState: () => 'hidden',
      );
      final results = await runSteps(_context(watch), [
        _step('A3b', (_) async {
          now += const Duration(seconds: 30);
          watch.check();
          throw StepFail('hero not back on screen');
        }),
      ]);
      expect(results.single.verdict, Verdict.notRun);
      expect(results.single.detail, contains('lifecycle=hidden'));
    },
  );

  test('StateSnapshot.restore puts back settings and likes', () async {
    final dir = await Directory.systemTemp.createTemp('snapshot-');
    addTearDown(() => dir.delete(recursive: true));
    final store = MemorySettingsStore();
    final favourites = _Favourites()
      ..ids.addAll(['tmdb:movie:1', 'tmdb:movie:2']);
    final changed = settingDefs.first.id;
    final removed = settingDefs[1].id;
    await store.write(changed, 'before');
    await store.write(removed, 'kept');
    final snapshot = StateSnapshot(
      store,
      favourites,
      File('${dir.path}/s.json'),
    );

    await snapshot.take();
    await store.write(changed, 'during');
    await store.delete(removed);
    await store.write(settingDefs[2].id, 'added');
    favourites.ids
      ..remove('tmdb:movie:1')
      ..add('tmdb:movie:3');
    await snapshot.restore();

    expect(store.read(changed), 'before');
    expect(store.read(removed), 'kept');
    expect(store.read(settingDefs[2].id), isNull);
    expect(favourites.ids, {'tmdb:movie:1', 'tmdb:movie:2'});
    expect(File('${dir.path}/s.json').existsSync(), isFalse);
  });
}
