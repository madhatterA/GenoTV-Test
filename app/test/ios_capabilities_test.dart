import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/ui_bindings.dart';

CapabilityReport _report() => CapabilityReport(
  hardwareDecode: true,
  decoders: const ['h264'],
  hdrOutput: false,
  hdrFormats: const [],
  displayModeSwitching: true,
  audioPassthrough: false,
  passthroughFormats: const [],
  diagnostics: const {},
);

void main() {
  test('iOS matches resolution only; desktop also controls refresh rate', () {
    final ios = availableSettingCapabilities(_report(), os: 'ios');
    expect(ios, contains(SettingCapability.displayModeSwitching));
    expect(ios, isNot(contains(SettingCapability.refreshRateControl)));
    final mac = availableSettingCapabilities(_report(), os: 'macos');
    expect(mac, contains(SettingCapability.refreshRateControl));
  });

  test('tvOS offers refresh control but no passthrough, device or GPU choice', () {
    final tv = availableSettingCapabilities(_report(), os: 'tvos');
    expect(tv, contains(SettingCapability.refreshRateControl));
    expect(tv, isNot(contains(SettingCapability.audioPassthrough)));
    expect(tv, isNot(contains(SettingCapability.audioDeviceSelection)));
    expect(tv, isNot(contains(SettingCapability.gpuBackend)));
  });

  test('only macOS and Windows have a window to put into fullscreen', () {
    for (final os in ['macos', 'windows']) {
      expect(hasDesktopWindow(os), isTrue, reason: os);
      expect(availableSettingCapabilities(_report(), os: os), contains(SettingCapability.desktopWindow));
    }
    for (final os in ['ios', 'tvos', 'android']) {
      expect(hasDesktopWindow(os), isFalse, reason: os);
      expect(availableSettingCapabilities(_report(), os: os), isNot(contains(SettingCapability.desktopWindow)));
    }
  });
}
