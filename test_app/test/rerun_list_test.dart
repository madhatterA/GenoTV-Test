import 'package:flutter_test/flutter_test.dart';
import 'package:genotv_test/journey/journey_core.dart';
import 'package:genotv_test/journey/catalog.dart';
import 'package:genotv_test/journey/rerun_list.dart';

JourneyStep _step(String id, String section) => JourneyStep(
  id: id,
  section: section,
  title: '',
  action: '',
  expectation: '',
  run: (_) async => '',
);

void main() {
  test('rerun list picks this device and all, by id, base id and chapter', () {
    const text = '''
# comment line
desktop-macos: A3b, c1  # trailing comment
tvos-tv: F1
all: g
''';
    final mac = rerunEntries(text, 'desktop-macos');
    expect(mac, {'a3b', 'c1', 'g'});
    expect(rerunEntries(text, 'tvos-tv'), {'f1', 'g'});
    bool m(String id, String section) => rerunMatches(_step(id, section), mac);
    expect(m('A3b', 'A'), isTrue);
    expect(m('A3', 'A'), isFalse);
    expect(m('C1-movies', 'C'), isTrue);
    expect(m('C10', 'C'), isFalse);
    expect(m('G7-web', 'G'), isTrue);
    expect(m('F1', 'F'), isFalse);
  });

  test(
    'exact selector deduplicates, orders, and includes prerequisite steps',
    () {
      final all = stepsFor(allSections);
      final selected = selectExactSteps(
        all,
        ' c2-movies, C2-tv, D3, D7, G12-web, U1, P39, C2-movies ',
      );
      expect(selected.map((step) => step.id), [
        'C2-movies',
        'C2-tv',
        'D3',
        'D7',
        'G0-web',
        'G12-web',
        'U1',
        'P39',
      ]);
    },
  );

  test('exact selector rejects unknown and deleted provider test IDs', () {
    final all = stepsFor(allSections);
    for (final input in ['missing-test', 'F2', 'F2b', 'I3']) {
      expect(() => selectExactSteps(all, input), throwsFormatException);
    }
  });

  test('exact selector does not expand a prefix like rerun selection does', () {
    final all = stepsFor(allSections);
    expect(() => selectExactSteps(all, 'C2'), throwsFormatException);
    expect(selectExactSteps(all, 'C2-movies').map((step) => step.id), [
      'C2-movies',
    ]);
  });
}
