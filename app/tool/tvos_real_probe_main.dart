// Runs the real app and writes its widget + render tree before each frame is composited, so the
// tree that crashed the tvOS engine can be read (the simulator shares the Mac's /tmp).
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:video_player/main.dart' as app;

mixin _DumpBeforePaint on RendererBinding {
  var _n = 0;

  @override
  void drawFrame() {
    final only = int.tryParse(_disable.replaceFirst('rrect', ''));  // rrect9 = all
    if (_disable.startsWith('rrect') && only != null) {
      var i = 0;
      void visit(RenderObject o) {
        if (o is RenderClipRRect && (i++ == only || _disable == 'rrect9')) o.clipBehavior = Clip.none;
        o.visitChildren(visit);
      }
      visit(renderView);
    }
    if (const ['stack', 'flex', 'viewport', 'paragraph', 'allclips'].contains(_disable)) {
      void visit(RenderObject o) {
        if ((_disable == 'stack' || _disable == 'allclips') && o is RenderStack) o.clipBehavior = Clip.none;
        if ((_disable == 'flex' || _disable == 'allclips') && o is RenderFlex) o.clipBehavior = Clip.none;
        if ((_disable == 'viewport' || _disable == 'allclips') && o is RenderViewport) o.clipBehavior = Clip.none;
        if (_disable == 'allclips') {
          if (o is RenderClipRRect) o.clipBehavior = Clip.none;
          if (o.runtimeType.toString() == '_RenderTheater') (o as dynamic).clipBehavior = Clip.none;
        }
        o.visitChildren(visit);
      }
      visit(renderView);
    }
    if (_disable == 'theater') {
      void visit(RenderObject o) {
        if (o.runtimeType.toString() == '_RenderTheater') (o as dynamic).clipBehavior = Clip.none;
        o.visitChildren(visit);
      }
      visit(renderView);
    }
    if (++_n <= 8) {
      final root = (this as WidgetsBinding).rootElement;
      File('/tmp/vp-tree-$_n.txt').writeAsStringSync(
        '${root?.toStringDeep()}\n--- render ---\n${renderView.toStringDeep()}',
      );
    }
    super.drawFrame();
  }
}

class _Binding extends BindingBase
    with
        GestureBinding,
        SchedulerBinding,
        ServicesBinding,
        PaintingBinding,
        SemanticsBinding,
        RendererBinding,
        _DumpBeforePaint,
        WidgetsBinding {}

const _disable = String.fromEnvironment('DISABLE');

Future<void> main() async {
  _Binding();
  // Flutter's own switches: show which layer kind trips the tvOS engine check.
  debugDisableClipLayers = _disable.contains('clip');
  debugDisableOpacityLayers = _disable.contains('opacity');
  debugDisablePhysicalShapeLayers = _disable.contains('physical');
  debugDisableShadows = _disable.contains('shadow');
  await app.main();
}
