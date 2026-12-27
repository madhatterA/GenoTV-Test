import '../media/source_spec.dart';
import 'source_status.dart';
import 'transport_failure.dart';
import 'transport_options.dart';

/// Resolves a [SourceSpec] to a playable [StreamHandle]. Provided by
/// Part 03. Consumed by Part 04 (status display) and Part 07 (wiring).
/// Part 02 never imports this — the player only ever sees a `Uri`.
abstract interface class StreamSource {
  /// Resolves a spec to something a player can open. Does not start
  /// playback.
  ///
  /// [options] applies to this stream only; a later change reaches the
  /// next [open].
  Future<StreamHandle> open(
    SourceSpec spec, {
    TransportOptions options = const TransportOptions(),
  });

  /// Deletes the cached data (and its persisted transport state) of every
  /// stream that is not open. Open streams are untouched. Returns the bytes
  /// freed on disk.
  Future<int> clearCache();

  /// Bytes of the item stored under [sourceKey] (`deriveSourceKey`) that are on disk now, and its full size
  /// when known. Reads the stored record and coverage; zero bytes for an unknown key.
  Future<({int have, int? total})> cachedBytes(String sourceKey);

  /// Deletes the stored bytes, partial-download files and persisted state of [sourceKey] (any download kept
  /// by [keepDownloading] is stopped first). Returns the bytes freed, or null when that stream is open now
  /// (playing): nothing is deleted then.
  Future<int?> deleteCached(String sourceKey);

  /// Keeps the open stream [spec] downloading after its player closes, until the whole file is on disk.
  /// Kept downloads are not capped by the streaming playback fallback window (256 MiB) and are allowed
  /// whenever free disk space holds the remaining bytes plus the safety reserve. Throws
  /// [TransportFailure.diskInsufficient] when free disk space is insufficient; returns false when the
  /// file size is unknown or the stream is RAM-only. Idempotent. The stream must be open when called.
  Future<bool> keepDownloading(SourceSpec spec);

  /// Stops the download kept for [sourceKey]; bytes already on disk stay.
  Future<void> stopKeeping(String sourceKey);

  /// The downloads kept now, by source key.
  Map<String, KeepStatus> get keeping;
}

/// How far a download kept by [StreamSource.keepDownloading] has come.
class KeepStatus {
  const KeepStatus({
    required this.have,
    required this.total,
    required this.paused,
    this.bytesPerSecond = 0,
    this.error,
  });

  final int have;
  final int? total;

  /// The origin is not answering (a stalled or failed connection, e.g. after iOS suspended the app).
  final bool paused;

  /// Live download speed in bytes per second (0 when unknown or idle).
  final double bytesPerSecond;

  /// Failure that halted this kept download (e.g. disk full), if any.
  final TransportFailure? error;
}

/// What the player opens. A localhost Range URL for HTTP/torrent sources, a
/// `file://` URI for local files. Valid until [dispose].
///
/// Deliberately has no `Future<List<int>> read(ByteRange)`: that would let
/// Part 02 or Part 04 pull bytes and invent a second data path. The player
/// only ever gets a `Uri`.
///
/// **Invariants Part 03 must hold**
/// (`research/technical/PLAYER_ARCHITECTURE.md`), copied verbatim so they
/// travel with the interface:
///
/// 1. A read request creates source demand; identical demand is
///    deduplicated.
/// 2. A seek invalidates obsolete demand and moves the active window.
/// 3. `available` is ranges. Never report readiness from a percentage.
/// 4. `dispose()` leaves no running process, no open socket, no scheduled
///    piece deadline.
/// 5. The server never returns `200`/`206` for bytes it does not have — it
///    waits or fails.
abstract interface class StreamHandle {
  Uri get playbackUri;

  /// Null until known.
  int? get totalBytes;

  /// Broadcast, emits on change (not on a timer), and replays the latest
  /// value to a new listener — a UI that subscribes one frame late must
  /// not see an empty state forever.
  Stream<SourceStatus> get status;

  /// Control-plane hint that playback is moving to this byte offset.
  /// Advisory only: the authoritative demand signal is the Range request
  /// the player actually issues. Part 03 must not be correct only when
  /// hints arrive.
  Future<void> seekHint(int byteOffset);

  /// Idempotent; releases jobs, pieces, sockets.
  Future<void> dispose();
}
