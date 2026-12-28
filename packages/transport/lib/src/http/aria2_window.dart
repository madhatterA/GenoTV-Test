import 'dart:async';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import '../cache/fs_native.dart';
import '../cache/range_ops.dart';
import '../open_timing.dart';
import 'block_disk_store.dart';
import 'http_options.dart';
import 'origin_lane.dart';

export 'origin_lane.dart' show OriginRateLimited;

/// Loopback slice server used to seek: aria2 has no HTTP offset-priority call
/// (aria2.h exposes only queue-position changePosition), so the wanted slice is
/// presented to aria2 as its own file, served from the origin via a Range request.
class Aria2Window {
  Aria2Window(
    this.spec,
    this.range,
    this.total,
    this.directory,
    this.server,
    this.options,
    this.timing,
    this.priority,
    this.logger, [
    this.onAnswer,
  ]);
  final SourceSpec spec;
  final ByteRange range;
  final int total;
  final Directory directory;
  final HttpServer server;
  TransportOptions options;

  /// Which turn in the origin lane the window's next piece takes (a [LanePriority]).
  final int Function(int next) priority;
  final AppLogger? logger;
  final OpenTiming? timing;
  final void Function(OriginAnswer)? onAnswer;
  int? gid;
  Object? failure;
  bool _closed = false;
  final _abort = RequestCancelToken();
  void interrupt() => _abort.cancel();
  RangeSet copied = RangeSet.empty();
  File get file => File('${directory.path}/window.bin');
  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/window');

  static Future<Aria2Window> open(
    SourceSpec spec,
    ByteRange range,
    int total,
    Directory cache, [
    TransportOptions options = const TransportOptions(),
    OpenTiming? timing,
    int Function(int next)? priority,
    AppLogger? logger,
    void Function(OriginAnswer)? onAnswer,
  ]) async {
    final directory = await cache.createTemp('aria2-window-');
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final window = Aria2Window(
        spec,
        range,
        total,
        directory,
        server,
        options,
        timing,
        priority ?? (_) => LanePriority.readAhead,
        logger,
        onAnswer,
      );
      server.listen(window._serve);
      return window;
    } catch (_) {
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  Future<void> _serve(HttpRequest request) async {
    var disconnected = false;
    unawaited(
      request.response.done.then<void>(
        (_) {},
        onError: (Object error, StackTrace stack) {
          disconnected = true;
        },
      ),
    );
    try {
      if (request.uri.path != '/window' ||
          (request.method != 'GET' && request.method != 'HEAD')) {
        request.response.statusCode = HttpStatus.notFound;
        await request.response.close();
        return;
      }
      final header = request.headers.value(HttpHeaders.rangeHeader);
      final match = header == null
          ? null
          : RegExp(r'^bytes=(\d+)-(\d*)$').firstMatch(header);
      final start = match == null ? 0 : int.parse(match[1]!);
      final end = match == null || match[2]!.isEmpty
          ? range.length - 1
          : int.parse(match[2]!);
      if ((header != null && match == null) ||
          start > end ||
          start >= range.length ||
          end >= range.length) {
        request.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        request.response.headers.set(
          'Content-Range',
          'bytes */${range.length}',
        );
        await request.response.close();
        return;
      }
      request.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      request.response.contentLength = end - start + 1;
      if (header != null) {
        request.response.statusCode = HttpStatus.partialContent;
        request.response.headers.set(
          'Content-Range',
          'bytes $start-$end/${range.length}',
        );
      }
      if (request.method == 'HEAD') {
        await request.response.close();
        return;
      }
      // The bytes come from the origin lane, one bounded piece at a time. Cancelling this response
      // (aria2 hung up, the window closed) drops the read; a piece on the wire is finished, not aborted.
      await request.response.addStream(
        OriginLane.read(
          spec.uri,
          options: options,
          headers: originHeaders(spec, options),
          start: range.start + start,
          endInclusive: range.start + end,
          priority: priority,
          abort: _abort,
          limit: () => downloadLimit(options),
          logger: logger,
          onAnswer: onAnswer,
        ).map((chunk) {
          timing?.markOnce('first origin byte (window)');
          return chunk;
        }),
      );
      await request.response.close();
    } catch (error) {
      // Let response.done distinguish local cancellation from origin failure.
      await Future<void>.value();
      if (!_closed && !disconnected) failure = error;
      await request.response.close().catchError((Object closeError) {
        if (!_closed && !disconnected) failure ??= closeError;
        return request.response;
      });
    }
  }

  final Set<Future<void>> _copies = {};

  /// Copies run until done or [close]; close waits for them before deleting.
  /// A null [destination] is a memory window: its bytes already sit in the stream's store at
  /// their file offsets, so ranges are only recorded as copied.
  Future<void> copyAvailable(
    RangeSet available,
    File? destination, {
    BlockDiskStore? destinationStore,
    bool releaseCopied = false,
    void Function(ByteRange)? onCopied,
    bool Function()? shouldStop,
  }) {
    if (_closed) return Future<void>.value();
    final copy = _copyAvailable(
      available,
      destination,
      destinationStore: destinationStore,
      releaseCopied: releaseCopied,
      onCopied: onCopied,
      shouldStop: () => _closed || (shouldStop?.call() ?? false),
    );
    _copies.add(copy);
    return copy.whenComplete(() => _copies.remove(copy));
  }

  Future<void> _copyAvailable(
    RangeSet available,
    File? destination, {
    BlockDiskStore? destinationStore,
    required bool releaseCopied,
    void Function(ByteRange)? onCopied,
    required bool Function() shouldStop,
  }) async {
    if (destination == null && destinationStore == null) {
      var pending = available;
      for (final done in copied.ranges) {
        pending = subtractRange(pending, done);
      }
      for (final fresh in pending.ranges) {
        copied = copied.add(fresh);
        onCopied?.call(fresh);
      }
      return;
    }
    final fs = releaseCopied ? FsNative() : null;
    if (available.ranges.isEmpty) return;
    final RandomAccessFile input;
    try {
      input = await file.open();
    } on PathNotFoundException {
      // close() deleted the window directory while this copy was starting
      // (a seek or dispose raced a status poll): nothing left to copy.
      if (_closed) return;
      rethrow;
    }
    final RandomAccessFile? output = destinationStore == null
        ? await destination!.open(mode: FileMode.writeOnlyAppend)
        : null;
    // Punching a hole costs a filesystem round trip (~100 ms on a phone's
    // flash); one per 256 KiB chunk made a large backlog take minutes, so the
    // copied bytes are released in batches.
    var punchFrom = -1;
    var punchLength = 0;
    void releaseBatch() {
      if (punchLength > 0) fs?.punchHole(file.path, punchFrom, punchLength);
      punchLength = 0;
    }

    try {
      var pending = available;
      for (final done in copied.ranges) {
        pending = subtractRange(pending, done);
      }
      for (final fresh in pending.ranges) {
        await input.setPosition(fresh.start);
        if (output != null) {
          await output.setPosition(range.start + fresh.start);
        }
        var remaining = fresh.length;
        while (remaining > 0) {
          if (shouldStop()) return;
          final count = remaining.clamp(0, 256 * 1024);
          final bytes = await input.read(count);
          if (bytes.length != count) {
            throw StateError('short aria2 seek-window read');
          }
          final start = fresh.endInclusive - remaining + 1;
          if (destinationStore != null) {
            await destinationStore.write(range.start + start, bytes);
          } else {
            await output!.writeFrom(bytes);
          }
          final done = ByteRange(start, start + count - 1);
          copied = copied.add(done);
          onCopied?.call(done);
          // The completed segment now lives in the main cache; its
          // staging blocks are released so both share one budget.
          if (fs != null) {
            if (punchLength == 0) punchFrom = start;
            punchLength += count;
            if (punchLength >= _punchBatch) releaseBatch();
          }
          remaining -= count;
        }
        releaseBatch();
        await output?.flush();
        copied = copied.add(fresh);
      }
    } finally {
      releaseBatch();
      await input.close();
      await output?.close();
    }
  }

  static const int _punchBatch = 1024 * 1024;

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await server.close(force: true);
    // Each copy reports its own failure to its caller.
    await Future.wait([for (final c in _copies) c.catchError((Object _) {})]);
    // The cache cleaner or a trailing file unlink may race with recursive
    // deletion (PathNotFoundException / ENOTEMPTY): gone is what we want.
    for (var attempt = 0; attempt < 5; attempt++) {
      try {
        await directory.delete(recursive: true);
        return;
      } on PathNotFoundException {
        return;
      } on FileSystemException {
        if (!await directory.exists()) return;
        if (attempt == 4) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 20 * (attempt + 1)));
      }
    }
  }
}
