import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:contracts/contracts.dart';

/// Fixed-size block disk cache for HTTP media streams.
///
/// Stores cached byte ranges in fixed-size block files (`b_<index>.blk`) under
/// `<basePath>.blocks/`, where `blockIndex = offset ~/ blockSize` and
/// `offsetInBlock = offset % blockSize`.
///
/// Because every file offset is strictly `< blockSize` (`4 MiB`), this
/// permanently eliminates:
/// 1. 32-bit signed `off_t` / `lseek` overflow in `dart:io`'s
///    `RandomAccessFile.setPosition` on 32-bit ARM (`armeabi-v7a`) and 32-bit
///    x86 devices whenever bit 31 of a logical stream offset is set
///    (`[2 GiB, 4 GiB)`, `[6 GiB, 8 GiB)`, etc.).
/// 2. Sparse-file and >4 GiB single-file limitations on FAT32/exFAT/eMMC TV
///    storage.
final class BlockDiskStore {
  BlockDiskStore(this.basePath, {this.blockSize = defaultBlockSize})
    : assert(blockSize > 0 && blockSize <= maxSafeBlockSize);

  /// Default block size (`4 MiB`): matches disk eviction batch granularity and
  /// keeps every file offset well beneath the 32-bit signed `off_t` boundary.
  static const int defaultBlockSize = 4 * 1024 * 1024;

  /// Hard upper bound (`64 MiB`) to guarantee no block file offset ever
  /// approaches 2 GiB on any 32-bit platform.
  static const int maxSafeBlockSize = 64 * 1024 * 1024;

  /// Suffix appended to [basePath] for the directory storing block files.
  static const String directorySuffix = '.blocks';

  final String basePath;
  final int blockSize;

  Directory get directory => Directory('$basePath$directorySuffix');

  File blockFile(int blockIndex) => File('${directory.path}/b_$blockIndex.blk');

  bool existsSync() => directory.existsSync();

  Future<bool> exists() => directory.exists();

  Future<void> ensureCreated() async {
    if (!await directory.exists()) {
      await directory.create(recursive: true);
    }
  }

  /// Writes [bytes] starting at logical stream [offset], splitting across
  /// [blockSize] boundaries so every [RandomAccessFile.setPosition] call is
  /// strictly `< blockSize`.
  Future<void> write(int offset, Uint8List bytes) async {
    if (offset < 0) throw RangeError.value(offset, 'offset');
    if (bytes.isEmpty) return;
    await ensureCreated();
    var pos = offset;
    var srcOffset = 0;
    var remaining = bytes.length;
    while (remaining > 0) {
      final blockIndex = pos ~/ blockSize;
      final offsetInBlock = pos % blockSize;
      assert(offsetInBlock >= 0 && offsetInBlock < blockSize);
      final count = math.min(remaining, blockSize - offsetInBlock);
      final file = blockFile(blockIndex);
      final raf = await file.open(mode: FileMode.writeOnlyAppend);
      try {
        await raf.setPosition(offsetInBlock);
        await raf.writeFrom(bytes, srcOffset, srcOffset + count);
        await raf.flush();
      } finally {
        await raf.close();
      }
      pos += count;
      srcOffset += count;
      remaining -= count;
    }
  }

  /// Reads up to [length] bytes starting at logical stream [offset].
  ///
  /// Returns fewer than [length] bytes if a block file is missing or shorter
  /// than expected (allowing callers to detect short reads and re-fetch).
  Future<Uint8List> read(int offset, int length) async {
    if (offset < 0) throw RangeError.value(offset, 'offset');
    if (length <= 0) return Uint8List(0);
    final builder = BytesBuilder(copy: false);
    var pos = offset;
    var remaining = length;
    while (remaining > 0) {
      final blockIndex = pos ~/ blockSize;
      final offsetInBlock = pos % blockSize;
      assert(offsetInBlock >= 0 && offsetInBlock < blockSize);
      final count = math.min(remaining, blockSize - offsetInBlock);
      final file = blockFile(blockIndex);
      RandomAccessFile raf;
      try {
        raf = await file.open(mode: FileMode.read);
      } on PathNotFoundException {
        break;
      }
      try {
        await raf.setPosition(offsetInBlock);
        final chunk = await raf.read(count);
        if (chunk.isNotEmpty) builder.add(chunk);
        if (chunk.length < count) break;
      } finally {
        await raf.close();
      }
      pos += count;
      remaining -= count;
    }
    return builder.takeBytes();
  }

  /// Returns `true` when every block overlapping [range] exists on disk and
  /// has sufficient length to cover the required slice of [range].
  Future<bool> hasRange(ByteRange range) async {
    if (range.start < 0 || range.endInclusive < range.start) return false;
    final firstBlock = range.start ~/ blockSize;
    final lastBlock = range.endInclusive ~/ blockSize;
    for (var b = firstBlock; b <= lastBlock; b++) {
      final file = blockFile(b);
      if (!await file.exists()) return false;
      final requiredEndInBlock = b == lastBlock
          ? range.endInclusive % blockSize
          : blockSize - 1;
      if (await file.length() <= requiredEndInBlock) return false;
    }
    return true;
  }

  /// Deletes every block file fully contained within [range] and returns the
  /// number of bytes freed.
  Future<int> evict(ByteRange range) async {
    if (range.start < 0 || range.endInclusive < range.start) return 0;
    final firstBlock = range.start ~/ blockSize;
    final lastBlock = range.endInclusive ~/ blockSize;
    var freed = 0;
    for (var b = firstBlock; b <= lastBlock; b++) {
      final blockStart = b * blockSize;
      final blockEnd = blockStart + blockSize - 1;
      if (blockStart >= range.start && blockEnd <= range.endInclusive) {
        final file = blockFile(b);
        try {
          if (await file.exists()) {
            freed += await file.length();
            await file.delete();
          }
        } on PathNotFoundException {
          // Already deleted.
        }
      }
    }
    return freed;
  }

  /// Total bytes currently stored across all block files in [directory].
  Future<int> allocatedBytes() async {
    if (!await directory.exists()) return 0;
    var total = 0;
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is File) {
          try {
            total += await entity.length();
          } on PathNotFoundException {
            // Concurrent eviction.
          }
        }
      }
    } on PathNotFoundException {
      return 0;
    }
    return total;
  }

  /// Deletes the entire block directory recursively.
  Future<void> deleteAll() async {
    try {
      if (await directory.exists()) {
        await directory.delete(recursive: true);
      }
    } on PathNotFoundException {
      // Already removed.
    }
  }
}
