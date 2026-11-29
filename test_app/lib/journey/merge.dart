// Merges results_*.json from one run into RESULTS.md + exit code 1 on any FAIL.
// Usage: dart run lib/journey/merge.dart <dir>
import 'dart:io';

import 'journey_report.dart';

void main(List<String> args) {
  final dir = Directory(args.first);
  final files = dir.listSync().whereType<File>().where((f) => RegExp(r'results_p\d\.json$').hasMatch(f.path)).toList()
    ..sort((a, b) => a.path.compareTo(b.path));
  final parts = [for (final f in files) JourneyReport.fromJson(f.readAsStringSync())];
  final all = JourneyReport(
    device: parts.isEmpty ? '?' : parts.first.device,
    results: [for (final p in parts) ...p.results],
    frames: [for (final p in parts) ...p.frames],
    metrics: {for (final p in parts) ...p.metrics},
  );
  File('${dir.path}/RESULTS.md').writeAsStringSync(all.toMarkdown());
  File('${dir.path}/RESULTS.json').writeAsStringSync(all.toJson());
  stdout.writeln('PASS ${all.count(Verdict.pass)} FAIL ${all.count(Verdict.fail)} SLOW ${all.count(Verdict.slow)} NOT RUN ${all.count(Verdict.notRun)}');
  for (final r in all.results.where((r) => r.verdict == Verdict.fail || r.verdict == Verdict.slow)) {
    stdout.writeln('${verdictLabel(r.verdict)} ${r.id}: ${r.detail}');
  }
  exit(all.count(Verdict.fail) > 0 ? 1 : 0);
}
