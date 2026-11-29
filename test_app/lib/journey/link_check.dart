// Checks every clip link once, at the start of a run, so the playback steps
// only try links that work on this network and this OS. Each link is asked for
// its first 100 KB and its last 64 KB, 10 links at a time, in the
// background while the other steps run.
import 'dart:async';
import 'dart:io';

import 'journey_core.dart' show StepNotRun;
import 'media_sources.dart';

const probeBytes = 100 * 1024;
const _parallel = 10;

typedef LinkLog = void Function(String line);

/// One run's link check. [start] begins it once; later calls reuse it.
class LinkCheck {
  LinkCheck(this._log, {this.probe = probeLink, this.sources = sourcesOf});

  final LinkLog _log;
  final Future<String?> Function(String url) probe;
  final List<String> Function(String key) sources;
  final _ready = Completer<void>();
  final _results = <String, Completer<String?>>{};
  final _problems = <String, String?>{};

  /// Checks every http(s) link of every key.
  Future<void> run() async {
    final urls = <String>{
      for (final key in bucketFiles.keys) ...sources(key).where(_isHttp),
    }.toList();
    for (final u in urls) {
      _results[u] = Completer();
    }
    _ready.complete();
    var next = 0;
    Future<void> worker() async {
      while (next < urls.length) {
        final url = urls[next++];
        final problem = await probe(url);
        _log('LINKS ${problem == null ? 'ok' : 'FAIL'} ${_short(url)}${problem == null ? '' : ': $problem'}');
        _problems[url] = problem;
        _results[url]!.complete(problem);
      }
    }

    await Future.wait([for (var i = 0; i < _parallel; i++) worker()]);
  }

  /// The links of [key] that passed, in priority order.
  /// Waits only for this key's links.
  Future<List<String>> working(String key) async {
    await _ready.future;
    final ok = <String>[];
    final bad = <String>[];
    for (final url in sources(key)) {
      if (!_isHttp(url)) {
        ok.add(url);
        continue;
      }
      final problem = await _results[url]!.future;
      problem == null ? ok.add(url) : bad.add('${_short(url)}: $problem');
    }
    // The check is the test's own HTTP request, not the app: an unreachable
    // host is this network's limit, not a failure of the app (TEST-02).
    if (ok.isEmpty && bad.isEmpty) {
      throw StepNotRun('"$key" has no link in this build (check GENOTV_R2_PUBLIC_URL)');
    }
    if (ok.isEmpty) throw StepNotRun('network: no working link for "$key": ${bad.join(' | ')}');
    return ok;
  }

  /// "N of M links work" plus the failures, for the report.
  String summary() {
    final ok = _problems.values.where((p) => p == null).length;
    final failed = [for (final e in _problems.entries) if (e.value != null) _short(e.key)];
    final pending = _results.length - _problems.length;
    return '$ok of ${_results.length} links work'
        '${pending > 0 ? ', $pending still being checked' : ''}'
        '${failed.isEmpty ? '' : '; failed: ${failed.join(', ')}'}';
  }
}

bool _isHttp(String url) => url.startsWith('http://') || url.startsWith('https://');

String _short(String url) => url.split('?').first;

/// Asks [url] for what the player reads: its first 100 KB and, for a media
/// file, its last 64 KB (an MP4 keeps its index at the end; the player seeks
/// there before the first frame). Both use ranged GETs. Null when both came
/// back, else why not. A connection that fails or times out is tried once
/// more (a busy Wi-Fi drops the odd connect); an HTTP answer is final.
Future<String?> probeLink(String url) async {
  final first = await _probeBoth(url);
  return first == null || first.contains('HTTP ') || first.contains('web page') || first.contains('no byte ranges')
      ? first
      : _probeBoth(url);
}

Future<String?> _probeBoth(String url) async {
  final (head, total) = await _probeRange(url, 'bytes=0-${probeBytes - 1}', needRanges: false);
  if (head != null) return head;
  final path = Uri.parse(url).path.toLowerCase();
  if (path.endsWith('.m3u8') || path.endsWith('.srt') || path.endsWith('.vtt')) return null;
  if (total == null) return 'end of file: no file size in the answer (no byte ranges)';
  if (total <= probeBytes) return null; // the first request already read the whole file
  // An explicit range: some servers (GitHub raw) refuse the "last N bytes" form.
  final (tail, _) = await _probeRange(url, 'bytes=${total - 64 * 1024}-${total - 1}', needRanges: true);
  return tail == null ? null : 'end of file: $tail';
}

/// One ranged GET: null or why it failed, plus the file size from
/// Content-Range (RFC 9110) when the server sent one.
Future<(String?, int?)> _probeRange(String url, String range, {required bool needRanges}) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final request = await client.getUrl(Uri.parse(url));
    request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close().timeout(const Duration(seconds: 15));
    final total = int.tryParse((response.headers.value('content-range') ?? '').split('/').last);
    if (response.statusCode != 200 && response.statusCode != 206) {
      return ('HTTP ${response.statusCode}', null);
    }
    if (needRanges && response.statusCode != 206) return ('no byte ranges (HTTP ${response.statusCode})', null);
    if (response.headers.contentType?.mimeType == 'text/html') {
      return ('a web page came back, not the file', null);
    }
    var got = 0;
    await for (final chunk in response.timeout(const Duration(seconds: 15))) {
      got += chunk.length;
      if (got >= probeBytes) break;
    }
    // A 200 shorter than the range asked for is the whole (small) file.
    final whole = response.statusCode == 200 && got < probeBytes ? got : null;
    return (got == 0 ? 'empty answer' : null, total ?? whole);
  } on Object catch (e) {
    return ('$e'.split('\n').first, null);
  } finally {
    client.close(force: true);
  }
}

LinkCheck? _current;

/// Starts this run's link check in the background (once per app run).
void startLinkCheck(LinkLog log) => _current ??= LinkCheck(log)..run();

/// The working links of [key]; starts the check if no run started it.
Future<List<String>> workingSourcesOf(String key, LinkLog log) {
  startLinkCheck(log);
  return _current!.working(key);
}

String linkCheckSummary() => _current?.summary() ?? 'not started';
