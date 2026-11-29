import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:contracts/fakes.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:playback/playback.dart';
import 'package:playback/src/controller/media_kit_playback_controller.dart';
import 'package:playback/src/surface/surface_output.dart';

PlayerLanguage _lang(String code) =>
    playerLanguages.firstWhere((l) => l.code == code);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    final path = Platform.environment['PLAYBACK_LIBMPV'];
    if (path == null || !File(path).existsSync()) {
      throw StateError(
        'PLAYBACK_LIBMPV must name the repo-built app mpv library',
      );
    }
    mk.MediaKit.ensureInitialized(libmpv: path);
  });

  test(
    'preferred languages select the matching tracks of a real clip',
    () async {
      final directory = await Directory.systemTemp.createTemp('preferred-');
      addTearDown(() => directory.delete(recursive: true));
      File('${directory.path}/eng.srt')
          .writeAsStringSync('1\n00:00:00,000 --> 00:00:01,000\nHello\n');
      File('${directory.path}/per.srt')
          .writeAsStringSync('1\n00:00:00,000 --> 00:00:01,000\nسلام\n');
      final clip = File('${directory.path}/clip.mkv');
      final generated = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'color=size=64x64:rate=24:duration=2',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:duration=2',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=880:duration=2',
        '-i',
        '${directory.path}/eng.srt',
        '-i',
        '${directory.path}/per.srt',
        '-map',
        '0:v',
        '-map',
        '1:a',
        '-map',
        '2:a',
        '-map',
        '3:0',
        '-map',
        '4:0',
        '-c:v',
        'mpeg4',
        '-c:a',
        'aac',
        '-c:s',
        'srt',
        '-metadata:s:a:0',
        'language=eng',
        '-metadata:s:a:1',
        'language=per',
        '-metadata:s:s:0',
        'language=eng',
        '-metadata:s:s:1',
        'language=per',
        '-y',
        clip.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());

      final player = mk.Player(
        configuration: const mk.PlayerConfiguration(vo: 'null'),
      );
      final controller = MediaKitPlaybackController(
        logger: MemoryLogger(),
        player: player,
        output: SurfaceOutput(
          attach: () async => throw UnsupportedError('headless track test'),
          texture: () async {},
          logger: MemoryLogger(),
          onError: (error, stack) => fail('Unexpected surface error: $error'),
        ),
      );
      try {
        await controller.open(clip.uri);
        await applyPreferredTracks(
          controller,
          audio: _lang('fa'),
          subtitle: _lang('fa'),
        );
        final tracks = controller.currentState.tracks;
        final selected = controller.currentState.selected;
        String? languageOf(List<Track> list, TrackChoice c) =>
            list.firstWhere((t) => t.id == c.id).language;
        expect(
          tracks.audio.map((t) => t.language),
          containsAll(['eng', 'per']),
        );
        expect(selected.audio.mode, TrackSelectionMode.specific);
        expect(languageOf(tracks.audio, selected.audio), 'per');
        expect(selected.subtitle.mode, TrackSelectionMode.specific);
        expect(languageOf(tracks.subtitle, selected.subtitle), 'per');

        final savedAudio = tracks.audio.firstWhere((t) => t.language == 'eng');
        final savedSubtitle = tracks.subtitle.firstWhere(
          (t) => t.language == 'eng',
        );
        await applyPreferredTracks(
          controller,
          audio: _lang('fa'),
          subtitle: _lang('fa'),
          savedAudioTrackId: savedAudio.id,
          savedSubtitleTrackId: savedSubtitle.id,
        );
        expect(
          controller.currentState.selected.audio,
          TrackChoice.specific(savedAudio.id),
        );
        expect(
          controller.currentState.selected.subtitle,
          TrackChoice.specific(savedSubtitle.id),
        );

        // Missing saved IDs fall back independently to the preferred languages.
        await applyPreferredTracks(
          controller,
          audio: _lang('fa'),
          subtitle: _lang('fa'),
          savedAudioTrackId: 'missing',
          savedSubtitleTrackId: 'missing',
        );
        expect(controller.currentState.selected, selected);

        // Saved choices are restored even when no language default is set.
        await applyPreferredTracks(
          controller,
          savedAudioTrackId: savedAudio.id,
          savedSubtitleTrackId: savedSubtitle.id,
        );
        final restored = controller.currentState.selected;
        expect(restored.audio, TrackChoice.specific(savedAudio.id));
        expect(restored.subtitle, TrackChoice.specific(savedSubtitle.id));

        // No Arabic track: the current choice is left alone.
        await applyPreferredTracks(controller, audio: _lang('ar'));
        expect(controller.currentState.selected, restored);
      } finally {
        await controller.dispose();
      }
    },
  );

  Future<(MediaKitPlaybackController, File)> clipWith(
    Directory directory, {
    required bool audio,
  }) async {
    File('${directory.path}/eng.srt')
        .writeAsStringSync('1\n00:00:00,000 --> 00:00:01,000\nHello\n');
    File('${directory.path}/per.srt')
        .writeAsStringSync('1\n00:00:00,000 --> 00:00:01,000\nسلام\n');
    final clip = File('${directory.path}/clip.mkv');
    final generated = await Process.run('ffmpeg', [
      '-v', 'error',
      '-f', 'lavfi', '-i', 'color=size=64x64:rate=24:duration=2',
      '-f', 'lavfi', '-i', 'sine=frequency=440:duration=2',
      '-i', '${directory.path}/eng.srt',
      '-i', '${directory.path}/per.srt',
      '-map', '0:v', if (audio) ...['-map', '1:a'], '-map', '2:0', '-map', '3:0',
      '-c:v', 'mpeg4', '-c:a', 'aac', '-c:s', 'srt',
      if (audio) ...['-metadata:s:a:0', 'language=eng'],
      '-metadata:s:s:0', 'language=eng',
      '-metadata:s:s:1', 'language=per',
      '-y', clip.path,
    ]);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    final controller = MediaKitPlaybackController(
      logger: MemoryLogger(),
      player: mk.Player(
        configuration: const mk.PlayerConfiguration(vo: 'null'),
      ),
      output: SurfaceOutput(
        attach: () async => throw UnsupportedError('headless track test'),
        texture: () async {},
        logger: MemoryLogger(),
        onError: (error, stack) => fail('Unexpected surface error: $error'),
      ),
    );
    return (controller, clip);
  }

  test('an explicit subtitle pick before the default pass is kept', () async {
    final directory = await Directory.systemTemp.createTemp('preferred-');
    addTearDown(() => directory.delete(recursive: true));
    final (controller, clip) = await clipWith(directory, audio: true);
    try {
      await controller.open(clip.uri);
      await controller.state.firstWhere((s) => s.tracks.subtitle.length == 2);
      final tracks = controller.currentState.tracks;
      final per = tracks.subtitle.firstWhere((t) => t.language == 'per');
      final sel = controller.currentState.selected;
      await controller.selectTrack(
        TrackSelection(
          video: sel.video,
          audio: sel.audio,
          subtitle: TrackChoice.specific(per.id),
        ),
      );
      await applyPreferredTracks(
        controller,
        audio: _lang('en'),
        subtitle: _lang('en'),
      );
      expect(
        controller.currentState.selected.subtitle,
        TrackChoice.specific(per.id),
      );
      final eng = tracks.audio.firstWhere((t) => t.language == 'eng');
      expect(
        controller.currentState.selected.audio,
        TrackChoice.specific(eng.id),
      );
    } finally {
      await controller.dispose();
    }
  });

  test('a file without audio applies the defaults once tracks are known',
      () async {
    // Video plus one subtitle, no audio. (Headless libmpv publishes no track
    // list for a video-only file without a video surface, so a fake is used.)
    final fake = FakePlaybackController();
    const video = Track(id: '1', type: TrackType.video);
    final done = applyPreferredTracks(fake, subtitle: _lang('fa'));
    var finished = false;
    unawaited(done.then((_) => finished = true));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(finished, isFalse, reason: 'waits for the track list');
    fake.setTracks(
      const TrackList(
        video: [video],
        audio: [],
        subtitle: [Track(id: '2', type: TrackType.subtitle, language: 'per')],
      ),
    );
    await done.timeout(const Duration(seconds: 5));
    expect(fake.currentState.selected.subtitle, TrackChoice.specific('2'));
  });
}
