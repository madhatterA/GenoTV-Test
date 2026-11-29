import 'dart:async';
import 'dart:io';

import 'package:content_sources/content_sources.dart';
import 'package:core/core.dart';
import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

// Live: the app's own code paths with the network policy installed. Prints
// HOST|scheme-used lines. Run: cd app && flutter test test/https_first_live.dart
void main() {
  final used = <String, Set<String>>{};
  test('live provider calls with https-first on', () async {
    HttpOverrides.global = null;
    installNetworkPolicy();
    networkPolicyObserver = (requested, actual) =>
        used.putIfAbsent('${requested.host}', () => {}).add(actual.scheme);
    addTearDown(() => HttpOverrides.global = null);
    final http = ProviderHttp();
    final results = <String, String>{};

    final movie = await TmdbClient(http: http).movie(27205);
    results['tmdb movie'] = '${movie.title} ${movie.year}';

    final poster = movie.posterPath!;
    final decoded = Completer<void>();
    final image = RoutedNetworkImage('https://img.genotv.net/t/p/w185$poster');
    image
        .loadImage(image, (buffer, {getTargetSize}) async {
          results['tmdb poster'] = '${buffer.length} bytes';
          decoded.complete();
          throw StateError('decode skipped');
        })
        .addListener(ImageStreamListener((_, _) {}, onError: (_, _) {}));
    await decoded.future.timeout(const Duration(seconds: 60));

    // ignore: avoid_print
    results.forEach((k, v) => print('RESULT|$k|$v'));
    // ignore: avoid_print
    used.forEach((h, s) => print('HOST|$h|${(s.toList()..sort()).join('+')}'));
    expect(results, hasLength(2));
  }, timeout: const Timeout(Duration(minutes: 5)));
}
