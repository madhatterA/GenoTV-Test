// Pure Dart (no Flutter imports): step results, JSON and Markdown rendering.
// Shared by the test wrapper, the merge tool (tool/user_journey/merge.dart)
// and any future in-app runner.
import 'dart:convert';

enum Verdict { pass, fail, slow, notRun }

String verdictLabel(Verdict v) => switch (v) {
  Verdict.pass => 'PASS',
  Verdict.fail => 'FAIL',
  Verdict.slow => 'SLOW',
  Verdict.notRun => 'NOT RUN',
};

class StepResult {
  StepResult({
    required this.id,
    required this.section,
    required this.title,
    required this.action,
    required this.expectation,
    required this.limitSec,
    required this.verdict,
    required this.seconds,
    required this.detail,
  });

  final String id, section, title, action, expectation, detail;
  final double limitSec;
  final Verdict verdict;
  final double? seconds;

  Map<String, Object?> toJson() => {
    'id': id,
    'section': section,
    'title': title,
    'action': action,
    'expectation': expectation,
    'limitSec': limitSec,
    'verdict': verdictLabel(verdict),
    'seconds': seconds,
    'detail': detail,
  };

  static StepResult fromJson(Map<String, dynamic> j) => StepResult(
    id: j['id'] as String,
    section: j['section'] as String,
    title: j['title'] as String,
    action: j['action'] as String,
    expectation: j['expectation'] as String,
    limitSec: (j['limitSec'] as num).toDouble(),
    verdict: Verdict.values.firstWhere((v) => verdictLabel(v) == j['verdict']),
    seconds: (j['seconds'] as num?)?.toDouble(),
    detail: j['detail'] as String,
  );
}

class FrameReport {
  FrameReport(this.label, this.frames, this.buildMs, this.rasterMs, this.over);
  final String label;
  final int frames, over;
  final List<double> buildMs, rasterMs; // [p50, p90, p99]

  Map<String, Object?> toJson() => {
    'label': label,
    'frames': frames,
    'buildMs': buildMs,
    'rasterMs': rasterMs,
    'over16_7': over,
  };

  static FrameReport fromJson(Map<String, dynamic> j) => FrameReport(
    j['label'] as String,
    j['frames'] as int,
    [for (final v in j['buildMs'] as List) (v as num).toDouble()],
    [for (final v in j['rasterMs'] as List) (v as num).toDouble()],
    j['over16_7'] as int,
  );
}

class JourneyReport {
  JourneyReport({
    required this.device,
    required this.results,
    required this.frames,
    this.metrics = const {},
  });
  final String device;
  final List<StepResult> results;
  final List<FrameReport> frames;
  final Map<String, String> metrics;

  String toJson() => const JsonEncoder.withIndent('  ').convert({
    'device': device,
    'results': [for (final r in results) r.toJson()],
    'frames': [for (final f in frames) f.toJson()],
    'metrics': metrics,
  });

  static JourneyReport fromJson(String text) {
    final j = jsonDecode(text) as Map<String, dynamic>;
    return JourneyReport(
      device: j['device'] as String,
      results: [
        for (final r in j['results'] as List)
          StepResult.fromJson(r as Map<String, dynamic>),
      ],
      frames: [
        for (final f in j['frames'] as List)
          FrameReport.fromJson(f as Map<String, dynamic>),
      ],
      metrics: Map<String, String>.from(j['metrics'] as Map),
    );
  }

  int count(Verdict v) => results.where((r) => r.verdict == v).length;

  String toMarkdown() {
    final b = StringBuffer()
      ..writeln('# User journey results ($device)')
      ..writeln()
      ..writeln(
        'PASS ${count(Verdict.pass)} / FAIL ${count(Verdict.fail)} / '
        'SLOW ${count(Verdict.slow)} / NOT RUN ${count(Verdict.notRun)}',
      )
      ..writeln()
      ..writeln('| step | verdict | seconds | limit | what happened |')
      ..writeln('| --- | --- | --- | --- | --- |');
    for (final r in results) {
      b.writeln(
        '| ${r.id} ${_c(r.title)} | ${verdictLabel(r.verdict)} | '
        '${r.seconds?.toStringAsFixed(2) ?? '-'} | '
        '${r.limitSec > 0 ? r.limitSec : '-'} | ${_c(r.detail)} |',
      );
    }
    if (frames.isNotEmpty) {
      b
        ..writeln()
        ..writeln('## Frame timings (ms)')
        ..writeln()
        ..writeln(
          '| phase | frames | build p50/p90/p99 | raster p50/p90/p99 | >16.7 ms |',
        )
        ..writeln('| --- | --- | --- | --- | --- |');
      for (final f in frames) {
        String t(List<double> v) => v.map((e) => e.toStringAsFixed(1)).join('/');
        b.writeln(
          '| ${f.label} | ${f.frames} | ${t(f.buildMs)} | ${t(f.rasterMs)} | ${f.over} |',
        );
      }
    }
    if (metrics.isNotEmpty) {
      b
        ..writeln()
        ..writeln('## Metrics')
        ..writeln();
      metrics.forEach((k, v) => b.writeln('- $k: $v'));
    }
    final rerun = [
      for (final r in results)
        if (r.verdict == Verdict.fail || r.verdict == Verdict.slow) r.id,
    ];
    if (rerun.isNotEmpty) {
      b
        ..writeln()
        ..writeln('Rerun line (paste into test_app/assets/rerun.txt):')
        ..writeln()
        ..writeln('    $device: ${rerun.join(', ')}');
    }
    return b.toString();
  }

  static String _c(String s) => s.replaceAll('|', '/').replaceAll('\n', ' ');
}
