// GenoTV Test: the real app (same composition, same screens) plus a self-test
// Test page in the sidebar that runs every test inside the app.
import 'dart:async';

import 'package:core/core.dart';
import 'package:flutter/material.dart';
import 'package:ui/ui.dart' show InputTiming;
import 'package:video_player/composition.dart';

import 'journey/self_test_overlay.dart';

const _autoRun = String.fromEnvironment('GENOTV_AUTORUN');

Future<void> main() async {
  InputTiming.flowBegin('start');
  WidgetsFlutterBinding.ensureInitialized();
  installNetworkPolicy();
  final composition = await AppComposition.create();
  composition.startAfterFirstFrame();
  runApp(
    SelfTestHost(composition: composition, autoRunSections: _autoRun),
  );
  WidgetsBinding.instance.addPostFrameCallback((_) => InputTiming.flowMark('start', 'first_frame'));
}
