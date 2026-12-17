import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/widgets.dart' show Size;
import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/catalog.dart';
import 'package:genotv_test/journey/element_driver.dart';
import 'package:genotv_test/journey/journey_core.dart';
import 'package:genotv_test/journey/journey_report.dart';
import 'package:genotv_test/journey/journey_runner.dart';
import 'package:genotv_test/journey/self_test_overlay.dart';
import 'package:genotv_test/journey/state_snapshot.dart';
import 'package:genotv_test/journey/steps_a_launch.dart';
import 'package:genotv_test/journey/steps_e_detail.dart';
import 'package:genotv_test/journey/steps_f_play.dart';
import 'package:genotv_test/journey/steps_i_settings.dart';
import 'package:genotv_test/journey/steps_k_device.dart';
import 'package:video_player/playback_session.dart' show PlaybackSessionSnapshot;

class _Driver extends Fake implements JourneyDriver {
  _Driver({
    this.kindValue = 'desktop',
    this.playerValue,
    this.playbackFailureValue,
    this.errorBannerMessageValue,
  });

  final String kindValue;
  final PlaybackController? playerValue;
  AppFailure? playbackFailureValue;
  String? errorBannerMessageValue;
  final Set<String> presentKeys = <String>{};
  final Map<String, List<String>> keyTexts = <String, List<String>>{};
  final List<String> allTexts = <String>[];
  final List<String> actions = <String>[];
  final Map<String, bool> toggles = <String, bool>{};
  int backCalls = 0;
  int scrollCalls = 0;
  int moveCalls = 0;
  void Function(Target target)? onActivate;
  void Function(Dir dir)? onScroll;

  @override
  String get kind => kindValue;
  @override
  double get timeFactor => 1;
  @override
  PlaybackController? get player => playerValue;
  @override
  AppFailure? get playbackFailure => playbackFailureValue;
  @override
  String? get errorBannerMessage => errorBannerMessageValue;
  @override
  Size get viewport => const Size(1280, 720);
  @override
  Future<void> pause(Duration d) async {}
  @override
  bool exists(Target target) =>
      target.kind == 'key' && presentKeys.contains(target.value);
  @override
  List<String> keysWithPrefix(String prefix) =>
      presentKeys.where((key) => key.startsWith(prefix)).toList();
  @override
  List<String> textsWithin(Target target) =>
      keyTexts[target.value] ?? const <String>[];
  @override
  List<String> visibleTexts() => allTexts;
  @override
  bool hasFocus() => true;
  @override
  bool focusWithin(Target target) => true;
  @override
  String focusInfo() => 'focus=test';
  @override
  bool isToggle(String key) => toggles.containsKey(key);
  @override
  bool toggleValue(String key) => toggles[key] ?? false;
  @override
  Future<bool> ensureVisible(Target target, {Target? within}) async {
    actions.add('ensureVisible:${target.value}');
    return exists(target);
  }

  @override
  Future<void> activate(Target target) async {
    actions.add('activate:${target.value}');
    if (target.kind == 'key' && toggles.containsKey(target.value)) {
      toggles[target.value] = !toggles[target.value]!;
    }
    onActivate?.call(target);
  }

  @override
  Future<void> back() async {
    backCalls++;
    actions.add('back');
  }

  @override
  Future<void> move(Dir dir, {int times = 1, Duration gap = Duration.zero}) async {
    moveCalls += times;
    actions.add('move:${dir.name}x$times');
  }

  @override
  Future<void> scroll(Dir dir, {int ticks = 5, Target? over}) async {
    scrollCalls++;
    actions.add('scroll:${dir.name}');
    onScroll?.call(dir);
  }
}

class _FakePlaybackController extends Fake implements PlaybackController {
  _FakePlaybackController(this.current);
  PlaybackState current;
  @override
  PlaybackState get currentState => current;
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

  test('P19: isTv auto-selects TvDriver when GENOTV_DRIVER is unset/empty; K3 skips on TV and A4/A5 run', () async {
    expect(resolveDriverKind(isTv: true, driverDefine: '', isMobileOs: true), 'tv');
    expect(resolveDriverKind(isTv: true, driverDefine: '   ', isMobileOs: false), 'tv');
    expect(resolveDriverKind(isTv: false, driverDefine: '', isMobileOs: true), 'phone');
    expect(resolveDriverKind(isTv: false, driverDefine: '', isMobileOs: false), 'desktop');
    expect(resolveDriverKind(isTv: true, driverDefine: 'phone', isMobileOs: true), 'phone');

    final androidTv = createJourneyDriver(
      isTv: true,
      log: (_) {},
      driverDefine: '',
      platformName: 'android',
      isMobileOs: true,
    );
    expect(androidTv, isA<TvDriver>());
    expect(androidTv.kind, 'tv');
    expect(androidTv.name, 'android-tv');

    final appleTv = createJourneyDriver(
      isTv: true,
      log: (_) {},
      driverDefine: '',
      platformName: 'ios',
      isMobileOs: true,
    );
    expect(appleTv, isA<TvDriver>());
    expect(appleTv.kind, 'tv');
    expect(appleTv.name, 'ios-tv');

    // A4 runs cleanly on TV driver (not skipped as phone-only).
    final tvDriver = _Driver(kindValue: 'tv')
      ..presentKeys.addAll(['home-screen', 'menu-item-home', 'row-0-item-0']);
    final tvCtx = JourneyContext(
      driver: tvDriver,
      isTv: true,
      settingsStore: MemorySettingsStore(),
      frames: FrameRecorder(),
      watch: FrameWatch(nextFrame: () async {}),
    );
    final a4 = stepsA().firstWhere((s) => s.id == 'A4');
    final a5 = stepsA().firstWhere((s) => s.id == 'A5');
    final k3 = stepsK().firstWhere((s) => s.id == 'K3');

    final results = await runSteps(tvCtx, [a4, a5, k3]);
    expect(results[0].verdict, Verdict.pass);
    expect(results[1].verdict, Verdict.pass);
    expect(results[2].verdict, Verdict.notRun);
    expect(results[2].detail, contains('TV'));

    // Even if a phone driver were constructed with app.isTv == true, K3 still gates on !app.isTv.
    final mismatchedCtx = JourneyContext(
      driver: _Driver(kindValue: 'phone'),
      isTv: true,
      settingsStore: MemorySettingsStore(),
      frames: FrameRecorder(),
      watch: FrameWatch(nextFrame: () async {}),
    );
    final k3Res = await runSteps(mismatchedCtx, [k3]);
    expect(k3Res.single.verdict, Verdict.notRun);
    expect(k3Res.single.detail, contains('TV'));
  });

  test('P20: waitFirstFrame fails fast (< 2s) on immediate session, player, or UI failure', () async {
    const transportErr = TransportFailure.memoryInsufficient(
      cause: 'Torrent playback requires at least 53 MiB',
    );
    final sessionCtx = JourneyContext(
      driver: _Driver(),
      frames: FrameRecorder(),
    );
    final failingSnapshot = PlaybackSessionSnapshot(
      playback: PlaybackState.initial(),
      source: null,
      failure: transportErr,
    );
    final sw1 = Stopwatch()..start();
    await expectLater(
      waitFirstFrame(
        sessionCtx,
        timeout: 240,
        readSessionSnapshot: () => failingSnapshot,
      ),
      throwsA(
        isA<StepFail>().having(
          (e) => e.message,
          'message',
          allOf(contains('transport.memory.insufficient'), contains('53 MiB')),
        ),
      ),
    );
    expect(sw1.elapsedMilliseconds, lessThan(2000));

    // PlayerController failure fails fast.
    const playerFailure = PlaybackFailure.decodeFailed(cause: 'hw init failed');
    final playerCtx = JourneyContext(
      driver: _Driver(
        playerValue: _FakePlaybackController(
          PlaybackState.initial().copyWith(failure: playerFailure),
        ),
      ),
      frames: FrameRecorder(),
    );
    final sw2 = Stopwatch()..start();
    await expectLater(
      waitFirstFrame(playerCtx, timeout: 240),
      throwsA(
        isA<StepFail>().having(
          (e) => e.message,
          'message',
          contains(playerFailure.code),
        ),
      ),
    );
    expect(sw2.elapsedMilliseconds, lessThan(2000));

    // ErrorView / StreamOpeningScreen failure (error-icon without stream-opening-title) fails fast.
    final uiDriver = _Driver()
      ..presentKeys.addAll(['error-icon', 'error-code-detail'])
      ..keyTexts['error-code-detail'] = ['transport.http.unreachable']
      ..allTexts.addAll(['Unable to play', 'The HTTP source is unreachable']);
    final uiCtx = JourneyContext(driver: uiDriver, frames: FrameRecorder());
    final sw3 = Stopwatch()..start();
    await expectLater(
      waitFirstFrame(uiCtx, timeout: 240),
      throwsA(
        isA<StepFail>().having(
          (e) => e.message,
          'message',
          contains('transport.http.unreachable'),
        ),
      ),
    );
    expect(sw3.elapsedMilliseconds, lessThan(2000));

    // PartialStateBanner / error banner fails fast.
    final bannerCtx = JourneyContext(
      driver: _Driver(errorBannerMessageValue: 'Not enough memory available'),
      frames: FrameRecorder(),
    );
    final sw4 = Stopwatch()..start();
    await expectLater(
      waitFirstFrame(bannerCtx, timeout: 240),
      throwsA(
        isA<StepFail>().having(
          (e) => e.message,
          'message',
          contains('Not enough memory available'),
        ),
      ),
    );
    expect(sw4.elapsedMilliseconds, lessThan(2000));

    // Driver-observed live playbackFailure (StreamOpeningScreen / ErrorView) fails fast.
    final liveFailureCtx = JourneyContext(
      driver: _Driver(playbackFailureValue: transportErr),
      frames: FrameRecorder(),
    );
    final sw5 = Stopwatch()..start();
    await expectLater(
      waitFirstFrame(liveFailureCtx, timeout: 240),
      throwsA(
        isA<StepFail>().having(
          (e) => e.message,
          'message',
          contains('transport.memory.insufficient'),
        ),
      ),
    );
    expect(sw5.elapsedMilliseconds, lessThan(2000));
  });

  test('P13: exerciseSettingsSection does not call back() when picker does not open on detail-subtitles', () async {
    final driver = _Driver(kindValue: 'tv')
      ..presentKeys.addAll([
        'detail-subtitles',
        'setting-subtitles.font',
        'setting-subtitles.assStyling',
      ])
      ..toggles['setting-subtitles.assStyling'] = false;
    final ctx = JourneyContext(
      driver: driver,
      isTv: true,
      settingsStore: MemorySettingsStore(),
      frames: FrameRecorder(),
    );
    await expectLater(
      exerciseSettingsSection(ctx, 'subtitles'),
      throwsA(
        isA<StepFail>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('subtitles.font opened no picker'),
            isNot(contains('disappeared from subtitles')),
          ),
        ),
      ),
    );
    expect(driver.backCalls, 0);
    // Sibling toggle row was still exercised cleanly.
    expect(
      driver.actions.where((a) => a == 'activate:setting-subtitles.assStyling').length,
      2,
    );
  });

  test('P17: waitForCastMember waits for detail-section-cast and valid cast-member-<id>', () async {
    final driver = _Driver(kindValue: 'tv');
    driver.onScroll = (_) {
      driver.presentKeys.addAll(['detail-section-cast', 'cast-member-19272']);
    };
    final ctx = JourneyContext(driver: driver, frames: FrameRecorder());
    // Initially absent -> triggers scroll once -> renders cast -> ensures visible.
    final sw = Stopwatch()..start();
    final key = await waitForCastMember(ctx, timeout: 5);
    expect(key, 'cast-member-19272');
    expect(driver.scrollCalls, greaterThanOrEqualTo(1));
    expect(driver.actions, contains('ensureVisible:cast-member-19272'));
    expect(sw.elapsedMilliseconds, lessThan(5000));
  });
}
