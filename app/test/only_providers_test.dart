import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/composition.dart';
import 'package:video_player/play_flow.dart';

void main() {
  PlayProviderEntry entry(String id) =>
      PlayProviderEntry(id: id, name: id, unavailableMessage: 'x');
  final all = [
    for (final id in ['source-a', 'source-b', 'torrents']) entry(id),
  ];

  test('empty flag keeps every provider', () {
    expect(onlyProviders(all, ''), all);
  });
  test('flag keeps only the listed ids, in the original order', () {
    final ids = onlyProviders(all, 'torrents, source-a').map((e) => e.id);
    expect(ids, ['source-a', 'torrents']);
  });
  test('unknown id leaves nothing', () {
    expect(onlyProviders(all, 'nope'), isEmpty);
  });
}
