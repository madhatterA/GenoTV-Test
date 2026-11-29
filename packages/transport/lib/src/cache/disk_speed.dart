import 'dart:io';
import 'dart:typed_data';

import 'package:core/core.dart';

const int _mib = 1024 * 1024;
const int _probeBytes = 64 * _mib;
const int _chunkBytes = 4 * _mib;

/// Measures how fast the cache volume writes, once per cache directory. The
/// result (MB/s as text) lives in `<cacheDir>/.disk_speed`; wiping the
/// directory makes the next start measure again. Neither this file nor the
/// probe file is ever counted or deleted as media (the cache only owns
/// `*.partial`, `aria2-window-*` and torrent paths named by a record).
class DiskSpeedProbe {
  DiskSpeedProbe(this.dir, this._logger);

  final Directory dir;
  final AppLogger _logger;

  File get _result => File('${dir.path}/.disk_speed');
  File get _probe => File('${dir.path}/.disk_speed_probe');

  /// Stored write speed in bytes per second; null when never measured or
  /// the file does not hold a number.
  Future<int?> stored() async {
    if (!await _result.exists()) return null;
    final mbs = double.tryParse((await _result.readAsString()).trim());
    return mbs == null || mbs <= 0 ? null : (mbs * _mib).round();
  }

  /// Measures when nothing is stored yet and at least 1 GiB is [free].
  /// Returns the speed in bytes per second, or null when it did not run.
  Future<int?> ensure({required int free}) async {
    final known = await stored();
    if (known != null || free < 1024 * _mib) return known;
    final chunk = Uint8List(_chunkBytes);
    final clock = Stopwatch()..start();
    final file = await _probe.open(mode: FileMode.write);
    try {
      for (var written = 0; written < _probeBytes; written += _chunkBytes) {
        await file.writeFrom(chunk);
      }
      await file.flush();
    } finally {
      clock.stop();
      await file.close();
      if (await _probe.exists()) await _probe.delete();
    }
    final seconds = clock.elapsedMicroseconds / 1e6;
    final mbs = (_probeBytes / _mib) / (seconds <= 0 ? 1e-6 : seconds);
    await _result.writeAsString(mbs.toStringAsFixed(1), flush: true);
    _logger.info('Storage: disk write speed ${mbs.toStringAsFixed(1)} MB/s');
    return (mbs * _mib).round();
  }
}
