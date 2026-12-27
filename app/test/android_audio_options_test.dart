import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/player_settings.dart';

void main() {
  late SettingsValues values;
  setUp(() {
    values = SettingsValues(MemorySettingsStore());
  });
  tearDown(() => values.dispose());

  test('Android audio policy restricts formats to the sink with eight PCM channels', () {
    final android = audioPlanOverridesFor(values, os: 'android');
    expect(android.restrictToSinkFormats, isTrue);
    expect(android.pcmChannelLimit, 8);
    for (final os in ['macos']) {
      final other = audioPlanOverridesFor(values, os: os);
      expect(other.restrictToSinkFormats, isFalse);
      expect(other.pcmChannelLimit, isNull);
    }
  });

  test('AudioTrack uses signed 16-bit PCM for every layout', () {
    for (final channels in [2, 6, 8]) {
      final options = audioEngineOptionsFor(
        values,
        os: 'android',
        info: MediaInfo(audioChannels: channels),
      );
      expect(options['ao'], 'audiotrack');
      expect(options['audio-format'], 's16');
      expect(options['audio-device'], 'auto');
    }
  });

  test('Fixed Android sample rate passes the selected rate to mpv', () async {
    await values.write(settingById('audio.outputMode'), 'Fixed');
    await values.write(settingById('audio.sampleRate'), '96000');
    expect(
      audioEngineOptionsFor(values, os: 'android')['audio-samplerate'],
      '96000',
    );
    // Empty device rate list and unknown source rate: 48000 (AudioTrack's mixer rate), mpv resamples.
    await values.write(settingById('audio.outputMode'), 'Optimized');
    expect(
      audioEngineOptionsFor(values, os: 'android')['audio-samplerate'],
      '48000',
    );
  });

  test('Android without a fixed rate always asks mpv for 48000, whatever the source or device says', () {
    final device = AudioDevice(id: 'x', name: 'TV', supportedSampleRates: [44100, 48000, 96000]);
    for (final rate in [null, 22050, 44100, 48000]) {
      final info = rate == null ? null : MediaInfo(audioSampleRate: rate);
      expect(audioEngineOptionsFor(values, os: 'android', info: info)['audio-samplerate'], '48000', reason: '$rate');
      expect(
        audioEngineOptionsFor(values, os: 'android', info: info, device: device)['audio-samplerate'],
        '48000',
        reason: '$rate with device',
      );
    }
  });

  test(
    'Android resampling quality uses the full swresample filter size',
    () async {
      for (final (quality, size, cutoff) in [
        ('Fast', 32, 0.97),
        ('Balanced', 64, 0.985),
        ('High', 256, 1.0),
      ]) {
        await values.write(settingById('audio.resamplingQuality'), quality);
        expect(
          audioEngineOptionsFor(values, os: 'android')['audio-swresample-o'],
          'filter_size=$size,cutoff=$cutoff',
        );
      }
    },
  );

  test('Android AO options preserve the existing non-Android option map', () {
    final macos = audioEngineOptionsFor(values, os: 'macos');
    final ios = audioEngineOptionsFor(values, os: 'ios');
    // macOS CoreAudio omits audio-stream-silence while iOS keeps it.
    expect(macos, isNot(contains('audio-stream-silence')));
    expect(ios['audio-stream-silence'], 'yes');
    expect(
      {
        for (final entry in ios.entries)
          if (entry.key != 'audio-stream-silence') entry.key: entry.value,
      },
      macos,
    );
    expect(macos, isNot(contains('ao')));
    expect(macos, isNot(contains('audio-format')));
    expect(macos['audio-swresample-o'], isEmpty);
    final android = audioEngineOptionsFor(values, os: 'android');
    // Android alone pins an unknown source rate to AudioTrack's 48000 mixer rate.
    expect(android['audio-samplerate'], '48000');
    expect(
      {
        for (final entry in android.entries)
          if (entry.key != 'ao' &&
              entry.key != 'audio-format' &&
              entry.key != 'audio-samplerate' &&
              entry.key != 'audio-swresample-o' &&
              entry.key != 'audio-stream-silence')
            entry.key: entry.value,
      },
      {
        for (final entry in macos.entries)
          if (entry.key != 'audio-samplerate' && entry.key != 'audio-swresample-o') entry.key: entry.value,
      },
    );
  });

  test('iOS plan limits PCM to the AVAudioSession maximum channels', () {
    final six = audioPlanOverridesFor(values, os: 'ios', maxChannels: 6);
    expect(six.pcmChannelLimit, 6);
    expect(six.restrictToSinkFormats, isFalse);
    // Kodi iOS hard-codes a stereo sink until the session says otherwise.
    expect(audioPlanOverridesFor(values, os: 'ios').pcmChannelLimit, 2);
    expect(
      audioPlanOverridesFor(
        values,
        os: 'macos',
        maxChannels: 6,
      ).pcmChannelLimit,
      isNull,
    );
  });

  test('S22: Android pre-open never sends unprobed audio-spdif even when passthrough is Enabled', () async {
    await values.write(settingById('audio.passthrough'), 'Enabled');
    await values.write(settingById('audio.receiver.dolbyDigital'), 'Enabled');
    await values.write(settingById('audio.receiver.ddPlus'), 'Enabled');
    final preOpen = audioEngineOptionsFor(values, os: 'android');
    expect(preOpen['audio-spdif'], isEmpty);

    final probedPlan = AudioPlan(
      step: AudioPlanStep.pcmMulti,
      outputCodec: 'pcm',
      channels: 6,
      lost: ['Atmos'],
      reason: 'eac3 not accepted by the pcmOnly output',
      audioSpdif: '',
      audioChannels: '5.1',
    );
    final postProbe = audioEngineOptionsFor(
      values,
      os: 'android',
      plan: probedPlan,
    );
    expect(postProbe['audio-spdif'], isEmpty);
    expect(postProbe['audio-channels'], '5.1');
    expect(probedPlan.reason, isNotNull);
  });
}
