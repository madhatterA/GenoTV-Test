// The rerun list (assets/rerun.txt, bundled into the build): which steps to run
// again per device. One line per device, `#` starts a comment:
//   desktop-macos: A3b, A4, F1
//   all: P35
// An entry is a step id (A3b), a step id's base before a dash (C1 = C1-movies,
// C1-tv, ...) or a chapter letter (G). Case does not matter.
import 'journey_core.dart';

/// The entries [text] lists for [device] and for `all`, lower-case.
Set<String> rerunEntries(String text, String device) => {
  for (final line in text.split('\n'))
    if (line.split('#').first.split(':') case [final key, final ids]
        when key.trim() == device || key.trim() == 'all')
      for (final id in ids.split(RegExp(r'[,\s]+')))
        if (id.isNotEmpty) id.toLowerCase(),
};

bool rerunMatches(JourneyStep step, Set<String> entries) {
  final id = step.id.toLowerCase();
  return entries.contains(id) ||
      entries.contains(id.split('-').first) ||
      entries.contains(step.section.toLowerCase());
}

/// Selects exact step IDs, validates every token, then adds all prerequisites
/// in suite order. Unlike rerun lists this never treats an ID prefix as a match.
List<JourneyStep> selectExactSteps(List<JourneyStep> all, String input) {
  final requested = input
      .split(',')
      .map((id) => id.trim().toLowerCase())
      .where((id) => id.isNotEmpty)
      .toSet();
  if (requested.isEmpty)
    throw const FormatException('Enter one or more test IDs.');
  final byId = {for (final step in all) step.id.toLowerCase(): step};
  final unknown = requested.where((id) => !byId.containsKey(id)).toList()
    ..sort();
  if (unknown.isNotEmpty) {
    throw FormatException(
      'Unknown test ID${unknown.length == 1 ? '' : 's'}: ${unknown.join(', ')}',
    );
  }
  final selected = <String>{...requested};
  final pending = [...requested];
  while (pending.isNotEmpty) {
    final step = byId[pending.removeLast()]!;
    for (final prerequisite in step.needs) {
      final id = prerequisite.toLowerCase();
      if (selected.add(id)) pending.add(id);
    }
  }
  return [
    for (final step in all)
      if (selected.contains(step.id.toLowerCase())) step,
  ];
}
