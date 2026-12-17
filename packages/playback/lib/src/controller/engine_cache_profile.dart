import 'dart:io';
import 'dart:math' as math;

/// Implemented by the app so playback does not depend on transport.
abstract interface class EngineCacheOwner {
  int reserve({required bool transport, required int requested});
  void close();
}

/// Full per-open option set. Never inherit a larger limit from an earlier file.
final class EngineCacheProfile {
  EngineCacheProfile(
    this.uri,
    this.bytes,
    Map<String, String> options, {
    this.totalRamBytes,
  }) : _options = {
         for (final entry in options.entries)
           if (_keys.contains(entry.key)) entry.key: entry.value,
       } {
    if (bytes < minimumBytes) {
      throw StateError('Insufficient memory for the playback queue');
    }
  }

  static const minimumBytes = 1024 * 1024;

  /// Devices with physical RAM at or below 2.5 GiB cap mpv's demuxer cache when
  /// reading through the local transport server to avoid double-buffering RAM.
  static const lowRamThresholdBytes = 2560 * minimumBytes;

  /// Hard ceiling on `demuxer-max-bytes + demuxer-max-back-bytes` for
  /// transport-backed streams on low-RAM devices (24 MiB).
  static const lowRamTransportMaxBytes = 24 * minimumBytes;

  static const _keys = {
    'cache',
    'cache-on-disk',
    'cache-pause',
    'cache-pause-wait',
    'cache-secs',
    'demuxer-readahead-secs',
    'demuxer-max-bytes',
    'demuxer-max-back-bytes',
  };

  static bool managed(String name) => _keys.contains(name.split('/').last);
  static bool viaTransport(Uri uri) =>
      const {'127.0.0.1', '::1', 'localhost'}.contains(uri.host);
  static bool isLowRam(int? totalRamBytes) =>
      totalRamBytes != null &&
      totalRamBytes > 0 &&
      totalRamBytes <= lowRamThresholdBytes;

  /// Best-effort OS physical RAM probe on Linux/Android (`/proc/meminfo`).
  static int? detectTotalRamBytes() {
    if (!Platform.isAndroid && !Platform.isLinux) return null;
    try {
      final file = File('/proc/meminfo');
      if (!file.existsSync()) return null;
      for (final line in file.readAsLinesSync()) {
        if (line.startsWith('MemTotal:')) {
          final match = RegExp(r'(\d+)').firstMatch(line);
          if (match != null) return int.parse(match.group(1)!) * 1024;
          break;
        }
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  final Uri uri;
  final int bytes;
  final int? totalRamBytes;
  final Map<String, String> _options;

  EngineCacheProfile update(Map<String, String> options) =>
      EngineCacheProfile(
        uri,
        bytes,
        {..._options, ...options},
        totalRamBytes: totalRamBytes,
      );

  num _limit(String key, num maximum) {
    final parsed = num.tryParse(_options[key] ?? '');
    return parsed == null || !parsed.isFinite || parsed < 0
        ? maximum
        : math.min(maximum, parsed);
  }

  late final Map<String, String> properties = _resolve();

  Map<String, String> _resolve() {
    final local = uri.isScheme('file');
    final transport = viaTransport(uri);
    final effectiveBytes = transport && isLowRam(totalRamBytes)
        ? math.min(bytes, lowRamTransportMaxBytes)
        : bytes;
    final back = effectiveBytes ~/ 5;
    final seconds = local
        ? 0
        : effectiveBytes <= 12 * minimumBytes
        ? 4
        : effectiveBytes <= 16 * minimumBytes
        ? 6
        : 10;
    final ahead = math.min(
      _limit('cache-secs', seconds),
      _limit('demuxer-readahead-secs', seconds),
    );
    return Map.unmodifiable({
      'cache-on-disk': 'no',
      'cache': local ? 'no' : 'yes',
      'cache-pause': local || transport ? 'no' : 'yes',
      'cache-pause-wait': _options.containsKey('cache-pause-wait')
          ? '${_limit('cache-pause-wait', math.max(1, ahead))}'
          : '1',
      'cache-secs': '$ahead',
      'demuxer-readahead-secs': '$ahead',
      'demuxer-max-bytes':
          '${_limit('demuxer-max-bytes', effectiveBytes - back).floor()}',
      'demuxer-max-back-bytes':
          '${_limit('demuxer-max-back-bytes', back).floor()}',
    });
  }

  String? mismatch(Map<String, String> actual) {
    for (final entry in properties.entries) {
      final value = actual[entry.key];
      if (value == entry.value) continue;
      if (value == null ||
          num.tryParse(value) == null ||
          num.tryParse(value) != num.tryParse(entry.value)) {
        return entry.key;
      }
    }
    return null;
  }
}
