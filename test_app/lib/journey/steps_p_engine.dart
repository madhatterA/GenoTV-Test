// Section P: the playback engine on this device, checked inside the app (no
// computer). Each check plays a clip through the production Play link page and
// reads mpv's own properties back. Clips come from media_sources.dart (public
// Cloudflare R2 bucket).
import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show settingById;
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:flutter/widgets.dart';
import 'package:playback/playback.dart' show createVideoSurface;
import 'package:ui/ui.dart' show AppPageRoute;
import 'package:video_player/subtitle_import.dart' show stageSubtitles;
import 'package:video_player/ui_bindings.dart' show ComposedPlayerRoute, PlayerRoute;

import 'element_driver.dart' show ElementDriver;
import 'journey_core.dart';
import 'link_check.dart';
import 'steps_b_sidebar.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'P', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

final _os = Platform.operatingSystem;

/// The OS's hardware decoder (Kodi 2.1 default) and mpv audio output.
final _hw = switch (_os) {
  'android' => 'mediacodec',
  'ios' || 'tvos' || 'macos' => 'videotoolbox',
  'windows' => 'd3d11va-copy',
  _ => '',
};
final _ao = switch (_os) {
  'android' => 'audiotrack',
  'ios' || 'tvos' => 'audiounit',
  'macos' => 'coreaudio',
  'windows' => 'wasapi',
  _ => '',
};

/// Keeps the playback checks short: the engine streams only what is played
/// (cache "Minimal", restored by the run) instead of fetching whole files, and
/// a desktop window that left fullscreen after a video is made wide again (the
/// Play link steps are written for the wide layout).
Future<void> _fastSetup(JourneyContext c) async {
  final values = c.app.settings.values;
  final cache = settingById('streaming.cacheSizeLimit');
  if (values.read<String>(cache) != 'Minimal') await values.write(cache, 'Minimal');
  if (c.d.kind == 'desktop' && c.d.viewport.width < 1100) {
    final fullscreen = settingById('display.fullscreenMode');
    await values.write(fullscreen, 'Windowed');
    await c.pause(600);
    await values.write(fullscreen, 'Fullscreen');
    await c.pause(1500);
    c.app.logger.info('JOURNEY window made wide again: ${c.d.viewport}');
  }
}

/// Submits the Play link field: Enter on a keyboard or remote, the Play button
/// on a phone (no Select key there, TEST-03).
Future<void> submitPlayLink(JourneyContext c) async {
  if (c.d.kind == 'phone') {
    await c.d.activate(t('Play'));
  } else {
    await c.d.select();
  }
}

/// Every controller the harness has seen, so a reused one is waited on for its next MediaOpened.
final _seen = <PlaybackController>{};

/// Tells which on-screen player belongs to the step. Older PlayerScreens can still be mounted (Android TV) and
/// the app hands a kept-alive controller to the next screen. At [submitted] every mounted controller is
/// remembered and watched: one of them counts as the step's own only after it emitted [MediaOpened] following
/// the submit (the controller emits it at the end of `open()`, after the new media loaded, so it cannot belong
/// to the previous media). A controller never seen before is new (its `isOpen` is asked instead).
final class _OwnPlayer {
  _OwnPlayer(this.c);
  final JourneyContext c;
  final _known = <PlaybackController, bool>{};
  final _subs = <StreamSubscription<PlaybackEvent>>[];
  bool _submitted = false;

  List<PlaybackController> get _mounted {
    final driver = c.rawDriver;
    if (driver is ElementDriver) return driver.players;
    final one = c.d.player;
    return one == null ? const [] : [one];
  }

  /// Call right before the URL is submitted: events are watched from here so none is missed between polls.
  void submitted() {
    _submitted = true;
    // A controller seen before may be kept alive by the app and reused by the next open (Android):
    // it counts as fresh only after a MediaOpened that arrives after this submit.
    _seen.addAll(_mounted);
    for (final p in _seen) {
      _known[p] = false;
      _subs.add(p.events.listen((e) {
        if (e is MediaOpened) _known[p] = true;
      }));
    }
  }

  PlaybackController? get fresh {
    final now = c.d.player;
    if (now == null || !_submitted) return null;
    _seen.add(now);
    // A player first seen after submit missed the MediaOpened event: ask it, or the step
    // would pause/read a player whose open (surface wait, loadfile) has not finished.
    final opened = _known[now] ?? (now is MediaKitPlaybackController && now.isOpen);
    return opened ? now : null;
  }

  Future<void> close() async {
    for (final s in _subs) {
      await s.cancel();
    }
  }
}

/// Opens [url] through the Play link page and waits until it plays for 1 s.
/// Returns the controller and the seconds to the first second of playback.
/// tvOS has no Play link page (by design): the player opens directly there,
/// so the player-control steps run with the remote (TEST-04).
Future<(MediaKitPlaybackController, double)> playLink(JourneyContext c, String url,
    {Duration minPosition = const Duration(seconds: 1)}) async {
  if (Platform.operatingSystem == 'tvos') return openPlayer(c, url, minPosition: minPosition);
  final own = _OwnPlayer(c);
  await c.goHome();
  await _fastSetup(c);
  await openDestination(c, 'play-link');
  await c.waitFor(k('playlink-field'), timeout: 5, record: false);
  await c.d.typeInto(k('playlink-field'), url);
  final sw = Stopwatch()..start();
  own.submitted();
  await submitPlayLink(c);
  await c.pause(1200);
  if (c.d.exists(k('playlink-field')) && own.fresh == null) await c.d.activate(t('Play'));
  while (own.fresh == null) {
    // The Play link screen already shows the probe failure (playlink_unreachable): no point waiting 20 s.
    final unreachable = c.d.visibleTexts().where((x) => x.startsWith('Could not reach')).firstOrNull;
    if (unreachable != null) throw StepFail('no player after Play for $url; Play link says: $unreachable');
    if (sw.elapsed.inSeconds > 20) {
      throw StepFail('no player 20 s after Play for $url; screen: '
          '${c.d.visibleTexts().where((x) => x.length > 2).take(12).join(' / ')}');
    }
    await c.pause(200);
  }
  final player = own.fresh! as MediaKitPlaybackController;
  await own.close();
  while (player.currentState.position < minPosition && !player.currentState.isCompleted) {
    if (player.currentState.failure case final f?) throw StepFail('playback failed: $f');
    if (sw.elapsed.inSeconds > 30) {
      final why = await player.readProperties(['playback-time', 'paused-for-cache', 'core-idle', 'demuxer-cache-duration',
          'frame-drop-count', 'vo-delayed-frame-count', 'estimated-vf-fps', 'video-params/pixelformat']);
      throw StepFail('$url did not reach $minPosition of playback in 30 s (mpv $why)');
    }
    await c.pause(200);
  }
  final secs = sw.elapsedMilliseconds / 1000;
  c.app.logger.debug('JOURNEY playback $url started in ${secs.toStringAsFixed(2)}s');
  return (player, secs);
}

/// Opens [url] in the app's own player screen (the route the app pushes after
/// a link is accepted), without going through the Play link page. Waits until
/// it has played [minPosition]; returns the controller and the seconds taken.
Future<(MediaKitPlaybackController, double)> openPlayer(JourneyContext c, String url,
    {Duration minPosition = const Duration(seconds: 1), SourceSpec? spec, String? title, String? mediaId}) async {
  final own = _OwnPlayer(c);
  await c.goHome();
  await _fastSetup(c);
  NavigatorState? root;
  void visit(Element e) {
    if (e is StatefulElement && e.state is NavigatorState) root = e.state as NavigatorState;
    if (root == null) e.visitChildElements(visit);
  }
  WidgetsBinding.instance.rootElement?.visitChildElements(visit);
  if (root == null) throw StepFail('no navigator to open the player on');
  final uri = Uri.parse(url);
  final media = MediaItem(id: mediaId ?? 'journey-$url', title: title ?? uri.pathSegments.lastOrNull ?? url, kind: MediaKind.movie);
  final source = spec ?? SourceSpec(
    kind: uri.isScheme('magnet')
        ? SourceKind.torrentMagnet
        : uri.path.toLowerCase().endsWith('.m3u8')
        ? SourceKind.hlsUrl
        : SourceKind.httpUrl,
    uri: uri,
  );
  final sw = Stopwatch()..start();
  own.submitted();
  unawaited(Navigator.of(root!.context, rootNavigator: true).push<void>(
    AppPageRoute<void>(
      fullscreenDialog: true,
      builder: (_) => ComposedPlayerRoute(
        route: PlayerRoute(media, source),
        createSession: (m, s) => c.app.createPlaybackSession(media: m, source: s),
        createVideoSurface: createVideoSurface,
        logger: c.app.logger,
      ),
    ),
  ));
  // HLS reads a playlist and its renditions before the player screen shows.
  final playerWait = source.kind == SourceKind.hlsUrl ? 30 : 20;
  while (own.fresh == null) {
    if (sw.elapsed.inSeconds > playerWait) throw StepFail('no new player $playerWait s after opening $url');
    await c.pause(200);
  }
  final player = own.fresh! as MediaKitPlaybackController;
  await own.close();
  while (player.currentState.position < minPosition && !player.currentState.isCompleted) {
    if (player.currentState.failure case final f?) throw StepFail('playback failed: $f');
    if (sw.elapsed.inSeconds > 30) {
      final why = await player.readProperties(['playback-time', 'paused-for-cache', 'core-idle', 'demuxer-cache-duration',
          'frame-drop-count', 'vo-delayed-frame-count', 'estimated-vf-fps', 'video-params/pixelformat']);
      throw StepFail('$url did not reach $minPosition of playback in 30 s (mpv $why)');
    }
    await c.pause(200);
  }
  final secs = sw.elapsedMilliseconds / 1000;
  c.app.logger.debug('JOURNEY playback $url started in ${secs.toStringAsFixed(2)}s');
  return (player, secs);
}

/// Plays the first source of [key] that starts, trying its backups in order.
Future<(MediaKitPlaybackController, double)> playSource(JourneyContext c, String key,
    {Duration minPosition = const Duration(seconds: 1), bool viaPlayLinkPage = false, String? mediaId}) async {
  final tried = <String>[];
  for (final url in await workingSourcesOf(key, c.app.logger.info)) {
    try {
      final started = viaPlayLinkPage
          ? await playLink(c, url, minPosition: minPosition)
          : await openPlayer(c, url, minPosition: minPosition, mediaId: mediaId);
      if (tried.isNotEmpty) c.app.logger.info('JOURNEY $key played from backup $url after: ${tried.join(' | ')}');
      return started;
    } on StepFail catch (e) {
      tried.add('$url: ${e.message}');
      c.app.logger.warn('JOURNEY $key source failed, trying the next: $url: ${e.message}');
    }
  }
  throw StepFail('no source of "$key" played: ${tried.join(' | ')}');
}

/// Downloads the first source of [key] that answers, trying backups in order
/// and waiting a little after a rate limit (HTTP 429).
Future<Uint8List> getSource(JourneyContext c, String key) async {
  final tried = <String>[];
  for (final url in await workingSourcesOf(key, c.app.logger.info)) {
    try {
      return await _get(url);
    } on StepFail catch (e) {
      tried.add('$url: ${e.message}');
      c.app.logger.warn('JOURNEY $key download failed, trying the next: $url: ${e.message}');
      if (e.message.contains('429')) await c.pause(5000);
    }
  }
  throw StepFail('no source of "$key" downloaded: ${tried.join(' | ')}');
}

/// Writes [settings], runs [body], then puts every touched setting back.
Future<String?> withSettings(
  JourneyContext c,
  Map<String, Object> settings,
  Future<String?> Function() body,
) async {
  final values = c.app.settings.values;
  final defs = [for (final id in settings.keys) settingById(id)];
  final before = {for (final d in defs) d: values.read<Object>(d)};
  try {
    for (final e in settings.entries) {
      await values.write(settingById(e.key), e.value);
    }
    return await body();
  } finally {
    for (final e in before.entries) {
      await values.write(e.key, e.value);
    }
  }
}

Future<Map<String, String>> _props(JourneyContext c, MediaKitPlaybackController p, List<String> names) async {
  final v = await p.readProperties(names);
  c.app.logger.debug('JOURNEY mpv $v');
  return v;
}

/// Polls mpv until [ok] holds (settings apply asynchronously).
Future<Map<String, String>> untilProps(JourneyContext c, MediaKitPlaybackController p,
    List<String> names, bool Function(Map<String, String>) ok, String what,
    {int timeoutSec = 8}) async {
  final sw = Stopwatch()..start();
  while (true) {
    final v = await _props(c, p, names);
    if (ok(v)) return v;
    if (sw.elapsed.inSeconds > timeoutSec) throw StepFail('$what: mpv says $v');
    await c.pause(200);
  }
}

Future<String?> _decoder(JourneyContext c, String clip, String? expected, {bool viaPage = false}) async {
  final (p, secs) = await playSource(c, clip, viaPlayLinkPage: viaPage);
  try {
    c.measured = secs;
    final v = await untilProps(c, p, ['hwdec-current', 'current-vo', 'video-codec'],
        (v) => v['hwdec-current']?.isNotEmpty == true, 'decoder not chosen');
    // A null [expected] accepts any decoder: the clip played (playSource), which is all the step asks.
    if (expected != null) c.check(v['hwdec-current'] == expected, '$clip decoder ${v['hwdec-current']}, expected $expected');
    return '$clip: ${v['hwdec-current']} on ${v['current-vo']} (${v['video-codec']})';
  } finally {
    await c.goHome();
  }
}


/// Downloads [url] (only the first [maxBytes] when given, by a Range request).
Future<Uint8List> _get(String url, {int? maxBytes}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
  try {
    final request = await client.getUrl(Uri.parse(url));
    if (maxBytes != null) request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${maxBytes - 1}');
    final response = await request.close().timeout(const Duration(seconds: 30));
    if (response.statusCode != 200 && response.statusCode != 206) {
      throw StepFail('$url answered HTTP ${response.statusCode}');
    }
    final out = BytesBuilder(copy: false);
    await for (final chunk in response.timeout(const Duration(seconds: 60))) {
      out.add(chunk);
      if (maxBytes != null && out.length >= maxBytes) break;
    }
    final bytes = out.takeBytes();
    return maxBytes != null && bytes.length > maxBytes ? Uint8List.sublistView(bytes, 0, maxBytes) : bytes;
  } finally {
    client.close(force: true);
  }
}

/// Serves [bytes] at http://127.0.0.1:<port>/<name> with byte-range support,
/// as a file that simply ends there (a cut-off download). The server runs in
/// its own isolate: the app's transport may block the main isolate while it
/// waits for data, which would starve a server living there.
Future<(int port, Isolate isolate)> _serve(String name, Uint8List bytes) async {
  final ready = ReceivePort();
  final isolate = await Isolate.spawn(
    _serverMain,
    (ready.sendPort, name, TransferableTypedData.fromList([bytes])),
  );
  final port = await ready.first.timeout(const Duration(seconds: 10)) as int;
  return (port, isolate);
}

Future<void> _serverMain((SendPort, String, TransferableTypedData) args) async {
  final (reply, name, data) = args;
  final bytes = data.materialize().asUint8List();
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  reply.send(server.port);
  await for (final req in server) {
    final res = req.response;
    if (req.uri.path != '/$name') {
      res.statusCode = HttpStatus.notFound;
      await res.close();
      continue;
    }
    var start = 0, end = bytes.length - 1;
    final range = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '');
    if (range != null && range[1]!.isNotEmpty) {
      start = int.parse(range[1]!);
      if (range[2]!.isNotEmpty) end = int.parse(range[2]!).clamp(start, bytes.length - 1);
    }
    if (start >= bytes.length) {
      res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      await res.close();
      continue;
    }
    res.statusCode = range != null ? HttpStatus.partialContent : HttpStatus.ok;
    res.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..set(HttpHeaders.contentTypeHeader, 'video/x-matroska')
      ..contentLength = end - start + 1;
    if (range != null) res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${bytes.length}');
    if (req.method != 'HEAD') res.add(Uint8List.sublistView(bytes, start, end + 1));
    await res.close();
  }
}

StepList stepsP() => [
  _s('P1', 'Capabilities of this device', 'probe decoders, HDR, audio passthrough, display modes',
      'the probe answers for this OS', (c) async {
    final report = await c.app.capabilities.probe();
    c.check(report.diagnostics['os'] == _os, 'probe says os=${report.diagnostics['os']}, this is $_os');
    c.app.logger.debug('JOURNEY capabilities ${report.diagnostics}');
    return 'hwdecode=${report.hardwareDecode} decoders=${report.decoders} hdr=${report.hdrOutput} '
        'passthrough=${report.passthroughFormats} modeSwitching=${report.displayModeSwitching}';
  }),
  _s('P2', 'Audio outputs', 'list the audio output devices', 'at most one is current', (c) async {
    final devices = await c.app.audio.devices();
    c.check(devices.where((d) => d.isCurrent).length <= 1, 'more than one current audio output');
    return '${devices.length} outputs: ${devices.map((d) => '${d.name}${d.isCurrent ? '*' : ''}').join(', ')}';
  }),
  _s('P3', 'Display modes', 'list the display modes', 'exactly one current mode when any are listed', (c) async {
    final modes = await c.app.displayModes.availableModes();
    if (modes.isNotEmpty) {
      c.check(modes.where((m) => m.isCurrent).length == 1, 'current modes: ${modes.where((m) => m.isCurrent).length}');
    }
    final cur = modes.where((m) => m.isCurrent).map((m) => '${m.width}x${m.height}@${m.refreshHz}');
    return '${modes.length} modes, current ${cur.join()}';
  }),
  _s('P4', 'H.264 plays on the hardware decoder', 'Play link: H.264 clip', 'hwdec-current = $_hw',
      // Through the Play link page, as a user would; the other checks open
      // the player screen directly.
      // tvOS has no Play link entry: it opens the player directly like the others.
      (c) async {
        await c.goHome();
        await c.showMenu();
        return _decoder(c, 'h264', _hw, viaPage: c.d.exists(k('menu-item-play-link')));
      }, 10),
  _s('P5', 'HEVC plays on the hardware decoder', 'Play link: HEVC clip', 'hwdec-current = $_hw',
      (c) => _decoder(c, 'hevc', _hw), 10),
  _s('P6', 'H.264 High 10 decodes', 'Play link: H.264 High 10 clip',
      'plays on a hardware decoder when the device has one, else software',
      // Hardware if the device can (VideoToolbox, Android MediaCodec), software if not, like every codec (owner
      // 2026-11-11): the step fails only when the clip does not play; the decoder used is in the report.
      (c) => _decoder(c, 'h264_hi10', null), 10),
  _s('P7', 'Hardware decoding Off uses software', 'Settings: hardware decoding Off; play H.264',
      'hwdec = no', (c) => withSettings(c, {'video.hwdec': 'Off'}, () => _decoder(c, 'h264', 'no')), 10),
  _s('P8', 'Rendering settings reach mpv', 'High scaling, hable tone mapping, debanding; play HEVC',
      'scale, tone-mapping and deband change in mpv', (c) => withSettings(c, {
        'video.scalingQuality': 'High',
        'video.toneMapping': 'hable',
        'video.debanding': true,
      }, () async {
        final (p, _) = await playSource(c, 'hevc');
        try {
          final v = await untilProps(c, p, ['scale', 'tone-mapping', 'deband'],
              (v) => v['scale'] == 'ewa_lanczossharp' && v['tone-mapping'] == 'hable' && v['deband'] == 'yes',
              'rendering settings not applied');
          return '$v';
        } finally {
          await c.goHome();
        }
      })),
  _s('P9', 'HDR10 is recognised and tone-mapped', 'Play link: HDR10 clip', 'PQ / BT.2020 source, a tone-mapping curve set',
      (c) async {
    final (p, _) = await playSource(c, 'hdr10');
    try {
      final v = {...await _props(c, p, ['video-params/gamma', 'video-params/primaries', 'tone-mapping', 'target-trc'])};
      final source = colourSource(p, v);
      c.check(v['video-params/gamma'] == 'pq' && v['video-params/primaries'] == 'bt.2020', 'not seen as HDR10: $v');
      c.check(v['tone-mapping']?.isNotEmpty == true, 'no tone mapping: $v');
      return 'colour from $source: $v';
    } finally {
      await c.goHome();
    }
  }),
  for (final codec in ['aac', 'ac3', 'eac3', 'dts'])
    _s('P10-$codec', '${codec.toUpperCase()} audio plays on $_ao', 'Play link: $codec clip',
        'current-ao = $_ao, audio flowing', (c) async {
      final (p, secs) = await playSource(c, codec);
      try {
        c.measured = secs;
        final devices = await c.app.audio.devices();
        if (devices.isEmpty) {
          throw StepNotRun('this host has 0 active audio output devices; $_ao cannot open');
        }
        final v = await untilProps(c, p, ['current-ao', 'audio-codec-name', 'audio-params/channel-count', 'audio-out-params/channel-count'],
            (v) => v['current-ao']?.isNotEmpty == true, 'no audio output');
        c.check(v['current-ao'] == _ao, 'audio output ${v['current-ao']}, expected $_ao');
        return '$v';
      } finally {
        await c.goHome();
      }
    }, 10),
  _s('P11', 'Fixed sample rate reaches mpv', 'Settings: output Fixed 48 kHz; play AAC', 'audio-samplerate = 48000',
      (c) => withSettings(c, {'audio.outputMode': 'Fixed', 'audio.sampleRate': '48000'}, () async {
        final (p, _) = await playSource(c, 'aac');
        try {
          final v = await untilProps(c, p, ['audio-samplerate', 'audio-out-params/samplerate'],
              (v) => v['audio-samplerate'] == '48000', 'fixed rate not applied');
          return '$v';
        } finally {
          await c.goHome();
        }
      })),
  _s('P12', 'Audio and subtitle tracks, speed and aspect', 'two audio + two subtitle tracks; switch each; 1.5x; 4:3',
      'mpv aid/sid/speed/aspect follow every choice', (c) async {
    final (p, _) = await playSource(c, 'player');
    try {
      // Track metadata can arrive after the first frame.
      for (var i = 0; i < 50; i++) {
        final t = p.currentState.tracks;
        if (t.audio.length >= 2 && t.subtitle.length >= 2) break;
        await c.pause(200);
      }
      final audio = p.currentState.tracks.audio, subs = p.currentState.tracks.subtitle;
      c.check(audio.length >= 2 && subs.length >= 2, 'need 2 audio + 2 subtitle tracks, have ${audio.length} + ${subs.length}');
      for (final a in audio.take(2)) {
        await p.selectTrack(TrackSelection(audio: TrackChoice.specific(a.id)));
        await untilProps(c, p, ['aid'], (v) => v['aid'] == a.id, 'audio track ${a.id}');
      }
      for (final s in subs.take(2)) {
        await p.selectTrack(TrackSelection(audio: TrackChoice.specific(audio.first.id), subtitle: TrackChoice.specific(s.id)));
        await untilProps(c, p, ['sid'], (v) => v['sid'] == s.id, 'subtitle track ${s.id}');
      }
      await p.setRate(1.5);
      await untilProps(c, p, ['speed'], (v) => double.tryParse(v['speed'] ?? '') == 1.5, 'speed 1.5');
      await p.setAspectRatio('4:3');
      await untilProps(c, p, ['video-aspect-override'], (v) {
        final a = double.tryParse(v['video-aspect-override'] ?? '');
        return a != null && (a - 4 / 3).abs() < 0.01;
      }, 'aspect 4:3');
      await p.setRate(1.0);
      await p.setAspectRatio(null);
      return 'audio ${audio.take(2).map((a) => a.id)}, subtitles ${subs.take(2).map((s) => s.id)}, 1.5x, 4:3';
    } finally {
      await c.goHome();
    }
  }),
  _s('P14', 'Seek into an unbuffered part', 'Play link: long MP4; seek to the middle', 'plays on from the new spot within 5 s',
      (c) async {
    // A saved resume position can arrive before the first decoded frame.
    final id = 'journey-seek-${DateTime.now().microsecondsSinceEpoch}';
    final (p, _) = await playSource(c, 'seek', mediaId: id);
    try {
      final ready = Stopwatch()..start();
      while (p.currentState.duration == Duration.zero) {
        if (p.currentState.failure case final failure?) {
          throw StepFail('playback failed before duration was known: $failure');
        }
        if (ready.elapsed >= const Duration(seconds: 10)) {
          throw StepFail('clip duration remained unknown after playback started');
        }
        await c.pause(100);
      }
      final duration = p.currentState.duration;
      c.check(duration > const Duration(seconds: 20), 'clip too short to seek ($duration)');
      final target = duration ~/ 2;
      final sw = Stopwatch()..start();
      await p.seek(target);
      while (p.currentState.position < target + const Duration(seconds: 1)) {
        if (sw.elapsed.inSeconds > 15) throw StepFail('no progress after seeking to $target (at ${p.currentState.position})');
        await c.pause(200);
      }
      c.measured = sw.elapsedMilliseconds / 1000;
      return 'seek to $target played on after ${c.measured!.toStringAsFixed(1)}s';
    } finally {
      await c.goHome();
    }
  }, 5),
  notRun('P16', 'P', 'Torrent plays', 'the R2 test catalog has no torrent fixture'),
  _s('P17', 'Farsi subtitle from the web over a video', 'play Tears of Steel, download its Persian .srt, add it',
      'the Farsi cue text is drawn by mpv', (c) async {
    final (p, _) = await playSource(c, 'tos');
    try {
      final srt = await getSource(c, 'farsi_srt');
      // The app's own subtitle import path: decode, stage to a file, add to mpv.
      final staged = await stageSubtitles([(name: 'TOS-Persian.srt', bytes: srt)]);
      await p.addExternalSubtitle(staged.single.uri, title: 'Farsi');
      await c.pause(800);
      final farsi = p.currentState.tracks.subtitle.where((t) => t.title == 'Farsi').firstOrNull;
      c.check(farsi != null, 'the added subtitle is not in the track list (${p.currentState.tracks.subtitle.map((t) => t.title)})');
      await p.selectTrack(TrackSelection(subtitle: TrackChoice.specific(farsi!.id)));
      // First cue: 00:00:23,000 --> 00:00:24,500.
      await p.seek(const Duration(milliseconds: 22800));
      if (!p.currentState.isPlaying) await p.play();
      final persian = RegExp('[\u0600-\u06FF]');
      // A slow origin takes many seconds to land the seek (tvOS: 8 s, TEST-12): the 8 s for the cue start
      // once the play head is there, not when the seek was asked for.
      final landing = Stopwatch()..start();
      while (p.currentState.position < const Duration(milliseconds: 22500) && landing.elapsed.inSeconds < 40) {
        await c.pause(200);
      }
      final sw = Stopwatch()..start();
      while (sw.elapsed.inSeconds < 8) {
        final text = (await _props(c, p, ['sub-text']))['sub-text'] ?? '';
        if (persian.hasMatch(text)) return 'cue shown: $text (${srt.length} bytes, UTF-8)';
        await c.pause(150);
      }
      throw StepFail('no Farsi text from mpv around 23 s (at ${p.currentState.position})');
    } finally {
      await c.goHome();
    }
  }, 30),
  _s('P18', 'Cut-off file ends cleanly', 'serve only the first 4 MB of an MKV from a local server and play it',
      'plays what is there, then ends or shows an error; never hangs', (c) async {
    final bytes = await _get((await workingSourcesOf('cutoff_source', c.app.logger.info)).first, maxBytes: 4 << 20);
    final (port, server) = await _serve('cutoff.mkv', bytes);
    // Through the player screen like every other open: on Android a headless session has no video view to
    // attach to (the engine is shared with the previous screen), so it could never start.
    try {
      final (p, _) = await openPlayer(c, 'http://127.0.0.1:$port/cutoff.mkv', minPosition: Duration.zero);
      await p.play();
      final sw = Stopwatch()..start();
      var last = p.currentState.position;
      final still = Stopwatch()..start();
      while (true) {
        final s = p.currentState;
        if (s.failure case final f?) return 'error shown at ${s.position}: $f';
        if (s.isCompleted) return 'ended cleanly at ${s.position} of ${bytes.length >> 20} MB';
        if (s.position != last) {
          last = s.position;
          still.reset();
        } else if (still.elapsed.inSeconds > 15) {
          throw StepFail('stuck at ${s.position} for 15 s (buffering=${s.isBuffering}): the end of the file hangs the player');
        }
        if (sw.elapsed.inSeconds > 120) throw StepFail('still playing after 120 s of a 4 MB file');
        await c.pause(500);
      }
    } finally {
      server.kill(priority: Isolate.immediate);
      await c.goHome();
    }
  }, 60),
];

/// mpv reports no `video-params/*` once the HDR output path (mediacodec_embed) runs. For gamma and primaries
/// that are empty in [v], fills in the params that latched the HDR decision when the surface mode is hdrNative.
/// Returns where the colour came from, for the step result.
String colourSource(MediaKitPlaybackController p, Map<String, String> v) {
  final latched = p.latchedHdrParams;
  final hdr = p.surfaceOutput.mode.value.kind == SurfaceModeKind.hdrNative;
  var used = 'mpv';
  void fill(String key, String? value) {
    if ((v[key] ?? '').isEmpty && hdr && value != null) {
      v[key] = value;
      used = 'latched HDR params';
    }
  }

  fill('video-params/gamma', latched?.gamma);
  fill('video-params/primaries', latched?.primaries);
  return used;
}
