import 'dart:ui' show Rect;

// Section F: play flow and providers (real network, real providers).

import 'package:contracts/contracts.dart' show PlaybackController, SourceState;
import 'package:core/core.dart' show settingById;
import 'package:video_player/playback_session.dart'
    show PlaybackSession, PlaybackSessionSnapshot;

import 'journey_core.dart';
import 'steps_b_sidebar.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'F', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

final _flow = [
  k('play-source-providers'),
  k('play-source-streams'),
  k('play-source-loading'),
  k('play-source-failed'),
  k('stream-row-0'),
];

bool isTorrentName(String n) => n == 'Torrents' || n == 'Playtorrio Direct';

/// Opens the first Home movie's play flow. Returns seconds to first flow view.
Future<double> openPlayFlow(JourneyContext c) async {
  await openOakStreet(c); // the owner's test title, never whatever Home shows first
  await c.waitFor(k('detail-play-action'), timeout: 10, record: false);
  final sw = Stopwatch()..start();
  await c.d.activate(k('detail-play-action'));
  await c.waitAny(_flow, timeout: 10, record: false);
  return sw.elapsedMilliseconds / 1000;
}

Future<void> showProviderList(JourneyContext c) async {
  await c.waitAny([k('play-source-providers'), k('stream-other-sources'), k('stream-row-0'), k('play-source-failed'), k('player-error-another')],
      timeout: 10, record: false);
  if (c.d.exists(k('play-source-providers'))) {
    // A single-pane sheet shows the list first and moves on to the remembered provider's streams ~0.2 s later.
    await c.pause(700);
    if (c.d.exists(k('play-source-providers'))) return;
    await c.waitAny([k('stream-other-sources'), k('stream-row-0'), k('play-source-failed'), k('player-error-another')],
        timeout: 10, record: false);
  }
  if (c.d.exists(k('player-error-another'))) {
    // Play went straight to the remembered stream and it failed: the error screen offers the list.
    await c.d.activate(k('player-error-another'));
    await c.waitFor(k('play-source-providers'), timeout: 8, record: false);
    return;
  }
  if (!c.d.exists(k('stream-other-sources'))) {
    final another = c.d.visibleTexts().where((x) => x.contains('another source')).toList();
    if (another.isNotEmpty) {
      await c.d.activate(Target.text(another.first)); // the failed-source panel's own way back
      await c.waitFor(k('play-source-providers'), timeout: 8, record: false);
      return;
    }
  }
  // On a phone or TV the "Other sources" row sits at the end of the (lazy) list.
  final scrolling = Stopwatch()..start(); // every wait ends within 30 s
  for (var i = 0; i < 40 && scrolling.elapsed.inSeconds < 25 && !c.d.exists(k('stream-other-sources')) && c.d.kind != 'desktop'; i++) {
    await c.d.scroll(Dir.down, ticks: 6);
    await c.pause(250);
  }
  if (c.d.exists(k('stream-other-sources'))) {
    await c.d.activate(k('stream-other-sources'));
  } else {
    await c.d.back();
  }
  final (seen, _) = await c.waitAny([k('play-source-providers'), k('detail-play-action')], timeout: 5, record: false);
  if (seen.value == 'detail-play-action') {
    // The flow closed (a long, still-loading list): open it again, it lists the providers.
    await c.d.activate(k('detail-play-action'));
    await c.waitAny(_flow, timeout: 10, record: false);
    await showProviderList(c);
  }
}

const oakTitle = 'The End of Oak Street';

/// Searches [oakTitle] and opens its detail page (owner's test title).
Future<void> openOakStreet(JourneyContext c) async {
  for (var attempt = 0; attempt < 2 && !c.d.exists(k('search-field')); attempt++) {
    await c.goHome();
    await c.pause(800);
    await openDestination(c, 'search');
    await c.pause(800);
  }
  if (!c.d.exists(k('search-field'))) {
    throw StepFail('search page did not open; menu keys ${c.d.keysWithPrefix('menu-')}, player ${c.d.exists(k('composed-player-screen'))}, texts ${c.d.visibleTexts().take(8)}');
  }
  await c.d.typeInto(k('search-field'), 'End of Oak Street');
  await c.waitAny([k('search-groups'), k('search-results')], timeout: 25, record: false);
  await c.pause(600);
  // Grouped results are rows; the flat list used on narrow/TV screens is a grid.
  final (first, _) = await c.waitAny([k('row-0-item-0'), k('grid-item-0')], timeout: 5, record: false);
  await c.d.activate(first);
  await c.waitAny([k('detail-page'), k('series-detail-page')], timeout: 10, record: false);
  await c.pause(400);
  c.check(c.hasText('Oak Street'), 'first search result is not $oakTitle');
  // The page's layout still moves for a moment after it opens (picture, score); a tap on the Play button's
  // old position hit a cast card (M5, 2026-11-15). Wait until the button stays put.
  Rect? before;
  for (var i = 0; i < 10; i++) {
    final now = c.d.rectOf(k('detail-play-action'));
    if (now != null && now == before) break;
    before = now;
    await c.pause(300);
  }
}

/// Scrolls the stream list until a row whose text satisfies [match] exists.
Future<String> findStreamRow(JourneyContext c, bool Function(String text) match) async {
  for (var round = 0; round < 14; round++) {
    for (final key in c.d.keysWithPrefix('stream-row-')) {
      if (!RegExp(r'^stream-row-\d+$').hasMatch(key)) continue;
      if (match(c.d.textsWithin(k(key)).join(' '))) return key;
    }
    await c.d.scroll(Dir.down, ticks: 4);
    await c.pause(250);
  }
  throw StepFail('no matching stream row');
}

/// Opens Oak Street, the [provider] and the row picked by [match]; returns
/// seconds from the click to the first frame (plus the row's text).
Future<(double, String)> playOak(JourneyContext c, String provider, bool Function(String) match,
    {double timeout = 60, bool disk5Gb = false}) async {
  if (disk5Gb) {
    // A whole file kept by an earlier run would make this a cache hit, not a stream.
    try {
      final freed = await c.app.streamSource.clearCache();
      c.app.logger.info('JOURNEY Oak Street disk 5 GB: cache cleared, freed ${(freed / 1048576).round()} MB');
    } on Object catch (e, st) {
      c.app.logger.warn('JOURNEY Oak Street disk 5 GB: cache clear failed', error: e, stack: st);
    }
  }
  final want = disk5Gb ? '5 GB' : 'Minimal';
  final cache = settingById('streaming.cacheSizeLimit');
  final values = c.app.settings.values;
  if (values.read<String>(cache) != want) await values.write(cache, want);
  c.app.logger.info('JOURNEY Oak Street disk: ${disk5Gb ? '5 GB' : '0'} (cache limit "$want")');
  final disk = ', disk ${disk5Gb ? '5 GB' : '0'}';
  // A provider origin that resets the connection or never answers is what a
  // user retries by hand: up to three tries, noted in the result.
  StepFail? last;
  // Emulators cannot reach torrent trackers (11-14 announce failures, no_metadata): one try there.
  final attempts = isTorrentName(provider) ? (c.d.kind == 'desktop' ? 2 : 1) : 3;
  for (var attempt = 1; attempt <= attempts; attempt++) {
    try {
      // Emulators are slower, and a cold torrent engine needs minutes for its first peers.
      final scale = c.d.timeFactor * (isTorrentName(provider) && c.d.kind != 'desktop' ? 2 : 1);
      final (secs, label) = await _playOakOnce(c, provider, match, timeout: timeout * scale);
      return (secs, attempt == 1 ? '$label$disk' : '$label$disk (attempt $attempt)');
    } on StepFail catch (e) {
      final retryable = e.message.contains('no first frame') ||
          e.message.contains('gave no streams') ||
          e.message.contains('no streams');
      if (!retryable || attempt == attempts) rethrow;
      last = e;
      c.metrics['play retry: $provider'] = 'attempt $attempt failed: ${e.message}';
      await c.goHome();
      await c.pause(8000);
    }
  }
  throw last!;
}

Future<(double, String)> _playOakOnce(JourneyContext c, String provider, bool Function(String) match,
    {double timeout = 60}) async {
  await openOakStreet(c);
  await c.waitFor(k('detail-play-action'), timeout: 10, record: false);
  await c.d.activate(k('detail-play-action'));
  await c.waitAny(_flow, timeout: 10, record: false);
  final o = await openProvider(c, provider, timeout: 40);
  if (o.streams == 0) throw StepFail('$provider gave no streams: ${o.error}');
  final key = await findStreamRow(c, match);
  final label = c.d.textsWithin(k(key)).join(' ');
  await c.d.activate(k(key));
  final secs = await waitFirstFrame(c, timeout: timeout);
  return (secs, label);
}

bool isYts1080(String s) => s.contains('1080') && s.toUpperCase().contains('YTS');

class ProviderOutcome {
  ProviderOutcome(this.name, this.streams, this.error, this.seconds, this.retried);
  final String name;
  final int streams;
  final String? error;
  final double seconds;
  final String? retried;
  @override
  String toString() => error == null
      ? '$name: $streams streams (${seconds.toStringAsFixed(1)}s)'
      : '$name: ERROR "$error" (${seconds.toStringAsFixed(1)}s)${retried == null ? '' : ' retry -> $retried'}';
}

/// Opens one provider from the provider list and waits for its streams or its
/// error (limit [timeout]).
Future<ProviderOutcome> openProvider(JourneyContext c, String name, {double timeout = 25}) async {
  await showProviderList(c);
  final sw = Stopwatch()..start();
  // Two-pane layouts also show the name in the stream rows ("1080p CCloud"): pick the provider's own row.
  final entry = c.playProviderNames.where((p) => p.name == name);
  // Two-pane layouts keep the previous provider's rows on screen right after the tap (TEST-08):
  // wait for them to change before reading the new list.
  final stale = c.d.textsWithin(k('stream-row-0')).join(' ');
  await c.d.activate(entry.isEmpty ? t(name) : k('provider-row-${entry.first.id}'));
  if (stale.isNotEmpty) {
    final wait = Stopwatch()..start();
    while (wait.elapsedMilliseconds < 5000 && c.d.textsWithin(k('stream-row-0')).join(' ') == stale) {
      await c.pause(100);
    }
  }
  final done = [k('stream-row-0'), k('play-source-failed'), k('source-retry'), k('stream-refresh')];
  try {
    await c.waitAny(done, timeout: timeout, record: false);
  } on StepFail {
    return ProviderOutcome(name, 0, 'no answer in ${timeout}s', sw.elapsedMilliseconds / 1000, null);
  }
  await c.pause(400);
  int streamRowCount() => c.d
      .keysWithPrefix('stream-row-')
      .where((e) => RegExp(r'^stream-row-\d+$').hasMatch(e))
      .length;
  var rows = streamRowCount();
  if (rows > 0) return ProviderOutcome(name, rows, null, sw.elapsedMilliseconds / 1000, null);
  if (!c.d.exists(k('play-source-failed')) && c.d.exists(k('stream-refresh'))) {
    await c.d.activate(k('stream-refresh'));
    await c.pause(200);
    try {
      await c.waitAny(done, timeout: timeout, record: false);
    } on StepFail {
      return ProviderOutcome(name, 0, 'no answer after refresh in ${timeout}s', sw.elapsedMilliseconds / 1000, null);
    }
    await c.pause(400);
    rows = streamRowCount();
    if (rows > 0) return ProviderOutcome(name, rows, null, sw.elapsedMilliseconds / 1000, null);
  }
  final secs = sw.elapsedMilliseconds / 1000;
  final names = {for (final p in c.playProviderNames) p.name};
  final panel = <String>[
    if (c.d.exists(k('play-source-failed')))
      ...c.d.textsWithin(k('play-source-failed'))
    else if (c.d.exists(k('play-source-streams')))
      ...c.d.textsWithin(k('play-source-streams'))
    else if (c.d.exists(k('play-source-pick-provider')))
      ...c.d.textsWithin(k('play-source-pick-provider'))
    else if (c.d.exists(k('play-source-loading')))
      ...c.d.textsWithin(k('play-source-loading')),
  ];
  final texts = panel.where((s) => s.length > 3 && !names.contains(s)).take(4).join(' / ');
  String? retried;
  if (c.d.exists(k('source-retry'))) {
    await c.d.activate(k('source-retry'));
    final r = Stopwatch()..start();
    try {
      await c.waitAny([k('stream-row-0'), k('play-source-failed')], timeout: 15, record: false);
      retried = c.d.exists(k('stream-row-0')) ? 'recovered' : 'failed again';
    } on StepFail {
      retried = 'no answer';
    }
    retried = '$retried after ${r.elapsedMilliseconds / 1000}s';
  }
  return ProviderOutcome(name, 0, texts.isEmpty ? 'empty list' : texts, secs, retried);
}

/// Waits for the first video frame (position moves) and returns the seconds.
///
/// Fails fast (< 2s) with the underlying error code/message as soon as
/// [session] or the player reports a failure or an error overlay/banner appears,
/// instead of waiting for [timeout] to expire.
Future<double> waitFirstFrame(
  JourneyContext c, {
  required double timeout,
  PlaybackSession? session,
  PlaybackSessionSnapshot? Function()? readSessionSnapshot,
}) async {
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < timeout * 1000) {
    final snap = readSessionSnapshot?.call() ?? session?.snapshot;
    if (snap != null) {
      if (snap.failure != null) {
        throw StepFail('session failure: ${snap.failure}');
      }
      if (snap.source?.state == SourceState.failed &&
          snap.source?.failure != null) {
        throw StepFail('source failure: ${snap.source!.failure}');
      }
    }
    final p = c.d.player;
    if (p != null) {
      final s = p.currentState;
      if (s.failure != null) throw StepFail('player failure: ${s.failure}');
      if (s.duration > Duration.zero &&
          s.position > const Duration(milliseconds: 300) &&
          !s.isBuffering) {
        final first = sw.elapsedMilliseconds / 1000;
        await _keepsPlaying(c, p);
        return first;
      }
    }
    final liveFailure = c.d.playbackFailure;
    if (liveFailure != null) {
      throw StepFail('playback failure: $liveFailure');
    }
    final banner = c.d.errorBannerMessage;
    if (banner != null) {
      throw StepFail('error banner: $banner');
    }
    if (c.d.exists(k('player-error-message')) ||
        c.d.exists(k('player-error-overlay'))) {
      final overlayTexts = c.d.textsWithin(k('player-error-overlay')).take(4);
      final msg = overlayTexts.isNotEmpty
          ? overlayTexts.join(' / ')
          : c.d.textsWithin(k('player-error-message')).join(' / ');
      throw StepFail('player error: $msg');
    }
    if (c.d.exists(k('error-icon')) || c.d.exists(k('error-code-detail'))) {
      final code = c.d.textsWithin(k('error-code-detail')).join(' ').trim();
      final texts = c.d
          .visibleTexts()
          .where((x) => x.length > 3)
          .take(5)
          .join(' / ');
      throw StepFail(
        'opening failed: ${code.isNotEmpty ? '$code: ' : ''}$texts',
      );
    }
    await c.pause(100);
  }
  throw StepFail('no first frame in ${timeout}s; loading text: ${c.d.textsWithin(k('stream-opening-status')).join(' ')}');
}

/// A first frame alone can be the only frame (TEST-16): the position must keep
/// moving for 2 s with no failure. The measured time stays the first frame's.
Future<void> _keepsPlaying(JourneyContext c, PlaybackController p) async {
  final from = p.currentState.position;
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < 6000) {
    final s = p.currentState;
    if (s.failure != null) throw StepFail('player failure after the first frame: ${s.failure}');
    if (s.position - from >= const Duration(seconds: 2)) return;
    await c.pause(100);
  }
  throw StepFail('first frame, then no progress: $from -> ${p.currentState.position} in 6 s');
}

/// Steps that cannot mean anything when the step they build on failed.
const _needs = {
  'F6': ['F1'],
  'F4': ['F6'],
  'F6d': ['F1'],
};

StepList stepsF() => [
  for (final x in _stepsF()) _needs.containsKey(x.id) ? x.withNeeds(_needs[x.id]!) : x,
];

StepList _stepsF() => [
  _s('F1', 'Play flow opens', 'open a Home movie and press Play',
      'source list or streams within 3 s', (c) async {
    final s = await openPlayFlow(c);
    c.measured = s;
    c.shared['movieOpened'] = true;
    return 'flow after ${s.toStringAsFixed(2)}s; providers ${[for (final p in c.app.playProviders) p.name].join(', ')}';
  }, 3),
  _s('F6', 'YTS 1080p torrent of The End of Oak Street -> first frame', 'Torrents provider, 1080p YTS row',
      'first frame within 30 s', (c) async {
    try {
      final (secs, label) = await playOak(c, 'Torrents', isYts1080, timeout: 60);
      c.measured = secs;
      c.shared['lastProvider'] = 'Torrents';
      c.metrics['first frame torrent YTS 1080p (s)'] = secs.toStringAsFixed(2);
      // Emulators on a network that drops UDP (trackers, DHT, uTP) only have HTTP trackers
      // and TCP peers: the limit scales with the device factor (tv x2.5, phone x2).
      // Over the budget is SLOW (internet-bound, fix-12 R1), not FAIL.
      return 'Torrents [$label] first frame ${secs.toStringAsFixed(1)}s';
    } finally {
      await c.goHome();
    }
  }, 30),
  _s('F4', 'Reopen goes straight to the last provider', 'leave, open same movie, Play',
      'opens on the used provider; "Other sources" returns to the list', (c) async {
    final used = c.shared['lastProvider'] as String?;
    if (used == null) throw StepNotRun('F6 produced no playback');
    await openOakStreet(c);
    await c.waitFor(k('detail-play-action'), timeout: 10, record: false);
    await c.d.activate(k('detail-play-action'));
    await c.waitAny(_flow, timeout: 10, record: false);
    await c.waitAny([k('stream-row-0'), k('play-source-streams')], timeout: 10, record: false);
    if (!c.d.exists(k('stream-other-sources')) && c.d.exists(k('play-source-providers'))) {
      // Desktop is two panes: the used provider's streams sit next to the provider list.
      c.check(c.d.exists(k('stream-row-0')), 'two-pane layout shows no stream rows for $used');
      await c.d.back();
      await c.pause(500);
      return 'opened on $used: streams shown next to the provider list; Back leaves the flow';
    }
    if (!c.d.exists(k('stream-other-sources'))) {
      throw StepFail('no "Other sources" row; flow keys: ${[for (final x in _flow) if (c.d.exists(x)) x.value]}, '
          'stream keys: ${c.d.keysWithPrefix('stream-').take(8)}, texts: ${c.d.visibleTexts().take(8)}');
    }
    await c.d.activate(k('stream-other-sources'));
    await c.waitFor(k('play-source-providers'), timeout: 4);
    return 'opened on $used; Other sources works';
  }),
  _s('F6d', 'YTS 1080p torrent of The End of Oak Street on a 5 GB disk -> first frame',
      'Torrents provider, 1080p YTS row, cache limit 5 GB', 'first frame within 30 s', (c) async {
    try {
      final (secs, label) = await playOak(c, 'Torrents', isYts1080, timeout: 60, disk5Gb: true);
      c.measured = secs;
      c.metrics['first frame torrent YTS 1080p 5 GB disk (s)'] = secs.toStringAsFixed(2);
      // Over the budget is SLOW (internet-bound, fix-12 R1), not FAIL.
      return 'Torrents [$label] first frame ${secs.toStringAsFixed(1)}s';
    } finally {
      await c.goHome();
    }
  }, 30),
];
