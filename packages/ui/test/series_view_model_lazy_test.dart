import 'package:flutter_test/flutter_test.dart';
import 'package:ui/ui.dart';

SeriesEpisode _ep(int s, int e) => SeriesEpisode(
  season: s,
  episode: e,
  title: 't',
  duration: Duration.zero,
  description: '',
);

void main() {
  test('a season not loaded yet is fetched once when chosen; a failure can be retried', () async {
    final asked = <int>[];
    var fail = true;
    final errors = <Object>[];
    final model = SeriesViewModel(
      seasons: [
        SeriesSeason(number: 1, title: 'S1', episodes: [_ep(1, 1)]),
        const SeriesSeason(number: 2, title: 'S2', episodes: [], loaded: false),
      ],
      loadSeason: (n) async {
        asked.add(n);
        if (fail) throw StateError('down');
        return [_ep(n, 1), _ep(n, 2)];
      },
      onLoadError: (e, _) => errors.add(e),
    );
    model.selectSeason(2);
    expect(model.seasonLoading, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(errors, hasLength(1));
    expect(model.season!.loaded, isFalse);

    fail = false;
    model.selectSeason(2); // retry
    await Future<void>.delayed(Duration.zero);
    expect(model.season!.episodes, hasLength(2));
    expect(model.focusedEpisode!.episode, 1);

    model.selectSeason(1);
    model.selectSeason(2);
    await Future<void>.delayed(Duration.zero);
    expect(asked, [2, 2]); // loaded seasons are not fetched again
  });
}
