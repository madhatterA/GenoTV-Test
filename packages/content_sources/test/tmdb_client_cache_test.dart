import 'dart:async';

import 'package:content_sources/content_sources.dart';
import 'package:flutter_test/flutter_test.dart';

class _GatedHttp extends ProviderHttp {
  final gates = <Completer<void>>[];
  final calls = <Uri>[];
  int active = 0;
  int maxActive = 0;
  Object? failNext;

  @override
  Future<Object?> getJson(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowNotFound = false,
  }) async {
    calls.add(uri);
    active++;
    if (active > maxActive) maxActive = active;
    final gate = Completer<void>();
    gates.add(gate);
    try {
      await gate.future;
      if (failNext case final error?) {
        failNext = null;
        throw error;
      }
      return {'id': 1, 'title': 'T'};
    } finally {
      active--;
    }
  }
}

void main() {
  test(
    'same URL once, cached within TTL, errors not cached, at most 6 at once',
    () async {
      final http = _GatedHttp();
      addTearDown(http.close);
      var now = DateTime.utc(2026, 10, 14);
      final client = TmdbClient(http: http, clock: () => now);

      // Two callers, one request.
      final a = client.movie(1);
      final b = client.movie(1);
      await Future<void>.delayed(Duration.zero);
      expect(http.calls, hasLength(1));
      http.gates.last.complete();
      await Future.wait([a, b]);

      // Opening the title again: no request. After the 10 min TTL: one.
      await client.movie(1);
      expect(http.calls, hasLength(1));
      now = now.add(const Duration(minutes: 11));
      final c = client.movie(1);
      await Future<void>.delayed(Duration.zero);
      http.gates.last.complete();
      await c;
      expect(http.calls, hasLength(2));

      // A failure is not remembered.
      http.failNext = const ContentSourceFailure.invalidResponse();
      final failing = client.movie(2);
      await Future<void>.delayed(Duration.zero);
      http.gates.last.complete();
      await expectLater(failing, throwsA(isA<ContentSourceFailure>()));
      final retry = client.movie(2);
      await Future<void>.delayed(Duration.zero);
      http.gates.last.complete();
      await retry;
      expect(http.calls, hasLength(4));

      // Ten different titles: never more than 6 in flight.
      final before = http.calls.length;
      final all = Future.wait([for (var i = 10; i < 20; i++) client.movie(i)]);
      for (var done = before; done < before + 10; done++) {
        await Future<void>.delayed(Duration.zero);
        http.gates[done].complete();
      }
      await all;
      expect(http.maxActive, 6);
    },
  );
}
