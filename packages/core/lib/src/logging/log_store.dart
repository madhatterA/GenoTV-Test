import 'dart:convert';
import 'dart:io';

/// The log files in one folder (`app.log`, rotated `app.<stamp>.log`, per-run `genotv_*.log`): reading the
/// tail, trimming to a total size, clearing. Newest files are kept; the oldest go first.
class LogStore {
  LogStore(this.directory, {this.maxTotalBytes = 30 * 1024 * 1024});

  final Directory directory;
  final int maxTotalBytes;

  static bool isLog(String name) => name.endsWith('.log');

  /// Log files, oldest first (by modification time, then name).
  List<File> files() {
    try {
      if (!directory.existsSync()) return const <File>[];
      final list = <(File, DateTime)>[];
      for (final e in directory.listSync().whereType<File>()) {
        if (!isLog(e.uri.pathSegments.last)) continue;
        try {
          list.add((e, e.lastModifiedSync()));
        } on FileSystemException {
          // A rotated/trimmed file may disappear concurrently.
        }
      }
      list.sort((a, b) {
        final byTime = a.$2.compareTo(b.$2);
        return byTime != 0 ? byTime : a.$1.path.compareTo(b.$1.path);
      });
      return [for (final e in list) e.$1];
    } on FileSystemException {
      return const <File>[];
    }
  }

  int totalBytes() {
    var sum = 0;
    for (final f in files()) {
      try {
        sum += f.lengthSync();
      } on FileSystemException {
        // Ignore vanishing files.
      }
    }
    return sum;
  }

  /// The last [lines] lines across the files, oldest line first.
  Future<List<String>> tail({int lines = 500}) async {
    final out = <String>[];
    for (final file in files().reversed) {
      final text = await file.readAsString(encoding: const Utf8Codec(allowMalformed: true));
      final fileLines = const LineSplitter().convert(text);
      out.insertAll(0, fileLines);
      if (out.length >= lines) break;
    }
    return out.length > lines ? out.sublist(out.length - lines) : out;
  }

  /// Deletes the oldest files until the total fits. When the newest file alone is over the limit, its oldest
  /// lines are dropped instead (the newest data is always kept, never wiped).
  /// Returns the bytes removed.
  Future<int> trim() async {
    var removed = 0;
    final all = files();
    int sizeOf(File file) {
      try {
        return file.lengthSync();
      } on FileSystemException {
        return 0;
      }
    }

    var total = all.fold<int>(0, (sum, f) => sum + sizeOf(f));
    for (var i = 0; i < all.length - 1 && total > maxTotalBytes; i++) {
      final size = sizeOf(all[i]);
      try {
        await all[i].delete();
        total -= size;
        removed += size;
      } on FileSystemException {
        // Skip unreadable/locked files without aborting trim or playback.
      }
    }
    if (total > maxTotalBytes && all.isNotEmpty) {
      final newest = all.last;
      try {
        final bytes = await newest.readAsBytes();
        var start = bytes.length - maxTotalBytes;
        if (start > 0) {
          // Start at the next line so no half line is left at the top.
          final nl = bytes.indexOf(10, start);
          start = nl == -1 ? start : nl + 1;
          await newest.writeAsBytes(bytes.sublist(start), flush: true);
          removed += start;
        }
      } on FileSystemException {
        // Disk errors during diagnostic trimming must never propagate.
      }
    }
    return removed;
  }

  /// Deletes every log file.
  Future<void> clear() async {
    for (final f in files()) {
      try {
        await f.delete();
      } on FileSystemException {
        // Skip vanished/locked files.
      }
    }
  }
}
