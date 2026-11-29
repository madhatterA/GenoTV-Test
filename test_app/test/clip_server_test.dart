import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/media_sources.dart';

void main() {
  final clips = jsonDecode(File('../tool/test_clips/clips.json').readAsStringSync()) as Map<String, dynamic>;
  test('clips.json lists every R2 media key', () {
    expect(clips.keys.toSet(), bucketFiles.keys.toSet());
  });

  test('each manifest source matches the R2 clip used by the app', () {
    for (final MapEntry(:key, :value) in clips.entries) {
      final entry = value as Map<String, dynamic>;
      expect(entry['source'], sourcesOf(key).single, reason: key);
      expect(entry.containsKey('backups'), isFalse, reason: key);
    }
  });
}
