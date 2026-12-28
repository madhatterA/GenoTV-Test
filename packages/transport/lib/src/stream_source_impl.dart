import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';
import 'package:flutter/widgets.dart';

import 'cache/cache_budget.dart';
import 'cache/http_playback_budget.dart';
import 'cache/http_read_window.dart';
import 'cache/playback_budget.dart';
import 'cache/torrent_playback_budget.dart';
import 'cache/cache_governor.dart' show RamLimits;
import 'cache/disk_speed.dart';
import 'cache/storage_policy.dart';
import 'cache/fs_native.dart';
import 'cache/range_ops.dart';
import 'cache/resume_pack.dart';
import 'http/aria2_backend.dart';
import 'http/block_disk_store.dart';
import 'http/http_backend_factory.dart';
import 'http/http_sparse_source.dart';
import 'http/origin_lane.dart';
import 'http/range_support_probe.dart';
import 'open_timing.dart';
import 'local/local_file_handle.dart';
import 'server/hls_proxy.dart';
import 'server/range_server.dart';
import 'server/sparse_source.dart';
import 'torrent/media_file_selector.dart';
import 'torrent/lt_ffi_session.dart';
import 'torrent/piece_mapper.dart';
import 'torrent/torrent_metadata.dart';
import 'torrent/torrent_options.dart';
import 'torrent/torrent_fetch.dart';
import 'torrent/torrent_session.dart';
import 'torrent/torrent_sparse_source.dart';

/// `TRANSPORT_LT_ALERT_TRACKER_ERROR` in lt_shim.h.
const int _ltAlertTrackerError = 5;

const String dhtStateFileName = 'dht_state.bin';

const Duration torrentMetadataTimeout = Duration(seconds: 60);
const Duration _seedDuration = Duration(minutes: 30);
const Duration _seedRatioCheck = Duration(seconds: 10);

typedef RangeServerFactory = Future<RangeServer> Function(AppLogger logger);
typedef HttpBackendFactory = Aria2Backend Function({
  AppLogger? logger,
  void Function()? onDiskFull,
  bool boundedTransfers,
});
typedef TorrentSessionAdapterFactory = Future<TorrentSessionAdapter> Function(
  String savePath,
);

abstract interface class TorrentSessionAdapter {
  Future<void> start();
  Future<TorrentHandleAdapter> addMagnet(
    String magnet, {
    required String savePath,
    bool payloadPaused = false,
  });
  Future<TorrentHandleAdapter> addTorrent(
    Uint8List data, {
    required String savePath,
    bool payloadPaused = false,
  });
  Future<TorrentHandleAdapter> loadResume(
    Uint8List data, {
    required String savePath,
    bool payloadPaused = false,
  });
  Future<void> dispose();
}

abstract interface class TorrentHandleAdapter {
  bool get metadataReady;
  List<TorrentFile> get files;
  int get pieceLength;
  TorrentSourceAdapter createSource({
    required int fileIndex,
    required PieceMapper mapper,
  });
  Uint8List saveResume();
  void setPiecePriority(int piece, int priority);
  void setPieceDeadline(int piece, int deadlineMs);
  void prioritizeFiles(List<int> priorities);
  void clearPieceDeadlines();
  Future<void> close();
}

abstract interface class TorrentSourceAdapter implements SparseSource {
  Future<void> seekHint(int byteOffset);
  SourceStatus get currentStatus;
  Future<void> dispose();
}

int _fnv1a(String text) {
  var hash = 0xcbf29ce484222325;
  for (final byte in utf8.encode(text)) {
    hash = (hash ^ byte) * 0x100000001b3;
  }
  return hash.toUnsigned(64);
}

class _StoragePlan {
  const _StoragePlan(
    this.mode,
    this.limit, [
    this.ramBudget = 0,
    this.inMemory = false,
    this.diskWindow,
  ]);
  final StorageMode mode;
  final int limit;

  /// The stream is held in memory only (Streaming mode and not complete on disk).
  final bool inMemory;
  final int? diskWindow;

  /// Memory a streaming session may use (see [ramBudgetBytes]).
  final int ramBudget;
}

class StreamSourceImpl implements StreamSource {
  StreamSourceImpl({
    required AppLogger logger,
    required this.cacheDir,
    this._state,
    this.resumeDir,
    this.protectedKeys,
    this.onKeepCompleted,
    this.startupScanLimit = 64,
    TorrentSessionAdapterFactory? torrentSessionFactory,
    RangeServerFactory? rangeServerFactory,
    @visibleForTesting HttpBackendFactory? httpBackendFactory,
    this.stallTimeout = const Duration(seconds: 8),
    this.measureDiskSpeed = true,
    this.playbackGrants,
    this.residentBytes,
    this.systemAvailableBytes,
    this.processAvailableBytes,
    this.exactCacheLimit = false,
    this.fs,
    this.udpBlockedGrace = const Duration(seconds: 15),
    this.fakeIpProbe = fakeIpActive,
  }) : _logger = logger.scoped('transport'),
       _torrentSessionFactory =
           torrentSessionFactory ?? _nativeTorrentSessionFactory,
       _rangeServerFactory =
           rangeServerFactory ??
           ((logger) => RangeServer.start(logger: logger)),
       _httpBackendFactory = httpBackendFactory ?? _defaultHttpBackendFactory {
    _startupExpiry = _budgetObject()
        .reconcileOrphans(maxEntries: startupScanLimit)
        .then<void>((_) {})
        .catchError((Object error, StackTrace stack) {
          _logger.error('Cache expiry failed', error: error, stack: stack);
        });
    playbackGrants?.addPressureListener(_onMemoryPressure);
  }

  final AppLogger _logger;
  final Directory cacheDir;

  /// Optional durable folder for `.resume` and `.pack` metadata, kept separate
  /// from disposable media cache in [cacheDir].
  final Directory? resumeDir;

  /// Optional callback returning kept/downloaded source keys to spare from
  /// cache eviction and startup reconciliation.
  final Set<String> Function()? protectedKeys;

  /// Called when a kept download finishes writing the entire file to disk.
  final void Function(String sourceKey, DateTime completedAt)? onKeepCompleted;

  /// Upper bound on directory entries inspected per startup reconciliation scan.
  final int startupScanLimit;

  /// How long the TCP paths get once UDP is known to be dead (tests shorten it).
  final Duration udpBlockedGrace;

  /// Whether the tunnel hands out fake-IP addresses (tests replace it).
  final Future<bool> Function() fakeIpProbe;

  /// How long a waiting reader may see no bytes before the HTTP download restarts (tests shorten it).
  final Duration stallTimeout;

  /// Whether the first open measures the cache volume's write speed in the
  /// background (tests that count files in the cache directory turn it off).
  final bool measureDiskSpeed;
  final PlaybackLedger? playbackGrants;
  final int Function()? residentBytes;
  final int? Function()? systemAvailableBytes;
  final int? Function()? processAvailableBytes;

  /// Tests of the cache window mechanics: `cacheLimitBytes` is the exact
  /// limit (always window mode, no free-space budget, no limit updates).
  @visibleForTesting
  final bool exactCacheLimit;

  /// Tests: a file-system probe with scripted free space.
  @visibleForTesting
  final FsNative? fs;
  final TransportStateRepository? _state;
  final TorrentSessionAdapterFactory _torrentSessionFactory;
  final RangeServerFactory _rangeServerFactory;
  final HttpBackendFactory _httpBackendFactory;

  static Aria2Backend _defaultHttpBackendFactory({
    AppLogger? logger,
    void Function()? onDiskFull,
    bool boundedTransfers = false,
  }) => createHttpBackend(
    logger: logger,
    onDiskFull: onDiskFull,
    boundedTransfers: boundedTransfers,
  );
  final Map<SourceSpec, Future<_SharedOpen>> _opens =
      <SourceSpec, Future<_SharedOpen>>{};
  // Cache files of the streams that are open right now; clearCache keeps them.
  final Map<SourceSpec, String> _openFiles = <SourceSpec, String>{};
  final Set<String> _activeTorrentDirs = <String>{};
  CacheBudget? _budget;
  StorageMonitor? _monitor;
  DiskSpeedProbe? _speedProbe;
  int? _observedDiskSpeed;
  Future<void>? _speedMeasure;
  late final Future<void> _startupExpiry;
  RangeServer? _server;
  Future<HlsProxy>? _hlsProxy;
  Aria2Backend? _httpBackend;

  /// Tests: the HTTP backend once a stream has opened.
  @visibleForTesting
  Aria2Backend? get httpBackend => _httpBackend;
  final Map<String, Future<void> Function()> _seeding = {};
  final Set<Future<void> Function(MemoryPressureLevel)> _pressureCallbacks = {};

  void _onMemoryPressure(MemoryPressureLevel level) {
    if (_disposed) return;
    unawaited(
      _budgetObject().evictInactive().then<void>((_) {}).catchError((
        Object error,
        StackTrace stack,
      ) {
        _logger.warn('Pressure cache eviction failed', error: error, stack: stack);
      }),
    );
    for (final cb in _pressureCallbacks.toList()) {
      unawaited(
        cb(level).catchError((Object error, StackTrace stack) {
          _logger.warn('Pressure stream handler failed', error: error, stack: stack);
        }),
      );
    }
  }
  TransportOptions? _latestOptions;
  TorrentSessionAdapter? _torrentSession;
  final _ramTorrents = <String>{};
  // Open torrents by source key: their resume data is saved when the app is
  // paused (Android TV kills paused apps) as well as when playback ends.
  final Map<String, TorrentHandleAdapter> _liveTorrents = {};
  _PauseObserver? _pauseObserver;
  DateTime? _diskFreezeUntil;
  bool get _diskCommitmentsFrozen =>
      _diskFreezeUntil != null && DateTime.now().isBefore(_diskFreezeUntil!);
  void _freezeDiskCommitments() {
    _diskFreezeUntil = DateTime.now().add(const Duration(minutes: 10));
  }

  bool _disposed = false;

  /// True while any transport stream handle is currently open.
  bool get hasActiveStreams => _opens.isNotEmpty;

  /// Verifies that any started loopback transport servers (`RangeServer`,
  /// `HlsProxy`) still accept connections and transparently rebinds them if OS
  /// suspension closed their listening sockets.
  Future<void> ensureServersListening({String reason = 'resume_rebind'}) async {
    if (_disposed) return;
    final server = _server;
    if (server != null) {
      await server.ensureListening(reason: reason);
    }
    final hlsFuture = _hlsProxy;
    if (hlsFuture != null) {
      try {
        final proxy = await hlsFuture;
        if (!_disposed) await proxy.ensureListening(reason: reason);
      } on Object catch (error, stack) {
        _logger.warn(
          'HLS proxy rebind check failed',
          error: error,
          stack: stack,
        );
      }
    }
  }

  static String _httpSizedKey(String baseKey, int? totalBytes) =>
      totalBytes != null && totalBytes > 0 ? '$baseKey|size:$totalBytes' : baseKey;

  @override
  Future<StreamHandle> open(
    SourceSpec spec, {
    TransportOptions options = const TransportOptions(),
  }) async {
    if (_disposed) throw StateError('stream source is disposed');
    final existing = _opens[spec];
    if (existing != null) {
      final shared = await existing;
      if (!shared._closed) return shared.acquire();
      // The previous open is still tearing down (Retry right after an error): wait for it, then open afresh.
      await shared._closing;
      return open(spec, options: options);
    }
    final opening = _open(spec, options);
    _opens[spec] = opening;
    try {
      return (await opening).acquire();
    } catch (error) {
      if (identical(_opens[spec], opening)) unawaited(_opens.remove(spec));
      // Only non-terminal range-probe incompatibilities fall back to direct
      // mpv playback via _FailedHandle. Terminal HTTP failures (404/401/403/
      // 410/DNS/rate-limit) rethrow immediately so PlaybackSession fails fast
      // without allocating mpv cache or mounting a video surface.
      if (spec.kind == SourceKind.httpUrl &&
          error is TransportFailure &&
          error.code == 'transport.http.no_range_support') {
        final failed = _SharedOpen(
          _FailedHandle(spec.uri, error),
          onClose: () => _remove(spec),
        );
        _opens[spec] = Future<_SharedOpen>.value(failed);
        return failed.acquire();
      }
      rethrow;
    }
  }

  /// A rate-limited or briefly failing origin is waited out (its Retry-After,
  /// capped at 60 s) instead of failing the open; the last answer is final.
  Future<RangeProbeResult> _probeOrWait(
    SourceSpec spec,
    TransportOptions options, {
    int headBytes = RangeSupportProbe.defaultHeadBytes,
  }) async {
    const attempts = 5;
    final started = Stopwatch()..start();
    for (var attempt = 1; ; attempt++) {
      try {
        return await RangeSupportProbe(
          options: options,
          logger: _logger,
        ).probe(spec, headBytes: headBytes);
      } on OriginRateLimited catch (error) {
        final wait = error.retryAfter ?? Duration(seconds: 2 * attempt);
        if (attempt >= attempts ||
            started.elapsed + wait > const Duration(minutes: 2)) {
          throw TransportFailure.httpUnreachable(cause: error);
        }
        _logger.warn(
          'origin busy at open, waiting ${wait.inSeconds}s (attempt $attempt)',
          error: error,
        );
        await Future<void>.delayed(wait);
      }
    }
  }

  Future<_SharedOpen> _open(SourceSpec spec, TransportOptions options) async {
    if (spec.kind == SourceKind.localFile) {
      return _SharedOpen(
        await LocalFileHandle.open(spec.uri),
        onClose: () => _remove(spec),
      );
    }
    if (spec.kind == SourceKind.hlsUrl) {
      final ledger = playbackGrants;
      final lease = ledger?.open(PlaybackWriter.transport);
      try {
        int? ram;
        if (lease != null && ledger != null) {
          final totalRam = _measure(() => _budgetObject().fs.totalRamBytes());
          final resident = residentBytes?.call();
          final avail = _availableMemory(totalRam, resident);
          final ceiling = ledger.ceilingFor(96 * 1024 * 1024);
          final sample = PlaybackCapacity(
            sampledAt: ledger.now,
            volume: 'media',
            processAvailable: avail.processAvailable,
            systemAvailable: avail.systemAvailable,
            totalRam: totalRam,
            rss: resident,
            portableFallback: true,
            ceiling: ceiling,
            pressure: ledger.activePressureCap,
          );
          final budget = math.min(
            sample.ramAllowance(ledger.promisedRam),
            ceiling,
          );
          // Always leave headroom for EngineCacheProfile (>= 1 MiB, normally
          // 1/4 of budget) so HLS proxy reservation cannot starve mpv's queue.
          final engineShare = math.max(2 * 1024 * 1024, budget ~/ 4);
          final targetRam = math.max(0, budget - engineShare);
          ram = lease.reserve(
            sample,
            ram: targetRam,
            minimumRam: HlsProxy.minimumRam,
          ).ram;
          if (ram < HlsProxy.minimumRam) {
            throw const TransportFailure.memoryInsufficient(
              cause: 'Insufficient memory for the HLS stream',
            );
          }
        }
        final proxy = await (_hlsProxy ??= _startHlsProxy());
        await proxy.ensureListening(reason: 'pre_open_rebind');
        final uri = proxy.register(spec, options, ram: ram, release: lease?.close);
        return _SharedOpen(
          HlsProxyHandle(proxy, uri),
          onClose: () => _remove(spec),
        );
      } catch (_) {
        lease?.close();
        rethrow;
      }
    }
    if (spec.kind != SourceKind.httpUrl) return _openTorrent(spec, options);
    final ledger = playbackGrants;
    if (ledger == null) return _openHttp(spec, options, null);
    final reservation = HttpPlaybackBudget(
      ledger,
      totalRam: _measure(() => _budgetObject().fs.totalRamBytes()),
      resident: residentBytes,
    );
    try {
      reservation.beforeProbe();
      return await _openHttp(spec, options, reservation);
    } catch (_) {
      reservation.close();
      rethrow;
    }
  }

  Future<HlsProxy> _startHlsProxy() async {
    try {
      return await HlsProxy.start(logger: _logger);
    } catch (_) {
      _hlsProxy = null;
      rethrow;
    }
  }

  int? _measure(int Function() read) {
    try {
      return read();
    } on FsNativeException {
      _logger.warn('Playback capacity probe unavailable. Using a bounded RAM fallback.');
      return null;
    }
  }

  Future<_SharedOpen> _openHttp(
    SourceSpec spec,
    TransportOptions options,
    HttpPlaybackBudget? reservation,
  ) async {
    await cacheDir.create(recursive: true);
    // First, so expiry applies before this item's own entry is looked up.
    final budget = await _cacheBudget(options);
    final timing = OpenTiming(_logger);
    final baseKey = deriveSourceKey(spec);
    var effectiveKey = baseKey;
    DownloadRecord? previous;
    try {
      if (spec.cacheKey != null &&
          spec.expectedBytes != null &&
          spec.expectedBytes! > 0) {
        final sizedKey = _httpSizedKey(baseKey, spec.expectedBytes);
        final sized = await _state?.get(sizedKey);
        if (sized != null) {
          previous = sized;
          effectiveKey = sizedKey;
        } else {
          final baseRecord = await _state?.get(baseKey);
          if (baseRecord != null &&
              baseRecord.totalBytes == spec.expectedBytes) {
            previous = baseRecord;
          } else if (baseRecord != null && baseRecord.totalBytes != null) {
            // Different mirror size than baseKey's stored partial: keep
            // baseKey intact and index this mirror under its size-scoped key.
            effectiveKey = sizedKey;
          } else {
            previous = baseRecord;
          }
        }
      } else {
        previous = await _state?.get(baseKey);
      }
    } catch (error, stack) {
      throw TransportFailure.engineUnavailable(
        cause: 'transport state repository failed: $error',
        stack: stack,
      );
    }
    final previousPath = previous?.filePath;
    if (previousPath != null &&
        previousPath.startsWith('${cacheDir.path}/') &&
        await _cachedHttpIsHtml(previousPath)) {
      _logger.warn('Discarding a cached HTML response for an HTTP stream');
      await _discardPartialByKey(effectiveKey, previousPath);
      previous = null;
    }
    // A complete copy on disk is served without asking the origin. A partial one with a stored size starts at
    // once and is checked against the origin in the background: the blocking probe is a full round trip.
    final complete = await _completeOnDisk(previous);
    if (reservation != null && complete && previousPath != null &&
        previousPath.startsWith('${cacheDir.path}/')) {
      // A verified, complete file needs neither a writer nor a new cache.
      final file = await LocalFileHandle.open(File(previousPath).uri);
      _openFiles[spec] = previousPath;
      reservation.close();
      return _SharedOpen(file, onClose: () => _remove(spec));
    }
    final storedPath = previous?.filePath;
    final trusted =
        !complete &&
        previous != null &&
        (previous.totalBytes ?? 0) > 0 &&
        (spec.expectedBytes == null ||
            previous.totalBytes == spec.expectedBytes) &&
        storedPath != null &&
        storedPath.startsWith('${cacheDir.path}/') &&
        await File(storedPath).exists();
    final RangeProbeResult probe;
    if (complete || trusted) {
      probe = RangeProbeResult(
        uri: spec.uri,
        totalBytes: previous!.totalBytes,
        validator: previous.validator,
        supported: true,
      );
      timing.mark(
        complete
            ? 'probe skipped: complete on disk'
            : 'probe skipped: stored size',
      );
    } else {
      timing.mark('probe start');
      probe = await _probeOrWait(spec, options);
      timing.mark('probe end');
    }
    if (previous != null &&
        previous.totalBytes != null &&
        probe.totalBytes != null &&
        previous.totalBytes != probe.totalBytes) {
      if (spec.cacheKey != null) {
        // Alternate mirror/encode with a different size under a shared base
        // cache key: preserve the existing valid partial and open a distinct
        // size-scoped pack/record for this origin size.
        final sizedKey = _httpSizedKey(baseKey, probe.totalBytes);
        effectiveKey = sizedKey;
        previous = await _state?.get(sizedKey);
      } else if (previous.validator != null &&
          probe.validator != null &&
          previous.validator != probe.validator) {
        _logger.warn(
          'cached validator and size differ from upstream '
          '(${previous.totalBytes} -> ${probe.totalBytes}): discarding the partial',
        );
        final stale = previous.filePath;
        if (stale != null) {
          await _discardPartialByKey(effectiveKey, stale);
        } else {
          await _state?.delete(effectiveKey);
        }
        previous = null;
      }
    } else if (previous?.validator != null &&
        probe.validator != null &&
        previous!.validator != probe.validator) {
      // CDNs often hand a different validator per edge node: the same size is the same file.
      if (previous.totalBytes == probe.totalBytes) {
        _logger.info(
          'cached validator differs from upstream, same size: keeping the cache',
        );
      } else {
        _logger.warn(
          'cached validator and size differ from upstream '
          '(${previous.totalBytes} -> ${probe.totalBytes}): discarding the partial',
        );
        final stale = previous.filePath;
        if (stale != null) {
          await _discardPartialByKey(effectiveKey, stale);
        } else {
          await _state?.delete(effectiveKey);
        }
        previous = null;
      }
    }
    final key = effectiveKey;
    final stored = previous?.filePath;
    final plan = reservation == null
        ? await _plan(
            budget, options, kind: 'http',
            size: probe.totalBytes ?? spec.expectedBytes, complete: complete,
          )
        : await _httpPlan(budget, options, reservation, probe.totalBytes);
    // No disk budget: the stream lives in memory and nothing of it touches the disk. The path
    // below is then only the name aria2 is given; no file of that name is ever created.
    final inRam = plan.inMemory;
    // The key embeds the full (signed, often >255 char) URL, so it cannot be a file name: use a
    // 64-bit FNV-1a hash of it. A stored path with an over-long name (written by a build that used
    // the raw key) is ignored, and so is one from another app container (every reinstall on Apple
    // devices gets a new container UUID): its directory is gone.
    final path = inRam
        ? '${cacheDir.path}/${_fnv1a(key).toRadixString(16)}.ram'
        : stored != null &&
              stored.startsWith('${cacheDir.path}/') &&
              stored.split('/').last.length <= 200
        ? stored
        : '${cacheDir.path}/${_fnv1a(key).toRadixString(16)}.partial';
    final limit = complete && probe.totalBytes != null
        ? math.max(plan.limit, probe.totalBytes!)
        : plan.limit;
    if (!inRam) {
      _openLimit(budget, limit);
      await budget.makeRoom(force: true);
    }
    var onDisk = !inRam;
    var storageAttached = false;
    var setupComplete = false;
    var setupFailed = false;
    var closing = false;
    var diskFullPending = false;
    var migrationAttempted = false;
    var migratedToRam = false;
    Future<void>? activeMigration;
    final migrationAbort = RequestCancelToken();
    late final HttpSparseSource source;
    late final String jobId;
    final backend = _httpBackend ??= identical(
            _httpBackendFactory,
            _defaultHttpBackendFactory,
          )
        ? createHttpBackend(
            logger: _logger,
            boundedTransfers: playbackGrants != null,
            stopSpeculativeReads: playbackGrants == null
                ? null
                : () => playbackGrants!.stopSpeculativeReads,
            onDiskFull: () =>
                unawaited(_diskFull('aria2 error code $aria2DiskFullCode')),
          )
        : _httpBackendFactory(
            logger: _logger,
            boundedTransfers: playbackGrants != null,
            onDiskFull: () =>
                unawaited(_diskFull('aria2 error code $aria2DiskFullCode')),
          );
    if (!inRam && await File('$path.evicted').exists()) {
      await _discardPartialByKey(key, path);
    }
    if (!inRam) _openFiles[spec] = path;
    final total = probe.totalBytes;
    final openUsed = await budget.openUsed;
    int initialAhead;
    if (plan.diskWindow case final window?) {
      initialAhead = httpWindowAhead(window, total);
    } else if (inRam) {
      final ring = plan.ramBudget;
      initialAhead = total != null && total <= ring
          ? total
          : math.max(0, ring - ring ~/ 5 - HttpSparseSource.ramEvictBatch);
    } else {
      initialAhead = total != null && total + openUsed <= budget.limit
          ? total
          : (budget.limit -
                    budget.backWindow -
                    budget.batchFor(16 * 1024 * 1024) -
                    openUsed)
                .clamp(0, budget.limit);
    }
    final readWindow = reservation == null ? null : HttpReadWindow(
      elapsed: () => reservation.ledger.now,
      pressure: () => reservation.ledger.underPressure,
    );
    if (readWindow != null && initialAhead != total) {
      initialAhead = readWindow.ahead(0, initialAhead, disk: !inRam);
    }

    // A write hit a full disk while the stream opened or played from disk:
    // queue early signals until setup completes, freeze new disk commitments,
    // verify continuity and RAM grant before deleting anything, and serialize
    // at most one recovery attempt with close().
    Future<void> runMigration() {
      if (activeMigration != null) return activeMigration!;
      if (migrationAttempted || closing || setupFailed || !onDisk) {
        return Future<void>.value();
      }
      migrationAttempted = true;
      final op = () async {
        if (closing || setupFailed || !onDisk) return;
        try {
          final ring = reservation != null
              ? reservation.migrate(total: total)
              : plan.ramBudget;
          if (ring <= 0) {
            throw const TransportFailure.memoryInsufficient(
              cause: 'Insufficient memory for HTTP disk-to-RAM migration',
            );
          }
          final resumeOffset = source.migrationOffset;
          final store = await backend.moveToRam(
            jobId,
            ring,
            resumeFrom: resumeOffset,
            onContinuityProven: source.prepareRamMigration,
            abort: migrationAbort,
          );
          if (closing) return;
          _logger.info(
            'Storage: disk full -> HTTP stream moved to memory, '
            'ring=${(ring / (1024 * 1024)).round()}MB',
          );
          if (storageAttached) {
            _detachStorage(plan);
            storageAttached = false;
          }
          onDisk = false;
          migratedToRam = true;
          _openFiles.remove(spec);
          await source.moveToRam(
            store,
            RamLimits(limit: ring, backWindow: ring ~/ 5),
            resumeFrom: resumeOffset,
          );
        } on Object catch (error, stack) {
          source.abortRamMigration();
          if (!closing) {
            final failure = error is TransportFailure
                ? error
                : TransportFailure.engineUnavailable(
                    cause: error,
                    stack: stack,
                  );
            source.fail(failure, clearAvailable: true);
            await _discardPartialStateByKey(key, path);
          }
          _logger.error(
            'Storage: moving the HTTP stream to memory failed',
            error: error,
            stack: stack,
          );
        }
      }();
      activeMigration = op;
      return op;
    }

    void handleDiskFullSignal() {
      _freezeDiskCommitments();
      _openFiles.remove(spec);
      if (sourceIsKeptFull(spec)) {
        final fullSource = source;
        if (!closing && !setupFailed) {
          fullSource.fail(
            TransportFailure.diskInsufficient(
              cause: 'disk full during kept download on ${cacheDir.path}',
            ),
          );
        }
        return;
      }
      if (inRam || migratedToRam || migrationAttempted || closing || setupFailed) {
        return;
      }
      diskFullPending = true;
      if (setupComplete) {
        unawaited(runMigration());
      }
    }

    try {
      jobId = await backend.addDownload(
        spec,
        path,
        options: options,
        totalBytes: total,
        initialWindow: total != null && total > 0 && initialAhead > 0
            ? ByteRange(0, (initialAhead - 1).clamp(0, total - 1))
            : null,
        timing: timing,
        ramRingBytes: inRam ? plan.ramBudget : null,
        onDiskFull: inRam ? null : handleDiskFullSignal,
        head: probe.head,
        validator: probe.validator,
      );
    } catch (_) {
      setupFailed = true;
      _openFiles.remove(spec);
      rethrow;
    }
    if (!inRam && !diskFullPending) {
      // Windows zero-fills everything before a far write into a non-sparse file (seconds for 2 GB): make
      // the partial sparse before the read-through's first far write. Elsewhere this is a no-op.
      try {
        final partial = File(path);
        if (!await partial.exists()) await partial.create();
        budget.fs.setSparse(path);
      } on FileSystemException catch (error, stack) {
        if (error.osError != null && isDiskFullErrno(error.osError!.errorCode)) {
          handleDiskFullSignal();
          unawaited(_diskFull('sparse partial setup'));
        } else {
          _logger.warn(
            'Storage: could not mark $path sparse; far writes may be slow',
            error: error,
            stack: stack,
          );
        }
      } on Object catch (error, stack) {
        _logger.warn(
          'Storage: could not mark $path sparse; far writes may be slow',
          error: error,
          stack: stack,
        );
      }
    }
    try {
      if (!inRam && !diskFullPending) {
        await _saveForKey(
          key,
          spec,
          path: path,
          total: probe.totalBytes,
          validator: probe.validator,
        );
      }
      final initial = await backend.status(jobId);
      final initialAvailable = initial.available;
      source = HttpSparseSource(
        file: File(path),
        totalBytes: probe.totalBytes,
        available: initialAvailable,
        backend: backend,
        jobId: jobId,
        logger: _logger,
        timing: timing,
        ram: backend.ramStore(jobId),
        readWindow: readWindow,
        stallTimeout: stallTimeout,
        pressure: playbackGrants == null ? null : () => playbackGrants!.underPressure,
        criticalPressure: playbackGrants == null
            ? null
            : () => playbackGrants!.stopSpeculativeReads,
        onDiskFailure: inRam
            ? null
            : () async {
                handleDiskFullSignal();
              },
      );
    } catch (_) {
      setupFailed = true;
      _openFiles.remove(spec);
      await backend.remove(jobId);
      rethrow;
    }
    Future<void> handleSourcePressure(MemoryPressureLevel level) =>
        source.onMemoryPressure(level);
    _pressureCallbacks.add(handleSourcePressure);
    source.enableCacheLimit(
      budget: budget,
      fs: budget.fs,
      logger: _logger,
      diskWindow: plan.diskWindow,
      ramLimits: inRam
          ? RamLimits(limit: plan.ramBudget, backWindow: plan.ramBudget ~/ 5)
          : null,
      onClosing: inRam
          ? null
          : (stop) async {
              if (migratedToRam || migrationAttempted || diskFullPending) {
                return;
              }
              final size = source.totalBytes;
              if (size != null && size > 0) {
                await budget.writePack(
                  PackInfo.closed(
                    key: key,
                    stop: stop,
                    total: size,
                    validator: probe.validator,
                  ),
                );
              }
            },
    );
    source.startMonitoring();
    // The stored size is checked here, off the open path. For unkeyed URLs a
    // different size is saved so the next open refreshes it; keyed mirrors
    // preserve their existing size-scoped partial without dropping it.
    RangeProbeResult? checked;
    if (trusted) {
      final stored = probe.totalBytes;
      unawaited(() async {
        try {
          final fresh = await _probeOrWait(spec, options, headBytes: 1);
          if (fresh.totalBytes != stored) {
            if (spec.cacheKey != null && fresh.totalBytes != null) {
              _logger.info(
                'mirror origin size (${fresh.totalBytes}) differs from stored ($stored); '
                'preserving existing partial and scoping future opens by size',
              );
            } else {
              checked = fresh;
              _logger.warn(
                'stored size $stored differs from the origin (${fresh.totalBytes}): '
                'the partial is dropped on the next open',
              );
            }
          } else {
            checked = fresh;
          }
        } on Object catch (error, stack) {
          _logger.warn('background probe failed', error: error, stack: stack);
        }
      }());
    }
    final RangeServer server;
    final Uri playbackUri;
    try {
      server = _server ??= await _rangeServerFactory(_logger);
      await server.ensureListening(reason: 'pre_open_rebind');
      if (!inRam && !diskFullPending) {
        _attachStorage(plan, limit);
        storageAttached = true;
      }
      playbackUri = server.register(
        source,
        timing: timing,
        filename: spec.uri.pathSegments.isEmpty
            ? 'stream'
            : spec.uri.pathSegments.last,
      );
    } catch (_) {
      setupFailed = true;
      if (storageAttached) {
        _detachStorage(plan);
        storageAttached = false;
      }
      _pressureCallbacks.remove(handleSourcePressure);
      _openFiles.remove(spec);
      await source.dispose();
      await backend.remove(jobId);
      rethrow;
    }
    setupComplete = true;
    if (diskFullPending && !closing) {
      unawaited(runMigration());
    }
    return _SharedOpen(
      _RemoteHandle(
        playbackUri,
        source,
        onSeek: source.seekHint,
        onDispose: () async {
          closing = true;
          _pressureCallbacks.remove(handleSourcePressure);
          migrationAbort.cancel();
          try {
            await activeMigration;
          } on Object {
            // runMigration logs and surfaces any failure on source.
          }
          if (storageAttached) {
            _detachStorage(plan);
            storageAttached = false;
          }
          onDisk = false;
          server.unregister(playbackUri);
          try {
            await source.dispose();
          } finally {
            await backend.remove(jobId);
            reservation?.close();
          }
          if (!inRam && !migratedToRam && !migrationAttempted && !diskFullPending) {
            await _saveForKey(
              key,
              spec,
              path: path,
              total: checked?.totalBytes ?? source.totalBytes,
              validator: checked?.validator ?? probe.validator,
            );
          }
        },
      ),
      onClose: () => _remove(spec),
    );
  }

  /// The `.torrent` the provider linked (magnet `xs`), fetched over HTTPS so
  /// metadata does not depend on UDP trackers or DHT. Null opens the magnet.
  Future<Uint8List?> _providerTorrentFile(
    Uri magnet,
    TransportOptions options,
    _NativeTorrentSessionAdapter? native,
  ) async {
    final link = torrentFileLink(magnet);
    if (link == null) return null;
    final bytes = await fetchTorrentFile(
      link, options, _logger,
      maxBytes: playbackGrants == null ? null : TorrentPlaybackBudget.metadata ~/ 2,
    );
    if (bytes == null) return null;
    final want = magnetInfoHash(magnet);
    if (native != null && want != null) {
      String got;
      try {
        got = native._session.native.infoHashOf(bytes).toLowerCase();
      } on Object catch (error) {
        _logger.warn('torrent file $link unreadable: $error');
        return null;
      }
      if (got != want) {
        _logger.warn('torrent file $link has hash $got, magnet wants $want');
        return null;
      }
    }
    _logger.info('metadata from the provider torrent file $link');
    return bytes;
  }

  Future<Uint8List> _torrentBytes(File file, bool bounded) async {
    if (!bounded) return file.readAsBytes();
    const limit = TorrentPlaybackBudget.metadata ~/ 2;
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in file.openRead(0, limit + 1)) {
      bytes.add(chunk);
    }
    if (bytes.length > limit) {
      throw const TransportFailure.engineUnavailable(
        cause: 'Torrent metadata exceeds the 2 MiB limit',
      );
    }
    return bytes.takeBytes();
  }

  Future<_SharedOpen> _openTorrent(
    SourceSpec spec,
    TransportOptions options,
  ) async {
    final ledger = playbackGrants;
    if (ledger == null) return _startTorrent(spec, options, null);
    final reservation = TorrentPlaybackBudget(ledger);
    try {
      return await _startTorrent(spec, options, reservation);
    } catch (_) {
      reservation.close();
      rethrow;
    }
  }

  ({int? processAvailable, int? systemAvailable}) _availableMemory(
    int? totalRam,
    int? resident,
  ) {
    int? clampRemaining(int? value) {
      if (value == null) return null;
      if (totalRam != null && resident != null) {
        final remaining = totalRam <= resident ? 0 : totalRam - resident;
        return math.min(value, remaining);
      }
      return value;
    }

    final proc = clampRemaining(processAvailableBytes?.call());
    final sysRaw = systemAvailableBytes != null
        ? systemAvailableBytes!.call()
        : (fs == null ? readOsAvailableRamBytes() : null);
    final sys = clampRemaining(sysRaw);
    return (processAvailable: proc, systemAvailable: sys);
  }

  /// Ephemeral bounded disk window used only when Minimal RAM mode cannot fit
  /// huge torrent pieces (4–16 MiB) while safe temp disk headroom exists.
  int? _ephemeralTempWindowBytes(CacheBudget budget, int pieceLength) {
    const mib = 1024 * 1024;
    if (pieceLength <= 0 || _diskCommitmentsFrozen) return null;
    final free = _measure(() => budget.fs.freeBytes(cacheDir.path));
    if (free == null || free <= reserveBytes) return null;
    final safe = (free - reserveBytes) ~/ 2;
    final minimum = math.max(64 * mib, 4 * pieceLength);
    if (safe < minimum) return null;
    final target = math.max(128 * mib, 8 * pieceLength);
    return math.min(safe, math.min(target, 256 * mib));
  }

  Future<_SharedOpen> _startTorrent(
    SourceSpec spec,
    TransportOptions options,
    TorrentPlaybackBudget? reservation,
  ) async {
    await cacheDir.create(recursive: true);
    // Before the torrent exists, so limiting starts the moment its metadata
    // arrives instead of after a burst of download.
    final budget = await _cacheBudget(options);
    var plan = await _plan(
      budget,
      options,
      kind: 'torrent',
      allowProbeFallback: reservation != null,
    );
    final totalRam = _measure(() => budget.fs.totalRamBytes());
    final resident = residentBytes?.call();
    final avail = _availableMemory(totalRam, resident);
    if (reservation != null) {
      if (plan.mode == StorageMode.streaming) {
        final provisionalRing = reservation.reserve(
          totalRam: totalRam,
          resident: resident,
          processAvailable: avail.processAvailable,
          systemAvailable: avail.systemAvailable,
        );
        plan = _StoragePlan(StorageMode.streaming, 0, provisionalRing, true);
      } else {
        reservation.reserveDiskWindow(
          totalRam: totalRam,
          resident: resident,
          processAvailable: avail.processAvailable,
          systemAvailable: avail.systemAvailable,
        );
        plan = _StoragePlan(
          plan.mode,
          plan.limit,
          plan.ramBudget,
          false,
          plan.limit,
        );
      }
    }
    final session = _torrentSession ??= await _startTorrentSession();
    final native = session is _NativeTorrentSessionAdapter ? session : null;
    if (reservation != null &&
        plan.mode == StorageMode.streaming &&
        native == null) {
      throw const TransportFailure.engineUnavailable(
        cause: 'Torrent playback requires bounded native memory storage',
      );
    }
    // Streaming mode: the torrent lives in memory, nothing goes to the disk.
    var inMemory = plan.mode == StorageMode.streaming && native != null;
    if (!inMemory) {
      if (plan.mode == StorageMode.streaming) _requireFloorSpace(budget);
      _openLimit(budget, plan.limit);
      await budget.makeRoom(force: true);
    }
    final key = deriveSourceKey(spec);
    _latestOptions = options;
    await _stopSeeding(key);
    final partialRamCap =
        (totalRam != null &&
                totalRam > 0 &&
                totalRam <= TorrentPlaybackBudget.lowRamThreshold) ||
            (playbackGrants?.underPressure ?? false)
        ? TorrentPlaybackBudget.diskWindowRamMin
        : TorrentPlaybackBudget.diskWindowRamMax;
    if (session is _NativeTorrentSessionAdapter) {
      try {
        session.apply(options, maxQueuedDiskBytes: partialRamCap);
      } catch (error, stack) {
        throw TransportFailure.engineUnavailable(cause: error, stack: stack);
      }
    }
    Uint8List? resume;
    try {
      if (reservation == null) resume = await _state?.torrentResumeData(key);
      if (resume != null && resume.isEmpty) resume = null;
      // The repository write is debounced and may not survive a kill; the
      // sidecar file lets a fully cached magnet reopen with no network.
      if (reservation == null) resume ??= await _readResumeFile(key);
    } catch (error, stack) {
      throw TransportFailure.engineUnavailable(
        cause: 'torrent resume repository failed: $error',
        stack: stack,
      );
    }
    // Behind a proxy trackers go through it, so only a direct run can be blocked.
    final direct = options.proxy.isEmpty;
    final fakeIp = direct && await fakeIpProbe();
    if (fakeIp) {
      _logger.warn('fake-IP address (198.18.0.0/15) found: UDP trackers skipped');
    }
    final isProtected = protectedKeys?.call().contains(key) ?? false;
    Directory? disposableDir;
    String? disposableDirName;
    var savePath = cacheDir.path;
    if (!inMemory && reservation != null && !isProtected) {
      disposableDirName =
          'torrent-window-${_fnv1a(key).toRadixString(16)}-${_resumeWrites++}';
      _activeTorrentDirs.add(disposableDirName);
      disposableDir = Directory('${cacheDir.path}/$disposableDirName');
      await disposableDir.create(recursive: true);
      savePath = disposableDir.path;
    }
    Future<void> cleanupDisposableDir() async {
      final dir = disposableDir;
      final dirName = disposableDirName;
      if (dir == null) return;
      if (protectedKeys?.call().contains(key) ?? false) {
        if (dirName != null) _activeTorrentDirs.remove(dirName);
        return;
      }
      try {
        if (await dir.exists()) await dir.delete(recursive: true);
      } on FileSystemException catch (error) {
        _logger.warn('Failed to remove disposable torrent cache: $error');
      } finally {
        if (dirName != null) _activeTorrentDirs.remove(dirName);
      }
    }

    late TorrentHandleAdapter torrent;
    String? ramKey;
    var registered = false;
    try {
      final fileBytes = resume != null
          ? null
          : spec.kind != SourceKind.torrentMagnet
          ? await _torrentBytes(File(spec.uri.toFilePath()), reservation != null)
          : await _providerTorrentFile(spec.uri, options, native);
      if (native != null) {
        // The key the native store is registered under (before the add).
        final lt = native._session.native;
        ramKey = resume != null
            ? lt.infoHashOf(resume)
            : fileBytes != null
            ? lt.infoHashOf(fileBytes)
            : lt.infoHashOf(
                Uint8List.fromList(utf8.encode(spec.uri.toString())),
                magnet: true,
              );
        if (inMemory) {
          if (reservation != null && !_ramTorrents.add(ramKey)) {
            throw const TransportFailure.engineUnavailable(
              cause: 'Another stream is using this torrent. Close it and retry.',
            );
          }
          registered = true;
          lt.ramRegister(ramKey, plan.ramBudget);
        }
      }
      torrent = resume != null
          ? await session.loadResume(
              resume,
              savePath: savePath,
              payloadPaused: true,
            )
          : fileBytes == null
          ? await session.addMagnet(
              fakeIp
                  ? withoutUdpTrackers(withHttpTrackers(spec.uri.toString()))
                  : withHttpTrackers(spec.uri.toString()),
              savePath: savePath,
              payloadPaused: true,
            )
          : await session.addTorrent(
              fileBytes,
              savePath: savePath,
              payloadPaused: true,
            );
    } catch (error, stack) {
      if (registered && ramKey != null) {
        _ramTorrents.remove(ramKey);
        native?._session.native.ramRelease(ramKey);
      }
      await cleanupDisposableDir();
      if (error is TransportFailure) rethrow;
      throw TransportFailure.torrentNoMetadata(cause: error, stack: stack);
    }
    void releaseRam() {
      if (ramKey != null) {
        _ramTorrents.remove(ramKey);
        native?._session.native.ramRelease(ramKey);
      }
    }

    if (torrent is _NativeTorrentHandleAdapter) {
      try {
        torrent.configure(options);
      } catch (error, stack) {
        await torrent.close();
        if (inMemory) releaseRam();
        await cleanupDisposableDir();
        throw TransportFailure.engineUnavailable(cause: error, stack: stack);
      }
    }
    TorrentSourceAdapter? source;
    RangeServer? server;
    Uri? playbackUri;
    var serverCreated = false;
    var transferred = false;
    try {
      final deadline = DateTime.now().add(torrentMetadataTimeout);
      // Tracker failures during the wait explain a missing-metadata failure
      // (e.g. UDP trackers blackholed by a VPN/proxy), so keep them.
      var trackerFailures = 0;
      String? lastTrackerFailure;
      final trackerWatch = session is _NativeTorrentSessionAdapter
          ? session._session.alerts
                .where((a) => a.kind == _ltAlertTrackerError)
                // libtorrent skipped this endpoint itself (loopback, tunnels):
                // no announce was made, so nothing failed (APP-13 log flood).
                .where((a) => !a.message.contains('skipping tracker announce (unreachable)'))
                .listen((a) {
                  trackerFailures++;
                  lastTrackerFailure = a.message;
                  _logger.debug('tracker announce failed: ${a.message}');
                })
          : null;
      // Direct run and every UDP tracker failed (or a fake-IP tunnel): the
      // TCP paths (provider file, http trackers) get a short grace, then the
      // open ends with a clear message instead of the full timeout.
      final udpTrackers = direct
          ? udpTrackerCount(spec.uri, options.trackers)
          : 0;
      DateTime? blockedSince;
      try {
        while (!torrent.metadataReady && DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
          if (direct && (fakeIp || (udpTrackers > 0 && trackerFailures >= udpTrackers))) {
            blockedSince ??= DateTime.now();
            if (DateTime.now().difference(blockedSince) >= udpBlockedGrace) break;
          }
        }
      } finally {
        await trackerWatch?.cancel();
      }
      if (!torrent.metadataReady && blockedSince != null) {
        throw TransportFailure.torrentUdpBlocked(
          cause: fakeIp
              ? 'fake-IP address in 198.18.0.0/15; no metadata after '
                    '${udpBlockedGrace.inSeconds} s'
              : '$trackerFailures tracker announce failures of $udpTrackers '
                    'UDP trackers, last: $lastTrackerFailure',
        );
      }
      if (!torrent.metadataReady) {
        throw TransportFailure.torrentNoMetadata(
          cause: trackerFailures == 0
              ? 'metadata did not arrive'
              : 'metadata did not arrive; $trackerFailures tracker announce '
                    'failures, last: $lastTrackerFailure',
        );
      }
      if (inMemory &&
          reservation != null &&
          !reservation.canFitInRam(torrent.pieceLength)) {
        final ephemeralLimit = _ephemeralTempWindowBytes(
          budget,
          torrent.pieceLength,
        );
        if (ephemeralLimit != null) {
          final metaResume = torrent.saveResume();
          await torrent.close();
          releaseRam();
          reservation.reserveDiskWindow(
            totalRam: totalRam,
            resident: resident,
            processAvailable: avail.processAvailable,
            systemAvailable: avail.systemAvailable,
          );
          disposableDirName =
              'torrent-ephemeral-${_fnv1a(key).toRadixString(16)}-${_resumeWrites++}';
          _activeTorrentDirs.add(disposableDirName);
          disposableDir = Directory('${cacheDir.path}/$disposableDirName');
          await disposableDir.create(recursive: true);
          savePath = disposableDir.path;
          torrent = await session.loadResume(
            metaResume,
            savePath: savePath,
            payloadPaused: true,
          );
          if (torrent is _NativeTorrentHandleAdapter) {
            torrent.configure(options);
          }
          inMemory = false;
          plan = _StoragePlan(
            StorageMode.window,
            ephemeralLimit,
            plan.ramBudget,
            false,
            ephemeralLimit,
          );
          _openLimit(budget, plan.limit);
          await budget.makeRoom(force: true);
          _logger.info(
            'Storage: torrent piece=${torrent.pieceLength} exceeds Minimal RAM -> '
            'ephemeral disk window=${(ephemeralLimit / (1024 * 1024)).round()}MB',
          );
        }
      }
      final ring = inMemory
          ? (reservation?.ringFor(torrent.pieceLength) ??
                torrentRingBytes(plan.ramBudget, torrent.pieceLength))
          : (reservation?.fallbackRingFor(torrent.pieceLength) ??
                torrentRingBytes(plan.ramBudget, torrent.pieceLength));
      final files = torrent.files;
      final selected = const MediaFileSelector().select(
        TorrentMetadata(files: files, pieceLength: torrent.pieceLength),
        fileHint: spec.fileHint,
        seasonNumber: spec.seasonNumber,
        episodeNumber: spec.episodeNumber,
        episodeTitle: spec.episodeTitle,
      );
      final fileIndex = files.indexOf(selected);
      final filePath = '$savePath/${selected.path}';
      if (!inMemory) {
        _openFiles[spec] = filePath;
      }
      if (reservation == null) {
        await _save(
          spec,
          path: filePath,
          total: selected.length,
          validator: null,
        );
        _openFiles[spec] = filePath;
      }
      final mapper = PieceMapper(
        pieceLength: torrent.pieceLength,
        fileOffsetInTorrent: selected.offset,
        fileLength: selected.length,
      );
      source = torrent.createSource(fileIndex: fileIndex, mapper: mapper);
      var onDisk = !inMemory;
      if (source is _NativeTorrentSourceAdapter) {
        if (inMemory && native != null) {
          native._session.native.ramRegister(ramKey!, ring);
          _logger.info(
            'Storage: torrent in memory, ring=${(ring / (1024 * 1024)).round()}MB '
            'piece=${torrent.pieceLength} bytes',
          );
        }
        final ramPlan = ramKey == null
            ? null
            : TorrentRam(key: ramKey, ringBytes: ring);
        await source.enableCacheLimit(
          budget: budget,
          logger: _logger,
          filePath: filePath,
          diskWindow: inMemory ? null : (plan.diskWindow ?? plan.limit),
          ram: inMemory ? ramPlan : null,
          ramFallback: inMemory ? null : ramPlan,
          onDiskFull: () => _diskFull('torrent file error'),
          // Disk full: the file is deleted (it is only our cache) and the
          // stored resume data stops claiming pieces that were on disk.
          onMovedToRam: () async {
            _detachStorage(plan);
            onDisk = false;
            _openFiles.remove(spec);
            if (disposableDir != null) {
              await cleanupDisposableDir();
            } else {
              await _deleteTorrentFile(filePath);
            }
            await budget.deletePack(key);
            if (reservation == null) {
              final bytes = torrent.saveResume();
              await _writeResumeFile(key, bytes);
              await _state?.putTorrentResumeData(key, bytes);
            }
          },
          onClosing: inMemory || disposableDir != null
              ? null
              : (stop) => budget.writePack(
                  PackInfo.closed(
                    key: key,
                    stop: stop,
                    total: selected.length,
                    pieceLength: torrent.pieceLength,
                    fileOffset: selected.offset,
                  ),
                ),
          pressure: playbackGrants == null
              ? null
              : () => playbackGrants!.underPressure,
          criticalPressure: playbackGrants == null
              ? null
              : () => playbackGrants!.stopSpeculativeReads,
        );
      } else {
        torrent.prioritizeFiles(<int>[
          for (var i = 0; i < files.length; i++) i == fileIndex ? 7 : 0,
        ]);
      }
      if (_server == null) {
        server = await _rangeServerFactory(_logger);
        _server = server;
        serverCreated = true;
      } else {
        server = _server;
      }
      await server!.ensureListening(reason: 'pre_open_rebind');
      final registeredUri = server.register(source, filename: selected.path);
      playbackUri = registeredUri;
      if (!inMemory) _attachStorage(plan, plan.limit);
      Future<void> handleTorrentPressure(MemoryPressureLevel level) async {
        if (source is _NativeTorrentSourceAdapter) {
          source.onMemoryPressure(level);
        }
      }

      if (source is _NativeTorrentSourceAdapter) {
        _pressureCallbacks.add(handleTorrentPressure);
      }
      final handle = _SharedOpen(
        _RemoteHandle(
          registeredUri,
          source,
          onSeek: source.seekHint,
          statusProvider: () => source!.currentStatus,
          onDispose: () async {
            _logger.info('torrent stream released: playback session ended');
            _pressureCallbacks.remove(handleTorrentPressure);
            if (onDisk) _detachStorage(plan);
            server!.unregister(registeredUri);
            _liveTorrents.remove(key);
            if (reservation != null) {
              try {
                await source!.dispose();
              } finally {
                try {
                  await torrent.close();
                } finally {
                  await cleanupDisposableDir();
                  await budget.deletePack(key);
                  releaseRam();
                  reservation.close();
                }
              }
              return;
            }
            try {
              final resumeBytes = torrent.saveResume();
              await _writeResumeFile(key, resumeBytes);
              final state = _state;
              if (state != null) {
                await state.putTorrentResumeData(key, resumeBytes);
                await _save(
                  spec,
                  path: filePath,
                  total: selected.length,
                  validator: null,
                );
              }
            } finally {
              await source!.dispose();
              final seeding = (_latestOptions ?? options).seeding;
              final inRam =
                  ramKey != null &&
                  (source is _NativeTorrentSourceAdapter && source.inRam);
              if (!inRam &&
                  torrent is _NativeTorrentHandleAdapter &&
                  seeding != SeedingMode.off) {
                _keepSeeding(key, torrent, seeding);
              } else {
                // A torrent in memory has nothing to seed once its stream ends.
                await torrent.close();
                if (inRam) releaseRam();
              }
            }
          },
        ),
        onClose: () => _remove(spec),
      );
      if (reservation == null) _liveTorrents[key] = torrent;
      transferred = true;
      return handle;
    } finally {
      if (!transferred) {
        try {
          if (source != null) await source.dispose();
        } finally {
          try {
            await torrent.close();
            if (inMemory) releaseRam();
          } finally {
            await cleanupDisposableDir();
            if (playbackUri != null) server?.unregister(playbackUri);
            if (serverCreated && server != null) {
              if (identical(_server, server)) _server = null;
              await server.close();
            }
          }
        }
      }
    }
  }

  /// After a stream closes, a torrent may keep seeding (ratio 1.0, or 30
  /// minutes) before it leaves the session.
  void _keepSeeding(
    String key,
    _NativeTorrentHandleAdapter torrent,
    SeedingMode mode,
  ) {
    late final Timer timer;
    Future<void> stop() async {
      timer.cancel();
      _seeding.remove(key);
      _logger.info('seeding torrent closed');
      try {
        await torrent.close();
      } catch (error, stack) {
        _logger.warn(
          'Seeding torrent close failed',
          error: error,
          stack: stack,
        );
      }
    }

    void check() {
      try {
        if (torrent.seededRatioReached) unawaited(stop());
      } catch (_) {
        unawaited(stop());
      }
    }

    timer = mode == SeedingMode.duration
        ? Timer(_seedDuration, () => unawaited(stop()))
        : Timer.periodic(_seedRatioCheck, (_) => check());
    _seeding[key] = stop;
  }

  /// Applies the live settings (rate caps, connection limit, seeding mode) to
  /// the running session and open streams; the rest wait for the next open.
  Future<void> applyGlobalOptions(TransportOptions options) async {
    if (_disposed) return;
    _latestOptions = options;
    final session = _torrentSession;
    if (session is _NativeTorrentSessionAdapter) session.apply(options);
    await _httpBackend?.updateOptions(options);
  }

  /// The running libtorrent session, for reading its settings back.
  LtFfiSession? get nativeTorrentSession {
    final session = _torrentSession;
    return session is _NativeTorrentSessionAdapter
        ? session._session.native
        : null;
  }

  /// Torrents currently kept seeding after their stream closed.
  int get seedingCount => _seeding.length;

  Future<void> _stopSeeding(String key) async => _seeding[key]?.call();

  Future<TorrentSessionAdapter> _startTorrentSession() async {
    try {
      final session = await _torrentSessionFactory(cacheDir.path);
      await session.start();
      if (session is _NativeTorrentSessionAdapter) {
        final warning = session.stateWarning;
        if (warning != null) {
          _logger.info(warning);
        } else {
          _logger.info(
            session.loadedStateBytes > 0
                ? 'dht state loaded (${session.loadedStateBytes} bytes)'
                : 'no saved dht state',
          );
        }
      }
      _pauseObserver ??= _PauseObserver(_persistOnPause)..register();
      return session;
    } catch (error, stack) {
      throw TransportFailure.engineUnavailable(cause: error, stack: stack);
    }
  }

  // Unique temp names: a pause save and a dispose save can overlap.
  int _resumeWrites = 0;

  File _resumeFile(String key) =>
      File('${(resumeDir ?? cacheDir).path}/${resumeFileName(key)}');

  Future<Uint8List?> _readResumeFile(String key) async {
    final file = _resumeFile(key);
    if (await file.exists()) {
      final bytes = await file.readAsBytes();
      return bytes.isEmpty ? null : bytes;
    }
    if (resumeDir != null) {
      final legacy = File('${cacheDir.path}/${resumeFileName(key)}');
      if (await legacy.exists()) {
        final bytes = await legacy.readAsBytes();
        return bytes.isEmpty ? null : bytes;
      }
    }
    return null;
  }

  /// Written to a temp name and renamed, so a kill never leaves half a file.
  Future<void> _writeResumeFile(String key, Uint8List bytes) async {
    await _resumeFile(key).parent.create(recursive: true);
    final tmp = File('${_resumeFile(key).path}.${_resumeWrites++}.tmp');
    await tmp.writeAsBytes(bytes, flush: true);
    await tmp.rename(_resumeFile(key).path);
  }

  Future<void> _save(
    SourceSpec spec, {
    required String path,
    required int? total,
    required String? validator,
  }) => _saveForKey(
    deriveSourceKey(spec),
    spec,
    path: path,
    total: total,
    validator: validator,
  );

  Future<void> _saveForKey(
    String key,
    SourceSpec spec, {
    required String path,
    required int? total,
    required String? validator,
  }) async {
    final state = _state;
    if (state == null) return;
    try {
      await state.upsert(
        DownloadRecord(
          sourceKey: key,
          kind: spec.kind,
          filePath: path,
          totalBytes: total ?? spec.expectedBytes,
          validator: validator,
          lastUsedAt: DateTime.now().toUtc(),
        ),
      );
    } catch (error, stack) {
      _logger.error('Transport persistence failed', error: error, stack: stack);
      throw TransportFailure.engineUnavailable(
        cause: 'transport state repository failed: $error',
        stack: stack,
      );
    }
  }

  void _remove(SourceSpec spec) {
    if (_opens[spec] is Future<_SharedOpen>) _opens.remove(spec);
    _openFiles.remove(spec);
  }

  @override
  Future<int> clearCache() async {
    if (_disposed) throw StateError('stream source is disposed');
    await _startupExpiry;
    for (final stop in List.of(_seeding.values)) {
      await stop();
    }
    return _budgetObject().clear();
  }

  @override
  Future<int?> deleteCached(String sourceKey) async {
    if (_disposed) throw StateError('stream source is disposed');
    await stopKeeping(sourceKey);
    if (_opens.keys.any((spec) => deriveSourceKey(spec) == sourceKey)) {
      return null;
    }
    return _budgetObject().removeKey(sourceKey);
  }

  // Downloads kept running after their player closed: the extra reference keeps the shared open (and with it
  // the whole-file download the cache governor starts when the file fits the limit) alive.
  final Map<String, _Keeper> _keepers = {};

  @override
  Map<String, KeepStatus> get keeping => {
    for (final e in _keepers.entries) e.key: e.value.status,
  };

  @override
  Future<bool> keepDownloading(SourceSpec spec) async {
    if (_disposed) throw StateError('stream source is disposed');
    final key = deriveSourceKey(spec);
    if (_keepers.containsKey(key)) return true;
    final opening = _opens[spec];
    if (opening == null) {
      throw StateError('keepDownloading needs the stream to be open');
    }
    final handle = (await opening).acquire();
    final total = handle.totalBytes;
    if (total == null || total <= 0) {
      await handle.dispose();
      return false;
    }
    if (exactCacheLimit) {
      if (total > _budgetObject().limit) {
        await handle.dispose();
        return false;
      }
    } else {
      final stored = await cachedBytes(key);
      final liveHave = handle is _RefHandle ? handle.availableBytes : 0;
      final have = math.max(stored.have, liveHave);
      final remaining = math.max(0, total - have);
      final free = freeCacheBytes();
      if (free != null &&
          !hasSpaceForDownload(freeBytes: free, remainingBytes: remaining)) {
        _logger.warn(
          'Kept download refused: free=$free bytes, '
          'remaining=$remaining bytes, reserve=$keepDownloadReserveBytes bytes',
        );
        await handle.dispose();
        throw TransportFailure.diskInsufficient(
          cause:
              'free $free bytes, needed ${remaining + keepDownloadReserveBytes} bytes '
              'on ${cacheDir.path}',
        );
      }
      if (handle is _RefHandle && handle.isInRam) {
        await handle.dispose();
        return false;
      }
    }
    _keptFullSpecs.add(spec);
    if (handle is _RefHandle) {
      handle.setKeepFull(true);
    }
    final keeper = _keepers[key] = _Keeper(
      handle,
      total,
      freeBytes: exactCacheLimit ? null : freeCacheBytes,
      onDiskInsufficient: (failure) {
        _logger.warn(
          'Kept download halted due to insufficient disk space: ${failure.cause}',
        );
        if (handle is _RefHandle) {
          handle.fail(failure);
        }
      },
    );
    keeper.listen(
      onCompleted: () {
        _keptFullSpecs.remove(spec);
        onKeepCompleted?.call(key, DateTime.now().toUtc());
      },
      complete: () => unawaited(stopKeeping(key)),
    );
    return true;
  }

  /// Tracks specs currently promoted to full-file kept downloads so disk-full
  /// handling fails visibly instead of migrating a kept download to RAM.
  final Set<SourceSpec> _keptFullSpecs = <SourceSpec>{};
  bool sourceIsKeptFull(SourceSpec spec) => _keptFullSpecs.contains(spec);

  /// Best-effort free bytes on the cache volume, or null if the native probe is unavailable.
  int? freeCacheBytes() {
    try {
      return _measure(() => _budgetObject().fs.freeBytes(cacheDir.path));
    } on TransportFailure {
      return null;
    } on Object {
      return null;
    }
  }

  @override
  Future<void> stopKeeping(String sourceKey) async {
    final keeper = _keepers.remove(sourceKey);
    _keptFullSpecs.removeWhere((spec) => deriveSourceKey(spec) == sourceKey);
    if (keeper != null) await keeper.dispose();
  }

  @override
  Future<({int have, int? total})> cachedBytes(String sourceKey) async {
    final record = await _state?.get(sourceKey);
    final path = record?.filePath;
    if (record == null || path == null) {
      return (have: 0, total: record?.totalBytes);
    }
    final file = File(path);
    final blockStore = BlockDiskStore(path);
    final hasBlocks = await blockStore.exists();
    if (!hasBlocks && (!await file.exists() || await file.length() == 0)) {
      return (have: 0, total: record.totalBytes);
    }
    if (hasBlocks && await blockStore.allocatedBytes() == 0) {
      return (have: 0, total: record.totalBytes);
    }
    final total = record.totalBytes;
    if (record.kind != SourceKind.httpUrl) {
      // A torrent file is sparse: the pieces that arrived are the allocated blocks.
      final have = _budgetObject().fs.allocatedBytes(path);
      return (have: total == null ? have : have.clamp(0, total), total: total);
    }
    final control = File('$path.aria2');
    if (!await control.exists()) return (have: 0, total: total);
    try {
      final coverage =
          jsonDecode(await control.readAsString()) as Map<String, dynamic>;
      var have = RangeSet.empty();
      for (final pair in coverage['ranges'] as List) {
        have = have.add(ByteRange(pair[0] as int, pair[1] as int));
      }
      return (
        have: rangesLength(have),
        total: total ?? coverage['total'] as int?,
      );
    } on FormatException {
      return (have: 0, total: total);
    } on TypeError {
      return (have: 0, total: total);
    }
  }

  Future<bool> _cachedHttpIsHtml(String path) async {
    try {
      final blockStore = BlockDiskStore(path);
      if (await blockStore.exists()) {
        return isHtmlMediaResponse(await blockStore.read(0, 512));
      }
      final file = await File(path).open();
      try {
        return isHtmlMediaResponse(await file.read(512));
      } finally {
        await file.close();
      }
    } on FileSystemException {
      return false;
    }
  }

  /// The record's file holds every byte of the item (aria2 coverage file).
  Future<bool> _completeOnDisk(DownloadRecord? record) async {
    final path = record?.filePath;
    final total = record?.totalBytes;
    if (path == null || total == null || total <= 0) return false;
    final file = File(path);
    final control = File('$path.aria2');
    final blockStore = BlockDiskStore(path);
    final hasBlocks = await blockStore.exists();
    if (!await control.exists() || await File('$path.evicted').exists()) {
      return false;
    }
    if (hasBlocks) {
      if (!await blockStore.hasRange(ByteRange(0, total - 1))) {
        return false;
      }
    } else if (!await file.exists() || await file.length() < total) {
      return false;
    }
    try {
      final coverage =
          jsonDecode(await control.readAsString()) as Map<String, dynamic>;
      var have = RangeSet.empty();
      for (final pair in coverage['ranges'] as List) {
        have = have.add(ByteRange(pair[0] as int, pair[1] as int));
      }
      return coverage['total'] == total &&
          have.containsRange(ByteRange(0, total - 1));
    } on FormatException {
      return false;
    } on TypeError {
      return false;
    }
  }

  /// Deletes a torrent's media file and the folders it leaves empty (inside
  /// the cache directory only).
  Future<void> _deleteTorrentFile(String path) async {
    final file = File(path);
    if (await file.exists()) await file.delete();
    var dir = file.parent;
    while (dir.path.startsWith('${cacheDir.path}/') &&
        await dir.exists() &&
        await dir.list().isEmpty) {
      await dir.delete();
      dir = dir.parent;
    }
  }

  Future<void> _discardPartialByKey(String key, String path) async {
    for (final name in [path, '$path.aria2', '$path.evicted']) {
      final file = File(name);
      if (await file.exists()) await file.delete();
    }
    await _state?.delete(key);
  }

  Future<void> _discardPartialStateByKey(String key, String path) async {
    final control = File('$path.aria2');
    try {
      if (await control.exists()) await control.delete();
    } on PathNotFoundException {
      // Already absent.
    }
    await _state?.delete(key);
  }

  CacheBudget _budgetObject() {
    try {
      return _budget ??= CacheBudget(
        dir: cacheDir,
        metadataDir: resumeDir,
        protectedKeys: () => {
          ..._keepers.keys,
          ...?protectedKeys?.call(),
        },
        fs: fs ?? FsNative(),
        logger: _logger,
        state: _state,
        openNames: _openNames,
        openKeys: () => {for (final s in _opens.keys) deriveSourceKey(s)},
      );
    } catch (error, stack) {
      throw TransportFailure.engineUnavailable(cause: error, stack: stack);
    }
  }

  /// Top-level cache entries (and aria2 control files) of the open streams.
  Set<String> _openNames() {
    final names = <String>{..._activeTorrentDirs};
    for (final path in {
      ..._openFiles.values,
      ...?_httpBackend?.activeWindowPaths,
    }) {
      if (!path.startsWith('${cacheDir.path}/')) continue;
      final top = path.substring(cacheDir.path.length + 1).split('/').first;
      names
        ..add(top)
        ..add('$top.aria2')
        ..add('$top.evicted');
    }
    return names;
  }

  /// The cache budget with startup orphan reconciliation completed.
  Future<CacheBudget> _cacheBudget(TransportOptions options) async {
    final budget = _budgetObject();
    await cacheDir.create(recursive: true);
    await _startupExpiry;
    _latestOptions = options;
    if (measureDiskSpeed && (playbackGrants == null || options.cacheLimitBytes != 0)) {
      _speedMeasure ??= _measureSpeed(budget);
    }
    return budget;
  }

  /// Once per transport, in the background: the write speed of the volume.
  Future<void> _measureSpeed(CacheBudget budget) async {
    try {
      final free = budget.fs.freeBytes(cacheDir.path);
      _observedDiskSpeed = await _speed.ensure(free: free);
    } on Object catch (error, stack) {
      _logger.warn(
        'Storage: disk speed probe failed',
        error: error,
        stack: stack,
      );
    }
  }

  DiskSpeedProbe get _speed =>
      _speedProbe ??= DiskSpeedProbe(cacheDir, _logger);

  StorageMonitor _storage() => _monitor ??= StorageMonitor(
    budget: _budgetObject(),
    freeBytes: () => _budgetObject().fs.freeBytes(cacheDir.path),
    userCapBytes: () => _latestOptions?.cacheLimitBytes,
    logger: _logger,
  );

  /// The only refusal left: not even the floor window fits.
  void _requireFloorSpace(CacheBudget budget) {
    final free = budget.fs.freeBytes(cacheDir.path);
    if (free < streamingRefuseBelowBytes) {
      throw TransportFailure.diskInsufficient(
        cause:
            'free $free bytes, needed $streamingRefuseBelowBytes bytes '
            'on ${cacheDir.path}',
      );
    }
  }

  Future<_StoragePlan> _httpPlan(
    CacheBudget budget,
    TransportOptions options,
    HttpPlaybackBudget reservation,
    int? size,
  ) async {
    if (_diskCommitmentsFrozen) {
      final ring = reservation.migrate(total: size);
      _logger.info('HTTP grant disk frozen -> using RAM ring=$ring');
      return _StoragePlan(StorageMode.streaming, 0, ring, true);
    }
    final cap = options.cacheLimitBytes;
    final free = cap == 0 ? null : _measure(() => budget.fs.freeBytes(cacheDir.path));
    int? own;
    int? speed;
    if (free != null && free > reserveBytes) {
      try {
        speed = _observedDiskSpeed ?? await _speed.stored();
        _observedDiskSpeed = speed;
        if (speed != null) own = await budget.usedBytes();
      } on Object catch (error, stack) {
        _logger.warn('Cannot verify disk capacity. Using RAM.', error: error, stack: stack);
      }
    }
    final grant = reservation.plan(total: size, free: free, retained: own, speed: speed, cap: cap);
    final ring = HttpPlaybackBudget.nativeRing(grant);
    final window = grant.disk;
    _logger.info('HTTP grant generation=${grant.generation} reason=${grant.reason} '
        'ring=$ring inFlight=${HttpPlaybackBudget.flight} disk=$window');
    if (window == 0) return _StoragePlan(StorageMode.streaming, 0, ring, true);
    final limit = storageBudget(free: free!, ownUsed: own!, userCapBytes: cap);
    final mode = size != null && size <= window ? StorageMode.fullFile : StorageMode.window;
    return _StoragePlan(mode, math.max(limit, window), ring, false, window);
  }

  /// Storage mode and cache limit for a stream that is opening (D2, D3).
  Future<_StoragePlan> _plan(
    CacheBudget budget,
    TransportOptions options, {
    required String kind,
    int? size,
    bool complete = false,
    bool allowProbeFallback = false,
  }) async {
    await cacheDir.create(recursive: true);
    final free = allowProbeFallback
        ? _measure(() => budget.fs.freeBytes(cacheDir.path))
        : budget.fs.freeBytes(cacheDir.path);
    final own = await budget.usedBytes();
    final cap = options.cacheLimitBytes;
    if (exactCacheLimit && cap != null) {
      return _StoragePlan(StorageMode.window, cap);
    }
    final int ramBudget;
    if (allowProbeFallback) {
      final totalRam = _measure(() => budget.fs.totalRamBytes());
      ramBudget = totalRam == null ? 64 * 1024 * 1024 : ramBudgetBytes(totalRam);
    } else {
      ramBudget = _ramBudget(budget);
    }
    final disk = free == null
        ? 0
        : storageBudget(free: free, ownUsed: own, userCapBytes: cap);
    final speed = await _speed.stored();
    _observedDiskSpeed = speed;
    final mode = chooseMode(
      disk: disk,
      size: size,
      diskBytesPerSecond: speed,
      minimal: cap == 0 || _diskCommitmentsFrozen || free == null,
    );
    final limit = mode == StorageMode.streaming ? streamingFloorBytes : disk;
    String gb(num? bytes) =>
        bytes == null ? '?' : (bytes / (1024 * 1024 * 1024)).toStringAsFixed(2);
    final inMemory = !complete && mode == StorageMode.streaming;
    _logger.info(
      'Storage: mode=${mode.name} budget=${gb(disk)}GB free=${gb(free)}GB '
      'own=${gb(own)}GB reserve=${gb(reserveBytes)}GB size=${gb(size)}GB '
      'speed=${speed == null ? '?' : (speed / (1024 * 1024)).toStringAsFixed(0)}MB/s '
      'kind=$kind'
      '${inMemory ? ' storage=ram ring=${(ramBudget / (1024 * 1024)).round()}MB' : ''}',
    );
    return _StoragePlan(mode, limit, ramBudget, inMemory);
  }

  /// [ramBudgetBytes] of this machine.
  int _ramBudget(CacheBudget budget) {
    try {
      return ramBudgetBytes(budget.fs.totalRamBytes());
    } on FsNativeException catch (error, stack) {
      throw TransportFailure.engineUnavailable(cause: error, stack: stack);
    }
  }

  /// A stream opening sets the limit only when no other stream is open: with
  /// streams open the monitor owns it (raises are damped, D5).
  void _openLimit(CacheBudget budget, int limit) {
    if (_monitor?.running ?? false) return;
    budget.limit = limit;
  }

  void _attachStorage(_StoragePlan plan, int limit) {
    if (exactCacheLimit) return;
    _storage().attach(limit, pinnedToFloor: plan.mode == StorageMode.streaming);
  }

  void _detachStorage(_StoragePlan plan) {
    if (exactCacheLimit) return;
    _monitor?.detach(pinnedToFloor: plan.mode == StorageMode.streaming);
  }

  /// A write hit a full disk (torrent file error / aria2 code 9): floor
  /// limit, free what is closed, evict behind the play heads.
  Future<void> _diskFull(String source) {
    _freezeDiskCommitments();
    return _storage().diskFull(source);
  }

  /// Small, path-free probe. No directory walks or files opened for telemetry.
  Map<String, int?> playbackStorage(SourceSpec spec) {
    final native = _budget?.fs ?? fs;
    final path = _openFiles[spec];
    int? measure(int Function(FsNative) read) {
      if (native == null) return null;
      try {
        return read(native);
      } on FsNativeException {
        return null;
      }
    }

    final allocated = path == null ? null : measure((f) => f.allocatedBytes(path));
    return {
      'totalRam': measure((f) => f.totalRamBytes()),
      'retained': _budget?.recentUsage,
      'writeSafe': _observedDiskSpeed == null || allocated == null || allocated <= 0
          ? null
          : (_observedDiskSpeed! >= diskSpeedFactor * defaultBytesPerSecond ? 1 : 0),
      'activeSources': _opens.length,
      'diskFiles': _openFiles.length,
      'limit': _budget?.limit,
      'free': measure((f) => f.freeBytes(cacheDir.path)),
      'tempFree': measure((f) => f.freeBytes(Directory.systemTemp.path)),
      'allocated': allocated,
    };
  }

  /// Bytes the media cache holds now (Settings shows it next to the cap).
  Future<int> cacheUsedBytes() => _budgetObject().usedBytes();

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    playbackGrants?.removePressureListener(_onMemoryPressure);
    _pressureCallbacks.clear();
    await _startupExpiry;
    for (final stop in List.of(_seeding.values)) {
      await stop();
    }
    final opens = List<Future<_SharedOpen>>.of(_opens.values);
    _opens.clear();
    for (final opening in opens) {
      try {
        await (await opening).dispose();
      } catch (error, stack) {
        _logger.warn(
          'Transport handle close failed',
          error: error,
          stack: stack,
        );
      }
    }
    _monitor?.dispose();
    await _speedMeasure;
    await _server?.close();
    _server = null;
    await (await _hlsProxy)?.close();
    _hlsProxy = null;
    await _httpBackend?.stop();
    _httpBackend = null;
    _pauseObserver?.unregister();
    _pauseObserver = null;
    if (playbackGrants == null || _latestOptions?.cacheLimitBytes != 0) await _saveDhtState();
    await _torrentSession?.dispose();
    _torrentSession = null;
  }

  /// App paused or detached: keep every open torrent's resume data and the
  /// DHT routing table. Failures are logged, never thrown into playback.
  Future<void> _persistOnPause() async {
    final state = _state;
    for (final entry in _liveTorrents.entries.toList()) {
      try {
        final bytes = entry.value.saveResume();
        await state?.putTorrentResumeData(entry.key, bytes);
        await _writeResumeFile(entry.key, bytes);
      } catch (error, stack) {
        _logger.error(
          'Saving torrent resume data on pause failed',
          error: error,
          stack: stack,
        );
      }
    }
    if (playbackGrants == null || _latestOptions?.cacheLimitBytes != 0) await _saveDhtState();
  }

  Future<void> _saveDhtState() async {
    final session = _torrentSession;
    if (session is! _NativeTorrentSessionAdapter) return;
    try {
      await session.saveDhtState();
    } catch (error, stack) {
      _logger.error('Saving DHT state failed', error: error, stack: stack);
    }
  }
}

/// Calls [onPause] when the app goes to the background or is torn down.
final class _PauseObserver with WidgetsBindingObserver {
  _PauseObserver(this.onPause);
  final Future<void> Function() onPause;

  void register() =>
      WidgetsFlutterBinding.ensureInitialized().addObserver(this);

  void unregister() => WidgetsBinding.instance.removeObserver(this);

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(onPause());
    }
  }
}

Future<TorrentSessionAdapter> _nativeTorrentSessionFactory(
  String savePath,
) async {
  final file = File('$savePath/$dhtStateFileName');
  final state = await file.exists() ? await file.readAsBytes() : null;
  return _NativeTorrentSessionAdapter(
    TorrentSession(savePath: savePath, state: state),
    file,
    state?.length ?? 0,
  );
}

final class _NativeTorrentSessionAdapter implements TorrentSessionAdapter {
  _NativeTorrentSessionAdapter(
    this._session,
    this._stateFile,
    this.loadedStateBytes,
  ) : stateWarning = _session.native.error.isEmpty
          ? null
          : _session.native.error;
  final TorrentSession _session;
  final File _stateFile;
  final int loadedStateBytes;

  /// Set when the saved DHT state could not be read (the session started
  /// without it).
  final String? stateWarning;

  /// Writes the DHT routing table to [_stateFile] (the native call returns
  /// before the file is touched, so no session lock is held while writing).
  Future<void> saveDhtState() async {
    if (_session.native.isDisposed) return;
    await _stateFile.writeAsBytes(_session.native.saveState(), flush: true);
  }

  @override
  Future<void> start() => _session.start();

  @override
  Future<TorrentHandleAdapter> addMagnet(
    String magnet, {
    required String savePath,
    bool payloadPaused = false,
  }) async => _NativeTorrentHandleAdapter(
    _session.addMagnet(
      magnet,
      savePath: savePath,
      payloadPaused: payloadPaused,
    ),
  );

  @override
  Future<TorrentHandleAdapter> addTorrent(
    Uint8List data, {
    required String savePath,
    bool payloadPaused = false,
  }) async => _NativeTorrentHandleAdapter(
    _session.addTorrent(data, savePath: savePath, payloadPaused: payloadPaused),
  );

  @override
  Future<TorrentHandleAdapter> loadResume(
    Uint8List data, {
    required String savePath,
    bool payloadPaused = false,
  }) async => _NativeTorrentHandleAdapter(
    _session.loadResume(data, savePath: savePath, payloadPaused: payloadPaused),
  );

  @override
  Future<void> dispose() => _session.dispose();

  late final String _defaultUserAgent = _session.native.setting('user_agent');

  /// Session-wide settings; applied on every open so a changed setting also
  /// reaches torrents that are already running.
  void apply(TransportOptions o, {int maxQueuedDiskBytes = 8 * 1024 * 1024}) =>
      applyTorrentSessionOptions(
        _session.native,
        o,
        _defaultUserAgent,
        maxQueuedDiskBytes: maxQueuedDiskBytes,
      );
}

final class _NativeTorrentHandleAdapter implements TorrentHandleAdapter {
  _NativeTorrentHandleAdapter(this._torrent);
  final LtTorrent _torrent;

  @override
  bool get metadataReady => _torrent.metadataReady;

  /// Per-torrent limits, peer cap, PEX and the extra trackers.
  void configure(TransportOptions o) => configureTorrent(_torrent, o);

  bool get seededRatioReached =>
      int.parse(_torrent.option('total_upload')) >=
      int.parse(_torrent.option('total_download'));

  @override
  List<TorrentFile> get files => [
    for (var i = 0; i < _torrent.fileCount; i++)
      () {
        final file = _torrent.file(i);
        return TorrentFile(
          path: file.path,
          offset: file.offset,
          length: file.size,
        );
      }(),
  ];

  @override
  int get pieceLength => _torrent.pieceLength;

  @override
  TorrentSourceAdapter createSource({
    required int fileIndex,
    required PieceMapper mapper,
  }) => _NativeTorrentSourceAdapter(
    TorrentSparseSource.fromNative(
      torrent: _torrent,
      fileIndex: fileIndex,
      mapper: mapper,
    ),
  );

  @override
  Uint8List saveResume() => _torrent.saveResume();

  @override
  void setPiecePriority(int piece, int priority) =>
      _torrent.setPiecePriority(piece, priority);

  @override
  void setPieceDeadline(int piece, int deadlineMs) =>
      _torrent.setPieceDeadline(piece, deadlineMs);

  @override
  void prioritizeFiles(List<int> priorities) =>
      _torrent.prioritizeFiles(priorities);

  @override
  void clearPieceDeadlines() => _torrent.clearPieceDeadlines();

  @override
  Future<void> close() async {
    await _torrent.close();
  }
}

final class _NativeTorrentSourceAdapter
    implements TorrentSourceAdapter, TransportStatsProvider {
  _NativeTorrentSourceAdapter(this._source);
  final TorrentSparseSource _source;

  @override
  int get totalBytes => _source.totalBytes;

  Future<void> enableCacheLimit({
    required CacheBudget budget,
    required AppLogger logger,
    required String filePath,
    int? diskWindow,
    TorrentRam? ram,
    TorrentRam? ramFallback,
    Future<void> Function()? onDiskFull,
    Future<void> Function()? onMovedToRam,
    Future<void> Function(int stop)? onClosing,
    bool Function()? pressure,
    bool Function()? criticalPressure,
  }) => _source.enableCacheLimit(
    budget: budget,
    logger: logger,
    filePath: filePath,
    diskWindow: diskWindow,
    ram: ram,
    ramFallback: ramFallback,
    onDiskFull: onDiskFull,
    onMovedToRam: onMovedToRam,
    onClosing: onClosing,
    pressure: pressure,
    criticalPressure: criticalPressure,
  );

  void onMemoryPressure(MemoryPressureLevel level) =>
      _source.onMemoryPressure(level);

  /// The torrent lives in memory (from the start, or after a full disk).
  bool get inRam => _source.inRam;

  @override
  RangeSet get available => _source.available;

  @override
  SourceStatus get currentStatus => _source.currentStatus;

  @override
  Future<TransportStats> readStats() => _source.readStats();

  @override
  Future<void> seekHint(int byteOffset) => _source.seekHint(byteOffset);

  @override
  Future<void> waitFor(ByteRange range) => _source.waitFor(range);

  @override
  Stream<List<int>> read(ByteRange range) => _source.read(range);

  @override
  void releaseDemand(Object token) => _source.releaseDemand(token);

  @override
  Future<void> dispose() => _source.dispose();
}

/// One kept download: holds a reference to the open stream until the whole file is on disk.
class _Keeper {
  _Keeper(this._handle, this._total, {this.freeBytes, this.onDiskInsufficient});
  final StreamHandle _handle;
  final int _total;
  final int? Function()? freeBytes;
  final void Function(TransportFailure failure)? onDiskInsufficient;
  StreamSubscription<SourceStatus>? _sub;
  int _have = 0;
  bool _paused = false;
  double _bytesPerSecond = 0;
  TransportFailure? _error;
  bool _completed = false;
  DateTime _lastSpaceCheck = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  KeepStatus get status => KeepStatus(
    have: _have,
    total: _total,
    paused: _paused,
    bytesPerSecond: _paused ? 0 : _bytesPerSecond,
    error: _error,
  );

  void listen({
    required void Function() onCompleted,
    required void Function() complete,
  }) {
    _sub = _handle.status.listen((s) {
      if (_completed) return;
      _have = rangesLength(s.available);
      _bytesPerSecond = s.bytesPerSecond;
      final failure = s.failure;
      if (s.state == SourceState.failed) {
        _error = failure;
        _paused = true;
      } else if (s.state == SourceState.stalled) {
        _paused = true;
      } else {
        _paused = false;
        _error = null;
      }
      if (_have >= _total) {
        _completed = true;
        onCompleted();
        complete();
        return;
      }
      final probe = freeBytes;
      if (probe != null && !_paused) {
        final now = DateTime.now().toUtc();
        if (now.difference(_lastSpaceCheck) >= const Duration(seconds: 5)) {
          _lastSpaceCheck = now;
          final free = probe();
          final remaining = math.max(0, _total - _have);
          if (free != null &&
              !hasSpaceForDownload(freeBytes: free, remainingBytes: remaining)) {
            final diskFailure = TransportFailure.diskInsufficient(
              cause:
                  'free $free bytes, needed ${remaining + keepDownloadReserveBytes} bytes',
            );
            _paused = true;
            _bytesPerSecond = 0;
            _error = diskFailure;
            onDiskInsufficient?.call(diskFailure);
          }
        }
      }
    });
  }

  Future<void> dispose() async {
    await _sub?.cancel();
    await _handle.dispose();
  }
}

class _SharedOpen {
  _SharedOpen(this._inner, {required this.onClose});
  final StreamHandle _inner;
  final void Function() onClose;
  int _refs = 0;
  bool _closed = false;

  StreamHandle acquire() {
    if (_closed) throw StateError('stream open is closed');
    _refs++;
    return _RefHandle(this, _inner);
  }

  Future<void> release() async {
    if (_closed || --_refs > 0) return;
    _closed = true;
    return _closing = _close();
  }

  Future<void>? _closing;

  Future<void> _close() async {
    try {
      await _inner.dispose();
    } finally {
      onClose();
    }
  }

  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    onClose();
    await _inner.dispose();
  }
}

class _RefHandle implements StreamHandle, TransportStatsProvider, OriginFailureSource, HlsThroughputSource {
  _RefHandle(this._owner, this._inner);
  final _SharedOpen _owner;
  final StreamHandle _inner;
  bool _disposed = false;
  @override
  Uri get playbackUri {
    _check();
    return _inner.playbackUri;
  }

  @override
  Stream<HlsSample> get samples {
    final inner = _inner;
    return inner is HlsThroughputSource ? (inner as HlsThroughputSource).samples : const Stream.empty();
  }

  @override
  HlsLoad? get loading {
    final inner = _inner;
    return inner is HlsThroughputSource ? (inner as HlsThroughputSource).loading : null;
  }

  @override
  String? get lastOriginFailure {
    final inner = _inner;
    return inner is OriginFailureSource ? (inner as OriginFailureSource).lastOriginFailure : null;
  }

  @override
  int? get totalBytes {
    _check();
    return _inner.totalBytes;
  }

  bool get isInRam {
    final inner = _inner;
    return inner is _RemoteHandle && inner.isInRam;
  }

  int get availableBytes {
    final inner = _inner;
    return inner is _RemoteHandle ? inner.availableBytes : 0;
  }

  void setKeepFull(bool value) {
    final inner = _inner;
    if (inner is _RemoteHandle) inner.setKeepFull(value);
  }

  void fail(TransportFailure failure) {
    final inner = _inner;
    if (inner is _RemoteHandle) inner.fail(failure);
  }

  @override
  Stream<SourceStatus> get status =>
      _disposed ? const Stream.empty() : _inner.status;
  @override
  Future<void> seekHint(int byteOffset) {
    _check();
    return _inner.seekHint(byteOffset);
  }

  @override
  Future<TransportStats> readStats() {
    _check();
    final inner = _inner;
    if (inner is! TransportStatsProvider) {
      throw UnsupportedError('this stream has no transfer statistics');
    }
    return (inner as TransportStatsProvider).readStats();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await _owner.release();
  }

  void _check() {
    if (_disposed) throw StateError('stream handle is disposed');
  }
}

class _FailedHandle implements StreamHandle {
  _FailedHandle(this._uri, this._failure);
  final Uri _uri;
  final TransportFailure _failure;
  bool _disposed = false;
  @override
  Uri get playbackUri {
    _check();
    return _uri;
  }

  @override
  int? get totalBytes {
    _check();
    return null;
  }

  @override
  Stream<SourceStatus> get status => _disposed
      ? const Stream<SourceStatus>.empty()
      : Stream<SourceStatus>.value(
          SourceStatus(
            state: SourceState.failed,
            available: RangeSet.empty(),
            totalBytes: null,
            bytesPerSecond: 0,
            peersOrConnections: 0,
            failure: _failure,
          ),
        );

  @override
  Future<void> seekHint(int byteOffset) async {
    _check();
  }

  @override
  Future<void> dispose() async {
    _disposed = true;
  }

  void _check() {
    if (_disposed) throw StateError('stream handle is disposed');
  }
}

class _RemoteHandle implements StreamHandle, TransportStatsProvider {
  _RemoteHandle(
    this._uri,
    this._source, {
    required this.onSeek,
    required this.onDispose,
    this.statusProvider,
  });
  final Uri _uri;
  final SparseSource _source;
  final Future<void> Function(int) onSeek;
  final Future<void> Function() onDispose;
  final SourceStatus Function()? statusProvider;
  final StreamController<SourceStatus> _events =
      StreamController<SourceStatus>.broadcast();
  SourceStatus? _lastStatus;
  Timer? _statusTimer;
  int _listeners = 0;
  bool _disposed = false;

  /// Status is polled at 2 Hz only while someone listens (THRESHOLDS).
  void _pollStatus(Timer _) {
    final next = _currentStatus;
    if (_lastStatus == null || !_sameStatus(_lastStatus!, next)) {
      _lastStatus = next;
      if (!_events.isClosed) _events.add(next);
    }
  }

  @override
  Uri get playbackUri {
    _check();
    return _uri;
  }

  @override
  int? get totalBytes {
    _check();
    return _source.totalBytes;
  }

  bool get isInRam => _source is HttpSparseSource && _source.inRam;

  int get availableBytes => rangesLength(_source.available);

  void setKeepFull(bool value) {
    if (_source is HttpSparseSource) _source.setKeepFull(value);
  }

  void fail(TransportFailure failure) {
    if (_source is HttpSparseSource) {
      _source.setKeepFull(false);
      _source.fail(failure);
    }
  }

  @override
  Stream<SourceStatus> get status {
    _check();
    return Stream<SourceStatus>.multi((multi) {
      // The timer is off with no listener, so a cached status may be stale.
      final fresh = _currentStatus;
      final last = _lastStatus;
      multi.add(
        last != null && _sameStatus(last, fresh) ? last : _lastStatus = fresh,
      );
      final sub = _events.stream.listen(multi.add);
      _listeners++;
      _statusTimer ??= Timer.periodic(
        const Duration(milliseconds: 500),
        _pollStatus,
      );
      multi.onCancel = () {
        if (--_listeners == 0) {
          _statusTimer?.cancel();
          _statusTimer = null;
        }
        return sub.cancel();
      };
    }, isBroadcast: true);
  }

  SourceStatus get _currentStatus {
    final provided = statusProvider;
    if (provided != null) return provided();
    final failure = _failure;
    final typedFailure = failure is TransportFailure
        ? failure
        : failure == null
        ? null
        : TransportFailure.engineUnavailable(cause: failure);
    final stall = _source is HttpSparseSource ? _source.stall : null;
    return SourceStatus(
      state: typedFailure != null
          ? SourceState.failed
          : stall != null
          ? SourceState.stalled
          : (_source.available.ranges.isEmpty
                ? SourceState.buffering
                : SourceState.ready),
      available: _source.available,
      totalBytes: _source.totalBytes,
      bytesPerSecond: _source is HttpSparseSource ? _source.bytesPerSecond : 0,
      peersOrConnections:
          _source is HttpSparseSource ? _source.peersOrConnections : 0,
      failure: typedFailure ?? stall,
    );
  }

  Object? get _failure => _source is HttpSparseSource ? _source.failure : null;

  bool _sameStatus(SourceStatus a, SourceStatus b) {
    if (a.state != b.state ||
        a.totalBytes != b.totalBytes ||
        a.bytesPerSecond.round() != b.bytesPerSecond.round() ||
        a.peersOrConnections != b.peersOrConnections ||
        a.failure?.code != b.failure?.code) {
      return false;
    }
    final left = a.available.ranges.toList();
    final right = b.available.ranges.toList();
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      if (left[i].start != right[i].start ||
          left[i].endInclusive != right[i].endInclusive) {
        return false;
      }
    }
    return true;
  }

  @override
  Future<void> seekHint(int byteOffset) {
    _check();
    return onSeek(byteOffset);
  }

  @override
  Future<TransportStats> readStats() {
    _check();
    final source = _source;
    if (source is! TransportStatsProvider) {
      throw UnsupportedError('this source has no transfer statistics');
    }
    return (source as TransportStatsProvider).readStats();
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _statusTimer?.cancel();
    await onDispose();
    await _events.close();
  }

  void _check() {
    if (_disposed) throw StateError('stream handle is disposed');
  }
}
