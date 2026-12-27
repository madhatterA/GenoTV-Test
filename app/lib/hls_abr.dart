// Adaptive HLS variant choice, copied from hls.js 1.4.10 (research/technical/playback/media_kit/media_kit/assets/
// web/hls1.4.10.js: EwmaBandWidthEstimator)
// for the estimator; the switching rule is the owner's (see HlsAbr). Deviations: planning/loop/playback-r13.md (Fix C).
import 'dart:math' as math;

import 'hls_start.dart';

/// Exponentially weighted moving average with a half-life in seconds of media (hls.js `EWMA`).
class Ewma {
  Ewma(this.halfLife) : _alpha = halfLife > 0 ? math.exp(math.log(0.5) / halfLife) : 0;
  final double halfLife;
  final double _alpha;
  double _estimate = 0;
  double totalWeight = 0;

  void sample(double weight, double value) {
    final adj = math.pow(_alpha, weight).toDouble();
    _estimate = value * (1 - adj) + adj * _estimate;
    totalWeight += weight;
  }

  double get estimate {
    if (_alpha > 0) {
      final zeroFactor = 1 - math.pow(_alpha, totalWeight);
      if (zeroFactor != 0) return _estimate / zeroFactor;
    }
    return _estimate;
  }
}

/// hls.js `EwmaBandWidthEstimator`: bit/s from finished segments, the lower of a fast and a slow average.
class BandwidthEstimator {
  BandwidthEstimator({double slow = 9, double fast = 3, this.defaultEstimate = 5e5, this.defaultTtfbMs = 100})
    : _slow = Ewma(slow),
      _fast = Ewma(fast),
      _ttfb = Ewma(slow);
  final double defaultEstimate;
  final double defaultTtfbMs;
  final Ewma _slow;
  final Ewma _fast;
  final Ewma _ttfb;

  /// [durationMs] spent loading [bytes] (hls.js subtracts the first-byte wait before calling this).
  void sample(double durationMs, int bytes) {
    final seconds = math.max(durationMs, 50) / 1000;
    final bps = 8 * bytes / seconds;
    _fast.sample(seconds, bps);
    _slow.sample(seconds, bps);
  }

  void sampleTtfb(double ms) {
    final seconds = ms / 1000;
    _ttfb.sample(math.sqrt2 * math.exp(-math.pow(seconds, 2) / 2), math.max(ms, 5));
  }

  /// Seeds the estimator with a persisted throughput reading (light weight so
  /// fresh segment samples quickly dominate once playback begins).
  void seed(double bitsPerSecond, {double weight = 0.5}) {
    if (!bitsPerSecond.isFinite || bitsPerSecond <= 0) return;
    _fast.sample(weight, bitsPerSecond);
    _slow.sample(weight, bitsPerSecond);
  }

  bool get canEstimate => _fast.totalWeight >= 0.001;
  double get estimate => canEstimate ? math.min(_fast.estimate, _slow.estimate) : defaultEstimate;
  double get ttfbMs => _ttfb.totalWeight >= 0.001 ? _ttfb.estimate : defaultTtfbMs;
}

/// One variant switch the player should make.
class AbrMove {
  const AbrMove(this.kind, this.to, this.bandwidth, this.bufferSec);

  /// `stall-down` or `up`.
  final String kind;
  final int to;
  final double bandwidth;
  final double bufferSec;
}

/// Follows the connection for one HLS stream: segment samples in, [AbrMove]s out. A switch reopens the stream in mpv
/// (seconds of black), so unlike hls.js it only moves on proof (owner, decisions.md): one level down after a real
/// stall, one level up after a long stall-free run when hls.js's own up check agrees.
class HlsAbr {
  HlsAbr(Iterable<HlsVariant> variants, HlsVariant start)
    : levels = ([...variants]..sort((a, b) => a.bandwidth - b.bandwidth)) {
    current = levels.indexOf(start);
  }

  /// Variants, lowest bitrate first.
  final List<HlsVariant> levels;
  final BandwidthEstimator estimator = BandwidthEstimator();
  late int current;
  Duration? _stallSince;
  Duration? _stableSince;
  Duration? _lastDown;

  /// Buffering with nothing buffered for this long is a stall.
  static const stall = Duration(seconds: 3);
  static const downEvery = Duration(seconds: 30);
  static const stableFor = Duration(seconds: 60);

  /// hls.js's up check: the estimate times its up factor must carry the level.
  static const upFactor = 0.7;

  /// A finished segment: [loadMs] from request to last byte, [firstByteMs] to its first byte.
  void onSample(int bytes, double loadMs, double firstByteMs) {
    estimator.sampleTtfb(firstByteMs);
    estimator.sample(loadMs - math.min(firstByteMs, estimator.ttfbMs), bytes);
  }

  /// The next level in [dir] of another bitrate with the codec set of the playing one, or -1.
  int _step(int dir) {
    for (var i = current + dir; i >= 0 && i < levels.length; i += dir) {
      if (levels[i].codecSet == levels[current].codecSet && levels[i].bandwidth != levels[current].bandwidth) return i;
    }
    return -1;
  }

  /// The switch to make now, or null. [now] is any monotonic clock; a returned move is taken as made. Call it only
  /// after the first frame. [buffering] is the player's stall flag, [bufferSec] what is buffered ahead.
  AbrMove? evaluate({required Duration now, required double bufferSec, required bool buffering}) {
    final stalled = buffering && bufferSec <= 0.05;
    _stallSince = stalled ? (_stallSince ?? now) : null;
    if (stalled) _stableSince = null;
    _stableSince ??= stalled ? null : now;
    final bw = estimator.estimate;
    AbrMove? move;
    final down = _step(-1);
    if (_stallSince != null && now - _stallSince! >= stall && down >= 0 && (_lastDown == null || now - _lastDown! >= downEvery)) {
      move = AbrMove('stall-down', down, bw, bufferSec);
      _lastDown = now;
    }
    final up = _step(1);
    if (move == null &&
        up >= 0 &&
        _stableSince != null &&
        now - _stableSince! >= stableFor &&
        estimator.canEstimate &&
        bw * upFactor > levels[up].bandwidth) {
      move = AbrMove('up', up, bw, bufferSec);
    }
    if (move != null) {
      current = move.to;
      _stallSince = null;
      _stableSince = now;
    }
    return move;
  }
}
