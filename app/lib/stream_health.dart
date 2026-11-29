import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:contracts/contracts.dart';
import 'package:flutter/foundation.dart';
import 'package:transport/transport.dart' show RangeSupportProbe;
import 'package:ui/ui.dart' show StreamHealth;

/// Is this stream link alive? Over the user's own connection with the link's
/// own headers, never through the proxy (planning/ROUTE_CHECK_PLAN.md 2.7).
/// HLS: the playlist is 200 and starts with `#EXTM3U`; a master playlist's
/// first quality is fetched too. File: the 1 KB ranged probe answers with at
/// least one byte. Any failure or silence past [timeout] means not working.
Future<bool> checkStreamLink(
  SourceSpec spec, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  try {
    return await switch (spec.kind) {
      SourceKind.hlsUrl => _playlistWorks(spec, timeout),
      _ => RangeSupportProbe(answerTimeout: timeout)
          .probe(spec, headBytes: 1024)
          .then((r) => (r.head?.length ?? 0) >= 1),
    }.timeout(timeout);
  } on Object {
    return false;
  }
}

Future<bool> _playlistWorks(SourceSpec spec, Duration timeout) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    var text = await _get(client, spec.uri, spec.headers);
    if (text == null) return false;
    if (text.contains('#EXT-X-STREAM-INF')) {
      final lines = const LineSplitter().convert(text);
      final at = lines.indexWhere((l) => l.startsWith('#EXT-X-STREAM-INF'));
      final next = lines
          .skip(at + 1)
          .firstWhere((l) => l.trim().isNotEmpty && !l.startsWith('#'), orElse: () => '');
      if (next.isEmpty) return false;
      text = await _get(client, spec.uri.resolve(next.trim()), spec.headers);
    }
    return text != null;
  } finally {
    client.close(force: true);
  }
}

/// The body when it is a 200 playlist, else null.
Future<String?> _get(HttpClient client, Uri uri, Map<String, String> headers) async {
  final request = await client.getUrl(uri);
  headers.forEach(request.headers.set);
  final response = await request.close();
  if (response.statusCode != HttpStatus.ok) {
    await response.drain<void>();
    return null;
  }
  final bytes = <int>[];
  await for (final chunk in response) {
    bytes.addAll(chunk);
    if (bytes.length > 256 * 1024) break;
  }
  final text = utf8.decode(bytes, allowMalformed: true);
  return text.trimLeft().startsWith('#EXTM3U') ? text : null;
}

/// Checks links [concurrency] at a time and keeps one mark per link. Links
/// with a saved mark keep showing it until the new check answers.
class StreamHealthChecker extends ChangeNotifier {
  StreamHealthChecker({
    required this.concurrency,
    this.check = checkStreamLink,
    this.onIdle,
  });

  final int concurrency;
  final Future<bool> Function(SourceSpec) check;

  /// Called when the queue has emptied and nothing is running (save the marks).
  final VoidCallback? onIdle;

  final Map<String, StreamHealth> health = {};
  final Set<String> _seen = {};
  final Queue<SourceSpec> _queue = Queue();
  int _active = 0;
  bool _disposed = false;

  /// Marks saved with the stream list; shown at once.
  void seed(Map<String, StreamHealth> saved) {
    saved.forEach((uri, mark) => health.putIfAbsent(uri, () => mark));
    notifyListeners();
  }

  /// Queues links not seen before (torrents are not checked).
  void add(Iterable<SourceSpec> specs) {
    for (final spec in specs) {
      if (spec.kind != SourceKind.hlsUrl && spec.kind != SourceKind.httpUrl) {
        continue;
      }
      final key = spec.uri.toString();
      if (!_seen.add(key)) continue;
      health.putIfAbsent(key, () => StreamHealth.checking);
      _queue.add(spec);
    }
    _pump();
    notifyListeners();
  }

  void _pump() {
    while (!_disposed && _active < concurrency && _queue.isNotEmpty) {
      final spec = _queue.removeFirst();
      _active++;
      check(spec).catchError((Object _) => false).then((ok) {
        health[spec.uri.toString()] = ok ? StreamHealth.works : StreamHealth.dead;
      }).whenComplete(() {
        _active--;
        if (_disposed) return;
        notifyListeners();
        _pump();
        if (_active == 0 && _queue.isEmpty) onIdle?.call();
      });
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
