import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

void main() {
  test(
    'cache hole punching and accounting preserve offsets above 4 GiB',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'fs-native-large-offset-',
      );
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/large.partial');
      const block = 64 * 1024;
      const low = block;
      const high = 4 * 1024 * 1024 * 1024 + low;
      final lowBytes = Uint8List(block)..fillRange(0, block, 0x31);
      final highBytes = Uint8List(block)..fillRange(0, block, 0x72);
      final writer = await file.open(mode: FileMode.write);
      try {
        await writer.setPosition(low);
        await writer.writeFrom(lowBytes);
        await writer.setPosition(high);
        await writer.writeFrom(highBytes);
        await writer.flush();
      } finally {
        await writer.close();
      }
      final fs = FsNative();
      expect(fs.allocatedBytes(file.path, offset: high, length: block), block);
      fs.punchHole(file.path, high, block);
      expect(fs.allocatedBytes(file.path, offset: high, length: block), 0);
      expect(fs.allocatedBytes(file.path, offset: low, length: block), block);
      expect(await file.length(), high + block);
      final reader = await file.open();
      try {
        await reader.setPosition(high);
        expect(await reader.read(block), Uint8List(block));
        await reader.setPosition(low);
        expect(await reader.read(block), lowBytes);
      } finally {
        await reader.close();
      }
    },
  );

  test(
    'punchHole frees blocks without changing size; free/allocated report',
    () async {
      final dir = await Directory.systemTemp.createTemp('fs-native-');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/f.bin');
      await file.writeAsBytes(
        Uint8List(8 * 1024 * 1024)..fillRange(0, 8 << 20, 7),
      );
      final fs = FsNative();
      expect(fs.allocatedBytes(file.path), 8 * 1024 * 1024);
      // Unaligned request: rounded inward, so only whole blocks are freed.
      fs.punchHole(file.path, 1024 * 1024 + 100, 4 * 1024 * 1024);
      expect(await file.length(), 8 * 1024 * 1024);
      expect(
        fs.allocatedBytes(
          file.path,
          offset: 1024 * 1024 + 4096,
          length: 4 * 1024 * 1024 - 8192,
        ),
        0,
      );
      expect(
        fs.allocatedBytes(file.path),
        lessThanOrEqualTo(4 * 1024 * 1024 + 8192),
      );
      expect(
        fs.allocatedBytes(file.path, offset: 6 * 1024 * 1024),
        2 * 1024 * 1024,
      );
      expect(fs.freeBytes(dir.path), greaterThan(0));
      expect(
        () => fs.punchHole('${dir.path}/missing', 0, 4096),
        throwsA(isA<FsNativeException>()),
      );
      // The surviving bytes are intact, the punched range reads as zeros.
      final bytes = await file.readAsBytes();
      expect(bytes[0], 7);
      expect(bytes[2 * 1024 * 1024], 0);
    },
  );

  test('setSparse accepts an existing file and rejects a missing path', () async {
    final dir = await Directory.systemTemp.createTemp('fs-native-sparse-');
    addTearDown(() => dir.delete(recursive: true));
    final file = await File('${dir.path}/new.partial').create();
    final fs = FsNative();
    fs.setSparse(file.path);
    expect(await file.length(), 0);
    expect(() => fs.setSparse('${dir.path}/missing.partial'), throwsA(isA<FsNativeException>()));
  });
}
