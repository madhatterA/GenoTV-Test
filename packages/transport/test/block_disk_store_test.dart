import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:transport/transport.dart';

void main() {
  test(
    'BlockDiskStore writes, reads, and evicts across 32-bit off_t danger zones with exact byte fidelity',
    () async {
      final dir = await Directory.systemTemp.createTemp('block-disk-store-');
      addTearDown(() => dir.delete(recursive: true));

      final basePath = '${dir.path}/dlrooz_6.45gib.partial';
      final store = BlockDiskStore(basePath);

      // Every offset in 32-bit signed off_t danger zones (bit 31 set:
      // [2 GiB, 4 GiB), [6 GiB, 8 GiB), plus >10 GiB), including the exact
      // failing 6.45 GiB Android TV offset 6,927,968,755 (0x1_9CF0_0573).
      const gib = 1024 * 1024 * 1024;
      final testCases = <(String, int, int)>[
        ('head-0', 0, 8192),
        ('2GiB+1', 2 * gib + 1, 16384),
        ('3GiB', 3 * gib, 32768),
        ('4GiB-4096-crossing-4GiB', 4 * gib - 4096, 12288),
        ('dlrooz-6.45GiB-tail', 6927968755, 65536),
        ('10GiB+12345-crossing-block', 10 * gib + 4 * 1024 * 1024 - 1024, 4096),
      ];

      final payloads = <int, Uint8List>{};
      for (var i = 0; i < testCases.length; i++) {
        final (label, offset, len) = testCases[i];
        final data = Uint8List.fromList(
          List<int>.generate(len, (j) => (i * 37 + j * 13 + offset) & 0xFF),
        );
        payloads[offset] = data;
        await store.write(offset, data);

        final range = ByteRange(offset, offset + len - 1);
        expect(
          await store.hasRange(range),
          isTrue,
          reason: '$label range should exist after write',
        );

        final readBack = await store.read(offset, len);
        expect(
          readBack,
          equals(data),
          reason: '$label bytes must match exactly',
        );
      }

      // Every physical block file on disk must stay <= blockSize (4 MiB),
      // permanently preventing 32-bit off_t overflow and >4 GiB FAT32 failures.
      final blockFiles = await store.directory
          .list()
          .where((e) => e is File)
          .cast<File>()
          .toList();
      expect(blockFiles, isNotEmpty);
      for (final file in blockFiles) {
        expect(
          await file.length(),
          lessThanOrEqualTo(BlockDiskStore.defaultBlockSize),
          reason: '${file.path} must never exceed blockSize',
        );
      }

      // Evict the block containing 3 GiB and verify it is freed while the
      // 6.45 GiB tail block and 10 GiB block remain intact.
      final evictRange = ByteRange(3 * gib, 3 * gib + BlockDiskStore.defaultBlockSize - 1);
      final freed = await store.evict(evictRange);
      expect(freed, greaterThan(0));
      expect(await store.hasRange(ByteRange(3 * gib, 3 * gib + 1023)), isFalse);
      expect(await store.read(3 * gib, 1024), isEmpty);

      const tailOffset = 6927968755;
      expect(
        await store.read(tailOffset, payloads[tailOffset]!.length),
        equals(payloads[tailOffset]),
      );

      // Full cleanup removes all block files.
      await store.deleteAll();
      expect(await store.exists(), isFalse);
      expect(await store.allocatedBytes(), 0);
    },
  );

  test(
    'HttpSparseSource reads exact bytes at 6.45 GiB tail offset via BlockDiskStore without setPosition overflow',
    () async {
      final dir = await Directory.systemTemp.createTemp('http-sparse-64bit-');
      addTearDown(() => dir.delete(recursive: true));

      const totalBytes = 6928101423; // exact dlrooz 6.45 GiB size
      const tailOffset = 6927968755; // exact failing offset 0x1_9CF0_0573
      const tailLen = 32768;

      final file = File('${dir.path}/dlrooz.partial');
      await file.create();
      final store = BlockDiskStore(file.path);
      final expected = Uint8List.fromList(
        List<int>.generate(tailLen, (i) => (i * 29 + 7) & 0xFF),
      );
      await store.write(tailOffset, expected);

      final source = HttpSparseSource(
        file: file,
        totalBytes: totalBytes,
        available: RangeSet.empty().add(
          ByteRange(tailOffset, tailOffset + tailLen - 1),
        ),
      );
      addTearDown(source.dispose);

      final out = BytesBuilder(copy: false);
      await for (final chunk in source.read(
        ByteRange(tailOffset, tailOffset + tailLen - 1),
      )) {
        out.add(chunk);
      }
      expect(out.takeBytes(), equals(expected));
    },
  );
}
