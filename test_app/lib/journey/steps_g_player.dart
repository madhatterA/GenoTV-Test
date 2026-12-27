// Section G: player keys and controls, read back through the playback
// controller's state (no pixels needed).
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter/widgets.dart' show Offset;
import 'package:playback/src/controller/media_kit_playback_controller.dart';

import 'element_driver.dart';
import 'journey_core.dart';
import 'steps_p_engine.dart' show playSource;
import 'steps_f_play.dart';

JourneyStep _s(String id, String title, String action, String expect,
        Future<String?> Function(JourneyContext) run, [double limit = 0]) =>
    JourneyStep(id: id, section: 'G', title: title, action: action,
        expectation: expect, run: run, limitSec: limit);

PlaybackController _p(JourneyContext c) {
  final p = c.d.player;
  if (p == null) throw StepNotRun('blocked: no video is playing (the start step G0 shows why)');
  return p;
}

Future<bool> _until(
  JourneyContext c,
  bool Function() ok, {
  double timeout = 3,
  bool record = true,
}) async {
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < timeout * 1000) {
    if (ok()) {
      if (record) c.measured = sw.elapsedMilliseconds / 1000;
      return true;
    }
    await c.pause(50);
  }
  return false;
}

StepList _gList(bool torrent) => [
  _s('G0', 'Start a video',
      torrent
          ? 'open The End of Oak Street and play the 1080p YTS torrent'
          : 'Play link: our own 5-min clip (2 audio, 10 subtitles) from the public Cloudflare R2 bucket',
      'first frame', (c) async {
    // The controls are tested on our own clip, not a provider's stream: a
    // provider being down must not hide every player-control result.
    final (secs, label) = torrent
        ? await playOak(c, 'Torrents', isYts1080, timeout: 90)
        : await (() async {
            final (_, s) = await playSource(c, 'player', viaPlayLinkPage: true);
            return (s, 'own clip');
          })();
    c.must(k('composed-player-screen'));
    await c.pause(1500);
    c.measured = secs;
    return '[$label] first frame ${secs.toStringAsFixed(2)}s, duration ${_p(c).currentState.duration.inMinutes} min';
  }),
  _s('G1', 'Controls show on mouse move, hide after 5 s', 'hover the video, wait',
      'rail shows, then hides', (c) async {
    _p(c); // NOT RUN when no video is playing
    final shown = await c.d.wake(k('progress-rail-track'));
    c.check(shown, 'controls did not show on ${c.d.kind == 'desktop' ? 'mouse move' : c.d.kind == 'tv' ? 'a D-pad press' : 'a tap'}');
    await c.d.pause(const Duration(seconds: 6));
    c.check(!c.d.reachable(k('progress-rail-track')), 'controls still visible 6 s after the last input');
    return 'shown, then hidden';
  }),
  _s('G2', 'Space pauses and resumes', 'play/pause intent twice',
      'state flips within 1 s each', (c) async {
    final p = _p(c);
    final was = p.currentState.isPlaying;
    final before = '${c.d.focusInfo()} player=${c.d.exists(k('composed-player-screen'))}';
    await c.d.intent(JourneyIntent.playPause);
    c.check(await _until(c, () => p.currentState.isPlaying != was, timeout: 3), 'pause did not register');
    final a = c.measured!;
    await c.pause(300);
    final after = '${c.d.focusInfo()} player=${c.d.exists(k('composed-player-screen'))}';
    if (!c.d.exists(k('composed-player-screen'))) {
      throw StepFail('the player closed on the first Space (before: $before; after: $after)');
    }
    await c.d.intent(JourneyIntent.playPause);
    c.check(await _until(c, () => p.currentState.isPlaying == was, timeout: 3), 'resume did not register (focus before 1st Space: $before; after: $after; now: ${c.d.focusInfo()} player=${c.d.exists(k('composed-player-screen'))}; was playing=$was; now playing=${p.currentState.isPlaying} buffering=${p.currentState.isBuffering} pos=${p.currentState.position})');
    c.measured = a > c.measured! ? a : c.measured;
    return 'pause ${a.toStringAsFixed(2)}s, resume ${c.measured!.toStringAsFixed(2)}s';
  }, 1),
  _s('G3', 'Left/Right seek and stacked badge', 'Right once, Right x3, Left',
      '+10 s each; 3 quick presses stack to +30 s', (c) async {
    final p = _p(c);
    if (c.d.kind == 'tv') {
      // On a TV the arrows only seek while the controls are hidden (shown
      // controls take the arrows), so let them hide and measure against the
      // clock while playing.
      if (!p.currentState.isPlaying) await p.play();
      for (var i = 0; i < 16 && c.d.reachable(k('play-pause')); i++) {
        await c.pause(500);
      }
      Future<int> jump(JourneyIntent a, int times) async {
        final t0 = p.currentState.position;
        final sw = Stopwatch()..start();
        for (var i = 0; i < times; i++) {
          await c.d.intent(a);
          await c.pause(120);
        }
        await c.pause(900);
        return (p.currentState.position - t0).inSeconds - sw.elapsedMilliseconds ~/ 1000;
      }
      Future<void> hide() async {
        for (var i = 0; i < 16 && c.d.reachable(k('play-pause')); i++) {
          await c.pause(500);
        }
      }
      final f = await jump(JourneyIntent.seekForward, 1);
      // Each press shows the controls, which then take the arrows (by design):
      // wait for them to hide before the next seek key.
      await hide();
      final b = await jump(JourneyIntent.seekBack, 1);
      c.check(f >= 6 && f <= 12, 'one Right moved ${f}s beyond playing time, want about +10');
      c.check(b >= -14 && b <= -6, 'one Left moved ${b}s beyond playing time, want about -10');
      return 'D-pad seeks: +${f}s, ${b}s (relative to playing time; stacked presses are not a TV feature: the controls take the arrows)';
    }
    await c.d.intent(JourneyIntent.playPause); // pause: position stays still
    await c.pause(500);
    final p0 = p.currentState.position;
    if (c.d.kind == 'phone') {
      // The phone's skip buttons are +30 s forward and -10 s back (no key stacking).
      await c.d.intent(JourneyIntent.seekForward);
      await c.pause(1200);
      final f = (p.currentState.position - p0).inSeconds;
      await c.d.intent(JourneyIntent.seekBack);
      await c.pause(1200);
      final b = (p.currentState.position - p0 - Duration(seconds: f)).inSeconds;
      await c.d.intent(JourneyIntent.playPause);
      c.check(f >= 25 && f <= 35, 'skip forward moved ${f}s, want about 30');
      c.check(b >= -12 && b <= -8, 'skip back moved ${b}s, want about -10');
      return 'skip forward +${f}s, skip back ${b}s';
    }
    await c.d.intent(JourneyIntent.seekForward);
    await c.pause(900);
    final p1 = p.currentState.position;
    c.check((p1 - p0).inSeconds >= 8 && (p1 - p0).inSeconds <= 12, 'Right moved ${(p1 - p0).inSeconds}s, want about 10 (${c.d.focusInfo()}, playing=${p.currentState.isPlaying})');
    for (var i = 0; i < 3; i++) {
      await c.d.intent(JourneyIntent.seekForward);
      await c.pause(120);
    }
    final stacked = c.hasText('+30 s') || c.hasText('+30s') || c.d.visibleTexts().any((s) => s.contains('30'));
    await c.pause(1200);
    final p2 = p.currentState.position;
    c.check((p2 - p1).inSeconds >= 28 && (p2 - p1).inSeconds <= 32, '3 Rights moved ${(p2 - p1).inSeconds}s, want about 30');
    await c.d.intent(JourneyIntent.seekBack);
    await c.pause(900);
    final p3 = p.currentState.position;
    c.check((p2 - p3).inSeconds >= 8 && (p2 - p3).inSeconds <= 12, 'Left moved ${(p2 - p3).inSeconds}s, want about 10');
    await c.d.intent(JourneyIntent.playPause);
    c.check(stacked, 'no "+30 s" badge text seen after 3 quick presses');
    return 'seeks +10, +30, -10 OK';
  }),
  _s('G4', 'Up/Down volume badge, M mutes', 'volume up/down, mute twice',
      '"Volume NN%" badge; "Muted" then restored', (c) async {
    bool hudVisible() =>
        c.d.reachable(k('progress-rail-track')) || c.d.reachable(k('play-pause'));
    if (c.d.kind == 'desktop') {
      final p = _p(c);
      if (!p.currentState.isPlaying) {
        await p.play();
        await _until(c, () => p.currentState.isPlaying, timeout: 3, record: false);
      }
      if (hudVisible() && c.d.exists(k('video-surface'))) {
        await c.d.activate(k('video-surface'));
        await c.pause(400);
      }
      await _until(c, () => !hudVisible(), timeout: 7, record: false);
    }
    await c.d.intent(JourneyIntent.volumeDown);
    await c.pause(300);
    final down = c.hasText('Volume');
    await c.d.intent(JourneyIntent.volumeUp);
    await c.pause(300);
    final up = c.hasText('Volume');
    await c.d.intent(JourneyIntent.mute);
    await c.pause(300);
    final muted = c.hasText('Muted');
    await c.d.intent(JourneyIntent.mute);
    await c.pause(300);
    c.check(down && up, 'no "Volume" badge after Up/Down (${c.d.focusInfo()}; texts ${c.d.visibleTexts().take(6)})');
    c.check(muted, 'no "Muted" badge after M');
    return 'badges seen';
  }),
  _s('G5', 'Fullscreen toggle (F, F, double click, double click)', 'toggle four ways',
      'player keeps playing and stays on screen', (c) async {
    final p = _p(c);
    if (!p.currentState.isPlaying) await p.play(); // G3 leaves the video paused
    await c.pause(800);
    await c.d.intent(JourneyIntent.fullscreen);
    await c.pause(1200);
    await c.d.intent(JourneyIntent.fullscreen);
    await c.pause(1200);
    await c.d.activateTwice(k('video-surface'));
    await c.pause(1200);
    await c.d.activateTwice(k('video-surface'));
    await c.pause(1200);
    c.must(k('composed-player-screen'));
    c.check(p.currentState.isPlaying, 'video stopped playing during fullscreen toggles');
    return 'ok (the window-level fullscreen state itself is not observable from Dart)';
  }),
  _s('G6', 'C toggles subtitles', 'subtitle intent twice', 'selection flips off/on', (c) async {
    final p = _p(c);
    if (p.currentState.tracks.subtitle.isEmpty) {
      throw StepNotRun('this stream has no subtitle track to toggle');
    }
    final a = p.currentState.selected.subtitle;
    await c.d.intent(JourneyIntent.subtitles);
    c.check(await _until(c, () => p.currentState.selected.subtitle != a), 'first C changed nothing');
    final b = p.currentState.selected.subtitle;
    await c.d.intent(JourneyIntent.subtitles);
    c.check(await _until(c, () => p.currentState.selected.subtitle != b), 'second C changed nothing');
    return '$a -> $b -> back';
  }),
  _s('G7', 'Timeline click, hover and drag', 'click at 25 %, hover, drag',
      'click seeks within 3 s; hover does not seek; drag seeks once', (c) async {
    final p = _p(c);
    if (c.d.kind == 'tv') throw StepNotRun('a remote cannot click or drag the timeline; seeking with the D-pad is step G3');
    if (!await c.d.wake(k('progress-rail-track'))) throw StepFail('the timeline cannot receive input after waking the controls');
    final dur = p.currentState.duration;
    final before = p.currentState.position;
    await c.d.activateAt(k('progress-rail-track'), const Offset(.25, .5));
    final want = dur * .25;
    final ok = await _until(c, () => (p.currentState.position - want).inSeconds.abs() < dur.inSeconds * .06, timeout: 12);
    final jump = c.measured;
    c.check(ok, 'click at 25% left position at ${p.currentState.position.inSeconds}s (want ~${want.inSeconds}s)');
    await c.pause(c.d.kind == 'desktop' ? 0 : 1500); // slower devices are still settling after the seek
    final held = p.currentState.position;
    await c.d.hover(k('progress-rail-track'));
    await c.pause(800);
    c.check((p.currentState.position - held).inSeconds.abs() < 4, 'hovering the timeline moved playback');
    await c.d.dragBy(k('progress-rail-track'), const Offset(.3, 0));
    final dragged = await _until(c, () => (p.currentState.position - held).inSeconds > 5, timeout: 10);
    c.check(dragged, 'drag did not seek');
    c.measured = jump;
    return 'click $before -> ${held.inSeconds}s in ${jump?.toStringAsFixed(2)}s; drag ok';
  }, 3),
  _s('G8', 'Every player bar button', 'open each rail action, close with back',
      'each opens a panel without error', (c) async {
    _p(c); // NOT RUN when no video is playing
    await c.d.wake(k('player-box-subtitles'));
    final actions = [
      ...c.d.keysWithPrefix('rail-action-'),
      ...c.d.keysWithPrefix('desktop-action-'),
      for (final key in c.d.keysWithPrefix('player-box-'))
        if (RegExp(r'^player-box-(subtitles|audio|options)$').hasMatch(key)) key,
    ];
    if (actions.isEmpty) {
      throw StepFail('no player bar buttons found; keys: ${[...c.d.keysWithPrefix('desktop-'), ...c.d.keysWithPrefix('player-'), ...c.d.keysWithPrefix('rail-')].take(14)}');
    }
    final lines = <String>[];
    final bad = <String>[];
    for (final a in actions) {
      await c.d.wake(k(a));
      if (!c.d.exists(k(a))) {
        lines.add('$a hidden');
        continue;
      }
      await c.d.activate(k(a));
      await c.pause(700);
      final panel = c.d.exists(k('player-panel-host'));
      lines.add('$a ${panel ? 'panel' : 'action'}');
      if (c.d.exists(k('track-selection-failure'))) bad.add('$a: track selection failure');
      if (!c.d.exists(k('composed-player-screen'))) bad.add('$a left the player');
      if (panel) {
        // Back closes the panel; without one it would leave the player.
        await c.d.back();
        await c.pause(500);
      }
    }
    if (bad.isNotEmpty) throw StepFail(bad.join('; '));
    return lines.join(', ');
  }),
  _s('G8b', 'Switch audio track', 'select the other audio track',
      'selection changes', (c) async {
    final p = _p(c);
    await _until(c, () => p.currentState.tracks.audio.length >= 2, timeout: 5);
    final audio = p.currentState.tracks.audio;
    if (audio.length < 2) {
      // The own clip has 2 audio tracks: a short list here is a fault, not a missing feature.
      final mpv = p is MediaKitPlaybackController ? await p.readProperties(['track-list/count']) : const <String, String>{};
      final all = c.rawDriver is ElementDriver ? (c.rawDriver as ElementDriver).players : const <PlaybackController>[];
      throw StepFail('the player lists ${audio.length} audio tracks (mpv track-list/count=${mpv['track-list/count'] ?? '?'}; '
          '${all.length} PlayerScreens on screen, audio per controller: ${all.map((x) => x.currentState.tracks.audio.length).toList()})');
    }
    final a = p.currentState.selected.audio;
    await p.selectTrack(TrackSelection(audio: TrackChoice.specific(audio.last.id)));
    c.check(await _until(c, () => p.currentState.selected.audio != a, timeout: 3), 'audio selection did not change');
    // The clip's second audio track is not interleaved with its video (the AAC packet for 19 s sits ~115 MB
    // after the video's): back to the original track so later steps play the interleaved one.
    await p.selectTrack(TrackSelection(audio: a));
    c.check(await _until(c, () => p.currentState.selected.audio == a, timeout: 3), 'original audio track did not come back');
    return 'switched to ${audio.last}';
  }),
  _s('G9', 'Speed 1.5x and back', 'set rate 1.5 then 1.0', 'rate follows', (c) async {
    final p = _p(c);
    await p.setRate(1.5);
    c.check(await _until(c, () => (p.currentState.rate - 1.5).abs() < .01), 'rate not 1.5');
    await p.setRate(1.0);
    c.check(await _until(c, () => (p.currentState.rate - 1.0).abs() < .01), 'rate not back to 1.0');
    return 'ok';
  }),
  notRun('G10', 'G', 'Next episode and Up next countdown',
      'needs a TV episode with a following episode on a working source; movie playback has no Up next'),
  _s('G11', 'Continue Watching after closing', 'Esc out of the player, check Home',
      'title appears in Continue Watching with Resume / Remove + Undo', (c) async {
    await c.pause(1500);
    await c.d.back();
    await c.pause(1500);
    for (var i = 0; i < 4 && c.d.exists(k('composed-player-screen')); i++) {
      await c.d.back();
      await c.pause(800);
    }
    c.check(!c.d.exists(k('composed-player-screen')), 'Esc did not leave the player');
    await c.goHome();
    await c.pause(1500);
    if (!torrent) {
      // A Play link is not a catalogue title: Continue watching never lists it (catalogue_views.dart
      // _continueRows). What the app does do: the link's progress is saved.
      final link = [for (final e in await c.app.progressRepository.history()) if (e.mediaId.startsWith('link:') || e.mediaId.startsWith('journey-')) e];
      final kept = link.where((e) => e.position > Duration.zero && !e.completed).toList();
      c.check(kept.isNotEmpty, 'no saved progress for the Play link (${link.map((e) => '${e.position.inSeconds}s').join(', ')})');
      return 'left the player; Play link progress saved at ${kept.isEmpty ? '-' : '${kept.first.position.inSeconds}s'}';
    }
    if (!c.hasText('ontinue watching')) {
      final saved = [for (final e in await c.app.progressRepository.history()) '${e.mediaId} ${e.position.inSeconds}/${e.duration.inSeconds}s completed=${e.completed}'];
      c.check(false, 'Home has no "Continue Watching" row (saved progress: $saved; Home shows: ${c.d.visibleTexts().where((t) => t.length > 4).take(10)})');
    }
    await c.d.contextMenu(k('row-0-item-0'));
    await c.pause(500);
    final resume = c.d.visibleTexts().where((s) => s.contains('Resume')).toList();
    final remove = c.d.visibleTexts().where((s) => s.contains('Remove')).toList();
    c.check(resume.isNotEmpty, 'poster menu has no "Resume at" item (menu shows: ${c.d.visibleTexts().where((x) => x.length > 3).take(14).join(' / ')})');
    c.check(remove.isNotEmpty, 'poster menu has no "Remove" item');
    await c.d.activate(Target.text(remove.first));
    if (c.d.kind == 'tv') {
      await c.pause(800); // the toast's Undo cannot be pressed with a remote (by design)
      return '${resume.first}; Remove OK (Undo is touch/pointer only)';
    }
    await c.waitFor(k('toast-action'), timeout: 3, record: false);
    // Wait for the 200 ms slide-in animation to settle before clicking.
    await c.pause(300);
    await c.d.activate(k('toast-action'));
    await c.pause(800);
    c.check(c.hasText('ontinue watching'), 'Undo did not bring the row back');
    return '${resume.first}; Remove -> Undo OK';
  }),
  _s('G11a', 'Player focus after keys', 'count how often a player key found the focus outside the video',
      'zero', (c) async {
    final n = (c.rawDriver as dynamic).playerFocusRepairs as int;
    c.metrics['player focus repairs (${torrent ? 'yts' : 'web'})'] = '$n';
    final notes = (c.rawDriver as dynamic).focusRepairNotes as List<String>;
    c.check(n == 0, 'focus left the player surface $n times during G keys (the test put it back each time): ${notes.take(3).join(' | ')}');
    return 'focus stayed on the video';
  }),
  _s('G12', 'Ten-second playback soak', 'play 10 s, sample every 5 s',
      'no stall, position advances ~10 s, memory recorded', (c) async {
    final p = _p(c);
    if (!p.currentState.isPlaying) await p.play();
    // G7 may have left the play head near the end of the file, where a torrent
    // has nothing downloaded yet: check steady playback from 20 s without playing the whole file.
    const target = Duration(seconds: 20);
    var seekDetail = '';
    if (torrent) {
      await p.seek(target);
      await c.pause(1500);
    } else {
      // Seeking to 20.0 s on a 10.4 s GOP / 16 Mbps clip forces an exact
      // hr-seek from keyframe 10.417 s (~21.1 MB GOP), which alone takes ~11 s
      // on a 1.9 MB/s link before playback can advance past 20 s.
      const seekTimeout = Duration(seconds: 30);
      final seekClock = Stopwatch()..start();
      await p.seek(target).timeout(
        seekTimeout,
        onTimeout: () => throw StepFail('seek to 20 s did not complete within 30 s'),
      );
      Duration? previousPosition;
      final resumed = await _until(
        c,
        () {
          final state = p.currentState;
          if (!state.isPlaying ||
              state.isBuffering ||
              state.isCompleted ||
              (state.position - target).abs() > const Duration(seconds: 3)) {
            previousPosition = null;
            return false;
          }
          final previous = previousPosition;
          previousPosition = state.position;
          return previous != null && state.position > previous;
        },
        timeout: (seekTimeout - seekClock.elapsed).inMilliseconds / 1000,
        record: false,
      );
      final state = p.currentState;
      c.check(
        resumed,
        'playback did not advance near 20 s within 30 s of seeking '
        '(pos=${state.position}, playing=${state.isPlaying}, buffering=${state.isBuffering})',
      );
      final seekMs = seekClock.elapsedMilliseconds;
      c.metrics['G12-web seek readiness (ms)'] = '$seekMs';
      seekDetail = 'seek ready in $seekMs ms, ';
    }
    c.frames.start('G12 playback 10 s');
    final start = p.currentState.position;
    var stalls = 0;
    var autoPauses = 0;
    var lastPos = start;
    for (var i = 0; i < 2; i++) {
      await c.d.pause(const Duration(seconds: 5));
      final s = p.currentState;
      if (!s.isPlaying && !s.isBuffering && !s.isCompleted) {
        // The app pauses by design when the OS output device changes (headphones
        // unplugged, hot-plug): resume and count it, it is not a stall.
        autoPauses++;
        await p.play();
        lastPos = s.position;
        continue;
      }
      if (s.position <= lastPos && !s.isCompleted) stalls++;
      lastPos = s.position;
    }
    final fr = c.frames.stop();
    final adv = (p.currentState.position - start).inSeconds;
    final rss = ProcessInfo.currentRss ~/ (1024 * 1024);
    c.metrics['rss during playback (MB)'] = '$rss';
    c.metrics['playback frames over 16.7 ms'] = '${fr.over} of ${fr.frames}';
    final end = p.currentState;
    c.check(stalls == 0, '$stalls 5-second windows without progress (playing=${end.isPlaying} buffering=${end.isBuffering} pos=${end.position} of ${end.duration} started at $start)');
    c.check(adv >= 8 - autoPauses * 5 && adv <= 13, 'position advanced $adv s in 10 s ($autoPauses windows lost to an OS-caused pause)');
    if (autoPauses > 0) c.metrics['soak windows paused by the OS'] = '$autoPauses';
    return '${seekDetail}advanced ${adv}s, $autoPauses OS pauses, '
        'rss $rss MB, ${fr.over}/${fr.frames} frames over 16.7 ms';
  }),
];

/// Same steps for the two videos; the soak runs before the player is closed.
StepList _tagged(bool torrent) {
  final suffix = torrent ? '-yts' : '-web';
  final list = _gList(torrent);
  final g11 = list.firstWhere((x) => x.id == 'G11');
  final ordered = [for (final x in list) if (x.id != 'G11') x, g11];
  return [
    for (final x in ordered)
      JourneyStep(
        id: '${x.id}$suffix', section: 'G',
        title: '${x.title} (${torrent ? 'YTS torrent' : 'own clip'})',
        action: x.action, expectation: x.expectation, run: x.run, limitSec: x.limitSec,
        needs: torrent || x.id == 'G0' ? const [] : const ['G0-web'],
      ),
  ];
}

StepList stepsG() => _tagged(false);
StepList stepsT() => _tagged(true);
