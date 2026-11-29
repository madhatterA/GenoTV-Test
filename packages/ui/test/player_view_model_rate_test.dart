import 'dart:async';

import 'package:contracts/contracts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ui/src/player/player_view_model.dart';

class _Controller implements PlaybackController {
  @override
  void resetForReuse() {}

  // ignore: close_sinks
  final states = StreamController<PlaybackState>.broadcast();
  @override
  PlaybackState currentState = PlaybackState.initial();
  @override
  Stream<PlaybackState> get state => states.stream;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  final base = PlaybackState.initial();
  late _Controller controller;
  late PlayerViewModel model;
  var notifications = 0;

  setUp(() {
    controller = _Controller();
    addTearDown(controller.states.close);
  });

  PlayerViewModel make() {
    notifications = 0;
    model = PlayerViewModel(controller: controller)
      ..addListener(() => notifications++);
    return model;
  }

  Future<void> tick(WidgetTester tester, int ms) async {
    controller.states.add(base.copyWith(position: Duration(milliseconds: ms)));
    await tester.pump();
  }

  testWidgets('chrome visible: every position tick reaches the UI', (
    tester,
  ) async {
    make();
    for (var i = 1; i <= 4; i++) {
      await tick(tester, i * 250);
    }
    expect(notifications, 4);
    model.dispose();
  });

  testWidgets('chrome hidden: position ticks reach the UI at 1 Hz, last kept', (
    tester,
  ) async {
    make();
    model.chromeVisible = false;
    for (var i = 1; i <= 8; i++) {
      await tick(tester, i * 250);
      await tester.pump(const Duration(milliseconds: 250));
    }
    // 2 s of 4 Hz ticks: first at once, then one per second.
    expect(notifications, lessThanOrEqualTo(3));
    await tester.pump(const Duration(seconds: 1));
    expect(model.position, const Duration(milliseconds: 2000));
    model.dispose();
  });

  testWidgets('chrome hidden: a non-position change is immediate', (
    tester,
  ) async {
    make();
    model.chromeVisible = false;
    await tick(tester, 250);
    final before = notifications;
    controller.states.add(base.copyWith(isPlaying: true));
    await tester.pump();
    expect(notifications, before + 1);
    expect(model.isPlaying, isTrue);
    model.dispose();
  });
}
