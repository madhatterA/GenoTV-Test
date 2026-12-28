import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'cancel_token.dart';

/// Structured HTTP status failure carrying an optional `Retry-After` hint so
/// [BoundedRetryPolicy] can distinguish transient statuses (`429`, `502`,
/// `503`, `504`) from terminal 4xx responses (`400`, `401`, `403`, `404`).
final class HttpStatusException implements Exception {
  const HttpStatusException(
    this.statusCode, {
    this.retryAfter,
    this.uri,
    this.message,
  });

  final int statusCode;
  final Duration? retryAfter;
  final Uri? uri;
  final String? message;

  @override
  String toString() =>
      'HttpStatusException($statusCode${message == null ? '' : ': $message'})';
}

/// Parses an HTTP `Retry-After` header value (delta-seconds or IMF-fixdate).
/// Returns null when the header is missing, malformed, or in the past.
Duration? parseRetryAfter(String? raw, {DateTime? now}) {
  if (raw == null) return null;
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final seconds = int.tryParse(trimmed);
  if (seconds != null) {
    if (seconds <= 0) return Duration.zero;
    return Duration(seconds: seconds);
  }
  try {
    final target = HttpDate.parse(trimmed);
    final diff = target.difference((now ?? DateTime.now()).toUtc());
    return diff.isNegative ? Duration.zero : diff;
  } on Object {
    return null;
  }
}

/// Hard-capped bounded retry policy shared by artwork and metadata clients.
///
/// Enforces a hard upper bound of [hardMaxRetries] retries (4 total attempts),
/// exponential backoff (`baseDelay * backoffMultiplier^retryIndex`) with full
/// jitter, a strict active-request wall cap, and a per-host concurrent retry
/// cap so transient failures cannot trigger retry storms.
final class BoundedRetryPolicy {
  BoundedRetryPolicy({
    int maxRetries = hardMaxRetries,
    this.attemptTimeout = const Duration(milliseconds: 3500),
    this.wallTimeout = const Duration(seconds: 12),
    this.baseDelay = const Duration(milliseconds: 200),
    this.backoffMultiplier = 2.0,
    int maxConcurrentRetriesPerHost = hardMaxConcurrentRetriesPerHost,
  }) : maxRetries = maxRetries.clamp(0, hardMaxRetries),
       maxConcurrentRetriesPerHost = maxConcurrentRetriesPerHost.clamp(
         1,
         hardMaxConcurrentRetriesPerHost,
       );

  /// Hard ceiling on retries regardless of caller configuration (4 attempts).
  static const int hardMaxRetries = 3;

  /// Hard ceiling on concurrent retries per host to prevent retry storms.
  static const int hardMaxConcurrentRetriesPerHost = 4;

  /// Transient HTTP status codes eligible for bounded retry.
  static const Set<int> retryableStatusCodes = <int>{429, 502, 503, 504};

  /// Preset for metadata/catalogue HTTP requests (`200ms * 2^n`, `3.5s` attempt, `<= 12s`).
  static final BoundedRetryPolicy metadata = BoundedRetryPolicy(
    maxRetries: 3,
    attemptTimeout: const Duration(milliseconds: 3500),
    wallTimeout: const Duration(seconds: 12),
    baseDelay: const Duration(milliseconds: 200),
    backoffMultiplier: 2.0,
    maxConcurrentRetriesPerHost: 4,
  );

  /// Preset for poster/hero artwork fetches (`200ms * 2^n`, `2.5s` attempt, `<= 10s`).
  static final BoundedRetryPolicy images = BoundedRetryPolicy(
    maxRetries: 3,
    attemptTimeout: const Duration(milliseconds: 2500),
    wallTimeout: const Duration(seconds: 10),
    baseDelay: const Duration(milliseconds: 200),
    backoffMultiplier: 2.0,
    maxConcurrentRetriesPerHost: 4,
  );

  /// Zero-retry policy for non-transient or single-shot operations.
  static final BoundedRetryPolicy none = BoundedRetryPolicy(
    maxRetries: 0,
    attemptTimeout: const Duration(seconds: 8),
    wallTimeout: const Duration(seconds: 8),
    baseDelay: Duration.zero,
    backoffMultiplier: 1.0,
    maxConcurrentRetriesPerHost: 1,
  );

  final int maxRetries;
  final Duration attemptTimeout;
  final Duration wallTimeout;
  final Duration baseDelay;
  final double backoffMultiplier;
  final int maxConcurrentRetriesPerHost;

  int get maxAttempts => maxRetries + 1;

  /// Default transient-error classifier. Never retries 400/401/403/404,
  /// decode errors, or explicit cancellations.
  static bool isTransientError(Object error) {
    if (error is RequestCancelledException || error is FormatException) {
      return false;
    }
    if (error is HttpStatusException) {
      return retryableStatusCodes.contains(error.statusCode);
    }
    return error is TimeoutException ||
        error is SocketException ||
        error is TlsException ||
        error is OSError ||
        error is HttpException ||
        error is http.ClientException;
  }

  /// Extracts a `Retry-After` duration from built-in error types when present.
  static Duration? retryAfterFor(Object error) {
    if (error is HttpStatusException) return error.retryAfter;
    return null;
  }

  /// Computes the delay before retry [retryIndex] (0-based) using full jitter
  /// over `baseDelay * backoffMultiplier^retryIndex`, honoring [retryAfter]
  /// when larger, and clamped to [remainingWall].
  Duration delayForRetry(
    int retryIndex, {
    Duration? retryAfter,
    Duration? remainingWall,
    Random? random,
  }) {
    final capMs =
        (baseDelay.inMilliseconds * pow(backoffMultiplier, retryIndex)).round();
    final rng = random ?? Random();
    final jitterMs = capMs <= 0 ? 0 : (rng.nextDouble() * capMs).round();
    var delay = Duration(milliseconds: jitterMs);
    if (retryAfter != null && retryAfter > delay) {
      delay = retryAfter;
    }
    if (remainingWall != null && delay > remainingWall) {
      return remainingWall.isNegative ? Duration.zero : remainingWall;
    }
    return delay;
  }
}

/// Bounded in-memory negative cache (e.g. 1h for 404 artwork or 24h for
/// missing OMDb entries).
final class NegativeCache {
  NegativeCache({
    this.defaultTtl = const Duration(hours: 1),
    this.maxEntries = 1000,
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration defaultTtl;
  final int maxEntries;
  final DateTime Function() _now;
  final LinkedHashMap<String, DateTime> _entries =
      LinkedHashMap<String, DateTime>();

  bool contains(String key) {
    final expiresAt = _entries[key];
    if (expiresAt == null) return false;
    if (!_now().isBefore(expiresAt)) {
      _entries.remove(key);
      return false;
    }
    return true;
  }

  void mark(String key, {Duration? ttl}) {
    _entries.remove(key);
    _entries[key] = _now().add(ttl ?? defaultTtl);
    while (_entries.length > maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  void clearKey(String key) => _entries.remove(key);

  void clear() => _entries.clear();

  int get length => _entries.length;
}

/// Shared HTTP request scheduler providing:
/// 1. Pre-timeout per-host concurrency bulkheads with priority ordering and
///    immediate cancellation of unstarted queued work.
/// 2. Bounded retries with exponential backoff + full jitter, `Retry-After`
///    handling, strict wall-time cap, and per-host retry token bucket (`<= 4`).
/// 3. In-flight request coalescing for identical GET keys with reference-counted
///    cancellation so cancelling one caller does not abort other waiters.
final class ResilientHttpScheduler {
  ResilientHttpScheduler({
    required this.maxConcurrentPerHost,
    BoundedRetryPolicy? policy,
    DateTime Function()? now,
    Random? random,
    Future<void> Function(Duration)? sleep,
  }) : assert(maxConcurrentPerHost >= 1),
       policy = policy ?? BoundedRetryPolicy.metadata,
       _now = now ?? DateTime.now,
       _random = random ?? Random(),
       _sleep = sleep ?? _defaultSleep;

  /// Shared scheduler preset for metadata requests (`max 6` concurrent/host).
  factory ResilientHttpScheduler.metadata({
    int maxConcurrentPerHost = 6,
    BoundedRetryPolicy? policy,
    DateTime Function()? now,
    Random? random,
    Future<void> Function(Duration)? sleep,
  }) => ResilientHttpScheduler(
    maxConcurrentPerHost: maxConcurrentPerHost,
    policy: policy ?? BoundedRetryPolicy.metadata,
    now: now,
    random: random,
    sleep: sleep,
  );

  /// Shared scheduler preset for artwork requests (`max 8` concurrent/host).
  factory ResilientHttpScheduler.images({
    int maxConcurrentPerHost = 8,
    BoundedRetryPolicy? policy,
    DateTime Function()? now,
    Random? random,
    Future<void> Function(Duration)? sleep,
  }) => ResilientHttpScheduler(
    maxConcurrentPerHost: maxConcurrentPerHost,
    policy: policy ?? BoundedRetryPolicy.images,
    now: now,
    random: random,
    sleep: sleep,
  );

  final int maxConcurrentPerHost;
  final BoundedRetryPolicy policy;
  final DateTime Function() _now;
  final Random _random;
  final Future<void> Function(Duration) _sleep;

  final Map<String, _HostBulkhead> _bulkheads = <String, _HostBulkhead>{};
  final Map<String, int> _activeRetries = <String, int>{};
  final Map<String, _CoalescedCall> _inFlight = <String, _CoalescedCall>{};

  static Future<void> _defaultSleep(Duration d) =>
      d <= Duration.zero ? Future<void>.value() : Future<void>.delayed(d);

  int activeForHost(String host) => _bulkheads[host]?.active ?? 0;
  int queuedForHost(String host) => _bulkheads[host]?.queued ?? 0;
  int activeRetriesForHost(String host) => _activeRetries[host] ?? 0;

  /// Schedules [task] under [host]'s pre-timeout concurrency bulkhead and
  /// bounded retry policy.
  ///
  /// When [coalesceKey] is non-null, concurrent callers with the same key share
  /// one underlying execution; cancelling one caller only cancels the shared
  /// execution once all waiters have cancelled.
  Future<T> run<T>({
    required String host,
    required Future<T> Function(RequestCancelToken attemptCancel) task,
    String? coalesceKey,
    int priority = 0,
    RequestCancelToken? cancel,
    BoundedRetryPolicy? policy,
    bool Function(Object error)? isRetryable,
    Duration? Function(Object error)? retryAfterOf,
  }) {
    if (cancel?.isCancelled == true) {
      return Future<T>.error(const RequestCancelledException());
    }
    final effectivePolicy = policy ?? this.policy;
    if (coalesceKey == null) {
      return _execute<T>(
        host: host,
        task: task,
        priority: priority,
        cancel: cancel,
        policy: effectivePolicy,
        isRetryable: isRetryable,
        retryAfterOf: retryAfterOf,
      );
    }

    var entry = _inFlight[coalesceKey] as _CoalescedCall<T>?;
    if (entry == null) {
      final sharedCancel = RequestCancelToken();
      late final _CoalescedCall<T> created;
      final future =
          _execute<T>(
            host: host,
            task: task,
            priority: priority,
            cancel: sharedCancel,
            policy: effectivePolicy,
            isRetryable: isRetryable,
            retryAfterOf: retryAfterOf,
          ).whenComplete(() {
            if (identical(_inFlight[coalesceKey], created)) {
              _inFlight.remove(coalesceKey);
            }
          });
      created = _CoalescedCall<T>(future, sharedCancel);
      _inFlight[coalesceKey] = created;
      entry = created;
    }

    final activeEntry = entry;
    activeEntry.waiters++;
    if (cancel == null) {
      return activeEntry.future.whenComplete(() {
        activeEntry.waiters--;
      });
    }

    var released = false;
    void release() {
      if (released) return;
      released = true;
      activeEntry.waiters--;
      if (activeEntry.waiters <= 0) {
        if (identical(_inFlight[coalesceKey], activeEntry)) {
          _inFlight.remove(coalesceKey);
        }
        activeEntry.cancel.cancel();
      }
    }

    final unregister = cancel.onCancel(release);
    return Future.any<T>([
      activeEntry.future,
      cancel.whenCancelled.then<T>(
        (_) => throw const RequestCancelledException(),
      ),
    ]).whenComplete(() {
      unregister();
      if (!released) {
        released = true;
        activeEntry.waiters--;
      }
    });
  }

  Future<T> _execute<T>({
    required String host,
    required Future<T> Function(RequestCancelToken attemptCancel) task,
    required int priority,
    required RequestCancelToken? cancel,
    required BoundedRetryPolicy policy,
    required bool Function(Object error)? isRetryable,
    required Duration? Function(Object error)? retryAfterOf,
  }) async {
    final bulkhead = _bulkheads.putIfAbsent(
      host,
      () => _HostBulkhead(maxConcurrentPerHost),
    );
    final checkRetryable = isRetryable ?? BoundedRetryPolicy.isTransientError;
    final extractRetryAfter = retryAfterOf ?? BoundedRetryPolicy.retryAfterFor;

    DateTime? activeStartedAt;
    var holdingRetryToken = false;

    try {
      for (var attempt = 0; attempt < policy.maxAttempts; attempt++) {
        if (cancel?.isCancelled == true) {
          throw const RequestCancelledException();
        }

        // Pre-timeout bulkhead: acquire host slot BEFORE starting attempt or
        // active-wall timers so queued work never starve-timeouts waiting.
        await bulkhead.acquire(priority: priority, cancel: cancel);
        var slotHeld = true;
        activeStartedAt ??= _now();

        final attemptCancel = RequestCancelToken();
        final unregisterParent = cancel?.onCancel(attemptCancel.cancel);
        try {
          if (cancel?.isCancelled == true) {
            throw const RequestCancelledException();
          }
          final elapsed = _now().difference(activeStartedAt);
          final remainingWall = policy.wallTimeout - elapsed;
          if (attempt > 0 && remainingWall <= Duration.zero) {
            throw TimeoutException(
              'Request exceeded wall timeout',
              policy.wallTimeout,
            );
          }
          final effectiveTimeout =
              remainingWall < policy.attemptTimeout &&
                  remainingWall > Duration.zero
              ? remainingWall
              : policy.attemptTimeout;

          final pending = task(attemptCancel);
          final timed = pending.timeout(
            effectiveTimeout,
            onTimeout: () {
              attemptCancel.cancel();
              throw TimeoutException(
                'Attempt ${attempt + 1} timed out',
                effectiveTimeout,
              );
            },
          );
          final result = cancel == null
              ? await timed
              : await Future.any<T>([
                  timed,
                  cancel.whenCancelled.then<T>((_) {
                    attemptCancel.cancel();
                    timed.ignore();
                    throw const RequestCancelledException();
                  }),
                ]);
          return result;
        } on RequestCancelledException {
          attemptCancel.cancel();
          rethrow;
        } on Object catch (error) {
          attemptCancel.cancel();
          if (cancel?.isCancelled == true) {
            throw const RequestCancelledException();
          }

          final isLastAttempt = attempt + 1 >= policy.maxAttempts;
          if (isLastAttempt || !checkRetryable(error)) {
            rethrow;
          }

          final remainingWall =
              policy.wallTimeout - _now().difference(activeStartedAt);
          if (remainingWall <= Duration.zero) {
            rethrow;
          }

          // Release the retry token from this attempt if we held one before
          // checking whether we can acquire a retry token for the next retry.
          if (holdingRetryToken) {
            _releaseRetryToken(host);
            holdingRetryToken = false;
          }

          // Per-host retry token bucket (`<= 4` concurrent retries/host).
          if (!_tryAcquireRetryToken(host, policy.maxConcurrentRetriesPerHost)) {
            rethrow;
          }
          holdingRetryToken = true;

          // Release the bulkhead slot while backing off so healthy requests
          // on the same host are not blocked during sleep.
          if (slotHeld) {
            bulkhead.release();
            slotHeld = false;
          }
          final retryAfter = extractRetryAfter(error);
          final delay = policy.delayForRetry(
            attempt,
            retryAfter: retryAfter,
            remainingWall: remainingWall,
            random: _random,
          );
          final afterDelayRemaining =
              policy.wallTimeout - _now().difference(activeStartedAt) - delay;
          if (afterDelayRemaining <= Duration.zero && delay > Duration.zero) {
            rethrow;
          }
          await _cancellableSleep(delay, cancel);
          continue;
        } finally {
          unregisterParent?.call();
          if (slotHeld) {
            bulkhead.release();
            slotHeld = false;
          }
        }
      }
      throw StateError('Unreachable retry loop exit');
    } finally {
      if (holdingRetryToken) {
        _releaseRetryToken(host);
      }
    }
  }

  Future<void> _cancellableSleep(
    Duration delay,
    RequestCancelToken? cancel,
  ) async {
    if (delay <= Duration.zero) return;
    if (cancel == null) {
      await _sleep(delay);
      return;
    }
    if (cancel.isCancelled) throw const RequestCancelledException();
    await Future.any<void>([
      _sleep(delay),
      cancel.whenCancelled.then<void>(
        (_) => throw const RequestCancelledException(),
      ),
    ]);
  }

  bool _tryAcquireRetryToken(String host, int limit) {
    final current = _activeRetries[host] ?? 0;
    if (current >= limit) return false;
    _activeRetries[host] = current + 1;
    return true;
  }

  void _releaseRetryToken(String host) {
    final current = _activeRetries[host] ?? 0;
    if (current <= 1) {
      _activeRetries.remove(host);
    } else {
      _activeRetries[host] = current - 1;
    }
  }
}

final class _CoalescedCall<T> {
  _CoalescedCall(this.future, this.cancel);

  final Future<T> future;
  final RequestCancelToken cancel;
  int waiters = 0;
}

final class _QueuedWaiter {
  _QueuedWaiter(this.priority, this.sequence, this.completer);

  final int priority;
  final int sequence;
  final Completer<void> completer;
}

/// Per-host priority semaphore supporting immediate removal of cancelled
/// unstarted waiters.
final class _HostBulkhead {
  _HostBulkhead(this.limit);

  final int limit;
  int _active = 0;
  int _sequence = 0;
  final List<_QueuedWaiter> _waiters = <_QueuedWaiter>[];

  int get active => _active;
  int get queued => _waiters.length;

  Future<void> acquire({int priority = 0, RequestCancelToken? cancel}) async {
    if (cancel?.isCancelled == true) {
      throw const RequestCancelledException();
    }
    if (_active < limit) {
      _active++;
      return;
    }
    final waiter = _QueuedWaiter(priority, _sequence++, Completer<void>());
    // Insert in descending priority order (FIFO within equal priority).
    var index = _waiters.length;
    for (var i = 0; i < _waiters.length; i++) {
      if (priority > _waiters[i].priority) {
        index = i;
        break;
      }
    }
    _waiters.insert(index, waiter);
    final unregister = cancel?.onCancel(() {
      if (!waiter.completer.isCompleted && _waiters.remove(waiter)) {
        waiter.completer.completeError(const RequestCancelledException());
      }
    });
    try {
      await waiter.completer.future;
    } finally {
      unregister?.call();
    }
    if (cancel?.isCancelled == true) {
      release();
      throw const RequestCancelledException();
    }
  }

  void release() {
    while (_waiters.isNotEmpty) {
      final next = _waiters.removeAt(0);
      if (!next.completer.isCompleted) {
        next.completer.complete();
        return;
      }
    }
    if (_active > 0) _active--;
  }
}
