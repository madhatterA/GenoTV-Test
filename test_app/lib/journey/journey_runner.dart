// Runs steps, logs every one through the app logger and saves JSON + Markdown.
import 'dart:io';
import 'dart:async';

import 'package:core/core.dart' show buildMode;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show PaintingBinding;

import 'element_driver.dart';
import 'journey_core.dart';
import 'journey_report.dart';
import 'link_check.dart';

Future<JourneyReport> runJourney(
  JourneyContext ctx,
  StepList steps, {
  required String outDir,
  required String tag,
  void Function(JourneyStep s)? onStart,
  void Function(StepResult r)? onResult,
}) async {
  final log = ctx.app.logger;
  // Every step and every action goes to the app's verbose log file.
  await ctx.app.settings.setVerboseLogging(true);
  log.info(
    'JOURNEY start $tag device=${ctx.d.name} build=$buildMode steps=${steps.length}',
  );
  // Checks every clip link in the background; the playback steps wait only for theirs.
  startLinkCheck(log.info);
  ctx.frames.install();
  ctx.watch.install();
  final previousOnError = FlutterError.onError;
  FlutterError.onError = (d) {
    final text =
        '${d.exceptionAsString().split('\n').first} @ ${(d.stack?.toString() ?? '').split('\n').take(60).join(' | ')}';
    if (isHandledArtworkTimeout(d.exception, d.stack)) {
      log.warn(
        'JOURNEY artwork request timed out; placeholder remains visible',
        error: text,
      );
      return;
    }
    ctx.flutterErrors.add(text);
    log.error('JOURNEY flutter error', error: text);
  };
  // An error no code awaited (a lost future) fails the step it happened in.
  final previousUncaught = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    final text =
        'uncaught: $error @ ${stack.toString().split('\n').take(4).join(' | ')}';
    ctx.flutterErrors.add(text);
    log.error('JOURNEY uncaught error', error: text);
    return true;
  };
  final results = await runSteps(
    ctx,
    steps,
    onStart: (s) {
      log.info(
        'JOURNEY ${s.id} start [${s.section}] ${s.title}: ${s.action} (expect: ${s.expectation})',
      );
      onStart?.call(s);
    },
    onResult: (r) {
      log.info(
        'JOURNEY ${r.id} ${verdictLabel(r.verdict)} '
        '${r.seconds?.toStringAsFixed(2) ?? '-'}s ${r.title}: ${r.detail}',
      );
      // Memory after every step: a leak shows as a climb, with the step that caused it.
      final img = PaintingBinding.instance.imageCache;
      log.info(
        'JOURNEY rss ${ProcessInfo.currentRss ~/ (1024 * 1024)} MB step=${r.id}'
        ' img=${img.currentSize}/${img.currentSizeBytes ~/ (1024 * 1024)}MB live=${img.liveImageCount}'
        ' pending=${img.pendingImageCount} max=${img.maximumSizeBytes ~/ (1024 * 1024)}MB',
      );
      onResult?.call(r);
    },
  );
  ctx.frames.uninstall();
  ctx.watch.uninstall();
  final driver = ctx.rawDriver;
  if (driver is TvDriver) {
    ctx.metrics['D-pad key presses'] = '${driver.dpadPresses}';
    ctx.metrics['D-pad walks that needed a direct focus request'] =
        '${driver.dpadFallbacks}: ${driver.fallbackNotes.take(6).join(' | ')}';
  }
  FlutterError.onError = previousOnError;
  PlatformDispatcher.instance.onError = previousUncaught;
  ctx.metrics['Clip links'] = linkCheckSummary();
  final report = JourneyReport(
    device: ctx.d.name,
    results: results,
    frames: ctx.frames.reports,
    metrics: ctx.metrics,
  );
  log.info(
    'JOURNEY end $tag pass=${report.count(Verdict.pass)} '
    'fail=${report.count(Verdict.fail)} slow=${report.count(Verdict.slow)} '
    'notrun=${report.count(Verdict.notRun)}',
  );
  final dir = Directory(outDir)..createSync(recursive: true);
  File('${dir.path}/results_$tag.json').writeAsStringSync(report.toJson());
  File('${dir.path}/results_$tag.md').writeAsStringSync(report.toMarkdown());
  return report;
}

/// Artwork already renders its error placeholder and keeps route retry
/// telemetry. Count only this known network timeout as handled.
bool isHandledArtworkTimeout(Object error, StackTrace? stack) =>
    error is TimeoutException &&
    (stack?.toString().contains('RoutedNetworkImage.fetchTmdb') ?? false);
