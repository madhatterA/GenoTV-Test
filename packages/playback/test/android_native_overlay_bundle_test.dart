import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

void main() {
  const architectures = <String, (int, int)>{
    'arm64-v8a': (2, 183),
    'armeabi-v7a': (1, 40),
    'x86_64': (2, 62),
  };

  for (final entry in architectures.entries) {
    test('${entry.key} ships native overlay and bitmap subtitle support', () {
      final directory = Directory(
        '../media_kit_libs_android_video/android/src/main/jniLibs/${entry.key}',
      );
      final bytes = File('${directory.path}/libmpv.so').readAsBytesSync();
      expect(bytes.take(4), [0x7f, 0x45, 0x4c, 0x46]);
      expect(bytes[4], entry.value.$1);
      expect(bytes[5], 1); // Little endian on each supported Android ABI.
      expect(
        ByteData.sublistView(bytes).getUint16(18, Endian.little),
        entry.value.$2,
      );
      final strings = String.fromCharCodes(bytes);
      for (final marker in [
        'overlay-surface',
        'overlay: software OSD drawing failed',
        'overlay: posted %d items',
        'overlay cleanup: cleared on uninit',
        'overlay cleanup: post failed',
        'pgssub',
        'dvdsub',
        'dvbsub',
      ]) {
        expect(
          strings.contains(marker),
          isTrue,
          reason: 'Native marker: $marker',
        );
      }
      for (final missing in ['pp_free_context', 'pp_postprocess']) {
        expect(strings.contains(missing), isFalse,
            reason: '$missing is referenced but no Android library provides it (APP-01)');
      }
      final build = File('${directory.path}/BUILD.txt').readAsStringSync();
      expect(build, contains('android-mediacodec-overlay.patch'));
      for (final flag in [
        'CONFIG_PGSSUB_DECODER',
        'CONFIG_DVDSUB_DECODER',
        'CONFIG_DVBSUB_DECODER',
        'CONFIG_SUP_DEMUXER',
        'CONFIG_SWSCALE_ALPHA',
      ]) {
        expect(build, contains('#define $flag 1'));
      }
    });
  }
}
