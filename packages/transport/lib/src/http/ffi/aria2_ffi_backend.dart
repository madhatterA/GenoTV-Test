import 'dart:ffi';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import '../aria2_backend.dart';
import '../../open_timing.dart';
import '../../cache/range_ops.dart';
import '../../cache/storage_policy.dart'
    show aria2DiskFullCode, isDiskFullErrno;
import '../aria2_window.dart';
import '../block_disk_store.dart';
import '../http_options.dart';
import '../origin_lane.dart';
import '../range_support_probe.dart';
import 'aria2_ffi_session.dart';

const _stateComplete = 3;

/// [Aria2Backend] backed by the in-process libaria2 shim (statically linked on
/// iOS, `libtransport_aria2_shim.dylib` on macOS). No aria2c program exists.
final class Aria2FfiBackend implements Aria2Backend {
  final bool boundedTransfers;

  Aria2FfiBackend({
    this.library,
    AppLogger? logger,
    this.onDiskFull,
    this.boundedTransfers = false,
    this.stopSpeculativeReads,
    @visibleForTesting this.beforeDiskWrite,
  }) : _logger = logger?.scoped('transport.http.aria2_ffi');
  final DynamicLibrary? library;

  /// Called when aria2 reports it ran out of disk space; the download is then
  /// retried through the normal window-retry path.
  final void Function()? onDiskFull;
  final bool Function()? stopSpeculativeReads;
  @visibleForTesting
  final void Function(String phase, int offset)? beforeDiskWrite;
  final AppLogger? _logger;
  final Map<String, _Job> _jobs = <String, _Job>{};
  Aria2FfiSession? _session;
  bool started = false;
  int _nextJob = 0;

  /// Memory store ids are process-wide (the native registry is), so the counter is too.
  static int _nextStoreId = 1000;

  /// A disk write failed for lack of space: freeze disk writes immediately, then
  /// notify the app-wide callback (limits) and the job's own (it moves to memory).
  void _noteDiskFull(_Job job) {
    if (job.ram == null && !job.diskFrozen) {
      job.diskFrozen = true;
      job.through?.cancel();
      job.through?.abort.cancel();
      job.tailAbort.cancel();
      job.window?.interrupt();
    }
    onDiskFull?.call();
    job.onDiskFull?.call();
  }

  static bool _isDiskFull(Object error) =>
      (error is FileSystemException &&
          error.osError != null &&
          isDiskFullErrno(error.osError!.errorCode)) ||
      (error is Aria2FfiException && error.code == aria2DiskFullCode);
  @override
  Future<void> start() async {
    if (started) return;
    try {
      final session = Aria2FfiSession(library ?? openAria2Library());
      final startupError = session.error;
      if (startupError.isNotEmpty) {
        session.dispose();
        throw Aria2FfiException('create session', startupError);
      }
      _session = session;
      started = true;
    } catch (error, stack) {
      _logger?.error(
        'libaria2 session unavailable',
        error: error,
        stack: stack,
      );
      throw TransportFailure.engineUnavailable(cause: error, stack: stack);
    }
  }

  @override
  Future<String> addDownload(
    SourceSpec spec,
    String outPath, {
    int? totalBytes,
    ByteRange? initialWindow,
    TransportOptions options = const TransportOptions(),
    OpenTiming? timing,
    int? ramRingBytes,
    void Function()? onDiskFull,
    Uint8List? head,
    String? validator,
  }) async {
    await start();
    if (totalBytes == null) {
      // The size comes from the origin lane's first answer; the whole file is then the window.
      final probe = await RangeSupportProbe(options: options).probe(spec);
      final size = probe.totalBytes;
      if (size == null) {
        throw const TransportFailure.httpNoRangeSupport(
          cause: 'the origin did not report the file size',
        );
      }
      return addDownload(
        spec,
        outPath,
        totalBytes: size,
        initialWindow: ByteRange(0, boundedTransfers ? math.min(size, _throughMin) - 1 : size - 1),
        options: options,
        timing: timing,
        ramRingBytes: ramRingBytes,
        onDiskFull: onDiskFull,
        head: probe.head,
        validator: probe.validator,
      );
    }
    final output = File(outPath);
    final ram = ramRingBytes == null
        ? null
        : _requireSession().ramStore(_nextStoreId++);
    if (totalBytes <= 0) {
      if (ram != null) await _releaseRam(ram);
      throw ArgumentError('bounded download requires its size');
    }
    // The store's cap is fixed by its first registration; the probe's head and the tail are written
    // before any window is registered.
    if (ram != null) {
      await _retryBusy(() => ram.register(outPath, ringBytes: ramRingBytes!));
    }
    final job = _Job(spec, output, options)
      ..timing = timing
      ..totalBytes = totalBytes
      ..desired = initialWindow
      ..ram = ram
      ..ringBytes = ramRingBytes ?? 0
      ..onDiskFull = onDiskFull
      ..validator = validator
      ..validatorKnown = validator != null;
    final control = File('$outPath.aria2');
    var reusable = false;
    // A memory download keeps nothing on disk: no partial, no coverage file.
    if (ram == null && await control.exists() && await job.diskStore.exists()) {
      try {
        final record =
            jsonDecode(await control.readAsString()) as Map<String, dynamic>;
        if (record['total'] == totalBytes) {
          var ranges = RangeSet.empty();
          for (final pair in record['ranges'] as List) {
            final range = ByteRange(pair[0] as int, pair[1] as int);
            if (range.start < 0 ||
                range.endInclusive >= totalBytes ||
                !await job.diskStore.hasRange(range)) {
              throw const FormatException('invalid cached HTTP range');
            }
            ranges = ranges.add(range);
          }
          job.copied = ranges;
          reusable = true;
        }
      } on FormatException {
        // Native aria2 control files and corrupt coverage cannot be reused.
      } on TypeError {
        // A coverage record with the wrong schema cannot claim file bytes.
      }
    }
    if (!reusable && ram == null) {
      await job.diskStore.deleteAll();
      if (await output.exists()) await output.delete();
      if (await control.exists()) await control.delete();
      try {
        await job.diskStore.ensureCreated();
        // Zero-byte anchor file so CacheBudget/orphan scans track this entry
        // cleanly while all cached bytes live in 4 MiB block files.
        await output.create(recursive: true);
      } on Object catch (error) {
        if (!_isDiskFull(error)) rethrow;
        _noteDiskFull(job);
      }
    }
    final jobId = 'bounded-${_nextJob++}';
    _jobs[jobId] = job;
    job.tailDone = (stopSpeculativeReads?.call() ?? false)
        ? Future<void>.value()
        : _prefetchTail(job);
    try {
      await job.run(() async {
        try {
          await _saveCoverage(job);
        } on Object catch (error) {
          if (!_isDiskFull(error)) rethrow;
          _noteDiskFull(job);
        }
        if (head != null && (job.ram != null || !job.diskFrozen)) {
          await _storeHead(job, head);
        }
        if (job.ram != null || !job.diskFrozen) {
          await _queueBounded(job);
        }
      });
    } catch (_) {
      job.tailAbort.cancel();
      await job.tailDone;
      _jobs.remove(jobId);
      if (ram != null) await _releaseRam(ram);
      rethrow;
    }
    timing?.mark('aria2 job added');
    return jobId;
  }

  @override
  Future<void> updateOptions(TransportOptions options) async {
    final limit = aria2TransferOptions(options)['max-download-limit'] ?? '0';
    for (final job in _jobs.values) {
      job.options = options;
      await job.run(() async {
        final window = job.window;
        final gid = window?.gid;
        if (window == null || gid == null) return;
        window.options = options;
        await _retryBusy(
          () =>
              _requireSession().changeOption(gid, 'max-download-limit', limit),
        );
      });
    }
  }

  /// Current value of an aria2 option of the job's running window download, read from the libaria2 session.
  Future<String> jobOption(String jobId, String name) {
    final gid = _jobs[jobId]?.window?.gid;
    if (gid == null) throw StateError('download $jobId has no running window');
    return _retryBusy(() => _requireSession().option(gid, name));
  }

  @override
  Future<BackendStatus> status(String jobId) {
    final job = _jobs[jobId];
    if (job == null) return Future.error(StateError('unknown download $jobId'));
    return job.run(() => _statusBounded(job));
  }

  /// Whole-file mode makes the running window the entire file, so a read far
  /// past what that window has fetched so far (an mkv/mp4 index at the end
  /// of the file) still lies "inside" it and would wait for every byte
  /// before it; the player times out first. Such a read re-targets the
  /// download to where it is needed.
  static bool _farAhead(_Job job, ByteRange? active, ByteRange range) {
    if (active == null) return false;
    var front = active.start;
    for (final done in job.copied.ranges) {
      if (done.start <= front && done.endInclusive >= front) {
        front = done.endInclusive + 1;
      }
    }
    return range.start > front + _farAheadSlack;
  }

  static const int _farAheadSlack = 32 * 1024 * 1024;
  static const int _windowShrinkSlack = 8 * 1024 * 1024;
  static const int _recoveryWindow = 2 * 1024 * 1024;
  static const int _firstWindow = 256 * 1024;

  @override
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  }) {
    final job = _jobs[jobId];
    if (job != null && updateAhead) job.copyAll = copyAll;
    if (job != null && job.totalBytes != null && !updateAhead) {
      job.demand = range;
      // A slow disk can leave minutes of status copying queued; when this
      // demand moves the window far (a seek), the copy in progress yields so the move runs
      // next. A demand inside the running window must not interrupt it.
      final active = job.window?.range;
      if (active != null &&
          !job.copied.containsRange(range) &&
          (range.start < active.start - _farAheadSlack ||
              range.start > active.endInclusive ||
              _farAhead(job, active, range))) {
        job.seekEpoch++;
      }
    }
    if (job != null && job.totalBytes != null) {
      return job.run(() async {
        if (!updateAhead && job.desired == null) return;
        if (range.start < 0 || range.endInclusive >= job.totalBytes!) {
          throw RangeError('window exceeds download size');
        }
        if (updateAhead) {
          job.desired = range;
          final active = job.window?.range;
          // Only cancel a live window when it is disjoint from the new window
          // or overshoots it by a wide margin; small shrink steps (e.g.
          // HttpReadWindow expiring back to 4 MiB during a slow seek) would
          // otherwise kill aria2 every second before it delivers a byte.
          if (active != null &&
              (range.endInclusive < active.start ||
                  range.start > active.endInclusive ||
                  active.endInclusive > range.endInclusive + _windowShrinkSlack)) {
            await _cancelWindow(job);
          }
        } else if (!job.copied.containsRange(range)) {
          final active = job.window?.range;
          final desired = job.desired;
          final gap = job.copied.firstGapFrom(range.start);
          final need = ByteRange(
            gap.start.clamp(range.start, range.endInclusive),
            range.endInclusive,
          );
          if (active == null ||
              need.start < active.start ||
              need.start > active.endInclusive ||
              _farAhead(job, active, need)) {
            if (desired == null ||
                _farAhead(job, active, need) ||
                need.start < desired.start ||
                need.start > desired.endInclusive) {
              final length = desired?.length ?? range.length;
              job.desired = ByteRange(
                need.start,
                (need.start + length - 1).clamp(
                  range.endInclusive,
                  job.totalBytes! - 1,
                ),
              );
            }
            await _cancelWindow(job);
            final running = job.through;
            if (running != null &&
                !running.finished &&
                !running.cancelled &&
                (range.start < running.position ||
                    range.start - running.position >= _throughReuse)) {
              running.cancel();
            }
          }
        }
        if (job.ram == null && job.diskFrozen) return;
        await _queueBounded(job);
        if (!updateAhead) await _statusBounded(job);
      });
    }
    return Future.error(StateError('unknown download $jobId'));
  }

  @override
  Future<void> setPaused(String jobId, {required bool paused}) {
    final job = _jobs[jobId];
    if (job == null) return Future.error(StateError('unknown download $jobId'));
    return job.run(() async {
      if (paused) {
        job.desired = null;
        await _cancelWindow(job);
      } else {
        await _queueBounded(job);
      }
    });
  }

  @override
  Future<void> forget(String jobId, ByteRange range) {
    final job = _jobs[jobId];
    if (job == null) return Future.error(StateError('unknown download $jobId'));
    return job.run(() async {
      job.copied = subtractRange(job.copied, range);
      // ponytail: an alive seek window is never inside an evicted range
      // (it sits at the play head, eviction happens a back window away).
      job.evicted = job.evicted.add(range);
      job.changes.add(job.copied);
      if (job.totalBytes != null && !job.diskFrozen) await _saveCoverage(job);
    });
  }

  @override
  Set<String> get activeWindowPaths => {
    for (final job in _jobs.values)
      if (job.window != null) job.window!.directory.path,
  };
  @override
  Stream<RangeSet> availabilityChanges(String jobId) =>
      _jobs[jobId]!.changes.stream;
  @override
  int reservedBytes(String jobId) {
    final job = _jobs[jobId];
    if (job == null) return 0;
    var occupied = job.copied;
    final window = job.window;
    if (window != null) occupied = occupied.add(window.range);
    return rangesLength(occupied);
  }

  /// A read-through that ends by itself after this much, or when aria2 has delivered the next [_overtakeProbe].
  static const int _throughCap = 32 * 1024 * 1024;
  static const int _overtakeProbe = 512 * 1024;

  /// A read-through always fetches at least this much, even outside the ahead window.
  static const int _throughMin = 4 * 1024 * 1024;

  /// A call this far ahead of the running read-through waits for it instead of starting another.
  static const int _throughReuse = 4 * 1024 * 1024;

  @override
  Future<void> readThrough(String jobId, int offset) =>
      _readThrough(jobId, offset, force: false);

  Future<void> _readThrough(
    String jobId,
    int offset, {
    required bool force,
  }) async {
    final job = _jobs[jobId];
    final total = job?.totalBytes;
    if (job == null || total == null || offset < 0 || offset >= total) return;
    if (job.closing || job.waitingForOrigin) return;
    if (job.ram == null && job.diskFrozen) return;
    if (!force && job.copied.containsRange(ByteRange(offset, offset))) {
      job.changes.add(job.copied);
      return;
    }
    final running = job.through;
    if (running != null &&
        !running.finished &&
        !running.cancelled &&
        offset >= running.position &&
        offset - running.position < _throughReuse) {
      return;
    }
    running?.cancel();
    final next = _ReadThrough(offset, ++job.generation);
    job.through = next;
    job.timing?.mark('read-through from $offset');
    _logger?.info(
      'read-through started at $offset',
      data: {'generation': next.generation},
    );
    final task = _runReadThrough(job, next);
    job.throughTasks.add(task);
    unawaited(task.whenComplete(() => job.throughTasks.remove(task)));
  }

  Future<void> _runReadThrough(_Job job, _ReadThrough run) async {
    try {
      for (var attempt = 1; !run.cancelled; attempt++) {
        try {
          if (job.ram == null && (job.diskFrozen || job.closing)) return;
          if (run.cancelled) return;
          await _streamThrough(job, run);
          return;
        } on TransportFailure catch (error) {
          // The origin answered for good (no range support, changed file): retrying cannot help.
          if (!run.cancelled) job.fatal = error;
          return;
        } catch (error, stack) {
          if (run.cancelled) return;
          if (_isDiskFull(error)) {
            _logger?.warn('read-through hit a full disk', error: error);
            _noteDiskFull(job);
            return;
          }
          if (error is OriginRateLimited) {
            // The origin said how long to wait: no retry before then (the
            // window queue honours the same time).
            _noteRateLimited(job, error);
            return;
          }
          if (attempt >= 2) {
            _logger?.warn('read-through failed', error: error, stack: stack);
            job.outage = TransportFailure.httpUnreachable(cause: error);
            return;
          }
          _logger?.warn(
            'read-through failed, retrying once',
            error: error,
            stack: stack,
          );
        }
      }
    } finally {
      run.finished = true;
    }
  }

  Future<void> _streamThrough(_Job job, _ReadThrough run) async {
    final total = job.totalBytes!;
    while (!run.cancelled && !job.closing && run.position < total) {
      final beforePos = run.position;
      final capEnd = math.min(total - 1, run.start + _throughCap - 1);
      final desired = job.desired;
      final inWindow =
          desired != null &&
          run.position >= desired.start &&
          run.position <= desired.endInclusive;
      // One read across the active ahead window (or _throughMin outside it): the origin lane serves it
      // in bounded pieces, the bytes the player waits for ahead of read-ahead. Returning from the loop
      // drops the rest of the read.
      final endInclusive = !boundedTransfers
          ? total - 1
          : inWindow
          ? math.min(capEnd, desired.endInclusive)
          : math.min(total - 1, run.start + _throughMin - 1);
      if (run.position > endInclusive) return;
      final chunks = OriginLane.read(
        job.spec.uri,
        options: job.options,
        headers: originHeaders(job.spec, job.options),
        start: run.position,
        abort: run.abort,
        endInclusive: endInclusive,
        priority: (_) => LanePriority.demand,
        limit: () => downloadLimit(job.options),
        logger: _logger,
        onAnswer: job.recordAnswer,
      );
      await for (final chunk in chunks) {
        if (run.cancelled || job.closing) return;
        if (run.position == run.start) {
          _logger?.debug(
            'read-through first byte',
            data: {
              'generation': run.generation,
              'offset': run.position,
              'ms': run.watch.elapsedMilliseconds,
            },
          );
        }
        job.timing?.markOnce('first origin byte (read-through)');
        if (job.ram case final ram?) {
          ram.write(run.position, chunk);
        } else {
          if (job.diskFrozen) return;
          beforeDiskWrite?.call('readThrough', run.position);
          if (run.cancelled || job.diskFrozen) return;
          final bytes = chunk is Uint8List ? chunk : Uint8List.fromList(chunk);
          await job.diskStore.write(run.position, bytes);
          if (run.cancelled) return;
        }
        final written = ByteRange(run.position, run.position + chunk.length - 1);
        run.position += chunk.length;
        job.copied = job.copied.add(written);
        job.evicted = subtractRange(job.evicted, written);
        job.failures = 0;
        job.outage = null;
        job.waitUntil = null;
        job.changes.add(job.copied);
        await _saveCoverageIfDue(job);
        final pos = run.position;
        if (pos >= total) return;
        final ahead = ByteRange(
          pos,
          (pos + _overtakeProbe - 1).clamp(pos, total - 1),
        );
        if (job.copied.containsRange(ahead)) {
          _logger?.info('read-through ended at $pos: aria2 is ahead');
          return;
        }
        if (pos - run.start >= _throughCap) return;
        // The cache limit's ahead window (the governor sets it) bounds what may be fetched, but a read-through
        // outside it (a container index near the file end) always takes a [_throughMin] chunk, otherwise it
        // would end after one small read and restart for the next one.
        final limit = job.desired?.endInclusive;
        if (limit != null && pos > limit && pos - run.start >= _throughMin) {
          return;
        }
      }
      if (!boundedTransfers || run.position <= beforePos) return;
      final nextDesired = job.desired;
      if (nextDesired == null ||
          run.position < nextDesired.start ||
          run.position > nextDesired.endInclusive ||
          run.position - run.start >= _throughCap) {
        return;
      }
    }
  }

  @override
  Future<void> restart(String jobId, int offset) {
    final job = _jobs[jobId];
    if (job == null || job.totalBytes == null) return Future<void>.value();
    if (job.closing || job.waitingForOrigin) return Future<void>.value();
    if (job.ram == null && job.diskFrozen) return Future<void>.value();
    final epoch = job.seekEpoch;
    final demand = job.demand;
    final window = job.window;
    final generation = job.generation;
    final watch = Stopwatch()..start();
    job.interruptReads();
    bool superseded() =>
        job.closing ||
        job.seekEpoch != epoch ||
        job.generation != generation ||
        job.waitingForOrigin ||
        job.demand != demand;
    return job.run(() async {
      if (job.closing) return;
      _logger?.debug(
        'restart acquired queue',
        data: {
          'ms': watch.elapsedMilliseconds,
          'generation': generation,
          'offset': offset,
        },
      );
      if (identical(window, job.window)) {
        await _cancelWindow(job, restarting: true);
      }
      if (superseded()) return;
      job.retryAt = null;
      job.outage = null;
      job.desired ??= ByteRange(
        offset,
        (offset + _firstWindow * 8 - 1).clamp(offset, job.totalBytes! - 1),
      );
      await _queueBounded(job);
      if (superseded()) return;
      _logger?.debug(
        'restart requeued',
        data: {
          'ms': watch.elapsedMilliseconds,
          'generation': generation,
          'offset': offset,
        },
      );
      await _readThrough(jobId, offset, force: true);
    });
  }

  @override
  String describe(String jobId) {
    final job = _jobs[jobId];
    if (job == null) return 'unknown job';
    final window = job.window;
    var gidState = 'none';
    if (window?.gid case final gid?) {
      try {
        gidState = '${_requireSession().status(gid).state}';
      } on Object catch (error) {
        // -3: the session lock was taken for a moment; not a download problem (status polling retries it).
        gidState = error is Aria2FfiException && error.code == -3
            ? 'busy'
            : 'unreadable ($error)';
      }
    }
    final through = job.through;
    return 'window=${window?.range ?? 'none'} gid=${window?.gid} gidState=$gidState '
        'originInFlight=${OriginLane.inFlightFor(job.spec.uri)} '
        'readThrough=${through == null || through.finished ? 'none' : through.position}';
  }

  /// Coverage is rewritten on open, on close and here while bytes arrive: a killed app (normal on TV and iOS)
  /// then reopens with almost everything it had copied.
  static const int _coverageEvery = 8 * 1024 * 1024;
  static const Duration _coverageInterval = Duration(seconds: 5);

  Future<void> _saveCoverageIfDue(_Job job) async {
    if (job.ram != null || job.diskFrozen || job.closing) return;
    final have = rangesLength(job.copied);
    if (have - job.savedBytes < _coverageEvery &&
        DateTime.now().difference(job.savedAt) < _coverageInterval) {
      return;
    }
    if (have == job.savedBytes) return;
    await _saveCoverage(job);
  }

  Future<void> _saveCoverage(_Job job, {bool allowClosing = false}) async {
    if (job.ram != null || job.diskFrozen || (job.closing && !allowClosing)) {
      return;
    }
    job.savedBytes = rangesLength(job.copied);
    job.savedAt = DateTime.now();
    final control = File('${job.file.path}.aria2');
    await control.writeAsString(
      jsonEncode({
        'total': job.totalBytes,
        'ranges': [
          for (final r in job.copied.ranges) [r.start, r.endInclusive],
        ],
      }),
      flush: true,
    );
  }

  Future<BackendStatus> _statusBounded(_Job job, {bool queue = true}) async {
    if (job.fatal case final fatal?) throw fatal;
    if (job.ram == null && job.diskFrozen) {
      await _cancelWindow(job);
      return BackendStatus(
        totalBytes: job.totalBytes,
        available: job.copied,
        paused: true,
        stall: job.outage,
        waitUntil: job.waitUntil,
      );
    }
    final window = job.window;
    final epoch = job.seekEpoch;
    final slice = Stopwatch()..start();
    Aria2FfiStatus? current;
    if (window != null) {
      final snapshot = await _retryBusy(
        () => _requireSession().status(window.gid!),
      );
      current = snapshot;
      final broken = window.failure ?? snapshot.failure;
      if (broken != null) {
        // The origin rejecting the request for good (no range support, a
        // changed file, 401/403 authorization rejection) is final; anything else retries.
        if (broken is TransportFailure) throw broken;
        if (isPermanentAuthCause(broken)) {
          final auth = TransportFailure.httpUnreachable(cause: broken);
          job.fatal = auth;
          await _cancelWindow(job);
          throw auth;
        }
        if (_isDiskFull(broken)) {
          _noteDiskFull(job);
          await _cancelWindow(job);
        } else {
          await _stallWindow(job, broken);
        }
        return BackendStatus(
          totalBytes: job.totalBytes,
          available: job.copied,
          paused: false,
          stall: job.outage,
        );
      }
      var wanted = RangeSet.empty();
      final demand = job.demand;
      if (job.copyAll || job.ram != null) {
        // A memory window's bytes are already in place: everything finished is available.
        wanted = snapshot.available;
      } else if (demand != null) {
        wanted = snapshot.available;
        final first = demand.start - window.range.start;
        final last = demand.endInclusive - window.range.start;
        if (first > 0) wanted = subtractRange(wanted, ByteRange(0, first - 1));
        if (last < window.range.length - 1) {
          wanted = subtractRange(
            wanted,
            ByteRange(last + 1, window.range.length - 1),
          );
        }
      }
      try {
        if (job.ram == null) beforeDiskWrite?.call('status', window.range.start);
        await window.copyAvailable(
          wanted,
          null,
          destinationStore: job.ram == null ? job.diskStore : null,
          releaseCopied: true,
          shouldStop: () =>
              job.seekEpoch != epoch ||
              (job.ram == null && job.diskFrozen) ||
              slice.elapsedMilliseconds > _copySlice.inMilliseconds,
          onCopied: (range) {
            final copied = ByteRange(
              range.start + window.range.start,
              range.endInclusive + window.range.start,
            );
            job.copied = job.copied.add(copied);
            job.evicted = subtractRange(job.evicted, copied);
            job.failures = 0;
            job.outage = null;
            job.waitUntil = null;
            job.changes.add(job.copied);
          },
        );
        await _saveCoverageIfDue(job);
      } on FileSystemException catch (error) {
        if (!_isDiskFull(error)) rethrow;
        _noteDiskFull(job);
        await _cancelWindow(job);
        return BackendStatus(
          totalBytes: job.totalBytes,
          available: job.copied,
          paused: true,
          stall: job.outage,
        );
      }
      if (snapshot.state == _stateComplete &&
          window.copied.containsRange(ByteRange(0, window.range.length - 1))) {
        await _cancelWindow(job);
      }
    }
    if (queue && (job.ram != null || !job.diskFrozen)) {
      await _queueBounded(job);
    }
    return BackendStatus(
      totalBytes: job.totalBytes,
      available: job.copied,
      paused: job.window == null && job.outage == null,
      bytesPerSecond: current?.downloadRate.toDouble() ?? 0,
      peersOrConnections: current?.connections ?? 0,
      stall: job.outage,
      waitUntil: job.waitUntil,
    );
  }

  /// One status call copies for at most this long: the queue is first come,
  /// first served, and a fast origin leaves a backlog that took 10 s to copy
  /// while the seek waited behind it. The next poll continues the copy.
  static const _copySlice = Duration(milliseconds: 400);

  static const int _tailPrefetch = 16 * 1024 * 1024;
  static const int _tailIndex = 1024 * 1024;

  /// Stores [bytes] at file offset [start] (disk or memory) and marks them available. Runs inside [_Job.run].
  Future<void> _store(_Job job, int start, Uint8List bytes) async {
    if (bytes.isEmpty) return;
    if (job.ram case final ram?) {
      ram.write(start, bytes);
    } else {
      if (job.diskFrozen || job.closing) return;
      beforeDiskWrite?.call(start == 0 ? 'head' : 'tail', start);
      await job.diskStore.write(start, bytes);
    }
    final range = ByteRange(start, start + bytes.length - 1);
    job.copied = job.copied.add(range);
    job.evicted = subtractRange(job.evicted, range);
    job.changes.add(job.copied);
    await _saveCoverage(job);
  }

  /// The probe's first bytes are data. A full disk here is the normal disk-full path (the job moves to
  /// memory); the head is then fetched again as playback asks.
  Future<void> _storeHead(_Job job, Uint8List head) async {
    try {
      await _store(job, 0, head);
    } on Object catch (error) {
      if (!_isDiskFull(error)) rethrow;
      _noteDiskFull(job);
    }
  }

  /// The index of a movie (mp4/mov moov, mkv cues) often sits at its end, and the player's first seek there
  /// otherwise waits for the head download to finish. The last 1 MiB is the second request of the open
  /// sequence; the rest of the last 16 MiB follows with the lowest priority. Best effort: a failure is
  /// logged and the normal window path serves the seek.
  /// Stops speculative background reads (tail prefetch / non-demanded ahead window)
  /// immediately on critical memory pressure.
  Future<void> cancelSpeculative(String jobId) {
    final job = _jobs[jobId];
    if (job == null) return Future<void>.value();
    job.tailAbort.cancel();
    return job.run(() async {
      job.desired = null;
      await _cancelWindow(job);
    });
  }

  Future<void> _prefetchTail(_Job job) async {
    if (stopSpeculativeReads?.call() ?? false) return;
    final total = job.totalBytes!;
    if (total < 4 * 1024 * 1024) return;
    // ponytail: files under 64 MiB get a quarter of themselves, not a whole 16 MiB.
    final tailBytes = boundedTransfers ? 2 * _tailIndex : _tailPrefetch;
    final from = total - math.min<int>(tailBytes, total ~/ 4);
    final index = total - _tailIndex;
    for (final (range, priority) in [
      (ByteRange(index, total - 1), LanePriority.open),
      if (index > from) (ByteRange(from, index - 1), LanePriority.tail),
    ]) {
      try {
        if (job.tailAbort.isCancelled || (job.ram == null && job.diskFrozen)) return;
        if (job.copied.containsRange(range)) continue;
        final bytes = BytesBuilder(copy: false);
        await for (final chunk in OriginLane.read(
          job.spec.uri,
          options: job.options,
          headers: originHeaders(job.spec, job.options),
          start: range.start,
          abort: job.tailAbort,
          endInclusive: range.endInclusive,
          priority: (_) => priority,
          limit: () => downloadLimit(job.options),
          logger: _logger,
          onAnswer: job.recordAnswer,
        )) {
          // A closed job drops the rest of its read.
          if (!_jobs.containsValue(job) || (job.ram == null && job.diskFrozen)) return;
          bytes.add(chunk);
        }
        if (job.tailAbort.isCancelled ||
            job.closing ||
            !_jobs.containsValue(job) ||
            (job.ram == null && job.diskFrozen)) {
          return;
        }
        await job.run(() async {
          if (!job.tailAbort.isCancelled &&
              !job.closing &&
              _jobs.containsValue(job) &&
              (job.ram != null || !job.diskFrozen)) {
            await _store(job, range.start, bytes.takeBytes());
          }
        });
      } catch (error, stack) {
        if (_isDiskFull(error)) _noteDiskFull(job);
        _logger?.warn('tail prefetch failed', error: error, stack: stack);
        return;
      }
    }
  }

  /// The origin went away under the running window: drop it and queue a new
  /// one after a backoff (0.5, 1, then 2 s), for as long as the job lives.
  /// [_statusBounded] reports the outage until bytes flow again.
  Future<void> _stallWindow(_Job job, Object cause) async {
    await _cancelWindow(job);
    job.outage = TransportFailure.httpUnreachable(cause: cause);
    // A rate-limited origin said how long to wait; honor it (capped).
    job.retryAt = DateTime.now().add(
      (cause is OriginRateLimited ? cause.retryAfter : null) ??
          Duration(milliseconds: 500 << job.failures.clamp(0, 2)),
    );
    if (cause is OriginRateLimited) job.waitUntil = job.retryAt;
    job.failures++;
    _logger?.warn(
      'origin unreachable, retrying (attempt ${job.failures})',
      error: cause,
    );
  }

  /// Hard upper bound (`512 MiB`) for a single aria2 staging window so
  /// `window.bin` offsets stay well beneath 2 GiB on 32-bit platforms.
  static const int _maxWindowBytes = 512 * 1024 * 1024;

  Future<void> _queueBounded(_Job job) async {
    if (job.window != null) return;
    if (job.ram == null && job.diskFrozen) return;
    final retryAt = job.retryAt;
    if (retryAt != null && DateTime.now().isBefore(retryAt)) return;
    final desired = job.desired;
    if (desired == null) return;
    final gap = job.copied.firstGapFrom(desired.start);
    if (gap.start > desired.endInclusive) return;
    final gapEnd = gap.endInclusive;
    var end = gapEnd != null && gapEnd < desired.endInclusive
        ? gapEnd
        : desired.endInclusive;
    if (end > gap.start + _maxWindowBytes - 1) {
      end = gap.start + _maxWindowBytes - 1;
    }
    // After an outage the player is starved: a small first window keeps all
    // the bandwidth on the bytes it waits for instead of striping it over
    // eight pieces far ahead.
    if (job.outage != null && end > gap.start + _recoveryWindow - 1) {
      end = gap.start + _recoveryWindow - 1;
    }
    // aria2 reports a piece only when it is whole. The first window is small so
    // the player's first read (container probe) does not wait for a full 1 MiB
    // piece on a slow link; the next window continues from the gap.
    if (!job.firstWindowOpened && end > gap.start + _firstWindow - 1) {
      end = gap.start + _firstWindow - 1;
    }
    job.firstWindowOpened = true;
    Aria2Window? window;
    try {
      window = await _openWindow(
        job,
        ByteRange(gap.start, end),
        job.totalBytes!,
      );
      job.window = window;
      job.timing?.markOnce('first window opened ${window.range}');
      window.gid = await _retryBusy(
        () => _requireSession().addUri(
          window!.uri,
          directory: window.file.parent.path,
          output: window.file.uri.pathSegments.last,
          options: _windowOptions(job),
        ),
      );
    } catch (error) {
      job.window = null;
      if (window != null) await _closeWindow(job, window);
      if (job.ram == null && _isDiskFull(error)) {
        _noteDiskFull(job);
        return;
      }
      rethrow;
    }
  }

  Future<Aria2Window> _openWindow(_Job job, ByteRange range, int total) async {
    final window = await Aria2Window.open(
      job.spec,
      range,
      total,
      job.file.parent,
      job.options,
      job.timing,
      (next) => _windowPriority(job, next),
      _logger,
      job.recordAnswer,
    );
    try {
      // The window's bytes land in the stream's store at their own file offsets.
      job.ram?.register(
        window.file.path,
        base: range.start,
        ringBytes: job.ringBytes,
      );
    } catch (_) {
      await window.close();
      rethrow;
    }
    return window;
  }

  /// Closes [window]'s directory, then (memory) unregisters its path: its aria2 download is gone by now.
  Future<void> _closeWindow(_Job job, Aria2Window window) async {
    await window.close();
    job.ram?.unregisterPath(window.file.path);
  }

  /// A window's next piece is what the player waits for when the demanded range starts at or just ahead of
  /// it (a far demand is the read-through's), the open sequence for the first window, read-ahead otherwise.
  int _windowPriority(_Job job, int next) {
    final demand = job.demand;
    if (demand != null &&
        !job.copied.containsRange(demand) &&
        demand.endInclusive >= next &&
        demand.start <= next + OriginLane.firstPiece) {
      return LanePriority.demand;
    }
    return job.copied.ranges.isEmpty
        ? LanePriority.open
        : LanePriority.readAhead;
  }

  /// A window is a loopback download: only limits, timeouts and tries apply to it; the origin is reached by
  /// the window, through the origin lane.
  Map<String, String> _windowOptions(_Job job) => {
    ...aria2StreamingOptions,
    ...aria2TransferOptions(job.options),
  };

  /// `remove` only queues the removal: the engine thread may still write the
  /// download's files until its state leaves active/waiting/paused (0..2) or
  /// the handle is gone. The window directory may be deleted after that.
  Future<void> _awaitStopped(int gid) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      try {
        if (_requireSession().status(gid).state > 2) return;
      } on Aria2FfiException catch (error) {
        if (error.code != -3) return; // handle gone
      }
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    throw TransportFailure.httpUnreachable(
      cause: 'aria2 window $gid did not stop',
    );
  }

  Future<void> _cancelWindow(_Job job, {bool restarting = false}) async {
    final window = job.window;
    if (window == null) return;
    final gid = window.gid;
    if (gid != null) {
      try {
        await removeWindowDownload(
          state: () => _requireSession().status(gid).state,
          remove: () => _retryBusy(() => _requireSession().remove(gid)),
          awaitStopped: () => _awaitStopped(gid),
        );
      } on Aria2FfiException catch (error, stack) {
        _logger?.warn(
          'libaria2 window remove failed',
          error: error,
          stack: stack,
        );
        if (restarting) throw TransportFailure.httpUnreachable(cause: error);
      }
    }
    await _closeWindow(job, window);
    job.window = null;
  }

  @override
  Aria2RamStore? ramStore(String jobId) => _jobs[jobId]?.ram;

  @override
  Future<Aria2RamStore> moveToRam(
    String jobId,
    int ringBytes, {
    int? resumeFrom,
    Future<void> Function()? onContinuityProven,
    RequestCancelToken? abort,
  }) {
    final job = _jobs[jobId];
    if (job == null) {
      return Future.error(StateError('unknown download $jobId'));
    }
    if (job.totalBytes == null || job.totalBytes! <= 0) {
      const failure = TransportFailure.httpNoRangeSupport(
        cause:
            'cannot migrate HTTP stream to RAM without total size and range support',
      );
      job.migrationAttempted = true;
      job.migrationFailure ??= failure;
      job.fatal ??= failure;
      return Future.error(failure);
    }
    return job.run(() async {
      if (job.closing || (abort?.isCancelled ?? false)) {
        throw const TransportFailure.engineUnavailable(
          cause: 'HTTP stream closed before migration',
        );
      }
      final existing = job.ram;
      if (existing != null) return existing;
      if (job.migrationAttempted) {
        throw job.migrationFailure ??
            const TransportFailure.engineUnavailable(
              cause: 'disk-to-RAM migration already failed',
            );
      }
      job.migrationAttempted = true;
      if (ringBytes <= 0) {
        const failure = TransportFailure.engineUnavailable(
          cause: 'insufficient memory grant for disk-to-RAM migration',
        );
        job.migrationFailure = failure;
        job.fatal = failure;
        throw failure;
      }

      // Freeze new disk writes and stop active disk writers before probing,
      // keeping the disk file and availability intact until continuity passes.
      job.diskFrozen = true;
      job.tailAbort.cancel();
      job.through?.cancel();
      job.through?.abort.cancel();
      await job.waitReadThrough();
      await _cancelWindow(job);

      final total = job.totalBytes!;
      final logicalOffset = (resumeFrom ?? job.demand?.start ?? job.desired?.start ?? 0)
          .clamp(0, total - 1);
      final firstGap = job.copied.firstGapFrom(logicalOffset);
      final probeOffset = (firstGap.start < total ? firstGap.start : logicalOffset)
          .clamp(0, total - 1);

      try {
        final answer = await _probeMigrationContinuity(
          job,
          probeOffset,
          total,
          abort: abort,
        );
        final expectedValidator = job.validator;
        if (expectedValidator != null && answer.validator != expectedValidator) {
          throw TransportFailure.httpValidatorChanged(
            cause:
                'validator changed during migration: expected $expectedValidator, got ${answer.validator}',
          );
        }
        if (answer.total != total) {
          throw TransportFailure.httpValidatorChanged(
            cause:
                'size changed during migration: expected $total, got ${answer.total}',
          );
        }
      } on Object catch (error) {
        if (job.closing || (abort?.isCancelled ?? false)) {
          throw const TransportFailure.engineUnavailable(
            cause: 'HTTP stream closed during migration',
          );
        }
        final failure = error is TransportFailure
            ? error
            : TransportFailure.httpUnreachable(cause: error);
        job.migrationFailure = failure;
        job.fatal = failure;
        throw failure;
      }

      if (job.closing || (abort?.isCancelled ?? false)) {
        throw const TransportFailure.engineUnavailable(
          cause: 'HTTP stream closed during migration',
        );
      }

      await onContinuityProven?.call();

      final ram = _requireSession().ramStore(_nextStoreId++);
      try {
        await _retryBusy(
          () => ram.register(job.file.path, ringBytes: ringBytes),
        );
      } catch (_) {
        await _releaseRam(ram);
        rethrow;
      }
      job.ram = ram;
      job.ringBytes = ringBytes;
      // The disk copy is not trusted (the disk is full): everything is fetched again from logicalOffset.
      job.copied = RangeSet.empty();
      job.evicted = RangeSet.empty();
      job.failures = 0;
      job.outage = null;
      job.retryAt = null;
      final span = math.min(
        total - logicalOffset,
        math.max(_firstWindow, math.min(ringBytes, job.desired?.length ?? ringBytes)),
      );
      job.desired = span > 0
          ? ByteRange(
              logicalOffset,
              (logicalOffset + span - 1).clamp(logicalOffset, total - 1),
            )
          : null;
      job.demand = job.desired;
      await job.diskStore.deleteAll();
      for (final path in [
        job.file.path,
        '${job.file.path}.aria2',
        '${job.file.path}.evicted',
      ]) {
        final file = File(path);
        try {
          if (await file.exists()) await file.delete();
        } on PathNotFoundException {
          // Already removed.
        }
      }
      job.changes.add(job.copied);
      await _queueBounded(job);
      return ram;
    });
  }

  Future<OriginAnswer> _probeMigrationContinuity(
    _Job job,
    int offset,
    int total, {
    RequestCancelToken? abort,
  }) async {
    final cancel = RequestCancelToken();
    final unregisterJob = job.migrationAbort.onCancel(cancel.cancel);
    final unregisterCaller = abort?.onCancel(cancel.cancel);
    try {
      OriginAnswer? answer;
      final bytes = await readAll(
        OriginLane.read(
          job.spec.uri,
          options: job.options,
          headers: originHeaders(job.spec, job.options),
          start: offset,
          endInclusive: offset,
          priority: (_) => LanePriority.open,
          what: 'migration continuity probe',
          single: true,
          logger: _logger,
          abort: cancel,
          onAnswer: (a) => answer = a,
        ),
      );
      if (cancel.isCancelled) {
        throw const TransportFailure.engineUnavailable(
          cause: 'migration continuity probe aborted',
        );
      }
      if (bytes.length != 1) {
        throw TransportFailure.httpUnreachable(
          cause: 'migration probe expected 1 byte at $offset, got ${bytes.length}',
        );
      }
      final first = answer;
      if (first == null) {
        throw const TransportFailure.httpUnreachable(
          cause: 'migration probe completed without an origin answer',
        );
      }
      return first;
    } finally {
      unregisterJob();
      unregisterCaller?.call();
    }
  }

  @override
  Future<void> remove(String jobId) async {
    final job = _jobs[jobId];
    if (job == null) return;
    job.closing = true;
    job.interruptReads();
    await job.waitReadThrough();
    await job.tailDone;
    await job.run(() async {
      try {
        await _statusBounded(job, queue: false);
      } on Object catch (error, stack) {
        // Teardown: a failure of the last status poll must not stop the cleanup or fail the close.
        _logger?.warn(
          'final status poll failed on remove',
          error: error,
          stack: stack,
        );
      } finally {
        await _cancelWindow(job);
        if (job.ram == null && !job.diskFrozen) {
          await _saveCoverage(job, allowClosing: true);
          final marker = File('${job.file.path}.evicted');
          if (await marker.exists()) await marker.delete();
        }
        _jobs.remove(jobId);
        final ram = job.ram;
        if (ram != null) await _releaseRam(ram);
        await job.close();
      }
    });
  }

  @override
  Future<void> stop() async {
    for (final job in _jobs.values) {
      job.closing = true;
      job.interruptReads();
      job.ram?.release();
    }
    final session = _session;
    _session = null;
    started = false;
    session?.dispose();
    for (final job in _jobs.values.toList()) {
      job.through?.cancel();
      await job.waitReadThrough();
      await job.tailDone;
      await job.run(() async {
        await job.window?.close();
        await job.close();
      });
    }
    _jobs.clear();
    OriginLane.closeAll();
  }

  Aria2FfiSession _requireSession() {
    final session = _session;
    if (session == null || session.isDisposed) {
      throw const TransportFailure.engineUnavailable(
        cause: 'libaria2 session is not running',
      );
    }
    return session;
  }

  /// Releases a stream's memory store on close: retried while the engine
  /// thread holds the session; a store the engine already dropped is gone.
  Future<void> _releaseRam(Aria2RamStore ram) async {
    await _retryBusy(ram.release);
  }

  void _noteRateLimited(_Job job, OriginRateLimited error) {
    final until = DateTime.now().add(
      error.retryAfter ?? const Duration(seconds: 5),
    );
    job.outage = TransportFailure.httpUnreachable(cause: error);
    job.retryAt = until;
    job.waitUntil = until;
    _logger?.warn(
      'origin asks to wait ${until.difference(DateTime.now()).inSeconds} s',
      error: error,
    );
  }

  Future<T> _retryBusy<T>(T Function() operation) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (true) {
      try {
        return operation();
      } on Aria2FfiException catch (error) {
        if (error.code != -3 || DateTime.now().isAfter(deadline)) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }
  }
}

class _Job {
  _Job(this.spec, this.file, this.options)
    : diskStore = BlockDiskStore(file.path);
  final SourceSpec spec;
  TransportOptions options;
  final File file;
  final BlockDiskStore diskStore;
  int? totalBytes;
  ByteRange? desired;
  ByteRange? demand;

  /// Memory store of a stream with no disk budget (null: bytes go to [file]), its ring and
  /// what to call when a disk write finds the disk full.
  Aria2RamStore? ram;
  int ringBytes = 0;
  void Function()? onDiskFull;
  String? validator;
  bool validatorKnown = false;
  bool diskFrozen = false;
  bool migrationAttempted = false;
  TransportFailure? migrationFailure;
  final migrationAbort = RequestCancelToken();
  final Set<Future<void>> throughTasks = {};
  Future<void>? tailDone;

  void recordAnswer(OriginAnswer answer) {
    if (!validatorKnown) {
      validator = answer.validator;
      validatorKnown = true;
    }
  }

  Future<void> waitReadThrough() async {
    while (throughTasks.isNotEmpty) {
      await Future.wait(throughTasks.toList());
    }
  }

  /// Every downloaded byte moves into the file, not only demanded ones.
  bool copyAll = false;

  /// Bumped by each demand window change; lets a running copy yield to it.
  int seekEpoch = 0;
  final changes = StreamController<RangeSet>.broadcast();
  RangeSet copied = RangeSet.empty();
  OpenTiming? timing;
  _ReadThrough? through;
  int generation = 0;
  bool closing = false;
  bool get waitingForOrigin =>
      waitUntil != null && DateTime.now().isBefore(waitUntil!);
  final tailAbort = RequestCancelToken();
  void interruptReads() {
    final previous = through;
    through = null;
    previous?.cancel();
    previous?.abort.cancel();
    window?.interrupt();
    tailAbort.cancel();
    migrationAbort.cancel();
  }

  /// A final origin answer from the read-through; the next status poll throws it.
  TransportFailure? fatal;
  int savedBytes = 0;
  DateTime savedAt = DateTime.fromMillisecondsSinceEpoch(0);
  // Ranges punched out of the file: aria2 still believes it has them.
  RangeSet evicted = RangeSet.empty();
  Aria2Window? window;

  /// Network outage state of a bounded job: consecutive failed windows, the
  /// earliest time the next one may start, and the failure to report.
  int failures = 0;
  bool firstWindowOpened = false;
  DateTime? retryAt;

  /// The origin's own Retry-After ends then (reported to the reader).
  DateTime? waitUntil;
  TransportFailure? outage;
  Future<void> _tail = Future.value();
  Future<void> close() async {
    await changes.close();
  }

  Future<T> run<T>(Future<T> Function() operation) {
    final result = _tail.then((_) => operation());
    // Each caller receives its failure; queue recovery lets cleanup still run.
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}

/// One origin GET streaming into the file from [start]; [position] is the next byte to write.
class _ReadThrough {
  _ReadThrough(this.start, this.generation) : position = start;
  final int generation;
  final watch = Stopwatch()..start();
  final abort = RequestCancelToken();
  final int start;
  int position;
  bool cancelled = false;
  bool finished = false;

  void cancel() => cancelled = true;
}

/// Opens the in-process aria2 shim. A platform whose libaria2 is not built
/// yet fails here, naming the missing library; there is no fallback.
DynamicLibrary openAria2Library() {
  if (Platform.isIOS) return DynamicLibrary.process();
  if (Platform.isAndroid) {
    return DynamicLibrary.open('libtransport_aria2_shim.so');
  }
  if (Platform.isWindows) {
    return DynamicLibrary.open('transport_aria2_shim.dll');
  }
  if (Platform.isMacOS) {
    const name = 'libtransport_aria2_shim.dylib';
    try {
      return DynamicLibrary.open(name);
    } catch (_) {
      for (final path in <String>[
        '${File(Platform.resolvedExecutable).parent.path}/../Frameworks/$name',
        '${Directory.current.path}/macos/libs/$name',
        '${Directory.current.path}/packages/transport/macos/libs/$name',
        '${Directory.current.path}/../packages/transport/macos/libs/$name',
      ]) {
        if (File(path).existsSync()) return DynamicLibrary.open(path);
      }
      rethrow;
    }
  }
  throw UnsupportedError(
    'libaria2 is not built for ${Platform.operatingSystem} yet '
    '(missing libtransport_aria2 shim)',
  );
}

/// Stops a window download. One that already finished or was removed (its state is past 0..2, or its handle is
/// gone) has nothing to stop: aria2 answers `-1` to removing it, which is not a failure. [state] throws
/// [Aria2FfiException] code -3 for a gone handle. Any other failure is rethrown.
@visibleForTesting
Future<void> removeWindowDownload({
  required int Function() state,
  required Future<void> Function() remove,
  required Future<void> Function() awaitStopped,
}) async {
  bool running() {
    try {
      return state() <= 2;
    } on Aria2FfiException catch (error) {
      if (error.code == -3) return false;
      rethrow;
    }
  }

  if (!running()) return;
  try {
    await remove();
    await awaitStopped();
  } on Aria2FfiException {
    // It may have finished between the check and the remove.
    if (!running()) return;
    rethrow;
  }
}
