import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:platform_services/platform_services.dart';

class _Service implements AudioOutputService {
  _Service(this.devs, this.ok);
  final List<AudioDevice> devs;
  final Set<String> ok;
  @override
  AudioPlan plan(
    Track track,
    AudioCapabilityModel model, {
    int? channels,
    Set<String>? decoders,
  }) => throw UnimplementedError();
  @override
  Future<List<AudioDevice>> devices() async => devs;
  @override
  Future<AudioNegotiation> negotiate(AudioStreamSpec s) async =>
      AudioNegotiation(
        passthrough: ok.contains(s.codec),
        requestedPassthrough: true,
        fallbackReason: ok.contains(s.codec) ? null : 'no ${s.codec}',
        deviceId: '1',
      );
}

AudioCapabilityModel m(AudioLink l) =>
    AudioCapabilityModel(link: l, deviceFormats: {...AudioFormat.values});

void main() {
  for (final selected in ['hdmi', 'speaker', 'missing', 'auto']) {
    test('detect selected $selected independently of default output', () async {
      final model = await detectAudioCapability(
        _Service([
          AudioDevice(id: 'hdmi', name: 'TV', kind: AudioDeviceKind.hdmi,
              isCurrent: selected == 'speaker'),
          AudioDevice(id: 'speaker', name: 'Speakers', kind: AudioDeviceKind.speaker,
              isCurrent: selected != 'speaker'),
        ], {'ac3'}),
        deviceId: selected,
      );
      expect(model.link, selected == 'hdmi' ? AudioLink.hdmiEarc : AudioLink.pcmOnly);
      expect(model.formats, selected == 'hdmi' ? {AudioFormat.ac3} : isEmpty);
    });
  }
  test(
    'link table: a receiver reporting everything is limited by the link',
    () {
      expect(m(AudioLink.hdmiEarc).formats, AudioFormat.values.toSet());
      expect(m(AudioLink.hdmiEarc).maxPcmChannels, 8);
      expect(m(AudioLink.arc).formats, {
        AudioFormat.ac3,
        AudioFormat.eac3,
        AudioFormat.dts,
      });
      expect(m(AudioLink.arc).maxPcmChannels, 2);
      expect(m(AudioLink.optical).formats, {AudioFormat.ac3, AudioFormat.dts});
      expect(m(AudioLink.optical).maxPcmChannels, 2);
      expect(m(AudioLink.pcmOnly).formats, isEmpty);
    },
  );

  test('device formats the receiver lacks are not allowed', () {
    final model = AudioCapabilityModel(
      link: AudioLink.hdmiEarc,
      deviceFormats: {AudioFormat.ac3},
    );
    expect(model.formats, {AudioFormat.ac3});
  });

  test('detect: HDMI current device with AC3/E-AC3 physical formats', () async {
    final model = await detectAudioCapability(
      _Service(
        [
          AudioDevice(
            id: '2',
            name: 'Speakers',
            kind: AudioDeviceKind.speaker,
          ),
          AudioDevice(
            id: '1',
            name: 'TV',
            kind: AudioDeviceKind.hdmi,
            isCurrent: true,
          ),
        ],
        {'ac3', 'eac3'},
      ),
    );
    expect(model.link, AudioLink.hdmiEarc);
    expect(model.formats, {AudioFormat.ac3, AudioFormat.eac3});
  });

  test('detect: non-HDMI, or no current device, is PCM only', () async {
    final speaker = await detectAudioCapability(
      _Service(
        [
          AudioDevice(
            id: '1',
            name: 'Speakers',
            kind: AudioDeviceKind.speaker,
            isCurrent: true,
          ),
        ],
        {'ac3'},
      ),
    );
    expect(speaker.link, AudioLink.pcmOnly);
    expect(speaker.formats, isEmpty);
    final none = await detectAudioCapability(_Service([], {'ac3'}));
    expect(none.link, AudioLink.pcmOnly);
  });

  test('S22: detectAudioCapability probes formats concurrently, not sequentially', () async {
    var active = 0;
    var peakActive = 0;
    final channel = _ProbeChannel(
      onInvoke: (method, args) async {
        if (method == PlatformMethods.audioDevices) {
          return {
            'os': 'android',
            'devices': [
              {
                'id': 'hdmi',
                'name': 'TV',
                'kind': 'hdmi',
                'isCurrent': true,
              },
            ],
          };
        }
        if (method == PlatformMethods.audioNegotiate) {
          active++;
          if (active > peakActive) peakActive = active;
          await Future<void>.delayed(const Duration(milliseconds: 25));
          active--;
          final codec = (args as Map)['codec'];
          final ok = codec == 'ac3' || codec == 'eac3';
          return {
            'passthrough': ok,
            'deviceId': 'hdmi',
            if (!ok) 'fallbackReason': 'sink does not accept $codec',
          };
        }
        return null;
      },
    );
    final service = AudioOutputServiceImpl(channel: channel);
    addTearDown(service.dispose);
    final model = await detectAudioCapability(service);
    expect(peakActive, greaterThanOrEqualTo(AudioFormat.values.length));
    expect(model.formats, {AudioFormat.ac3, AudioFormat.eac3});
  });

  test('S22: AudioOutputServiceImpl caches probes per route and drops timed-out EAC3 with explicit fallbackReason', () async {
    var deviceCalls = 0;
    var negotiateCalls = 0;
    final events = StreamController<Object?>.broadcast();
    addTearDown(events.close);
    final channel = _ProbeChannel(
      eventsStream: events.stream,
      onInvoke: (method, args) async {
        if (method == PlatformMethods.audioDevices) {
          deviceCalls++;
          return {
            'os': 'macos',
            'devices': [
              {'id': 'hdmi', 'name': 'Receiver', 'kind': 'hdmi', 'isCurrent': true},
            ],
          };
        }
        if (method == PlatformMethods.audioNegotiate) {
          negotiateCalls++;
          final codec = (args as Map)['codec'];
          if (codec == 'eac3') {
            // Simulate hung sink negotiation exceeding probeTimeout.
            await Future<void>.delayed(const Duration(milliseconds: 250));
          }
          return {'passthrough': true, 'deviceId': 'hdmi'};
        }
        return null;
      },
    );
    final service = AudioOutputServiceImpl(
      channel: channel,
      probeTimeout: const Duration(milliseconds: 50),
    );
    addTearDown(service.dispose);

    await service.devices();
    await service.devices();
    expect(deviceCalls, 1, reason: 'same route reuses cached device list');

    const ac3 = AudioStreamSpec(
      codec: 'ac3',
      channels: 6,
      sampleRate: 48000,
      bitDepth: 16,
      requestedPassthrough: true,
    );
    await service.negotiate(ac3);
    await service.negotiate(ac3);
    expect(negotiateCalls, 1, reason: 'same route reuses cached negotiation');

    const eac3 = AudioStreamSpec(
      codec: 'eac3',
      channels: 6,
      sampleRate: 48000,
      bitDepth: 16,
      requestedPassthrough: true,
    );
    final timedOut = await service.negotiate(eac3);
    expect(timedOut.passthrough, isFalse);
    expect(timedOut.fallbackReason, isNotNull);
    expect(timedOut.fallbackReason, contains('timed out'));
    expect(timedOut.fallbackReason, contains('eac3'));

    // Route change invalidates caches.
    events.add({'event': 'audioRouteChanged'});
    await Future<void>.delayed(Duration.zero);
    await service.devices();
    expect(deviceCalls, 2);
  });
}

final class _ProbeChannel implements PlatformChannel {
  _ProbeChannel({
    required this.onInvoke,
    Stream<Object?>? eventsStream,
  }) : _events = eventsStream ?? const Stream<Object?>.empty();

  final Future<Object?> Function(String method, Object? arguments) onInvoke;
  final Stream<Object?> _events;

  @override
  Future<Object?> invoke(String method, [Object? arguments]) =>
      onInvoke(method, arguments);

  @override
  Stream<Object?> get events => _events;

  @override
  Future<void> dispose() async {}
}
