import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart' show RequestCancelToken;

import '../open_timing.dart';
import 'ffi/aria2_ffi_session.dart' show Aria2RamStore;

/// Options shared by the process and iOS FFI aria2 backends.
const aria2StreamingOptions = <String, String>{
  'continue': 'true',
  'allow-overwrite': 'false',
  'auto-file-renaming': 'false',
  'file-allocation': 'none',
  // aria2 only talks to the app's loopback window server, which feeds it from the origin lane: one
  // connection, so it asks in file order.
  'split': '1',
  'max-connection-per-server': '1',
  'min-split-size': '8M',
  'stream-piece-selector': 'inorder',
};

class BackendStatus {
  BackendStatus({
    this.totalBytes,
    RangeSet? available,
    this.bytesPerSecond = 0,
    this.peersOrConnections = 0,
    this.paused = false,
    this.error,
    this.stall,
    this.waitUntil,
  }) : available = available ?? RangeSet.empty();
  final int? totalBytes;
  final RangeSet available;
  final double bytesPerSecond;
  final int peersOrConnections;

  /// The main download is paused (by the cache limit or a seek window).
  final bool paused;
  final Object? error;

  /// The origin is unreachable right now and the backend is retrying with a
  /// backoff. Unlike [error] it is not final: it clears when bytes flow again.
  final TransportFailure? stall;

  /// The origin asked to wait (HTTP 429/503 Retry-After) until then: no bytes
  /// before it is expected, not a stall.
  final DateTime? waitUntil;
}

abstract interface class Aria2Backend {
  Future<void> start();

  /// [head] is the file's first bytes, already fetched by the probe: they are stored as data. Without
  /// [totalBytes] the size is asked from the origin and the whole file is the window.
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
  });

  /// With [ramRingBytes] the download goes to a memory store (cap 2 x ring) and nothing to disk;
  /// [onDiskFull] is called when a disk write of this download finds the disk full.
  /// The job's memory store, or null for a disk download.
  Aria2RamStore? ramStore(String jobId);

  /// Disk full: the sized download continues in a new memory store once origin continuity is proven;
  /// the disk copy is forgotten and deleted.
  Future<Aria2RamStore> moveToRam(
    String jobId,
    int ringBytes, {
    int? resumeFrom,
    Future<void> Function()? onContinuityProven,
    RequestCancelToken? abort,
  });

  /// Applies changed live settings (the download rate cap) to the running
  /// jobs and to windows opened later.
  Future<void> updateOptions(TransportOptions options);
  Future<BackendStatus> status(String jobId);

  /// Cached bytes plus the current bounded staging request, counted once.
  int reservedBytes(String jobId);
  Set<String> get activeWindowPaths;
  Stream<RangeSet> availabilityChanges(String jobId);

  ///
  /// With [updateAhead], [copyAll] also moves every downloaded byte of the
  /// window into the file at once (the whole item is being kept), not only
  /// what a reader asked for.
  Future<void> changeWindow(
    String jobId,
    ByteRange range, {
    bool updateAhead = false,
    bool copyAll = false,
  });

  /// Pauses or resumes the main download. No effect while a seek window owns
  /// the pause.
  Future<void> setPaused(String jobId, {required bool paused});

  /// Marks [range] as no longer on disk, so a later read re-fetches it.
  Future<void> forget(String jobId, ByteRange range);
  Future<void> remove(String jobId);

  /// Streams the origin straight into the file from [offset] (one GET, no aria2) so a reader whose bytes the
  /// aria2 window is not delivering is served as they arrive. One per job; a call near the running one keeps it.
  /// It ends when aria2 has overtaken it. No effect on jobs without a known size.
  Future<void> readThrough(String jobId, int offset);

  /// Drops the running window and read-through of [jobId] and starts again at [offset].
  Future<void> restart(String jobId, int offset);

  /// The job's window range, aria2 state and in-flight origin requests, for the stall log line.
  String describe(String jobId);
  Future<void> stop();
}
