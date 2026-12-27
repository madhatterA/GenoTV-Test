import 'dart:convert';

import 'package:flutter/material.dart';

import '../platform/adaptive_behavior.dart';
import '../platform/form_factor.dart';
import '../theme/rivulet_tokens.dart';

/// Draws throwaway poster, hero scrim, pill border, and fade primitives once,
/// under the opaque pages, right after frame 1 so the GPU programs needed by
/// Home shelves and route transitions are compiled at startup (Part 08 task 32).
class ShaderWarmup extends StatefulWidget {
  const ShaderWarmup({super.key});

  // 8x8 solid JPEG: the same decode and upload path as a real poster.
  static final _jpeg = base64Decode(
    '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDABALDA4MChAODQ4SERATGCgaGBYWGDEjJR0oOjM9PDkzODdASFxOQERXRTc4UG1RV19iZ2hnPk1xeXBkeFxlZ2P/2wBDARESEhgVGC8aGi9jQjhCY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2NjY2P/wAARCAAIAAgDASIAAhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQAAAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWmp6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEAAwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSExBhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElKU1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwDhaKKKYH//2Q==',
  );

  @override
  State<ShaderWarmup> createState() => _ShaderWarmupState();
}

class _ShaderWarmupState extends State<ShaderWarmup>
    with SingleTickerProviderStateMixin {
  late final AnimationController _scale = AnimationController(
    vsync: this,
    lowerBound: 1,
    upperBound: RivuletFocusMetrics.standard.tileFocusScaleTv,
    duration: const Duration(milliseconds: 250),
  );
  late final Animation<double> _fade = Tween<double>(
    begin: 0.99,
    end: 1.0,
  ).animate(_scale);
  bool _scheduled = false;
  bool _done = false;

  @override
  void initState() {
    super.initState();
    // Schedule immediately after frame 1 so GPU shaders compile without a
    // fixed multi-second delay.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _scheduled) return;
      _scheduled = true;
      final disableAnimations =
          MediaQuery.maybeDisableAnimationsOf(context) ?? false;
      final isTv = AdaptiveBehavior.formFactorOf(context) == FormFactor.tv;
      if (disableAnimations || isTv) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) setState(() => _done = true);
        });
        return;
      }
      _scale.forward().whenComplete(() {
        if (mounted) setState(() => _done = true);
      });
    });
  }

  @override
  void dispose() {
    _scale.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_done) return const SizedBox.shrink();
    final colors = RivuletTokens.of(context).colors;
    return ExcludeSemantics(
      child: FadeTransition(
        opacity: _fade,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 6.3,
              height: 9.1,
              child: ScaleTransition(
                scale: _scale,
                child: RepaintBoundary(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(RivuletRadius.medium),
                    child: Stack(
                      fit: StackFit.expand,
                      children: <Widget>[
                        ColoredBox(color: colors.tintFill),
                        Image.memory(
                          ShaderWarmup._jpeg,
                          fit: BoxFit.cover,
                          gaplessPlayback: true,
                        ),
                        // Warm hero scrim gradient shader.
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: <Color>[
                                colors.scrim.withValues(alpha: 0),
                                colors.scrim,
                              ],
                            ),
                          ),
                        ),
                        // Warm rounded control border shader.
                        DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(
                              RivuletRadius.control,
                            ),
                            border: Border.all(
                              color: colors.hairline,
                              width: 1,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
