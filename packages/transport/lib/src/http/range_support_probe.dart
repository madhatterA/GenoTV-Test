import 'dart:convert';
import 'dart:typed_data';

import 'package:contracts/contracts.dart';
import 'package:core/core.dart';

import 'http_options.dart';
import 'origin_lane.dart';

class RangeProbeResult {
  const RangeProbeResult({
    required this.uri,
    required this.totalBytes,
    required this.validator,
    required this.supported,
    this.head,
  });
  final Uri uri;
  final int? totalBytes;
  final String? validator;
  final bool supported;

  /// The file's first bytes, which the probe request carried: they are data, not thrown away.
  final Uint8List? head;
}

/// How long one probe attempt may wait for an answer; a second attempt follows once, then the open fails.
const int _defaultAnswerSeconds = 8;

/// An upstream can apply Range to an HTML landing page or denial document.
/// Those bytes satisfy HTTP range semantics but cannot be sent to the player.
bool isHtmlMediaResponse(List<int> head) {
  final prefix = utf8
      .decode(head.take(512).toList(), allowMalformed: true)
      .trimLeft()
      .toLowerCase();
  return prefix.startsWith('<!doctype html') ||
      prefix.startsWith('<html') ||
      prefix.startsWith('<head') ||
      prefix.startsWith('<body');
}

/// The probe is the first request of the open sequence, through the origin lane: `Range: bytes=0-131071`.
/// Its 206 carries `Content-Range: bytes 0-N/<total>` plus ETag / Last-Modified (size, validator, range
/// support) and the first 128 KiB of the file so `handleAcquired` returns fast while multi-connection
/// aria2 fetches remaining leading bytes in parallel. A ranged GET, never a HEAD: a private presigned URL
/// (Cloudflare R2, S3) is signed for a single method.
class RangeSupportProbe {
  RangeSupportProbe({
    this.options = const TransportOptions(),
    this.answerTimeout = const Duration(seconds: _defaultAnswerSeconds),
    this.logger,
  });

  /// Synchronous startup probe read size (128 KiB).
  static const int defaultHeadBytes = 128 * 1024;

  final TransportOptions options;
  final Duration answerTimeout;
  final AppLogger? logger;

  /// [headBytes] is how much of the file's start the request asks for (a revalidation of a stored size asks
  /// for 1 byte; the open asks for [defaultHeadBytes], which is stored as data).
  Future<RangeProbeResult> probe(
    SourceSpec spec, {
    int headBytes = defaultHeadBytes,
  }) async {
    // The user's own connection timeout is one attempt; the default is two short attempts. An origin that
    // accepts the connection and never answers (blocked CDN) would otherwise leave the opening screen on
    // "Connecting…" forever.
    final custom = options.connectTimeoutSeconds > 0;
    final limit = custom
        ? Duration(seconds: options.connectTimeoutSeconds)
        : answerTimeout;
    for (var attempt = 1; ; attempt++) {
      try {
        // The retry waits longer: a slow but working origin (a far CDN on a poor link) answers in 10-20 s;
        // a dead one still fails.
        return await _probe(
          spec,
          custom || attempt == 1 ? limit : limit * 2.5,
          headBytes,
        );
      } on TransportFailure catch (error) {
        if (isPermanentAuthCause(error.cause)) rethrow;
        // A dead first address fails the connect after the connect timeout;
        // the retry reaches a working one (tvOS F3, 2026-11-09).
        final cause = error.cause.toString();
        final silent =
            cause.startsWith('origin did not answer') ||
            cause.contains('timed out');
        if (!silent || custom || attempt >= 2) rethrow;
      }
    }
  }

  Future<RangeProbeResult> _probe(
    SourceSpec spec,
    Duration wait,
    int headBytes,
  ) async {
    OriginAnswer? answer;
    final head = await readAll(
      OriginLane.read(
        spec.uri,
        options: options,
        headers: originHeaders(spec, options),
        start: 0,
        endInclusive: headBytes - 1,
        priority: (_) => LanePriority.open,
        answerTimeout: wait,
        what: 'ranged probe',
        logger: logger,
        single: true,
        onAnswer: (a) => answer = a,
      ),
    );
    if (isHtmlMediaResponse(head)) {
      throw const TransportFailure.httpUnreachable(
        cause: 'The link returned an HTML page instead of media.',
      );
    }
    final first = answer!;
    return RangeProbeResult(
      uri: first.uri,
      totalBytes: first.total,
      validator: first.validator,
      supported: true,
      head: head,
    );
  }
}
