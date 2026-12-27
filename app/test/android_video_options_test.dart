import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/player_settings.dart';

void main() {
  late SettingsValues values;
  setUp(() {
    values = SettingsValues(MemorySettingsStore());
  });
  tearDown(() => values.dispose());

  // media_kit starts every Android emulator with hwdec=no, Kodi's default is
  // MediaCodec on (android_reference 2.1): Android always writes hwdec.
  test('Android always applies the hardware decoding default at open', () {
    final android = changedEngineSettings(values, os: 'android');
    expect(
      android,
      containsAll({
        settingById('video.hwdec'),
        settingById('video.pixelFormat'),
        settingById('video.toneMapping'),
      }),
    );
    expect(
      engineOptionsFor(values, scope: android, os: 'android'),
      containsPair('hwdec', 'mediacodec'),
    );
    final options = engineOptionsFor(values, scope: android, os: 'android');
    expect(options['vd-lavc-software-fallback'], 'yes');
    expect(options['vf'], '');
    expect(options['tone-mapping'], 'auto');
    expect(changedEngineSettings(values, os: 'linux'), {
      settingById('playback.networkTimeout'),
      settingById('playback.cachePreset'),
    });
    expect(
      changedEngineSettings(values, os: 'macos'),
      containsAll({
        settingById('video.hwdec'),
        settingById('video.pixelFormat'),
        settingById('video.toneMapping'),
      }),
    );
    expect(
      engineOptionsFor(
        values,
        scope: changedEngineSettings(values, os: 'macos'),
        os: 'macos',
      ),
      containsPair('hwdec', 'videotoolbox'),
    );
  });

  test(
    'Android CPU filters select hardware copy at open and on live edits',
    () async {
      await values.write(settingById('video.pixelFormat'), 'nv12');
      final open = engineOptionsFor(
        values,
        scope: changedEngineSettings(values, os: 'android'),
        os: 'android',
      );
      expect(open['hwdec'], 'mediacodec-copy');
      expect(open['vf'], 'format=nv12');
      final live = engineOptionsFor(
        values,
        scope: {settingById('video.pixelFormat')},
        os: 'android',
      );
      expect(live['hwdec'], 'mediacodec-copy');
      expect(live['vf'], 'format=nv12');
      expect(
        live.keys.toList().indexOf('hwdec'),
        lessThan(live.keys.toList().indexOf('vf')),
      );

      await values.reset(settingById('video.pixelFormat'));
      final reset = engineOptionsFor(
        values,
        scope: {settingById('video.pixelFormat')},
        os: 'android',
      );
      expect(reset['hwdec'], 'mediacodec');
      expect(reset['vf'], '');
      expect(
        reset.keys.toList().indexOf('vf'),
        lessThan(reset.keys.toList().indexOf('hwdec')),
      );
      await values.write(settingById('video.chroma'), '4:4:4');
      final chroma = engineOptionsFor(
        values,
        scope: {settingById('video.chroma')},
        os: 'android',
      );
      expect(chroma['hwdec'], 'mediacodec-copy');
      expect(chroma['vf'], 'format=yuv444p');
      await values.write(settingById('video.decoder'), 'software');
      expect(
        engineOptionsFor(
          values,
          scope: {settingById('video.chroma')},
          os: 'android',
        )['hwdec'],
        'no',
      );
      expect(
        engineOptionsFor(
          values,
          scope: {settingById('video.chroma')},
          os: 'macos',
        ),
        {
          'vd-lavc-software-fallback': 'yes',
          'hwdec': 'no',
          'vf': 'format=yuv444p',
        },
      );
      expect(
        engineOptionsFor(
          values,
          scope: {settingById('video.chroma')},
          os: 'linux',
        ),
        {'vf': 'format=yuv444p'},
      );
    },
  );

  test('Android hardware decoding choices still map to mpv', () async {
    await values.write(settingById('video.hwdec'), 'Off');
    expect(
      engineOptionsFor(
        values,
        scope: changedEngineSettings(values, os: 'android'),
        os: 'android',
      ),
      containsPair('hwdec', 'no'),
    );
    await values.write(settingById('video.hwdec'), 'Auto');
    await values.write(settingById('video.decoder'), 'software');
    expect(
      engineOptionsFor(
        values,
        scope: changedEngineSettings(values, os: 'android'),
        os: 'android',
      )['hwdec'],
      'no',
    );
  });

  test('the default Balanced preset reaches mpv with ~2 minutes read-ahead', () {
    final options = engineOptionsFor(
      values,
      scope: changedEngineSettings(values),
    );
    expect(options['demuxer-readahead-secs'], '120');
    expect(options['demuxer-max-bytes'], '134217728');
    // The start buffer (cache-pause-wait) is not part of the preset.
    expect(options.containsKey('cache-pause-wait'), isFalse);
  });

  test('TV04: tvOS and iOS keep hwdec=videotoolbox with no gpu-api overwrite or vf filter on defaults', () {
    for (final os in ['tvos', 'ios']) {
      final scope = changedEngineSettings(values, os: os);
      final options = engineOptionsFor(values, scope: scope, os: os);
      expect(options['hwdec'], 'videotoolbox', reason: os);
      expect(options.containsKey('gpu-api'), isFalse, reason: os);
      expect(options['vf'], isEmpty, reason: os);
    }
  });
}
